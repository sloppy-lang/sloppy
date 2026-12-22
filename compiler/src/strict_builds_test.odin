#+build !wasi
package sloppy

// What a user gets from a build that no test of one part of the compiler sees.

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// A release build is laid out and inlined by what its functions are, and not by what they, their types, their fields, a variant, a union's members or
// an interface's methods are called, so a rename leaves the machine code the same size. Nor does a line added to the source move anything, with `-g`,
// which says each instruction's line.
@(test)
a_rename_leaves_a_release_build_as_it_was :: proc(t: ^testing.T) {
	program := `type Point = { x: int, y: int }
type Shape =
  | Dot
  | Circle { radius: int }
  | Square { side: int }
type Cat = { lives: int }
type Dog = { barks: int }
type Bird = { wings: int }
alias Pet = Cat | Dog | Bird
interface Sized {
  fn alpha(self): int
  fn beta(self): int
}
type Box: Sized = { w: int }
fn Box.alpha(self): int { return self.w }
fn Box.beta(self): int { return self.w * 2 }

fn shift<T>(items: List<T>, by: fn(T): T): List<T> {
  return items.map(by)
}

fn area(p: Point): int {
  return p.x * p.y
}

fn grow(p: Point): Point {
  return Point { x: p.x + 1, y: p.y * 2 }
}

fn total(points: List<Point>): int {
  var sum = 0
  for p in points { sum += area(p) }
  return sum
}

fn sizeOf(s: Shape): int {
  return match s {
    .Circle { radius } => radius * 3
    .Square { side } => side * side
    .Dot => 0
  }
}

fn legs(p: Pet): int {
  return match p {
    c: Cat => c.lives
    d: Dog => d.barks * 4
    b: Bird => b.wings
  }
}

fn measure(s: Sized): int {
  return s.alpha() + s.beta()
}

fn main() {
  let points = shift([Point { x: 1, y: 2 }, Point { x: 3, y: 4 }], grow)
  let shapes = [Shape.Dot, Shape.Circle { radius: 2 }, Shape.Square { side: 3 }]
  let pets: List<Pet> = [Cat { lives: 9 }, Dog { barks: 2 }, Bird { wings: 2 }]
  print("${total(points)} ${shift([1, 2, 3], n => n * 7).map(n => "${n}").join(",")} ${shapes.map(sizeOf).join(",")} ${pets.map(legs).join(",")} ${measure(Box { w: 5 })}")
  print(debug(points[0]))
}
`
	said := "40 7,14,21 0,6,9 9,8,2 15\nPoint { x: 2, y: 4 }\n"
	// What's renamed, with what the program then prints.
	Rename :: struct {
		what: string,
		from: []string,
		to:   []string,
	}
	// The type's new name is as long as the old one, as it's text the program writes, whose length can change how it's copied.
	renames := []Rename {
		{"functions and a type, whose name `debug` prints", {"Point", "area", "grow"}, {"Plane", "surfaceOf", "g"}},
		{"a variant", {"Circle"}, {"Ring"}},
		{"fields", {"radius", "lives", "w:", "self.w"}, {"span", "souls", "width:", "self.width"}},
		{"a union's member, which puts it last", {"Cat"}, {"Zcat"}},
		{"an interface's method, which puts it last", {"alpha"}, {"zeta"}},
	}
	renamed :: proc(text: string, from, to: []string) -> string {
		out := text
		for each, i in from do out, _ = strings.replace_all(out, each, to[i])
		return out
	}
	Built :: struct {
		text: int,
		said: string,
	}
	build :: proc(t: ^testing.T, what, text: string, flags: ..string) -> Built {
		dir := "build/release_rename"
		write_program(t, dir, {{"main.slop", text}})
		code, output := sloppy_in(dir, ..slice.concatenate([][]string{{"build", "--release"}, flags, {"-o", "out", "main.slop"}}))
		testing.expectf(t, code == 0, "%s didn't build:\n%s", what, output)
		_, stdout, _, _ := exec_through_signals(os.Process_Desc{command = {fmt.tprintf("%s/out", dir)}})
		binary, _ := os.read_entire_file(fmt.tprintf("%s/out", dir), context.allocator)
		_ = os.remove_all(dir)
		return {elf_section_size(binary, ".text"), string(stdout)}
	}
	before := build(t, "the program", program)
	testing.expectf(t, before.said == said && before.text > 0, "%d bytes of code: %q", before.text, before.said)
	for each in renames {
		after := build(t, each.what, renamed(program, each.from, each.to))
		testing.expectf(t, after.said == renamed(said, each.from, each.to), "renamed %s, it printed %q", each.what, after.said)
		testing.expectf(t, after.text == before.text, "renamed %s, its code is %d bytes, and %d before", each.what, after.text, before.text)
	}
	lines := build(t, "with -g", program, "-g")
	shifted := build(t, "a line further down, with -g", strings.concatenate({"// A line more.\n", program}), "-g")
	testing.expectf(t, lines.text > 0 && shifted.text == lines.text, "with a line more, its code is %d bytes, and %d before", shifted.text, lines.text)
}

// `env.all()` reads the C library's own `environ`, which a build that hides what it links has to leave as it is.
@(test)
every_variable_is_read_in_any_build :: proc(t: ^testing.T) {
	dir := "build/reads_environ"
	write_program(t, dir, {{"main.slop", "import std/env\n\nfn main() {\n  print(\"${env.all().get(\"SLOPPY_SEEN\") == Some(\"yes\")}\")\n}\n"}})
	for mode in ([][]string{{"run"}, {"run", "--release"}, {"run", "--sanitize"}}) {
		code, output := sloppy_with_env(dir, {"SLOPPY_SEEN=yes"}, ..slice.concatenate([][]string{mode, {"main.slop"}}))
		testing.expectf(t, code == 0 && output == "true\n", "%v: exit %d: %q", mode, code, output)
	}
	_ = os.remove_all(dir)
}

// A program is linked with the C of the libraries it imports, and with no other's. `math` has none of its own.
@(test)
only_imported_libraries_are_linked :: proc(t: ^testing.T) {
	for each in ([]struct {
		program:    string,
		wants_time: bool,
	}{{"basics", false}, {"math", false}, {"time_clock", true}}) {
		built := built_program(t, fmt.tprintf("%s/run/%s.slop", TESTS_DIR, each.program))
		if !built.ok do continue
		has := "sl_tz_offset_seconds" in built.symbols
		testing.expectf(t, has == each.wants_time, "%s has time's C: %v", each.program, has)
		testing.expectf(t, built_symbols_starting(built, "gooey_") == 0 && built_symbols_starting(built, "sl_gooey") == 0, "%s has gooey's C", each.program)
	}
}

// The size of a release build's code, and what it says it defines with `-g`, which changes none of its code.
@(private = "file")
release_build :: proc(t: ^testing.T, name, text: string, loc := #caller_location) -> (code: int, symbols: string) {
	// Each test has folders of its own, as the suite runs tests in several processes, and two of them call a program `given`.
	dir := fmt.tprintf("build/release_of_%s_%s", loc.procedure, name)
	write_program(t, dir, {{"main.slop", text}})
	exit, output := sloppy_in(dir, "build", "--release", "-g", "-o", "out", "main.slop")
	if !testing.expectf(t, exit == 0, "%s didn't build:\n%s", name, output) do return
	binary, _ := os.read_entire_file(fmt.tprintf("%s/out", dir), context.allocator)
	_, names, _, _ := exec_through_signals(os.Process_Desc{command = {"nm", "--defined-only", fmt.tprintf("%s/out", dir)}})
	_ = os.remove_all(dir)
	return elf_section_size(binary, ".text"), string(names)
}

// A function whose parameter is `None` unless it's given, called only by calls that leave it out, costs a release build nothing: its code is as big as
// where the function doesn't take it, with a `let ... else` on it written as its `else`, and an `if let` as what's done otherwise. A parameter in the
// middle, with others of its type on both sides; a generic function, made for two types; a method; one passed on to another function, and to itself;
// and `None` written out, which is what leaving it out gives. A debug build keeps the parameter.
@(test)
a_parameter_no_call_gives_costs_a_release_build_nothing :: proc(t: ^testing.T) {
	for case_ in ([][3]string{
		{"let_else",
		 "fn f(x: int, p: int? = None): int { let v = p else { let y = x * 10\n  return y + 1 }\n  return v + x\n}\nfn main() { print(\"${f(3)}\") }\n",
		 "fn f(x: int): int {               let y = x * 10\n  return y + 1\n}\n\nfn main() { print(\"${f(3)}\") }\n"},
		{"middle",
		 "fn f(a: string, b: string, p: string? = None, c: string = \"c\", d: string = \"d\"): string { if let s = p { return s }\n  return \"${a}${b}${c}${d}\"\n}\nfn main() { print(f(\"a\", \"b\", d: \"D\")) }\n",
		 "fn f(a: string, b: string, c: string = \"c\", d: string = \"d\"): string {\n  return \"${a}${b}${c}${d}\"\n}\nfn main() { print(f(\"a\", \"b\", d: \"D\")) }\n"},
		{"else_if",
		 "fn f(x: int, p: int? = None): string { if let v = p { return \"${v}\" } else if x > 2 { return \"big\" }\n  return \"small\"\n}\nfn main() { print(f(3)) }\n",
		 "fn f(x: int): string {                                    if x > 2 { return \"big\" }\n  return \"small\"\n}\nfn main() { print(f(3)) }\n"},
		{"generic",
		 "fn f<T>(x: T, p: T? = None): T { if let v = p { return v }\n  return x\n}\nfn main() { print(\"${f(1)} ${f(\"a\")}\") }\n",
		 "fn f<T>(x: T): T {\n  return x\n}\nfn main() { print(\"${f(1)} ${f(\"a\")}\") }\n"},
		{"method",
		 "type Box = { v: int }\nfn Box.get(self, extra: int? = None, k: int = 1): int { let e = extra else { return self.v * k }\n  return e }\nfn main() { print(\"${Box { v: 2 }.get(k: 3)}\") }\n",
		 "type Box = { v: int }\nfn Box.get(self, k: int = 1): int {                                       return self.v * k\n  }\nfn main() { print(\"${Box { v: 2 }.get(k: 3)}\") }\n"},
		{"passed_on",
		 "fn f(x: int, p: int? = None): int { let v = p else { return x }\n  return v }\nfn g(x: int, q: int? = None): int { return f(x + 1, p: q) }\nfn r(n: int, q: int? = None): int { if n == 0 { return f(n, p: q) }\n  return r(n - 1, q: q) }\nfn main() { print(\"${g(1)} ${r(3)} ${f(2, p: None)}\") }\n",
		 "fn f(x: int): int {                return x\n  }\nfn g(x: int): int { return f(x + 1) }\nfn r(n: int): int { if n == 0 { return f(n) }\n  return r(n - 1) }\nfn main() { print(\"${g(1)} ${r(3)} ${f(2)}\") }\n"},
	}) {
		with, _ := release_build(t, case_[0], case_[1])
		without, _ := release_build(t, case_[0], case_[2])
		testing.expectf(t, with > 0 && with == without, "%s: %d bytes of code with the parameter, and %d without it", case_[0], with, without)
	}
	// One that a call gives is there, or the sizes would say nothing.
	given := "fn f(x: int, p: int? = None): int { let v = p else { return x }\n  return v * 3 }\nfn main(args: List<string>) { print(\"${f(args.length)} ${f(1, p: Some(args.length))}\") }\n"
	never, _ := strings.replace(given, "f(1, p: Some(args.length))", "f(1)", 1)
	with, _ := release_build(t, "given", given)
	without, _ := release_build(t, "given", never)
	testing.expectf(t, with > without, "a parameter that's given is code: %d bytes with it, and %d where nothing gives it", with, without)
}

// The same of a parameter that's an empty list unless it's given: what the function does with one that isn't empty is left out, whether it asks itself,
// or passes it on to one that does, or back and forth with another, or a task or a method does. All that's left is the asking.
@(test)
an_empty_list_no_call_gives_costs_a_release_build_nothing :: proc(t: ^testing.T) {
	// LLVM 20, which Alpine's kit is made with, leaves the asking and the empty list's release in `main`, 128 to 304 bytes.
	MOST := path_exists("/etc/alpine-release") ? 320 : 64
	for case_ in ([][3]string{
		{"asked", "fn n(items: List<string> = []): string { return if items.isEmpty() { \"none\" } else { items.join(\"+\") } }\nfn main() { print(n()) }\n",
		 "fn n(): string { return \"none\" }\nfn main() { print(n()) }\n"},
		{"passed_on", "fn c(items: List<int>): string { return if items.length == 0 { \"zero\" } else { \"${items.length}\" } }\nfn p(items: List<int> = []): string { return c(items) }\nfn main() { print(p()) }\n",
		 "fn c(): string { return \"zero\" }\nfn p(): string { return c() }\nfn main() { print(p()) }\n"},
		{"back_and_forth", "fn tick(n: int, items: List<int> = []): string { return if n == 0 { if items.isEmpty() { \"none\" } else { \"${items.length}\" } } else { tock(n - 1, items) } }\nfn tock(n: int, items: List<int>): string { return tick(n, items: items) }\nfn main() { print(tick(3)) }\n",
		 "fn tick(n: int): string { return if n == 0 { \"none\" } else { tock(n - 1) } }\nfn tock(n: int): string { return tick(n) }\nfn main() { print(tick(3)) }\n"},
		{"in_a_task", "fn w(items: List<int> = []): string { return if items.isEmpty() { \"none\" } else { \"${items.length}\" } }\nfn main() { scope s { s.spawn(() => print(w())) } }\n",
		 "fn w(): string { return \"none\" }\nfn main() { scope s { s.spawn(() => print(w())) } }\n"},
		{"a_method", "type B = { v: int }\nfn B.show(self, items: List<string> = []): string { return if items.isEmpty() { \"bare\" } else { items.join(\",\") } }\nfn main() { print(B { v: 1 }.show()) }\n",
		 "type B = { v: int }\nfn B.show(self): string { return \"bare\" }\nfn main() { print(B { v: 1 }.show()) }\n"},
	}) {
		with, _ := release_build(t, case_[0], case_[1])
		without, _ := release_build(t, case_[0], case_[2])
		testing.expectf(t, without > 0 && with - without <= MOST, "%s: %d bytes of code with the parameter, and %d without it", case_[0], with, without)
	}
	// One that a call gives is there.
	given := "fn n(items: List<string> = []): string { return if items.isEmpty() { \"none\" } else { items.join(\"+\") } }\nfn main(args: List<string>) { print(\"${n()} ${n(items: args)}\") }\n"
	never, _ := strings.replace(given, "n(items: args)", "n()", 1)
	with, _ := release_build(t, "given", given)
	without, _ := release_build(t, "given", never)
	testing.expectf(t, with - without > MOST, "a list that's given is code: %d bytes with it, and %d where nothing gives it", with, without)
}

// A function called both with a parameter it can leave out and without it is made once, with it, and so is one whose value is taken too. What's made is
// the same whichever the program reaches first.
@(test)
a_function_with_a_parameter_left_out_is_made_once :: proc(t: ^testing.T) {
	dir := "build/made_once"
	both := "fn f(x: int, p: int? = None): int { let v = p else { return x }\n  return v }\n"
	for main in ([]string{"fn main() { print(\"${f(1)} ${f(1, p: Some(2))}\") }\n", "fn main() {\n  let g = f\n  print(\"${g(1, None)} ${[1].map(n => f(n)).length}\")\n}\n"}) {
		write_program(t, dir, {{"a.slop", strings.concatenate({both, main})}})
		made := built_functions_named(built_program(t, dir), "f")
		testing.expectf(t, len(made) == 1, "`f` should be one function, and it's %d, in:\n%s", len(made), main)
	}
	// `f` folds `p` and hands it to `g`, which only hands it back.
	each := "fn f(n: int, p: string? = None): string {\n  if n == 0 {\n    let s = p else { return \"none\" }\n    return s\n  }\n  return g(n - 1, p: p)\n}\nfn g(n: int, p: string? = None): string { return f(n, p: p) }\nfn main(args: List<string>) {\n"
	code: [2][2]string
	for calls, i in ([]string{"  print(f(args.length))\n  print(g(args.length))\n}\n", "  print(g(args.length))\n  print(f(args.length))\n}\n"}) {
		write_program(t, dir, {{"a.slop", strings.concatenate({each, calls})}})
		built := built_program(t, dir)
		for name, j in ([]string{"f", "g"}) {
			made := built_functions_named(built, name)
			if testing.expectf(t, len(made) == 1, "`%s` should be one function, and it's %d", name, len(made)) do code[i][j] = made[0].code
		}
	}
	testing.expectf(t, code[0] == code[1] && code[0][0] != "", "`f` and `g` should be the same whichever is called first:\n%v\nand:\n%v", code[0], code[1])
	_ = os.remove_all(dir)
}

// `xs[i]` needs no check where the loop only goes through positions of `xs`, whether it's a list, bytes or a text, or a `MutList` that the loop doesn't
// make shorter: a release build of one has nothing that says a position is out of range. Where the loop goes further, it does.
@(test)
a_loop_through_positions_checks_none_of_them :: proc(t: ^testing.T) {
	for case_ in ([]struct {
		name, text: string,
		checks:     bool,
	} {
		{"list", "fn f(xs: List<int>, to: int): int {\n  var n = 0\n  for i in 0..xs.length { n = n +% xs[i] }\n  return n +% to\n}\nfn main(args: List<string>) { print(\"${f(args.map(a => a.length), args.length *% 2)}\") }\n", false},
		{"list_past", "fn f(xs: List<int>, to: int): int {\n  var n = 0\n  for i in 0..to { n = n +% xs[i] }\n  return n\n}\nfn main(args: List<string>) { print(\"${f(args.map(a => a.length), args.length *% 2)}\") }\n", true},
		{"bytes", "fn f(data: Bytes): int {\n  var n = 0\n  for i in 0..data.length { n = n +% data.at(i) }\n  return n\n}\nfn main(args: List<string>) { print(\"${f(args.join(\"\").toBytes())}\") }\n", false},
		{"bytes_past", "fn f(data: Bytes, to: int): int {\n  var n = 0\n  for i in 0..to { n = n +% data.at(i) }\n  return n\n}\nfn main(args: List<string>) { print(\"${f(args.join(\"\").toBytes(), args.length *% 2)}\") }\n", true},
		{"text", "fn f(data: string): int {\n  var n = 0\n  for i in 0..data.length { n = n +% data.byteAt(i) }\n  return n\n}\nfn main(args: List<string>) { print(\"${f(args.join(\"\"))}\") }\n", false},
		{"text_past", "fn f(data: string, to: int): int {\n  var n = 0\n  for i in 0..to { n = n +% data.byteAt(i) }\n  return n\n}\nfn main(args: List<string>) { print(\"${f(args.join(\"\"), args.length *% 2)}\") }\n", true},
		{"mut_list", "fn main(args: List<string>) {\n  let m: MutList<int> = MutList.empty()\n  for a in args { m.push(a.length) }\n  for i in 0..m.length { m[i] = m[i] +% m[i] }\n  print(\"${m.length}\")\n}\n", false},
		{"mut_list_past", "fn main(args: List<string>) {\n  let m: MutList<int> = MutList.empty()\n  for a in args { m.push(a.length) }\n  for i in 0..args.length *% 2 { m[i] = m[i] +% m[i] }\n  print(\"${m.length}\")\n}\n", true},
	}) {
		code, symbols := release_build(t, case_.name, case_.text)
		checks := strings.contains(symbols, "index_unfit") || strings.contains(symbols, "sl_panic")
		testing.expectf(t, code > 0 && checks == case_.checks, "%s: checks a position: %v", case_.name, checks)
	}
}

// `let _ = item` of what a closure holds keeps nothing: the closure's code calls nothing at all.
@(test)
what_a_closure_only_holds_isnt_counted_again :: proc(t: ^testing.T) {
	made := built_functions_named(built_program(t, TESTS_DIR + "/run/loop_shapes.slop"), "closure in holding")
	if !testing.expectf(t, len(made) == 1, "one closure in `holding`, not %d", len(made)) do return
	testing.expectf(t, made[0].code != "" && !strings.contains(made[0].code, "call "), "it should do nothing:\n%s", made[0].code)
}

// A program that uses no JSON has nothing of the writers and readers for a `json.Format`, and a release build of one that only writes JSON the plain way
// has none of the runtime's part of them. One that uses a format has both, or the search finds nothing.
@(test)
a_program_without_json_has_nothing_of_its_formats :: proc(t: ^testing.T) {
	spelled :: proc(t: ^testing.T, path: string) -> int {
		n := 0
		for f in built_program(t, path).functions do if strings.contains(f.name, "Spelled") do n += 1
		return n
	}
	for path in ([]string{TESTS_DIR + "/run/http_plain.slop", TESTS_DIR + "/image/plain.slop"}) {
		n := spelled(t, path)
		testing.expectf(t, n == 0, "%s uses no JSON, and has %d functions for a format", path, n)
	}
	testing.expect(t, spelled(t, TESTS_DIR + "/run/json_format_data.slop") > 0, "a program with a format should have functions for it")
	out := "build/no_formats"
	for each in ([][2]string{{"json_direct", ""}, {"http_plain", ""}, {"json_format_data", "has"}}) {
		code, output := sloppy_in(".", "build", "--release", "-g", "-o", out, fmt.tprintf("%s/run/%s.slop", TESTS_DIR, each[0]))
		testing.expectf(t, code == 0, "%s didn't build:\n%s", each[0], output)
		_, names, _, _ := exec_through_signals(os.Process_Desc{command = {"nm", "--defined-only", out}})
		for word in ([]string{"sl_json_spell", "sl_json_key", "sl_json_tag"}) {
			has := strings.contains(string(names), word)
			testing.expectf(t, has == (each[1] == "has"), "a release build of %s has `%s`: %v", each[0], word, has)
		}
	}
	_ = os.remove(out)
}

// A `Marshal` union's JSON writer is the prelude's `$writeJsonUnion`, which asks which variant the value is, each once, and hands it to
// `$writeJsonVariant`, made for that variant. What that makes for `Kind.Box` is what writing it by hand makes, as `boxJson` does. Nothing is made to
// hold the answer. `$writeJsonNames`, a union of names', is a test and a `$jsonRaw` for each, and counts nothing.
@(test)
a_unions_json_writer_asks_each_variant_once :: proc(t: ^testing.T) {
	built := built_program(t, TESTS_DIR + "/run/json_union_writer.slop")
	written := built_functions_named(built, "boxJson")
	if !testing.expectf(t, len(written) == 1, "one `boxJson`, not %d", len(written)) do return
	calls, found := built_calls_made(written[0].code), false
	for made in built_functions_named(built, "$writeJsonVariant") do found ||= built_calls_made(made.code) == calls
	testing.expectf(t, found, "one `$writeJsonVariant` should call what `boxJson` does:\n%s", calls)
	unions := built_functions_named(built, "$writeJsonUnion")
	testing.expectf(t, len(unions) == 3, "there should be a writer for `Kind`, `Page<Kind>` and `Page<int>`, and there are %d", len(unions))
	for made in unions {
		testing.expectf(t, strings.count(made.code, "<lab_call_fn_tag_") == 3 && built_calls(made.code, "fn") == 3 && !built_makes(made.code), "each of 3 variants should be asked about once, and handed to its own writer, with nothing made:\n%s", made.code)
	}
	names := built_functions_named(built, "$writeJsonNames")
	testing.expectf(t, len(names) == 1 && strings.count(names[0].code, "<lab_call_fn_tag_") == 2 && built_calls(names[0].code, "fn") == 2 && built_calls(names[0].code, "lab_retain") == 0, "a union of names should be a test and a `$jsonRaw` for each:\n%v", names)
}
