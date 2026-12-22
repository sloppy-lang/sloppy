#+build !wasi
package sloppy

import "core:strings"
import "core:testing"

@(test)
lab_arithmetic_keeps_the_rule :: proc(t: ^testing.T) {
	file := new(Source_File)
	file.path, file.text = "quantity.slop", `
type Quantity(int): Arithmetic where self > 0
fn scaled(q: Quantity, by: int): Quantity { return q * by }
fn main() { print(debug(scaled(Quantity(3), 0).value)) }
`
	check_program(file)
	if !testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file)) do return
	// Multiplication by zero doesn't overflow, but its result is not a Quantity.
	p: Lab_IR_Program
	if !testing.expect_value(t, lab_ir_program(file, &p), "") do return
	defer p.gen^ = {}
	rule := ""
	for fn in p.module.functions do if fn.display == "$where_Quantity" do rule = strings.trim_prefix(fn.name, "lab_")
	testing.expect(t, rule != "", "the rule isn't in the program")
	for fn in p.module.functions {
		if fn.display != "scaled" do continue
		for call in fn.calls do if call.instance == rule do return
	}
	testing.expect(t, false, "missing Quantity rule in scaled")
}

@(test)
a_type_that_grows_without_end_is_said :: proc(t: ^testing.T) {
	for each in ([][2]string{
		{"fn grow<T>(x: T) { grow([x]) }\nfn main() { grow(1) }\n", "`grow` is given a type 49 deep"},
		{"fn nest<T>(x: T, n: int): string {\n  if n == 0 { return \"${x}\" }\n  return nest([x], n - 1)\n}\nfn main() { print(nest(1, 3)) }\n", "`nest` is given a type 49 deep"},
	}) {
		file := new(Source_File)
		file.path, file.text = "nested.slop", each[0]
		check_program(file)
		testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
		lower_to_check(file)
		testing.expectf(t, strings.contains(format_diagnostics(file), each[1]), "%s", format_diagnostics(file))
	}
}
