#+build linux
package sloppy

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Arithmetic on numbers of 1, 2 or 4 bytes (ABI 12, lab_mem_narrow): what has only its low bytes is read only through them.
@(test)
narrow_operations_are_verified :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	make_fn :: proc(code: ..Lab_Op) -> Lab_Function {
		f := Lab_Function{name = "narrow", result = .I64}
		append(&f.params, Lab_Kind.I64, Lab_Kind.I64)
		append(&f.code, ..code)
		return f
	}
	a, b := Lab_Op{op = .Arg, kind = .I64, a = 0}, Lab_Op{op = .Arg, kind = .I64, a = 1}
	zext := Lab_Op{op = .Extend, kind = .I64, a = 0, line = 4}
	sext := Lab_Op{op = .Extend, kind = .I64, a = 0, line = 4, value = 1}
	sum := Lab_Op{op = .Offset, kind = .I64, a = 0, b = 1, value = 1, line = 4}
	good := [?]Lab_Function {
		make_fn(a, b, sum, {op = .Extend, kind = .I64, a = 2, line = 4}, {op = .Return, a = 3}),
		make_fn(a, b, sum, {op = .Extend, kind = .I64, a = 2, line = 2, value = 1}, {op = .Return, a = 3}), // fewer bytes
		make_fn(a, b, {op = .Wmul, kind = .I64, a = 0, b = 1, line = 2}, {op = .Xor, kind = .I64, a = 2, b = 0, line = 2}, {op = .Extend, kind = .I64, a = 3, line = 2}, {op = .Return, a = 4}),
		make_fn(a, b, zext, {op = .Shr, kind = .I64, a = 2, b = 1, line = 4}, {op = .Return, a = 3}), // already extended
		make_fn(a, b, sext, {op = .Extend, kind = .I64, a = 1, line = 4, value = 1}, {op = .Div, kind = .I64, a = 2, b = 3, line = 4, value = 1}, {op = .Return, a = 4}),
		make_fn(a, b, zext, {op = .Extend, kind = .I64, a = 1, line = 4}, {op = .Add, kind = .I64, a = 2, b = 3, line = 4, target = 6}, {op = .Return, a = 4}, {op = .Return, a = 0}),
		make_fn(a, b, {op = .Div, kind = .I64, a = 0, b = 1, line = 8}, {op = .Return, a = 2}), // u64's: UDIV
		make_fn(a, b, {op = .Rem, kind = .I64, a = 0, b = 1, line = 8}, {op = .Return, a = 2}),
	}
	for &f, i in good do testing.expectf(t, lab_verify_memory(&f) == "", "case %d: %s", i, lab_verify_memory(&f))
	bad := [?]Lab_Function {
		make_fn(a, b, sum, {op = .Return, a = 2}), // what's above its bytes
		make_fn(a, b, sum, {op = .Eq, kind = .Bool, a = 2, b = 0}, {op = .When, a = 3, target = 5}, {op = .Return, a = 0}, {op = .Return, a = 1}),
		make_fn(a, b, {op = .Offset, kind = .I64, a = 0, b = 1, value = 1, line = 2}, {op = .Extend, kind = .I64, a = 2, line = 4}, {op = .Return, a = 3}), // more bytes than it has
		make_fn(a, b, {op = .Offset, kind = .I64, a = 0, b = 1, value = 8, line = 4}, {op = .Extend, kind = .I64, a = 2, line = 4}, {op = .Return, a = 3}), // scaled
		make_fn(a, b, {op = .Offset, kind = .I64, a = 0, b = 1, value = 1, line = 3}, {op = .Extend, kind = .I64, a = 2, line = 2}, {op = .Return, a = 3}), // not a width
		make_fn(a, b, sum, {op = .Shl, kind = .I64, a = 0, b = 2, line = 4}, {op = .Extend, kind = .I64, a = 3, line = 4}, {op = .Return, a = 4}), // shifted by what's partly unknown
		make_fn(a, b, {op = .Shr, kind = .I64, a = 0, b = 1, line = 4}, {op = .Return, a = 2}), // not extended
		make_fn(a, b, sext, {op = .Shr, kind = .I64, a = 2, b = 1, line = 4}, {op = .Return, a = 3}), // extended with its sign
		make_fn(a, b, zext, {op = .Div, kind = .I64, a = 2, b = 2, line = 4, value = 1}, {op = .Return, a = 3}), // of the other sign
		make_fn(a, b, zext, {op = .Add, kind = .I64, a = 2, b = 2, line = 2, target = 5}, {op = .Return, a = 3}, {op = .Return, a = 0}), // only of 4 bytes
		make_fn(a, b, {op = .Add, kind = .I64, a = 0, b = 1, line = 4, target = 4}, {op = .Return, a = 2}, {op = .Return, a = 0}), // not extended
		make_fn(a, b, zext, {op = .Add, kind = .I64, a = 2, b = 2, line = 4, target = 5}, {op = .Return, a = 3}, {op = .Return, a = 3}), // nothing made where it goes
		make_fn(a, b, {op = .Div, kind = .I64, a = 0, b = 1, line = 8, value = 1}, {op = .Return, a = 2}), // a word's signed one has no width
		make_fn(a, b, {op = .Shr, kind = .I64, a = 0, b = 1, line = 8}, {op = .Return, a = 2}), // only DIV and REM have 8
	}
	for &f, i in bad do testing.expectf(t, lab_verify_memory(&f) != "", "case %d was accepted", i)
}

// Each narrow operation, written by native.so (or the writer SLOPPY_LAB_PLUGIN names), gives what C gives for a number of that type, as
// sloppy.h has it: `+%` as a cast of the words' sum, `+` as __builtin_add_overflow, shifts and division as SL_SHL, SL_SHR and SL_DIV
// do once the operands are in range. Check both the debug and the release entry where the writer has both.
@(test)
narrow_operations_agree_with_c :: proc(t: ^testing.T) {
	when ODIN_ARCH != .amd64 do return
	else {
		plugin := os.get_env("SLOPPY_LAB_PLUGIN", context.allocator)
		if plugin == "" {
			plugin = "build/kit/native.so"
			if !path_exists(plugin) do return
		}
		temp := os.get_env("TMPDIR", context.allocator)
		work := fmt.aprintf("%s/sloppy-lab-narrow-%d", temp != "" ? temp : "/tmp", os.get_pid())
		if !testing.expect(t, os.make_directory(work) == nil) do return
		defer os.remove_all(work)
		Case :: struct {
			name, c: string,
			op: Lab_Opcode,
			value: i64, // OFFSET's
			width: int,
			sign: bool,
			checked: bool,
			shift: bool, // b is a count, not a number of the type
			divides: bool,
		}
		cases := make([dynamic]Case)
		types := [?]string{"", "int8_t", "int16_t", "", "int32_t", "", "", "", "int64_t"}
		// And u64's division and remainder, the word's UDIV and UREM, by anything but 0: by u64.max too, which SL_DIV in sloppy.h gets wrong.
		append(&cases, Case{"div", "(uint64_t)(x / y)", .Div, 0, 8, false, false, false, true})
		append(&cases, Case{"rem", "(uint64_t)(x % y)", .Rem, 0, 8, false, false, false, true})
		for width in ([]int{1, 2, 4}) do for sign in ([]bool{false, true}) {
			T := sign ? types[width] : strings.concatenate({"u", types[width]})
			wrap :: proc(T, op: string) -> string {return fmt.aprintf("(%s)((uint64_t)x %s (uint64_t)y)", T, op)}
			append(&cases, Case{"add", wrap(T, "+"), .Offset, 1, width, sign, false, false, false})
			append(&cases, Case{"sub", wrap(T, "-"), .Offset, -1, width, sign, false, false, false})
			append(&cases, Case{"wmul", wrap(T, "*"), .Wmul, 0, width, sign, false, false, false})
			append(&cases, Case{"and", wrap(T, "&"), .And, 0, width, sign, false, false, false})
			append(&cases, Case{"or", wrap(T, "|"), .Or, 0, width, sign, false, false, false})
			append(&cases, Case{"xor", wrap(T, "^"), .Xor, 0, width, sign, false, false, false})
			append(&cases, Case{"shl", fmt.aprintf("(%s)((uint64_t)x << n)", T), .Shl, 0, width, sign, false, true, false})
			append(&cases, Case{sign ? "sar" : "shr", fmt.aprintf("(%s)(x >> n)", T), sign ? .Sar : .Shr, 0, width, sign, false, true, false})
			append(&cases, Case{"div", fmt.aprintf("(%s)(x / y)", T), .Div, 0, width, sign, false, false, true})
			append(&cases, Case{"rem", fmt.aprintf("(%s)(x %% y)", T), .Rem, 0, width, sign, false, false, true})
			if width == 4 {
				for op in ([]string{"add", "sub", "mul"}) {
					code := op == "add" ? Lab_Opcode.Add : op == "sub" ? .Sub : .Mul
					append(&cases, Case{fmt.aprintf("checked_%s", op), fmt.aprintf("({{ %s r; __builtin_%s_overflow(x, y, &r) ? GONE : (int64_t)r; }})", T, op), code, 0, width, sign, true, false, false})
				}
			}
		}
		functions := make([dynamic]Lab_Function)
		driver := strings.builder_make()
		strings.write_string(&driver, "#include <stdint.h>\n#include <stdio.h>\n#define GONE ((int64_t)1 << 40)\n")
		strings.write_string(&driver, "static const int64_t values[] = {0, 1, 2, 3, 7, -1, -2, -3, 31, 32, 127, 128, 255, 256, 32767, 32768, 65535, 65536, 0x7fffffff, 0x80000000, 0xffffffff, -0x80000000LL, -0x7fffffffLL, 0x123456789LL, -0x123456789LL, INT64_MAX, INT64_MIN, INT64_MIN + 1, 0x100000000LL, 0x7ffffffffffffffeLL};\n")
		strings.write_string(&driver, "int main(void) {\n  int wrong = 0, made = 0;\n  const int count = sizeof values / sizeof *values;\n")
		for c, i in cases {
			T := c.sign ? types[c.width] : strings.concatenate({"u", types[c.width]})
			name := fmt.aprintf("narrow_%s_%s%d", c.name, c.sign ? "i" : "u", 8 * c.width)
			b: Lab_Mem_Builder
			b.fn = Lab_Function{name = name, result = .I64}
			append(&b.fn.params, Lab_Kind.I64, Lab_Kind.I64)
			lab_mem_op(&b, .Arg, .I64, 0)
			lab_mem_op(&b, .Arg, .I64, 1)
			x, y := 0, 1
			if c.width < 8 {
				x = lab_mem_op(&b, .Extend, .I64, 0, value = c.sign ? 1 : 0, width = c.width)
				if !c.shift do y = lab_mem_op(&b, .Extend, .I64, 1, value = c.sign ? 1 : 0, width = c.width)
			}
			if c.width == 8 {
				lab_mem_op(&b, .Return, a = lab_mem_narrow(&b, c.op, x, y, 8, false))
			} else if c.checked {
				made := lab_mem_op(&b, c.op, .I64, x, y, c.sign ? 1 : 0, c.width)
				lab_mem_op(&b, .Return, a = made)
				lab_mem_land(&b, made)
				lab_mem_op(&b, .Return, a = lab_mem_const(&b, i64(1) << 40))
			} else {
				made := lab_mem_narrow(&b, c.op, x, y, c.width, c.sign, c.value)
				lab_mem_op(&b, .Return, a = lab_mem_op(&b, .Extend, .I64, made, value = c.sign ? 1 : 0, width = c.width))
			}
			testing.expectf(t, lab_verify_memory(&b.fn) == "", "%s: %s", name, lab_verify_memory(&b.fn))
			append(&functions, b.fn)
			fmt.sbprintf(&driver, "  extern int64_t %s(int64_t, int64_t);\n", name)
			fmt.sbprintf(&driver, "  for (int i = 0; i < count; ++i) for (int j = 0; j < count; ++j) {{\n")
			fmt.sbprintf(&driver, "    %s x = (%s)values[i], y = (%s)values[j]; int64_t b = values[j]; unsigned n = (unsigned)(values[j] & %d);\n", T, T, T, 8 * c.width - 1)
			if c.shift do strings.write_string(&driver, "    b = n; (void)y;\n")
			// SL_DIV and SL_REM take 0 and -1 first, and lab_con_sum does too; a number with no sign is never -1.
			if c.divides do strings.write_string(&driver, c.sign ? "    if (y == 0 || y == -1) continue;\n" : "    if (y == 0) continue;\n")
			fmt.sbprintf(&driver, "    int64_t want = %s, got = %s(values[i], b); ++made;\n", c.c, name)
			fmt.sbprintf(&driver, "    if (got != want && wrong++ < 20) printf(\"%s %%lld %%lld: %%lld, wanted %%lld\\n\", (long long)values[i], (long long)b, (long long)got, (long long)want);\n  }}\n", name)
			_ = i
		}
		strings.write_string(&driver, "  printf(\"%d of %d wrong\\n\", wrong, made);\n  return wrong != 0;\n}\n")
		object, source, program := fmt.aprintf("%s/narrow.o", work), fmt.aprintf("%s/driver.c", work), fmt.aprintf("%s/narrow", work)
		write_atomic(source, strings.to_string(driver))
		run :: proc(command: ..string) -> (string, bool) {
			runs := run_children({command}, capture = true, timeout_seconds = 120)
			return strings.concatenate({string(runs[0].stdout), string(runs[0].stderr)}), runs[0].code == 0 && runs[0].cant_start == ""
		}
		for release in ([]bool{false, true}) {
			if release && !lab_release_parts_entry(plugin, "lab_emit_release") do continue
			if err := lab_emit_memory(functions[:], plugin, object, release); !testing.expectf(t, err == "", "%s", err) do return
			said, linked := run("clang", "-std=gnu11", "-O1", "-w", source, object, "-o", program)
			if !testing.expectf(t, linked, "%s", said) do return
			out, ran := run(program)
			testing.expectf(t, ran && strings.has_prefix(out, "0 of "), "release=%t: %s", release, out)
		}
	}
}
