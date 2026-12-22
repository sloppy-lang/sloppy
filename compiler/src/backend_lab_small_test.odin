#+build !wasi
package sloppy

import "core:strings"
import "core:testing"

// goes with the C path: the small program linked in place of C's object.
@(test)
lab_small_requires_closed_imports_and_plain_entry :: proc(t: ^testing.T) {
	old, early := lab_enabled, lab_early
	defer lab_enabled, lab_early = old, early
	lab_enabled, lab_early = true, true
	emit :: proc(t: ^testing.T, text: string) -> string {
		file := new(Source_File)
		file.path, file.text = "test.slop", text
		check_program(file)
		if program_has_errors(file) {
			testing.expectf(t, false, "%s", format_diagnostics(file))
			return ""
		}
		source := generate_c(file, .Program)
		m, lowered, total := lab_module()
		if lowered != total do return ""
		testing.expect_value(t, lab_verify(m), "")
		assembly := lab_small_assembly(m, source)
		object := lab_small_object(m, source)
		testing.expect(t, (assembly == "") == (object == nil))
		if object != nil {
			testing.expect(t, strings.has_prefix(string(object), "\x7fELF\x02\x01"))
			for d in m.data do testing.expect(t, strings.contains(string(object), tprintf("%s\x00", string(d.bytes))))
		}
		return assembly
	}
	// Access in reverse order. The fields own the strings, the getter only borrows.
	code := emit(t, `
type Pair = { left: string, right: string }
fn use(p: Pair) {
  print(p.right)
  print(p.left)
}
fn main() { use(Pair { left: "L", right: "R" }) }
`)
	testing.expect(t, strings.contains(code, "_f_right: mov 24(%rdi)"))
	testing.expect(t, strings.contains(code, "_f_left: mov 16(%rdi)"))
	testing.expect(t, emit(t, `fn main() { print(debug(42)) }`) != "")
	testing.expect(t, emit(t, `fn main() { print("left\0right") }`) != "")
	testing.expect(t, emit(t, `
fn show(value: string?) { print(value ?? "missing") }
fn main() { show(None); show("hello") }
`) != "")
	testing.expect(t, strings.contains(emit(t, `fn main() { panic("bad") }`), "call lab_fail"))
	testing.expect(t, emit(t, `fn main(args: List<string>) { print(debug(args.length)) }`) == "")
	testing.expect(t, emit(t, `fn main() { print(debug(true)) }`) == "")
	testing.expect(t, emit(t, `fn main() { exit(7) }`) == "")
	testing.expect(t, emit(t, `fn main() { sleep(Duration.millis(1)) }`) == "")
	testing.expect(t, emit(t, `
type Item = { name: string, count: int }
fn main() {
  let item = Item { name: "one", count: 1 }
  print(item.name)
}
`) == "")
}
