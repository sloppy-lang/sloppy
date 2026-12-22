#+build !wasi
package sloppy

import "core:strings"
import "core:testing"

@(test)
lab_lambda_f32_and_void :: proc(t: ^testing.T) {
	file := new(Source_File)
	file.path, file.text = "f32void.slop", `
fn adjust(bias: f32): fn(f32): f32 { return x => x + bias }
fn main() {
  print("${float(adjust(f32(1.5))(f32(2.0)))}")
  let r: Result<void, Error> = Ok()
  if let Ok(v) = r {
    let h = (x: void) => 11
    print("${h(v)}")
  }
}
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	p: Lab_IR_Program
	if !testing.expect_value(t, lab_ir_program(file, &p), "") do return
	defer p.gen^ = {}
	entries: [dynamic]Lab_Function
	if !testing.expect_value(t, lab_ir_resolve(&p, &entries), "") do return
	testing.expect_value(t, lab_verify(p.module), "")
	bodies := 0
	for fn in p.module.functions {
		if !strings.has_prefix(fn.name, "lab_fn_lambda_") do continue
		bodies += 1
		testing.expect_value(t, len(fn.params), fn.display == "closure in adjust" ? 2 : 1)
		for kind, i in fn.params do testing.expect(t, kind == .I64 && !fn.takes[i])
		testing.expect_value(t, fn.result, .I64)
	}
	testing.expect_value(t, bodies, 2)
}
