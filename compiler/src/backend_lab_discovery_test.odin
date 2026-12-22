#+build !wasi
package sloppy

import "core:strings"
import "core:testing"

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_scalar_checked_sites :: proc(t: ^testing.T) {
	old, early, apart, layout := lab_enabled, lab_early, positions_apart, c_layout
	defer lab_enabled, lab_early, positions_apart, c_layout = old, early, apart, layout
	lab_enabled, positions_apart = true, true
	file := new(Source_File)
	file.path, file.text = "cost.slop", `
fn cost(n: int): int {
  let value = n * 5
  if value > 2 { return 2 + (value - 2) / 2 }
  return value
}
fn total(n: int): int {
  var sum = 0
  sum += cost(n)
  return sum
}
fn main() { print(debug(total(5))) }
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	lab_early = false
	generate_c(file, .Program)
	before, _, _ := lab_module()
	ir := lab_json(before)
	lab_early = true
	text := generate_c(file, .Program)
	after, _, _ := lab_module()
	testing.expect(t, ir == lab_json(after))
	testing.expect(t, !strings.contains(text, "_f_cost_at"))
	testing.expect(t, !strings.contains(text, "_f_total_at"))
	testing.expect(t, lab_skipped() >= 2)
}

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

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_direct_call_plan :: proc(t: ^testing.T) {
	old, early, apart, layout := lab_enabled, lab_early, positions_apart, c_layout
	defer lab_enabled, lab_early, positions_apart, c_layout = old, early, apart, layout
	lab_enabled, positions_apart = true, true
	file := new(Source_File)
	file.path, file.internal = "planned.slop", true
	file.text = `
type Row = { text: string }
fn pass<T>(value: T): T { return value }
fn Row.choose(self, other: string): string {
  if self.text.length > 1 { return self.text }
  return other
}
fn fresh(text: string): Row { return Row { text: pass(text) } }
fn pick(xs: List<Row>): string {
  let rows = xs.take(2)
  return (rows.last() ?? fresh("")).choose(pass("small"))
}
fn project(x: Result<string, int>): string { return x.ok() ?? "error" }
fn main() {
  yield()
  print(pick([fresh("one"), fresh("two")]))
  print(project(Ok("three")))
}
`
	lab_check_plan(t, file)
	testing.expect_value(t, lab_skipped(), 9)
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_direct_loop_moves_and_sites :: proc(t: ^testing.T) {
	old, early, apart, layout := lab_enabled, lab_early, positions_apart, c_layout
	defer lab_enabled, lab_early, positions_apart, c_layout = old, early, apart, layout
	lab_enabled, positions_apart = true, true
	file := new(Source_File)
	file.path = "sites.slop"
	file.text = `
fn shout(s: string): string { return s.upper() }
fn count(words: List<string>): int {
  var n = 0
  for word in words { n += shout(word).length }
  return n
}
fn first(words: List<string>): string { return words[0] }
fn same(a: string, b: string): bool { return a == b }
fn check(words: List<string>): bool {
  return same(b: first(words), a: shout("one"))
}
fn main() {
  yield()
  let words = ["one", "two"]
  if check(words) { print("same") }
  print(debug(count(words)))
}
`
	lab_check_plan(t, file)
	testing.expect(t, program_uses_tasks() && lab_skipped() >= 2)
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_direct_branch_results :: proc(t: ^testing.T) {
	old, early, apart, layout := lab_enabled, lab_early, positions_apart, c_layout
	defer lab_enabled, lab_early, positions_apart, c_layout = old, early, apart, layout
	lab_enabled, positions_apart = true, true
	file := new(Source_File)
	file.path = "branches.slop"
	file.text = `
type Style = | Loud | Quiet
fn choose(style: Style, text: string, fallback: string): string {
  return if text == "" {
    fallback
  } else if text.length == 1 {
    text
  } else {
    match style {
      .Loud => { let result = text; result }
      .Quiet => fallback
    }
  }
}
fn main() { print(choose(Style.Loud, "hello", "empty")) }
`
	lab_check_plan(t, file)
	testing.expect(t, lab_skipped() >= 2)
}

lab_check_plan :: proc(t: ^testing.T, file: ^Source_File) {
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	lab_early = false
	before := generate_c(file, .Program)
	module, _, _ := lab_module()
	ir := lab_json(module)
	parts := split_c(before, 5)
	lab_early = true
	after := generate_c(file, .Program)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	module, _, _ = lab_module()
	testing.expect(t, lab_json(module) == ir)
	testing.expect(t, before == after)
	direct := split_c(after, 5)
	for _, i in parts.files do testing.expect(t, part_text(parts, i) == part_text(direct, i))
}
