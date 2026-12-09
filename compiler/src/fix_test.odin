#+build !wasi
package sloppy

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// Every fix offered, for every mistake there is: applied on its own, it must remove its error and bring no new one, except what that error hid. The
// mistakes are shared out over the two tests below, as one of them would hold a shard of the suite to itself.
@(private = "file")
fixes_remove_their_errors :: proc(t: ^testing.T, paths: []string) -> (offered, total: int) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	had := context.allocator
	defer context.allocator = had
	context.allocator = virtual.arena_allocator(&arena)

	messages :: proc(file: ^Source_File) -> []string {
		out := make([dynamic]string)
		for source in files_with_errors(file) {
			for d in source.diagnostics do append(&out, d.message)
		}
		return out[:]
	}
	for path in paths {
		// The compiler frees nothing, which is right for one program; here each is let go of once its fixes are tried, or the two tests hold
		// every program checked, several times over, at once.
		defer {
			free_all(context.allocator)
			free_all(context.temp_allocator)
		}
		program := load_file(path)
		if len(program.parts) > 0 do continue // a directory's files have their own tests
		check_program(program)
		before := messages(program)
		total += len(before)
		found := make([dynamic]Diagnostic)
		for d in program.diagnostics {
			if d.fix.has do append(&found, d)
		}
		for d in found {
			offered += 1
			// With what has to change with it, from the end so each one's offsets still hold.
			all := make([dynamic]Fix)
			append(&all, d.fix)
			for also in d.also do append(&all, also)
			slice.sort_by(all[:], proc(a, b: Fix) -> bool { return a.from > b.from })
			text := program.text
			for f in all do text = strings.concatenate({text[:f.from], f.text, text[f.to:]})
			file := new(Source_File)
			file.path = program.path
			file.text = text
			check_program(file)
			after := messages(file)
			testing.expectf(t, len(after) < len(before) || !slice.contains(after, d.message), "%s:%d: `%s` should go, and it's still there after putting in %q:\n%s", path, d.pos.line, d.message, d.fix.text, format_diagnostics(file))
			for source in files_with_errors(file) {
				for later in source.diagnostics {
					m := later.message
					// Reported only once nothing else is wrong, or caused by `let a = None` with nothing to say what it holds: a fix can bring these out.
					// An unused value is one of them: `await f()` hides that `f()` is unused, until the fix takes `await` away.
					if strings.contains(m, "is never used") || strings.contains(m, "nothing uses it") || strings.contains(m, "can't work out the type") || strings.contains(m, "might be empty") do continue
					testing.expectf(t, slice.contains(before, m), "%s:%d: putting in %q for `%s` brought a new error: %s", path, d.pos.line, d.fix.text, d.message, m)
				}
			}
		}
	}
	return offered, total
}

@(test)
every_fix_removes_its_error :: proc(t: ^testing.T) {
	paths := slice.concatenate([][]string{list_slop(TESTS_DIR + "/habits"), list_slop(TESTS_DIR + "/err")})
	offered, total := fixes_remove_their_errors(t, paths[:len(paths) / 2])
	fmt.printfln("fixes: %d offered, on %d errors", offered, total)
	testing.expectf(t, offered >= 45, "only %d fixes on offer", offered)
}

@(test)
the_rest_of_the_fixes_remove_their_errors :: proc(t: ^testing.T) {
	paths := slice.concatenate([][]string{list_slop(TESTS_DIR + "/habits"), list_slop(TESTS_DIR + "/err")})
	offered, total := fixes_remove_their_errors(t, paths[len(paths) / 2:])
	fmt.printfln("fixes: %d offered, on %d errors", offered, total)
	testing.expectf(t, offered >= 45, "only %d fixes on offer", offered)
}

@(test)
machine_results_say_the_code_and_the_fix :: proc(t: ^testing.T) {
	dir := "build/fix_machine"
	_ = os.remove_all(dir)
	testing.expect(t, os.make_directory_all(dir) == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/a.slop", dir), "fn main() {\n  const x = null\n  print(\"${x}\")\n}\n") == nil)
	code, output := sloppy_in(dir, "check", "--machine", "a.slop")
	testing.expect_value(t, code, 1)
	lines := strings.split_lines(strings.trim_right(output, "\n"))
	first := strings.split(lines[0], "\t")
	testing.expectf(t, len(first) == 10, "%v", first)
	if len(first) == 10 {
		testing.expect_value(t, first[5], "Sloppy has no `const`")
		testing.expect_value(t, first[7], "other-language")
		testing.expect_value(t, first[8], "14:19:let")
	}
	second := strings.split(lines[1], "\t")
	testing.expectf(t, len(second) == 10 && second[7] == "unknown-name" && second[8] == "24:28:None", "%v", second)

	// Parsing runs first, but errors are still reported in reading order.
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/a.slop", dir), "fn main() {\n  print(nope)\n  const x = 1\n  print(\"${x}\")\n}\n") == nil)
	code, output = sloppy_in(dir, "check", "--machine", "a.slop")
	testing.expectf(t, strings.contains(strings.split_lines(output)[0], "`nope`"), "%s", output)

	// In a directory, a fix's offsets are from the start of its own file.
	split := "build/fix_machine_split"
	_ = os.remove_all(split)
	testing.expect(t, os.make_directory_all(split) == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/a.slop", split), "fn main() { print(one()) }\n") == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/b.slop", split), "const X = 1\nfn one(): string { return \"${X}\" }\n") == nil)
	code, output = sloppy_in(split, "check", "--machine", ".")
	fields := strings.split(strings.trim_right(output, "\n"), "\t")
	testing.expectf(t, len(fields) == 10 && fields[8] == "0:5:let", "%v", fields)
	code, output = sloppy_in(split, "fix", ".")
	testing.expectf(t, code == 0, "exit %d:\n%s", code, output)
	data, _ := os.read_entire_file(fmt.aprintf("%s/b.slop", split), context.allocator)
	testing.expect_value(t, string(data), "let X = 1\nfn one(): string { return \"${X}\" }\n")
	data, _ = os.read_entire_file(fmt.aprintf("%s/a.slop", split), context.allocator)
	testing.expect_value(t, string(data), "fn main() { print(one()) }\n")
}

// A standard library's import written without `std/` says what to write, and `sloppy fix` writes it, keeping what the import lists, its name and its `.*`.
@(test)
a_bare_standard_import_is_fixed :: proc(t: ^testing.T) {
	dir := "build/fix_std"
	_ = os.remove_all(dir)
	defer os.remove_all(dir)
	testing.expect(t, os.make_directory_all(dir) == nil)
	path := fmt.aprintf("%s/a.slop", dir)
	wrong := "import time { PlainDate, Instant }\nimport json as j\nimport math.*\nimport fetch\n\nfn main() {\n  let _ = fetch.client\n  let _ = Instant.fromEpochSeconds(0)\n  print(\"${PlainDate.parse(\"2026-11-29\").isOk()} ${j.encode(1)} ${PI > 3.0}\")\n}\n"
	right := "import std/time { PlainDate, Instant }\nimport std/json as j\nimport std/math.*\nimport std/fetch\n\nfn main() {\n  let _ = fetch.client\n  let _ = Instant.fromEpochSeconds(0)\n  print(\"${PlainDate.parse(\"2026-11-29\").isOk()} ${j.encode(1)} ${PI > 3.0}\")\n}\n"
	testing.expect(t, os.write_entire_file(path, wrong) == nil)
	code, output := sloppy_in(dir, "check", "a.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "a.slop:1:8: error: there's no package called `time`") && strings.contains(output, "help: `time` is a standard library, so write `import std/time { PlainDate, Instant }`. Without `std/`, an import names a package of this project's.") && strings.contains(output, "write `import std/json as j`") && strings.contains(output, "write `import std/math.*`") && strings.contains(output, "4 errors"), "one error an import, with nothing after. exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "fix", "a.slop")
	testing.expectf(t, code == 0 && strings.contains(output, "fixed 4 errors"), "exit %d:\n%s", code, output)
	data, _ := os.read_entire_file(path, context.allocator)
	testing.expect_value(t, string(data), right)
	code, output = sloppy_in(dir, "run", "a.slop")
	testing.expectf(t, code == 0 && output == "true 1 true\n", "exit %d:\n%s", code, output)

	// Another language's import of a library is written with `std/` straight away.
	testing.expect(t, os.write_entire_file(path, "import { encode } from \"json\"\nuse time\n\nfn main() {\n  let _ = time.Now.instant()\n  print(encode(1))\n}\n") == nil)
	code, output = sloppy_in(dir, "fix", "a.slop")
	data, _ = os.read_entire_file(path, context.allocator)
	testing.expect_value(t, string(data), "import std/json { encode }\nimport std/time\n\nfn main() {\n  let _ = time.Now.instant()\n  print(encode(1))\n}\n")
}

// What the prelude keeps behind an import gets it written: a namespace's import alone, a name added to a library's import, and one new import at the
// top in a round, which the next round's go after.
@(test)
a_prelude_name_gets_its_import :: proc(t: ^testing.T) {
	dir := "build/fix_prelude_imports"
	_ = os.remove_all(dir)
	defer os.remove_all(dir)
	testing.expect(t, os.make_directory_all(dir) == nil)
	path := fmt.aprintf("%s/a.slop", dir)
	wrong := "// Moved names.\n\nfn main() {\n  let seen = Atom.new(fs.exists(\"a.slop\"))\n  stdout.write(\"${seen.get()} ${catchPanic(() => 1) ?? 0} ${env.get(\"SLOPPY_NOT_SET\") ?? \"unset\"}\\n\")\n}\n"
	right := "// Moved names.\nimport std/tasks { Atom, catchPanic }\nimport std/fs\nimport std/io { stdout }\nimport std/env\n\nfn main() {\n  let seen = Atom.new(fs.exists(\"a.slop\"))\n  stdout.write(\"${seen.get()} ${catchPanic(() => 1) ?? 0} ${env.get(\"SLOPPY_NOT_SET\") ?? \"unset\"}\\n\")\n}\n"
	testing.expect(t, os.write_entire_file(path, wrong) == nil)
	code, output := sloppy_in(dir, "fix", "--only", "missing-import", "a.slop")
	testing.expectf(t, code == 0, "exit %d:\n%s", code, output)
	data, _ := os.read_entire_file(path, context.allocator)
	testing.expect_value(t, string(data), right)
	code, output = sloppy_in(dir, "run", "a.slop")
	testing.expectf(t, code == 0 && output == "true 1 unset\n", "exit %d:\n%s", code, output)

	// A name added to the last import and a new import after it, at the same place in one round: the name goes on the line it's for.
	both := "import std/io\n\nfn main() {\n  print(\"${program.stopping()}\")\n  stdout.write(\"x\")\n}\n"
	testing.expect(t, os.write_entire_file(path, both) == nil)
	code, output = sloppy_in(dir, "fix", "a.slop")
	testing.expectf(t, code == 0 && strings.contains(output, "fixed 2 errors"), "exit %d:\n%s", code, output)
	data, _ = os.read_entire_file(path, context.allocator)
	testing.expect_value(t, string(data), "import std/io { stdout }\nimport std/program\n\nfn main() {\n  print(\"${program.stopping()}\")\n  stdout.write(\"x\")\n}\n")
}

@(test)
sloppy_fix_applies_what_has_one_answer :: proc(t: ^testing.T) {
	dir := "build/fix_program"
	_ = os.remove_all(dir)
	testing.expect(t, os.make_directory_all(dir) == nil)
	path := fmt.aprintf("%s/a.slop", dir)
	wrong := "async fn f(n: int): int {\n  return n\n}\n\nfunction g(s: string) -> int {\n  return s.len()\n}\n\nfn main() {\n  const a = f(1)\n  var i = 0\n  i++\n  for (let k = 0; k < 3; k++) { i += k }\n  print(a)\n  print(\"${g(\"x\") === 1}\")\n  print(\"${i}\")\n}\n"
	right := "fn f(n: int): int {\n  return n\n}\n\nfn g(s: string): int {\n  return s.length\n}\n\nfn main() {\n  let a = f(1)\n  var i = 0\n  i += 1\n  for k in 0..3 { i += k }\n  print(\"${a}\")\n  print(\"${g(\"x\") == 1}\")\n  print(\"${i}\")\n}\n"
	testing.expect(t, os.write_entire_file(path, wrong) == nil)
	code, output := sloppy_in(dir, "fix", "a.slop")
	testing.expectf(t, code == 0 && strings.contains(output, "fixed "), "exit %d:\n%s", code, output)
	data, _ := os.read_entire_file(path, context.allocator)
	testing.expect_value(t, string(data), right)
	code, output = sloppy_in(dir, "run", "a.slop")
	testing.expectf(t, code == 0 && output == "1\ntrue\n4\n", "exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "fix", "a.slop")
	testing.expectf(t, code == 0 && strings.contains(output, "nothing to fix"), "exit %d:\n%s", code, output)

	// What isn't certain stays as it is and is reported, with a count of what's left.
	testing.expect(t, os.write_entire_file(path, "fn main() {\n  const a = 1\n  print(nope)\n  print(\"${a}\")\n}\n") == nil)
	code, output = sloppy_in(dir, "fix", "a.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "fixed 1 error") && strings.contains(output, "there's nothing called `nope`") && strings.contains(output, "1 error left"), "exit %d:\n%s", code, output)
	data, _ = os.read_entire_file(path, context.allocator)
	testing.expectf(t, strings.contains(string(data), "let a = 1") && strings.contains(string(data), "print(nope)"), "%s", string(data))

	// Here `None` would have nothing to say what it holds, which is worse than before, so the fix is undone.
	stuck := "fn main() {\n  let a = null\n  print(\"${a}\")\n}\n"
	testing.expect(t, os.write_entire_file(path, stuck) == nil)
	code, output = sloppy_in(dir, "fix", "a.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "`null`") && !strings.contains(output, "fixed "), "exit %d:\n%s", code, output)
	data, _ = os.read_entire_file(path, context.allocator)
	testing.expect_value(t, string(data), stuck)

	// A conversion that could change the value is left for the person to write; one that can't is made.
	lossy := "fn a(x: int): int { return x }\nfn b(x: i8): i8 { return x }\nfn c(x: float): float { return x }\nfn d(x: u8): u8 { return x }\nfn half(): float { return 1.5 }\nfn big(): int { return 300 }\nfn neg(): i8 { return i8(0 - 1) }\nfn main() {\n  print(\"${a(half())}${b(big())}${c(big())}${d(neg())}\")\n}\n"
	testing.expect(t, os.write_entire_file(path, lossy) == nil)
	code, output = sloppy_in(dir, "fix", "a.slop")
	testing.expectf(t, code == 1 && !strings.contains(output, "fixed ") && strings.contains(output, "4 errors left"), "exit %d:\n%s", code, output)
	data, _ = os.read_entire_file(path, context.allocator)
	testing.expect_value(t, string(data), lossy)
	testing.expect(t, os.write_entire_file(path, "fn a(x: int): int { return x }\nfn small(): i8 { return i8(1) }\nfn main() {\n  print(\"${a(small())}\")\n}\n") == nil)
	code, output = sloppy_in(dir, "fix", "a.slop")
	testing.expectf(t, code == 0 && strings.contains(output, "fixed 1 error"), "exit %d:\n%s", code, output)
	data, _ = os.read_entire_file(path, context.allocator)
	testing.expectf(t, strings.contains(string(data), "a(int(small()))"), "%s", string(data))

	code, output = sloppy_in(dir, "fix")
	testing.expect_value(t, code, 2)

	// A type of one value is made where what it holds is given (literals included) and read the other way round, named as each file names it.
	shades := "build/fix_shades"
	_ = os.remove_all(shades)
	testing.expect(t, os.make_directory_all(fmt.aprintf("%s/paint", shades)) == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/sloppy.scoop", shades), "source: \".\"\n") == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/paint/paint.slop", shades), "pub type Shade(int)\npub fn lighter(s: Shade = 0x10): Shade { return Shade(s.value + 1) }\n") == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/a.slop", shades), "import paint\nfn n(): int { return paint.lighter(s: 2) }\nfn main() { print(\"${n()} ${b()}\") }\n") == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/b.slop", shades), "import paint.*\nfn b(): bool { return lighter() == 0x11 }\n") == nil)
	// Three errors, though `a.slop`'s takes two changes: the count is of errors, as `check` shows them.
	code, output = sloppy_in(shades, "fix", ".")
	testing.expectf(t, code == 0 && strings.contains(output, "fixed 3 errors"), "exit %d:\n%s", code, output)
	data, _ = os.read_entire_file(fmt.aprintf("%s/paint/paint.slop", shades), context.allocator)
	testing.expect_value(t, string(data), "pub type Shade(int)\npub fn lighter(s: Shade = Shade(0x10)): Shade { return Shade(s.value + 1) }\n")
	data, _ = os.read_entire_file(fmt.aprintf("%s/a.slop", shades), context.allocator)
	testing.expect_value(t, string(data), "import paint\nfn n(): int { return paint.lighter(s: paint.Shade(2)).value }\nfn main() { print(\"${n()} ${b()}\") }\n")
	data, _ = os.read_entire_file(fmt.aprintf("%s/b.slop", shades), context.allocator)
	testing.expect_value(t, string(data), "import paint.*\nfn b(): bool { return lighter() == Shade(0x11) }\n")
	code, output = sloppy_in(shades, "run", ".")
	testing.expectf(t, code == 0 && output == "3 true\n", "exit %d:\n%s", code, output)
}

// `--only CODE` fixes only errors with that code, and leaves a deliberate mistake like those in `tests/err`.
@(test)
sloppy_fix_only_fixes_what_it_is_told_to :: proc(t: ^testing.T) {
	dir := "build/fix_only"
	_ = os.remove_all(dir)
	testing.expect(t, os.make_directory_all(dir) == nil)
	path := fmt.aprintf("%s/a.slop", dir)
	testing.expect(t, os.write_entire_file(path, "fn main() {\n  const a = 1\n  let b: string = 2\n  print(\"${a} ${b}\")\n}\n") == nil)
	code, output := sloppy_in(dir, "fix", "--only", "other-language", "a.slop")
	data, _ := os.read_entire_file(path, context.allocator)
	testing.expectf(t, code == 1 && string(data) == "fn main() {\n  let a = 1\n  let b: string = 2\n  print(\"${a} ${b}\")\n}\n" && strings.contains(output, "1 error left"), "exit %d:\n%s\n%s", code, output, string(data))
}

// The project's own directory is the whole project, as no path is, though it's a package too: `sloppy fix .` at the root fixes `src` and the files beside
// `sloppy.scoop`, and `sloppy fix src` only `src`.
@(test)
sloppy_fix_at_the_root_fixes_the_project :: proc(t: ^testing.T) {
	dir := "build/fix_root"
	_ = os.remove_all(dir)
	defer os.remove_all(dir)
	testing.expect(t, os.make_directory_all(fmt.aprintf("%s/src", dir)) == nil)
	wrong := "import json\n\nfn main() {\n  print(json.encode(1))\n}\n"
	right := "import std/json\n\nfn main() {\n  print(json.encode(1))\n}\n"
	main := fmt.aprintf("%s/src/main.slop", dir)
	beside := fmt.aprintf("%s/service.slop", dir)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/sloppy.scoop", dir), "// the root\n") == nil)
	testing.expect(t, os.write_entire_file(main, wrong) == nil)
	testing.expect(t, os.write_entire_file(beside, wrong) == nil)
	code, output := sloppy_in(dir, "fix", ".")
	testing.expectf(t, code == 0 && strings.contains(output, "src:\nfixed 1 error") && strings.contains(output, ".:\nfixed 1 error"), "exit %d:\n%s", code, output)
	data, _ := os.read_entire_file(main, context.allocator)
	testing.expect_value(t, string(data), right)
	data, _ = os.read_entire_file(beside, context.allocator)
	testing.expect_value(t, string(data), right)

	testing.expect(t, os.write_entire_file(main, wrong) == nil)
	testing.expect(t, os.write_entire_file(beside, wrong) == nil)
	code, output = sloppy_in(dir, "fix", "src")
	testing.expectf(t, code == 0 && output == "fixed 1 error\n", "exit %d:\n%s", code, output)
	data, _ = os.read_entire_file(beside, context.allocator)
	testing.expect_value(t, string(data), wrong)
}

// `--only` takes a code an error can have, and says which those are when it's given another.
@(test)
fix_only_takes_a_code_errors_have :: proc(t: ^testing.T) {
	code, output := sloppy_in(".", "fix", "--only", "nope", "tests/ok")
	testing.expectf(t, code == 2 && strings.contains(output, "no error has the code `nope`") && strings.contains(output, "`unknown-name`") && strings.contains(output, "`dot-number`"), "exit %d:\n%s", code, output)
	code, output = sloppy_in(".", "fix", "--only")
	testing.expectf(t, code == 2 && strings.contains(output, "`--only` takes one of `unknown-name`"), "exit %d:\n%s", code, output)
}

// A public type's methods that make it an interface it says are each made `pub` by `sloppy fix`, in whichever of the package's files they're in,
// and so is a `compare` that orders its type, which is `Ord` without saying so, and a `test fn`, which stays one. What's fixed checks and runs,
// with another package's template reaching the conversions through `Marshal<string>`.
@(test)
sloppy_fix_makes_what_fulfils_an_interface_pub :: proc(t: ^testing.T) {
	dir := "build/fix_fulfils"
	_ = os.remove_all(dir)
	defer os.remove_all(dir)
	testing.expect(t, os.make_directory_all(fmt.aprintf("%s/seats", dir)) == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/sloppy.scoop", dir), "source: \".\"\n") == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/seats/a.slop", dir), "pub interface Priced { fn cents(self): int }\npub type Seat: Priced, Marshal<string> = { row: string }\nfn Seat.cents(self) { return 900 }\n") == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/seats/b.slop", dir), "fn Seat.marshal(self): string { return self.row }\nfn Seat.unmarshal(raw: string): Result<Seat> { return Ok(Seat { row: raw }) }\npub type Row = { n: int }\nfn Row.compare(self, other: Row): int { return self.n - other.n }\npub type Fake: Priced = { n: int }\ntest fn Fake.cents(self): int { return 1 }\nfn Row.toString(self): string { return \"row ${self.n}\" }\n") == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/main.slop", dir), "import seats\n\nfn sent<T>(x: T): string {\n  return match type T {\n    Marshal<string> => x.marshal()\n    _ => \"\"\n  }\n}\n\nfn main() { print(\"${sent(seats.Seat { row: \"B\" })} ${seats.Seat { row: \"C\" }.cents()} ${seats.Row { n: 1 } < seats.Row { n: 2 }} ${seats.Row { n: 3 }.toString()}\") }\n") == nil)
	code, output := sloppy_in(dir, "check", "--machine", ".")
	testing.expectf(t, code == 1 && strings.count(output, "\tneeds-pub\t") == 6, "exit %d:\n%s", code, output)
	testing.expectf(t, strings.contains(output, "`Row.compare` is part of how `Row` is `Ord`, so it has to be `pub`, as `Row` is"), "a `compare` that orders its type makes it `Ord`:\n%s", output)
	testing.expectf(t, strings.contains(output, "Write `test pub fn Fake.cents`."), "a `test fn` is told what it'll be:\n%s", output)
	testing.expectf(t, strings.contains(output, "`Row.toString` is part of how `Row` is `Shown`, so it has to be `pub`, as `Row` is"), "a `toString` of its own makes a type `Shown`:\n%s", output)
	code, output = sloppy_in(dir, "fix", ".")
	testing.expectf(t, code == 0 && strings.contains(output, "fixed 6 errors"), "exit %d:\n%s", code, output)
	data, _ := os.read_entire_file(fmt.aprintf("%s/seats/a.slop", dir), context.allocator)
	testing.expect_value(t, string(data), "pub interface Priced { fn cents(self): int }\npub type Seat: Priced, Marshal<string> = { row: string }\npub fn Seat.cents(self) { return 900 }\n")
	data, _ = os.read_entire_file(fmt.aprintf("%s/seats/b.slop", dir), context.allocator)
	testing.expect_value(t, string(data), "pub fn Seat.marshal(self): string { return self.row }\npub fn Seat.unmarshal(raw: string): Result<Seat> { return Ok(Seat { row: raw }) }\npub type Row = { n: int }\npub fn Row.compare(self, other: Row): int { return self.n - other.n }\npub type Fake: Priced = { n: int }\ntest pub fn Fake.cents(self): int { return 1 }\npub fn Row.toString(self): string { return \"row ${self.n}\" }\n")
	code, output = sloppy_in(dir, "run", ".")
	testing.expectf(t, code == 0 && output == "B 900 true row 3\n", "exit %d:\n%s", code, output)
}

// A call that leaves out a `Scope`, as one written before the function took it, gets the one around it, whether the function's std's or the program's
// own. Outside any scope there's nothing to pass, so it says where to get one and changes nothing.
@(test)
a_scope_left_out_is_the_one_around_it :: proc(t: ^testing.T) {
	dir := "build/fix_scope"
	_ = os.remove_all(dir)
	defer os.remove_all(dir)
	testing.expect(t, os.make_directory_all(dir) == nil)
	path := fmt.aprintf("%s/a.slop", dir)
	wrong := "import std/process\n\nfn watch(s: Scope, every: int, then: fn()) {\n  s.spawn(() => {\n    sleep(Duration.millis(every))\n    then()\n  })\n}\n\nfn started(s: Scope) {\n  s.spawn(() => print(\"started\"))\n}\n\nfn kept(within: Scope) {\n  watch(5, () => print(\"kept\"))\n}\n\nfn main() {\n  scope s {\n    process.onSignal(.Usr1, () => print(\"usr1\"))\n    started()\n    scope inner {\n      watch(every: 1, then: () => print(\"inner\"))\n    }\n    kept(s)\n  }\n}\n"
	right := "import std/process\n\nfn watch(s: Scope, every: int, then: fn()) {\n  s.spawn(() => {\n    sleep(Duration.millis(every))\n    then()\n  })\n}\n\nfn started(s: Scope) {\n  s.spawn(() => print(\"started\"))\n}\n\nfn kept(within: Scope) {\n  watch(within, 5, () => print(\"kept\"))\n}\n\nfn main() {\n  scope s {\n    process.onSignal(s, .Usr1, () => print(\"usr1\"))\n    started(s)\n    scope inner {\n      watch(inner, every: 1, then: () => print(\"inner\"))\n    }\n    kept(s)\n  }\n}\n"
	testing.expect(t, os.write_entire_file(path, wrong) == nil)
	code, output := sloppy_in(dir, "check", "a.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "a.slop:20:5: error: `process.onSignal` needs a value for `s`, the scope that what it starts runs in") && strings.contains(output, "help: Pass `s`, the scope this is in, and what it starts ends when that scope does.") && strings.contains(output, "Pass `inner`") && strings.contains(output, "Pass `within`") && strings.contains(output, "4 errors"), "one error a call, with nothing after. exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "fix", "a.slop")
	testing.expectf(t, code == 0 && strings.contains(output, "fixed 4 errors"), "exit %d:\n%s", code, output)
	data, _ := os.read_entire_file(path, context.allocator)
	testing.expect_value(t, string(data), right)
	code, output = sloppy_in(dir, "run", "a.slop")
	testing.expectf(t, code == 0 && strings.contains(output, "started\n") && strings.contains(output, "inner\n") && strings.contains(output, "kept\n"), "exit %d:\n%s", code, output)

	// With no scope around it, there's no fix: the help says where one comes from, and the file stays as it was.
	outside := "fn started(s: Scope) {\n  s.spawn(() => print(\"started\"))\n}\n\nfn main() {\n  started()\n}\n"
	testing.expect(t, os.write_entire_file(path, outside) == nil)
	code, output = sloppy_in(dir, "fix", "a.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "a.slop:6:3: error: `started` needs a value for `s`, the scope that what it starts runs in") && strings.contains(output, "help: Call it inside `scope s { ... }` and pass `s`, and what it starts ends when that scope does, or pass a `Scope` the caller gives.") && strings.contains(output, "1 error left"), "exit %d:\n%s", code, output)
	data, _ = os.read_entire_file(path, context.allocator)
	testing.expect_value(t, string(data), outside)

	// An argument whose type says it isn't a scope moves along, and one that is stays where it is, so the error is about what's left out after it.
	testing.expect(t, os.write_entire_file(path, "fn started(s: Scope, n: int) {\n  s.spawn(() => print(\"${n}\"))\n}\n\nfn main() {\n  scope s {\n    let n = 5\n    started(n)\n  }\n}\n") == nil)
	code, output = sloppy_in(dir, "fix", "a.slop")
	data, _ = os.read_entire_file(path, context.allocator)
	testing.expectf(t, code == 0 && string(data) == "fn started(s: Scope, n: int) {\n  s.spawn(() => print(\"${n}\"))\n}\n\nfn main() {\n  scope s {\n    let n = 5\n    started(s, n)\n  }\n}\n", "exit %d:\n%s\n%s", code, output, string(data))
	testing.expect(t, os.write_entire_file(path, "fn started(s: Scope, n: int) {\n  s.spawn(() => print(\"${n}\"))\n}\n\nfn main() {\n  scope s {\n    started(s)\n  }\n}\n") == nil)
	code, output = sloppy_in(dir, "check", "a.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "error: `started` needs a value for `n`\n") && strings.contains(output, "1 error"), "exit %d:\n%s", code, output)

	// A function given by its name isn't a scope either, and a closure that stays on this thread, as `s.spawn`'s does, can take `s`.
	testing.expect(t, os.write_entire_file(path, "fn watch(s: Scope, then: fn()) {\n  s.spawn(() => then())\n}\n\nfn hello() {\n  print(\"hello\")\n}\n\nfn main() {\n  scope s {\n    s.spawn(() => watch(hello))\n  }\n}\n") == nil)
	code, output = sloppy_in(dir, "fix", "a.slop")
	data, _ = os.read_entire_file(path, context.allocator)
	testing.expectf(t, code == 0 && string(data) == "fn watch(s: Scope, then: fn()) {\n  s.spawn(() => then())\n}\n\nfn hello() {\n  print(\"hello\")\n}\n\nfn main() {\n  scope s {\n    s.spawn(() => watch(s, hello))\n  }\n}\n", "exit %d:\n%s\n%s", code, output, string(data))

	// One that goes to another core can't, and the help says so, and what to write instead. Passing `s` there only brings another error, so it stays as it was.
	parallel := "fn started(s: Scope) {\n  s.spawn(() => print(\"started\"))\n}\n\nfn main() {\n  scope s {\n    let t = s.parallel(() => {\n      started()\n      return 1\n    })\n    print(\"${t.wait()}\")\n  }\n}\n"
	testing.expect(t, os.write_entire_file(path, parallel) == nil)
	code, output = sloppy_in(dir, "fix", "a.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "help: Pass `s`, the scope this is in, and what it starts ends when that scope does. If the closure it's in goes to another core, as `s.parallel`'s does, `s` can't go with it, as a `Scope` stays on its thread: start `scope inner { ... }` inside the closure and pass `inner`.") && strings.contains(output, "1 error left"), "exit %d:\n%s", code, output)
	data, _ = os.read_entire_file(path, context.allocator)
	testing.expect_value(t, string(data), parallel)
}

// A value made with a rule fails with a `Refusal`, so a function written when it failed with an `Error` is declared `Result<T, Refusal>` where that's
// all it fails with, together with each function that passes its error on and fails no other way, and a `let` that says its type is written so too.
// What also fails with an `Error` of its own, has its error read, or is how its type is an interface is left, and the error says why and where.
// Run again, it finds nothing more. What's fixed runs, and says the rule's words.
@(test)
sloppy_fix_declares_what_a_rule_refuses :: proc(t: ^testing.T) {
	dir := "build/fix_refusal"
	_ = os.remove_all(dir)
	defer os.remove_all(dir)
	testing.expect(t, os.make_directory_all(dir) == nil)
	path := fmt.aprintf("%s/a.slop", dir)
	head := "type Slug(string) where self.length > 3 else Invalid(\"too_short\", \"has to be longer than 3\")\n"
	wrong := strings.concatenate({head, "fn slug(raw: string): Result<Slug> { return Slug(raw.trim()) }\nfn slugged(raw: string): Result<string, Error> {\n  let made = try slug(raw)\n  return Ok(made.value)\n}\nfn twice(raw: string): Result<string> { return slugged(\"${raw}${raw}\") }\nfn main(args: List<string>) {\n  let one: Result<Slug> = Slug(\"ab${args.length}\")\n  print(\"${debug(twice(\"a\"))} ${debug(one)} ${slug(\"abcd\").expect(\"long enough\").value}\")\n  print(\"${slugged(\"ab\").isErr()}\")\n}\n"})
	right := strings.concatenate({head, "fn slug(raw: string): Result<Slug, Refusal> { return Slug(raw.trim()) }\nfn slugged(raw: string): Result<string, Refusal> {\n  let made = try slug(raw)\n  return Ok(made.value)\n}\nfn twice(raw: string): Result<string, Refusal> { return slugged(\"${raw}${raw}\") }\nfn main(args: List<string>) {\n  let one: Result<Slug, Refusal> = Slug(\"ab${args.length}\")\n  print(\"${debug(twice(\"a\"))} ${debug(one)} ${slug(\"abcd\").expect(\"long enough\").value}\")\n  print(\"${slugged(\"ab\").isErr()}\")\n}\n"})
	testing.expect(t, os.write_entire_file(path, wrong) == nil)
	code, output := sloppy_in(dir, "check", "a.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "2 errors") && strings.contains(output, "Declare `Result<Slug, Refusal>` to pass them on"), "exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "fix", "a.slop")
	testing.expectf(t, code == 0 && strings.contains(output, "fixed 2 errors"), "exit %d:\n%s", code, output)
	data, _ := os.read_entire_file(path, context.allocator)
	testing.expect_value(t, string(data), right)
	code, output = sloppy_in(dir, "run", "a.slop")
	testing.expectf(t, code == 0 && output == "Err(\"has to be longer than 3\") Err(\"has to be longer than 3\") abcd\ntrue\n", "exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "fix", "a.slop")
	testing.expectf(t, code == 0 && strings.contains(output, "nothing to fix"), "exit %d:\n%s", code, output)

	// Left as it is, each saying why, with what reads it: an `Error` of its own, a use that reads the error as an `Error`'s, an interface's method.
	left := strings.concatenate({head, "fn both(raw: string): Result<Slug> {\n  if raw.isEmpty() { return Err(Error(\"empty\")) }\n  return Slug(raw)\n}\nfn read(raw: string): Result<Slug> { return Slug(raw) }\ninterface Parses { fn parsed(self): Result<Slug> }\ntype Text: Parses = { raw: string }\nfn Text.parsed(self): Result<Slug> { return Slug(self.raw) }\nfn main() {\n  let shown = match read(\"ab\") {\n    Ok(s) => s.value\n    Err(e) => e.message\n  }\n  print(\"${debug(both(\"ab\"))} ${shown} ${debug(Text { raw: \"ab\" }.parsed())}\")\n}\n"})
	testing.expect(t, os.write_entire_file(path, left) == nil)
	code, output = sloppy_in(dir, "fix", "a.slop")
	testing.expectf(t, code == 1 && !strings.contains(output, "fixed ") && strings.contains(output, "3 errors left") && strings.contains(output, "`sloppy fix` leaves it, as `both` fails with an `Error` of its own too.") && strings.contains(output, "`sloppy fix` leaves it, as what `read` gives is used where its error stays an `Error`.") && strings.contains(output, "a.slop:11:21: read here") && strings.contains(output, "`sloppy fix` leaves it, as `Text.parsed` is how `Text` is `Parses`, which says what it returns."), "exit %d:\n%s", code, output)
	data, _ = os.read_entire_file(path, context.allocator)
	testing.expect_value(t, string(data), left)
	// What the help offers instead compiles: `.context(...)` makes it each function's own `Error`.
	by_hand, _ := strings.replace_all(left, "return Slug(raw)\n}", "return Slug(raw).context(\"a slug\")\n}")
	by_hand, _ = strings.replace_all(by_hand, "{ return Slug(raw) }", "{ return Slug(raw).context(\"a slug\") }")
	by_hand, _ = strings.replace_all(by_hand, "{ return Slug(self.raw) }", "{ return Slug(self.raw).context(\"a slug\") }")
	testing.expect(t, os.write_entire_file(path, by_hand) == nil)
	code, output = sloppy_in(dir, "run", "a.slop")
	testing.expectf(t, code == 0 && output == "Err(\"a slug: has to be longer than 3\") a slug: has to be longer than 3 Err(\"a slug: has to be longer than 3\")\n", "exit %d:\n%s", code, output)

	// A public function another package passes on is left in its own package, which says where; one the other only `.expect`s is declared.
	project := "build/fix_refusal_project"
	_ = os.remove_all(project)
	defer os.remove_all(project)
	testing.expect(t, os.make_directory_all(fmt.aprintf("%s/slugs", project)) == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/sloppy.scoop", project), "source: \".\"\n") == nil)
	lib := strings.concatenate({"pub ", head, "pub fn slug(raw: string): Result<Slug> { return Slug(raw) }\npub fn sure(raw: string): Result<Slug> { return Slug(raw) }\n"})
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/slugs/slugs.slop", project), lib) == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/main.slop", project), "import slugs\n\nfn named(raw: string): Result<string> {\n  let s = try slugs.slug(raw)\n  if s.value == \"none\" { return Err(Error(\"not that one\")) }\n  return Ok(s.value)\n}\n\nfn main() { print(\"${debug(named(\"ab\"))} ${slugs.sure(\"abcd\").expect(\"long enough\").value}\") }\n") == nil)
	code, output = sloppy_in(project, "fix", ".")
	// Fixed on its own, the package can't see what imports it, so it's left; the program's turn sees both, and changes what nothing reads.
	testing.expectf(t, code == 1 && strings.contains(output, "fixed 1 error") && strings.contains(output, "`sloppy fix` leaves it, as `slug` is public, and what the packages that import this one do with what it gives is only seen with them") && strings.contains(output, "`sloppy fix` leaves it, as what `slug` gives is used where its error stays an `Error`.") && strings.contains(output, "main.slop:4:15: read here"), "exit %d:\n%s", code, output)
	data, _ = os.read_entire_file(fmt.aprintf("%s/slugs/slugs.slop", project), context.allocator)
	testing.expect_value(t, string(data), strings.concatenate({"pub ", head, "pub fn slug(raw: string): Result<Slug> { return Slug(raw) }\npub fn sure(raw: string): Result<Slug, Refusal> { return Slug(raw) }\n"}))
}

// An `Error`'s `message` is a field, so `e.message()` is told to lose its parentheses, and `sloppy fix --only field-call` takes them off, found
// by the receiver's type: in text, after a call, through `?.` and in a closure, and never another type's `message()`, which is a method. Run again,
// it finds nothing.
@(test)
sloppy_fix_reads_an_errors_message_as_a_field :: proc(t: ^testing.T) {
	dir := "build/fix_error_message"
	_ = os.remove_all(dir)
	defer os.remove_all(dir)
	testing.expect(t, os.make_directory_all(dir) == nil)
	path := fmt.aprintf("%s/a.slop", dir)
	head := "type Note = { text: string }\nfn Note.message(self): string { return self.text }\nfn failing(): Result<int> { return Err(Error(\"boom\")) }\nfn first(es: List<Error>): Error? { return es.first() }\n"
	wrong := strings.concatenate({head, "fn main() {\n  let e = Error(\"bang\")\n  let n = Note { text: \"kept\" }\n  let said = failing().err()?.message() ?? \"none\"\n  print(\"${e.message()} ${first([e])?.message() ?? \"none\"} ${said} ${n.message()} ${[e].map(x => x.message())}\")\n  let length = Error(\"four\").message().length\n  print(\"${length}\")\n}\n"})
	right := strings.concatenate({head, "fn main() {\n  let e = Error(\"bang\")\n  let n = Note { text: \"kept\" }\n  let said = failing().err()?.message ?? \"none\"\n  print(\"${e.message} ${first([e])?.message ?? \"none\"} ${said} ${n.message()} ${[e].map(x => x.message)}\")\n  let length = Error(\"four\").message.length\n  print(\"${length}\")\n}\n"})
	testing.expect(t, os.write_entire_file(path, wrong) == nil)
	code, output := sloppy_in(dir, "check", "--machine", "a.slop")
	testing.expectf(t, code == 1 && strings.count(output, "\tfield-call\t") == 5 && strings.contains(output, "`sloppy fix` takes them off every one."), "exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "fix", "--only", "field-call", "a.slop")
	testing.expectf(t, code == 0 && strings.contains(output, "fixed 5 errors"), "exit %d:\n%s", code, output)
	data, _ := os.read_entire_file(path, context.allocator)
	testing.expect_value(t, string(data), right)
	code, output = sloppy_in(dir, "fix", "--only", "field-call", "a.slop")
	testing.expectf(t, code == 0 && strings.contains(output, "nothing to fix"), "exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "run", "a.slop")
	testing.expectf(t, code == 0 && output == "bang bang boom kept [\"bang\"]\n4\n", "exit %d:\n%s", code, output)
}
