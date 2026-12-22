#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// Every body is lowered in the check, so a body that's found under its key and comes out different is one whose key left something out.
// goes with the C path: the bodies kept between builds are read by the C generator alone.
@(test)
a_kept_body_is_what_lowering_it_again_gives :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux do return
	old_enabled, old_early := lab_enabled, lab_early
	cache := "build/cache-kept"
	_ = os.remove_all(cache)
	_ = os.make_directory_all(cache)
	defer {
		lab_enabled, lab_early = old_enabled, old_early
		lab_keep, lab_kept_path = .Off, ""
		os.remove_all(cache)
	}
	lab_enabled, lab_early = true, true
	program := `
type Size = { width: int, height: int = 2 }
type Shape = | Box(Size) | Dot
fn area(s: Shape): int {
  return match s {
    .Box(size) => size.width * size.height
    .Dot => 0
  }
}
fn names(xs: List<string>): string { return xs.map(x => "<${x}>").join(", ") }
fn tripled(n: int): int { return n * 3 }
fn main() {
  print("${area(Shape.Box(Size { width: 3 }))} ${names(["a", "b"])} ${tripled(4)}")
}
`
	generate := proc(t: ^testing.T, text: string) -> (same, differs: int) {
		file := new(Source_File)
		file.path, file.text = "kept.slop", text
		check_program(file)
		testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
		if program_has_errors(file) do return
		lab_keep, lab_kept_path = .Check, "build/cache-kept/state"
		lab_kept_same, lab_kept_differs = 0, 0
		generate_c(file, .Program)
		return lab_kept_same, lab_kept_differs
	}
	same, differs := generate(t, program)
	testing.expect_value(t, same, 0)
	all: int
	all, differs = generate(t, program)
	testing.expect(t, all > 0)
	testing.expect_value(t, differs, 0)

	// The body that's edited is new, and the others are kept.
	edited, _ := strings.replace_all(program, "tripled(4)", "tripled(5)")
	same, differs = generate(t, edited)
	testing.expectf(t, same > 0 && same < all, "%d of %d", same, all)
	testing.expect_value(t, differs, 0)

	// A default and a field are written outside the bodies that use them.
	default, _ := strings.replace_all(edited, "height: int = 2", "height: int = 5")
	same, differs = generate(t, default)
	testing.expectf(t, same > 0 && same < all, "%d of %d", same, all)
	testing.expect_value(t, differs, 0)
	field, _ := strings.replace_all(default, "{ width: int,", "{ depth: string = \"\", width: int,")
	same, differs = generate(t, field)
	testing.expectf(t, same > 0 && same < all, "%d of %d", same, all)
	testing.expect_value(t, differs, 0)

	// What was kept is changed behind its key, which the check has to see.
	kept, err := os.read_entire_file("build/cache-kept/state", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	spoiled, changed := strings.replace(string(kept), "Return", "Retorn", 1, context.temp_allocator)
	if !changed do spoiled, changed = strings.replace(string(kept), "return", "retorn", 1, context.temp_allocator)
	testing.expect(t, changed)
	testing.expect(t, try_write_atomic("build/cache-kept/state", spoiled))
	_, differs = generate(t, field)
	testing.expect_value(t, differs, 1)
}

@(private = "file")
SAVED :: "build/cache-saved/state"

@(private = "file")
generate_keeping :: proc(t: ^testing.T, text: string, keep: Lab_Keep_Mode) -> (made: string, reused: int) {
	file := new(Source_File)
	file.path, file.text = "saved.slop", text
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	lab_keep, lab_kept_path = keep, SAVED
	c_text := strings.clone(generate_c(file, .Program))
	lab_saving_wait()
	lab_keep = .Off
	module, _, _ := lab_module()
	return fmt.aprintf("%s\n%v", c_text, module), lab_reused_bodies()
}

// Builds from kept bodies and gives what lowering all of them does, whatever changed, whatever's in the file and whoever has which number.
// goes with the C path: the bodies kept between builds are read by the C generator alone.
@(test)
kept_bodies_give_what_lowering_them_all_does :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux do return
	old_enabled, old_early, old_spare := lab_enabled, lab_early, lab_saved_spare
	cache := "build/cache-saved"
	_ = os.remove_all(cache)
	_ = os.make_directory_all(cache)
	defer {
		lab_enabled, lab_early, lab_saved_spare = old_enabled, old_early, old_spare
		lab_keep, lab_kept_path, stable_id_hash_bits = .Off, "", 64
		os.remove_all(cache)
	}
	lab_enabled, lab_early = true, true
	path :: SAVED
	program := `
import json

interface Named { fn name(self): string }
type Size = { width: int, height: int = 2 }
type Cat: Named = { called: string, size: Size? }
type Shape = | Box(Size) | Dot | Both(string, int?)
fn Cat.name(self): string { return self.called }
fn area(s: Shape): int {
  return match s {
    .Box(size) => size.width * size.height
    .Dot => 0
    .Both(text, n) => text.length + (n ?? 7)
  }
}
fn greet(xs: List<Named>): string { return xs.map(x => "<${x.name()}>").join(", ") }
fn parsed(text: string): Result<int, string> {
  let n = text.toInt() else { return Err("not ${text}") }
  if n > 10 { return Err("too many") }
  return Ok(n * 3)
}
fn total(xs: List<float>): float {
  var sum = 0.5
  for x in xs { sum += x / 2.0 }
  return sum
}
fn main() {
  var seen = 0
  let each = (n: int) => { seen += n }
  for s in [Shape.Box(Size { width: 3 }), Shape.Dot, Shape.Both("ab", None)] { each(area(s)) }
  print("${seen} ${greet([Cat { called: "a", size: None }])} ${debug(parsed("4"))} ${total([1.5, 2.5])}")
}
`
	program, _ = strings.replace(program, "import json\n\n", "", 1)
	same := proc(t: ^testing.T, text, what: string, loc := #caller_location) -> int {
		made, reused := generate_keeping(t, text, .Reuse)
		whole, _ := generate_keeping(t, text, .Off)
		testing.expectf(t, made == whole, "%s: not the same", what, loc = loc)
		return reused
	}
	testing.expect_value(t, same(t, program, "new"), 0)
	all := same(t, program, "again")
	testing.expect(t, all > 0)
	edits := [][2]string{
		{"seen += n }", "seen += n + 1 }"},
		{"height: int = 2", "height: int = 5"},
		{"{ width: int,", "{ depth: string = \"\", width: int,"},
		{"too many", "far too many"},
		{"\nfn greet", "\n\n\nfn greet"},
		{"| Dot |", "| Dot | Round(float) |"},
		{".Dot => 0\n", ".Dot => 0\n    .Round(r) => if r > 1.5 { 1 } else { 3 }\n"},
		{"n * 3", "n * 4"},
		{"type Cat: Named = { called: string,", "type Cat: Named = { called: string, age: int = 1,"},
	}
	text := program
	for edit, i in edits {
		before := text
		text, _ = strings.replace_all(text, edit[0], edit[1])
		testing.expectf(t, text != before, "edit %d isn't one", i)
		if i == 5 do continue // it needs the next
		reused := same(t, text, edit[1])
		testing.expectf(t, reused > 0 || i == 4 || i == 6, "%s: nothing was kept", edit[1]) // those move every body or change every type
	}
	testing.expect_value(t, same(t, program, "back"), all)

	// Nothing in the file is believed for being there.
	good, err := os.read_entire_file(path, context.allocator)
	if !testing.expect(t, err == nil) do return
	for i in 0 ..< 60 {
		bad := slice.clone(good)
		at := len(bad) * i / 60
		if i % 3 == 0 do bad = bad[:at]
		else do bad[at] ~= u8(1 + i)
		testing.expect(t, try_write_atomic(path, string(bad)))
		same(t, program, fmt.tprintf("damaged at %d of %d", at, len(good)))
	}

	// It's written anew when most of it is nothing anyone uses.
	testing.expect(t, try_write_atomic(path, string(good)))
	lab_saved_spare = -len(good)
	text, _ = strings.replace_all(text, "n * 4", "n * 5") // as only a build with something to add writes anything
	same(t, text, "written anew")
	anew, _ := os.read_entire_file(path, context.allocator)
	testing.expectf(t, len(anew) < len(good), "%d bytes, from %d", len(anew), len(good))
	testing.expect(t, same(t, text, "from the new one") > 0)
	lab_saved_spare = old_spare

	// So few numbers that many things have one that should be another's, and an edit moves them.
	stable_id_hash_bits = 9
	_ = os.remove(path)
	same(t, program, "few numbers")
	testing.expect(t, same(t, program, "few numbers again") > 0)
	same(t, text, "few numbers, edited")
	same(t, program, "few numbers, back")
}
