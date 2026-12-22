#+build !wasi
package sloppy

import "core:os"
import "core:strings"
import "core:testing"

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_callback_call_plan :: proc(t: ^testing.T) {
	if !lab_forward_native_supported() do return
	old, early, apart, layout := lab_enabled, lab_early, positions_apart, c_layout
	defer lab_enabled, lab_early, positions_apart, c_layout = old, early, apart, layout
	size, set := os.lookup_env("SLOPPY_SPLIT_BYTES", context.allocator)
	defer {
		if set do os.set_env("SLOPPY_SPLIT_BYTES", size)
		else do os.unset_env("SLOPPY_SPLIT_BYTES")
	}
	lab_enabled, lab_early, positions_apart = true, false, true
	file := new(Source_File)
	file.path, file.internal = "plans.slop", true
	file.text = `
fn show(a: int, b: int? = None, c: string? = None, d: float = 1.25,
        e: int = 0, f: int = 0, g: int = 0, h: int = 0, i: int = 0, j: int = 0,
        k: int = 0, l: int = 0, m: int = 0, n: int = 0, o: int = 0, p: int = 0,
        x: bool = false, y: bool = false,
        child: fn(): int) { print(debug(a + child() + (if x || y { 1 } else { 0 }))) }
fn run(f: fn(int): void) { f(3) }
fn note(i: int) { print(debug(i)) }
fn via(f: fn(): int): int { return f() }
fn group(a: fn(): int, b: fn(): int, c: fn(): int, d: fn(): int,
         e: int = 0, f: int = 0, g: int = 0, h: int = 0, i: int = 0, j: int = 0,
         k: int = 0, l: int = 0, m: int = 0, n: int = 0, o: int = 0, p: int = 0, q: int = 0) {
  print(debug(via(a) + via(b) + via(c) + via(d)))
}
fn main() {
  yield()
  let s = debug(45)
  run(n => {
    note(n)
    group(() => n, () => n, () => n, () => n)
    show(n, child: () => s.length)
    show(n, child: () => s.length + n)
  })
  run(n => {
    let positive = n > 0
    if positive && n < 10 {
      show(if !positive { 17 } else { n }, x: !positive, y: positive || !positive, child: () => s.length)
    }
  })
  run(n => {
    defer print(s)
    show(n, child: () => s.length)
  })
}
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	os.set_env("SLOPPY_SPLIT_BYTES", "1000000")
	_ = generate_c(file, .Program)
	before, _, _ := lab_module()
	ir := lab_json(before)
	os.set_env("SLOPPY_SPLIT_BYTES", "1")
	_ = generate_c(file, .Program)
	after, _, _ := lab_module()
	testing.expect(t, ir == lab_json(after))
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_callback_task_exits :: proc(t: ^testing.T) {
	old, early, apart, layout := lab_enabled, lab_early, positions_apart, c_layout
	defer lab_enabled, lab_early, positions_apart, c_layout = old, early, apart, layout
	size, set := os.lookup_env("SLOPPY_SPLIT_BYTES", context.allocator)
	defer {
		if set do os.set_env("SLOPPY_SPLIT_BYTES", size)
		else do os.unset_env("SLOPPY_SPLIT_BYTES")
	}
	os.set_env("SLOPPY_SPLIT_BYTES", "1")
	lab_enabled, lab_early, positions_apart = true, false, true
	file := new(Source_File)
	file.path, file.internal = "exits.slop", true
	file.text = `
fn forward(child: fn(): void) { child() }
fn show(a: string, b: string, c: string, d: string, e: int = 0,
        f: int = 0, g: int = 0, h: int = 0, i: int = 0, j: int = 0,
        k: int = 0, l: int = 0, m: int = 0, n: int = 0, o: int = 0, p: int = 0,
        z0: int = 0, z1: int = 0, z2: int = 0, z3: int = 0, z4: int = 0, z5: int = 0, z6: int = 0, z7: int = 0, z8: int = 0, z9: int = 0, z10: int = 0, z11: int = 0, z12: int = 0, z13: int = 0, z14: int = 0, z15: int = 0, z16: int = 0, z17: int = 0,
        child: fn(): void) {
  if a.length + b.length + c.length + d.length == 0 { panic("empty") }
  forward(child)
}
fn main() {
  yield()
  let s = debug(1)
  let run = () => {
    show(s, s, s, s, child: () => {})
    show(debug(2), s, s, s, child: () => {})
    show(debug(3), debug(4), debug(5), debug(6), child: () => {})
    show(s, s, s, s, child: () => { panic("last") })
  }
  run()
  show(debug(7), "a", "b", "c", child: () => {})
}
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	text := generate_c(file, .Program)
	// Forwarding the child requires a real heap owner. Arguments are
	// released left to right. Overflowing the
	// three slots leaves the first two releases ahead of the combined check.
	testing.expect_value(t, strings.count(text, "if (fn_0_end1("), 1)
	testing.expect(t, strings.contains(text, "if (fn_0_end2(sl_t4, sl_t6))"))
	testing.expect(t, strings.contains(text, "sl_release(sl_t8);\nsl_release(sl_t9);\nif (fn_0_end3(sl_t10, sl_t11, sl_t13))"))
	testing.expect(t, strings.contains(text, "sl_release(sl_t16);\n}\nreturn 0;"))
	// In the ordinary fallback the final call still checks the task flag.
	testing.expect_value(t, strings.count(text, "if (fn_0_end2("), 2)
	body := text
	for line in strings.split_lines_iterator(&body) {
		if strings.contains(line, "_f_show_lent(") do testing.expect(t, !strings.contains(line, "SlUnit sl_t"))
	}
	module, _, _ := lab_module()
	ir := lab_json(module)
	lab_early = true
	early_text := generate_c(file, .Program)
	testing.expect(t, text == early_text)
	module, _, _ = lab_module()
	testing.expect(t, ir == lab_json(module))
	// Direct invocation can keep an uncounted environment locally.
	// It does not contribute a release or split the argument batch.
	direct := new(Source_File)
	direct.path, direct.internal = "direct.slop", true
	direct.text, _ = strings.replace_all(file.text, "forward(child)", "child()")
	check_program(direct)
	if !testing.expect(t, !program_has_errors(direct)) do return
	local := generate_c(direct, .Program)
	testing.expect(t, strings.contains(local, " = &esl_t"))
	testing.expect(t, strings.contains(local, "sl_release(sl_t8);\nif (fn_0_end3(sl_t9, sl_t10, sl_t11))"))
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_split_closure_captures :: proc(t: ^testing.T) {
	old, early, layout := lab_enabled, lab_early, c_layout
	defer lab_enabled, lab_early, c_layout = old, early, layout
	size, set := os.lookup_env("SLOPPY_SPLIT_BYTES", context.allocator)
	defer {
		if set do os.set_env("SLOPPY_SPLIT_BYTES", size)
		else do os.unset_env("SLOPPY_SPLIT_BYTES")
	}
	lab_enabled, lab_early = true, false
	file := new(Source_File)
	file.path, file.text = "captures.slop", `
fn run(draw: fn(int): void) { draw(4) }
// Keep the caller in C by exceeding the lab argument limit of 32 words.
fn show(a: int = 0, b: int = 0, c: int = 0, d: int = 0, e: int = 0,
        f: int = 0, g: int = 0, h: int = 0, i: int = 0, j: int = 0,
        k: int = 0, l: int = 0, m: int = 0, n: int = 0, o: int = 0, p: int = 0,
        z0: int = 0, z1: int = 0, z2: int = 0, z3: int = 0, z4: int = 0, z5: int = 0, z6: int = 0, z7: int = 0, z8: int = 0, z9: int = 0, z10: int = 0, z11: int = 0, z12: int = 0, z13: int = 0, z14: int = 0, z15: int = 0, z16: int = 0, z17: int = 0,
        child: fn(): int) { print(debug(child())) }
fn main() {
  let a = debug(123)
  let b = debug(45)
  // The call to show keeps this body in C even when all its parameters lower.
  let discard = (x: string, y: string, n: f32, z: string, w: string) => {
    show(child: () => 1)
  }
  discard(a, b, 1.0, b, a)
  show(child: () => 1)
  run(n => {
    show(child: () => a.length + b.length)
    show(child: () => a.length + n)
  })
}
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	os.set_env("SLOPPY_SPLIT_BYTES", "1000000")
	one := generate_c(file, .Program)
	before, _, _ := lab_module()
	ir := lab_json(before)
	testing.expect(t, !strings.contains(one, "fn_0_env"))
	testing.expect(t, !strings.contains(one, "fn_0_rel4"))
	os.set_env("SLOPPY_SPLIT_BYTES", "1")
	split := generate_c(file, .Program)
	after, _, _ := lab_module()
	testing.expect(t, ir == lab_json(after))
	// The one in `run`'s closure, and that closure itself.
	testing.expect_value(t, strings.count(split, " = fn_0_env2("), 2)
	testing.expect_value(t, strings.count(split, " = fn_0_env(sizeof("), 1)
	testing.expect(t, strings.contains(split, "->sl_c0 = lab_ref_get_obj("))
	// Release the owned parameters in reverse order, skipping the scalar.
	testing.expect(t, strings.contains(split, "fn_0_rel4(sl_v5, sl_v4, sl_v2, sl_v1);"))
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_lambda_entries :: proc(t: ^testing.T) {
	old, early, layout := lab_enabled, lab_early, c_layout
	defer lab_enabled, lab_early, c_layout = old, early, layout
	lab_enabled, lab_early = true, false
	file := new(Source_File)
	file.path = "lambda.slop"
	file.text = `
fn direct(): fn(bool, string): string {
  return (keep, word) => if keep { word } else { "none" }
}
fn join(s: string, other: string): string { return "${s}${other}" }
fn capture(s: string): fn(string): string { return other => join(s, other) }
type Shade(int)
fn paint(scale: float, shade: Shade, label: string): fn(string): string {
  return suffix => "${scale.fixed(2)}:${shade.value}:${join(label, suffix)}"
}
fn scaleBy(scale: float): fn(float): float { return x => x * scale }
fn leaf(n: int): fn(int): int { return x => x + n }
type Packet(Bytes)
fn main() {
  let id = (x: Packet) => x
  print(id(Packet(Bytes.new([65]))).value.toHex())
  print(capture("prefix")(direct()(true, "suffix")))
  print(paint(scaleBy(0.5)(3.0), Shade(7), "dark")("er"))
  print(debug(leaf(1)(2)))
}
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	text := generate_c(file, .Program)
	module, _, _ := lab_module()
	testing.expect_value(t, lab_verify(module), "")
	bodies, total, direct := lab_lambda_counts()
	testing.expect_value(t, total, 6)
	testing.expect_value(t, bodies, 5) // all but the one that takes a Packet
	testing.expect_value(t, direct, 1)
	for fn in module.functions {
		if !strings.has_prefix(fn.name, "lab_fn_lambda_") do continue
		if strings.contains(fn.name, "_f_direct_") {
			testing.expect(t, len(fn.params) == 3 && fn.params[0] == .Obj && !fn.takes[0] &&
			               fn.params[1] == .Bool && fn.params[2] == .Str && fn.takes[2])
			testing.expect(t, strings.contains(text, tprintf("extern SlString * %s(SlClosure *self", fn.name)))
		} else if strings.contains(fn.name, "_f_paint_") {
			testing.expect(t, len(fn.params) == 4 && fn.params[0] == .I64 && fn.params[1] == .I64 &&
			               fn.params[2] == .Str && !fn.takes[2] && fn.params[3] == .Str && fn.takes[3])
			testing.expect(t, strings.contains(text, "memcpy(&bits0, &env->sl_c0, sizeof bits0);"))
			testing.expect(t, strings.contains(text, tprintf("return %s(bits0, env->sl_c1, env->sl_c2, sl_a0);", fn.name)))
		} else if strings.contains(fn.name, "_f_leaf_") || strings.contains(fn.name, "_f_scaleBy_") {
			testing.expect(t, len(fn.params) == 2 && fn.params[0] == .I64 && fn.params[1] == .I64)
		} else if !strings.contains(fn.name, "_f_main_") {
			testing.expect(t, strings.contains(fn.name, "_f_capture_"))
			testing.expect(t, len(fn.params) == 2 && fn.params[0] == .Str && !fn.takes[0] &&
			               fn.params[1] == .Str && fn.takes[1])
			testing.expect(t, strings.contains(text, tprintf("return %s(env->sl_c0, sl_a0);", fn.name)))
		}
	}
	ir := lab_json(module)
	lab_early = true
	generate_c(file, .Program)
	module, _, _ = lab_module()
	testing.expect(t, ir == lab_json(module))
}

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

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_wide_capture_entries :: proc(t: ^testing.T) {
	old, early, layout := lab_enabled, lab_early, c_layout
	defer lab_enabled, lab_early, c_layout = old, early, layout
	size, set := os.lookup_env("SLOPPY_SPLIT_BYTES", context.allocator)
	defer {
		if set do os.set_env("SLOPPY_SPLIT_BYTES", size)
		else do os.unset_env("SLOPPY_SPLIT_BYTES")
	}
	lab_enabled, lab_early = true, false
	file := new(Source_File)
	file.path, file.text = "wide_captures.slop", `
fn add6(a: int, b: int, c: int, d: int, e: int, f: int): int { return a + b + c + d + e + f }
fn emit(x: int): void { print(debug(x)) }
fn make(flag: bool, text: string, n: int): fn(int, int, int, int, int, int): int {
  return (a, b, c, d, e, f) => {
    if flag { return add6(a, b, c, d, e, f) + text.length + n }
    return add6(f, e, d, c, b, a) + n
  }
}
fn makeVoid(a: int, b: int, c: int, d: int): fn(int, int, int, int, int, int): void {
  return (p, q, r, s, t, u) => { emit(a + b + c + d + p + q + r + s + t + u) }
}
fn main() {
  print(debug(make(flag: true, text: "xy", n: 3)(1, 2, 3, 4, 5, 6)))
  makeVoid(1, 2, 3, 4)(1, 2, 3, 4, 5, 6)
}
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	os.set_env("SLOPPY_SPLIT_BYTES", "1")
	split := generate_c(file, .Program)
	module, _, _ := lab_module()
	testing.expect_value(t, lab_verify(module), "")
	bodies, total, _ := lab_lambda_counts()
	testing.expect_value(t, total, 2)
	testing.expect_value(t, bodies, 2)
	seen := 0
	for cb in lab_callbacks() {
		if strings.contains(cb.name, "_f_make_") {
			testing.expect(t, cb.count == 3 && cb.args == 6 && !cb.unit && cb.target != "")
			testing.expect(t, cb.offsets[0] == -24 && cb.offsets[1] == 32 && cb.offsets[2] == 40)
			seen += 1
		} else if strings.contains(cb.name, "_f_makeVoid_") {
			testing.expect(t, cb.count == 4 && cb.args == 6 && cb.unit && cb.target != "")
			testing.expect(t, cb.offsets[0] == 24 && cb.offsets[1] == 32 &&
			               cb.offsets[2] == 40 && cb.offsets[3] == 48)
			seen += 1
		}
		testing.expect(t, !strings.contains(split, cb.target),
		               tprintf("split C still contains native target %s", cb.target))
		result := cb.unit ? "SlUnit" : "int64_t"
		testing.expect(t, strings.contains(split, tprintf("extern %s %s(SlClosure *self", result, cb.name)))
	}
	testing.expect_value(t, seen, 2)
	ir := lab_json(module)
	os.set_env("SLOPPY_SPLIT_BYTES", "1000000")
	one := generate_c(file, .Program)
	module, _, _ = lab_module()
	testing.expect(t, ir == lab_json(module))
	testing.expect(t, strings.contains(one, "lab_fn_lambda_"))
}
