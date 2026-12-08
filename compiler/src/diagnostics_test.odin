#+build !wasi
package sloppy

import "core:slice"
import "core:strings"
import "core:testing"

// A diagnostic in `text`, made by hand rather than found by checking, underlining the first `under` in it, or one character when that's empty.
@(private = "file")
with_mark :: proc(text, under, message: string, at: int = -1) -> ^Source_File {
	file := new(Source_File)
	file.path = "x.slop"
	file.text = text
	from := at >= 0 ? at : strings.index(text, under)
	before := text[:from]
	line_start := strings.last_index_byte(before, '\n') + 1
	if strings.has_prefix(before[line_start:], BYTE_ORDER_MARK) do line_start += len(BYTE_ORDER_MARK)
	pos := Pos{from, i32(strings.count(before, "\n") + 1), i32(strings.rune_count(before[line_start:]) + 1)}
	report(file, pos, from + len(under), message)
	return file
}

// Exactly what's printed for a mistake, with the marker counted in the columns a terminal shows rather than in bytes.
@(test)
the_marker_is_under_what_it_marks :: proc(t: ^testing.T) {
	Case :: struct {
		name, text, under, want: string,
	}
	long := strings.repeat("ab, ", 40)
	wide_long := strings.repeat("日本, ", 30)
	cases := []Case {
		{"ASCII", "let x = 1 + nope\n", "nope", "x.slop:1:13: error: m\n  let x = 1 + nope\n              ^^^^\n\n"},
		{"accents before it", "let s = \"åäö\" + nope\n", "nope", "x.slop:1:17: error: m\n  let s = \"åäö\" + nope\n                  ^^^^\n\n"},
		{"an accent that goes on the letter before", "let s = \"e\u0301\" + nope\n", "nope", "x.slop:1:16: error: m\n  let s = \"e\u0301\" + nope\n                ^^^^\n\n"},
		{"wide characters before it", "let s = \"日本語\" + nope\n", "nope", "x.slop:1:17: error: m\n  let s = \"日本語\" + nope\n                     ^^^^\n\n"},
		{"wide characters under it", "let s = \"日本語\" + 1\n", "\"日本語\"", "x.slop:1:9: error: m\n  let s = \"日本語\" + 1\n          ^^^^^^^^\n\n"},
		{"an emoji", "let s = \"😀\" + nope\n", "nope", "x.slop:1:15: error: m\n  let s = \"😀\" + nope\n                 ^^^^\n\n"},
		{"tabs, copied", "fn f() {\n\t\tnope()\n}\n", "nope", "x.slop:2:3: error: m\n  \t\tnope()\n  \t\t^^^^\n\n"},
		{"CRLF", "fn f() {\r\n  nope()\r\n}\r\n", "nope", "x.slop:2:3: error: m\n    nope()\n    ^^^^\n\n"},
		{"a byte order mark", "\xEF\xBB\xBFlet x = nope\n", "nope", "x.slop:1:9: error: m\n  let x = nope\n          ^^^^\n\n"},
		{"a span over several lines", "fn f() {\n  nope()\n}\n", "{\n  nope()\n}", "x.slop:1:8: error: m\n  fn f() {\n         ^… to line 3\n\n"},
		{"a span to the end of its line, and no further", "let x = nope\nlet y = 1\n", "nope", "x.slop:1:9: error: m\n  let x = nope\n          ^^^^\n\n"},
		{
			"a long line, cut around it",
			strings.concatenate({"let x = [", long, "nope, ", long, "1]\n"}),
			"nope",
			// From column 116, to put `nope` in the middle of 110: a space, 13 of `ab, ` and `nope, `, then 12 and a half.
			strings.concatenate({"x.slop:1:170: error: m\n  … ", strings.repeat("ab, ", 13), "nope, ", strings.repeat("ab, ", 12), "ab,…\n   ", strings.repeat(" ", 53), "^^^^\n\n"}),
		},
		{
			"a long line of wide characters, cut at whole ones",
			strings.concatenate({"let x = [", wide_long, "nope, ", wide_long, "1]\n"}),
			"nope",
			// From column 136, which is half way through a `日`, so from the `本` after it, 52 columns before `nope`.
			strings.concatenate({"x.slop:1:130: error: m\n  …本, ", strings.repeat("日本, ", 8), "nope, ", strings.repeat("日本, ", 8), "日本…\n   ", strings.repeat(" ", 52), "^^^^\n\n"}),
		},
		{
			"a span longer than what's shown",
			strings.concatenate({"let x = [", long, long, "1]\n"}),
			strings.concatenate({"[", long, long, "1]"}),
			// From where it starts, for 110 columns.
			strings.concatenate({"x.slop:1:9: error: m\n  …[", strings.repeat("ab, ", 27), "a…\n   ", strings.repeat("^", 110), "…\n\n"}),
		},
	}
	for c in cases {
		got := format_diagnostics(with_mark(c.text, c.under, "m"))
		testing.expectf(t, got == c.want, "%s: expected\n%s\nbut got\n%s", c.name, c.want, got)
	}
	// At the end of a line, with nothing to underline, the marker is just past it.
	got := format_diagnostics(with_mark("fn f() {\n", "", "m", at = 8))
	testing.expectf(t, got == "x.slop:1:9: error: m\n  fn f() {\n          ^\n\n", "at the end of a line:\n%s", got)
}

// A file that starts with a byte order mark reads as if it didn't, with the same columns.
@(test)
a_byte_order_mark_is_skipped :: proc(t: ^testing.T) {
	plain, marked := new(Source_File), new(Source_File)
	plain.path, marked.path = "x.slop", "x.slop"
	plain.text = "fn f(): int { return nope }\n"
	marked.text = strings.concatenate({"\xEF\xBB\xBF", plain.text})
	check_program(plain)
	check_program(marked)
	testing.expect_value(t, len(marked.diagnostics), 1)
	testing.expect_value(t, len(plain.diagnostics), 1)
	if len(marked.diagnostics) == 1 && len(plain.diagnostics) == 1 {
		testing.expect_value(t, marked.diagnostics[0].pos.line, 1)
		testing.expect_value(t, marked.diagnostics[0].pos.col, plain.diagnostics[0].pos.col)
		testing.expect_value(t, marked.diagnostics[0].message, plain.diagnostics[0].message)
	}
}

// The count under a list of errors is of what's in the list, so a mistake shown once for several places counts once. `--machine` counts a
// length in characters, as it does a column.
@(test)
what_is_counted_is_what_is_shown :: proc(t: ^testing.T) {
	file := new(Source_File)
	file.path = "x.slop"
	file.text = "fn f(): int { return nope + nope + \"åäö\" }\n"
	check_program(file)
	text := format_diagnostics(file)
	testing.expectf(t, strings.count(text, "error:") == shown_count(file) && shown_count(file) < len(file.diagnostics), "%d shown of %d:\n%s", shown_count(file), len(file.diagnostics), text)
	marked := with_mark("let s = \"åäö\"\n", "\"åäö\"", "m")
	testing.expect_value(t, machine_length(marked, marked.diagnostics[0]), 5)
}

// Another place a mistake is about is shown under it, with its own line, and so is each other place the same mistake is made.
@(test)
other_places_are_shown_with_their_lines :: proc(t: ^testing.T) {
	file := with_mark("fn f() {}\nfn f() {}\nlet a = nope\nlet b = nope\n", "f", "m", at = 13)
	relate(&file.diagnostics[0], Pos{3, 1, 4}, 4, "first declared here")
	report(file, Pos{28, 3, 9}, 32, "n")
	report(file, Pos{41, 4, 9}, 45, "n")
	want := "x.slop:2:4: error: m\n  fn f() {}\n     ^\n  x.slop:1:4: first declared here\n    fn f() {}\n       ^\n\n" +
		"x.slop:3:9: error: n\n  let a = nope\n          ^^^^\n  also at x.slop:4:9\n    let b = nope\n            ^^^^\n\n"
	got := format_diagnostics(file)
	testing.expectf(t, got == want, "expected\n%s\nbut got\n%s", want, got)
}

// A `${` with no `}` in a string whose quotes pair up is one error, at the `${`, and the rest of the line is read as it was meant. It's here
// and not in tests/err, as the editors' highlighters read that line differently, and they're held to every file there.
@(test)
an_unclosed_interpolation_is_one_error :: proc(t: ^testing.T) {
	for text in ([]string{"fn f(name: string) {\n  print(\"hello ${name\")\n  print(\"after\")\n}\n", "fn f(name: string) {\n  print(\"a ${name.f(\"x\") b\")\n}\n"}) {
		file := new(Source_File)
		file.path, file.text = "x.slop", text
		check_program(file)
		testing.expectf(t, len(file.diagnostics) == 1, "one error, for %q:\n%s", text, format_diagnostics(file))
		if len(file.diagnostics) == 0 do continue
		d := file.diagnostics[0]
		testing.expectf(t, d.message == "this `${` is never closed" && text[d.pos.offset:d.end] == "${" && d.pos.line == 2, "at the `${`, for %q:\n%s", text, format_diagnostics(file))
	}
}

// A standard library's template is held to what's `pub`, as any package's is: it reaches the program's private type's method only through the
// interface it asked for the type as, and its `has` arm doesn't take a type whose method it couldn't call, so the one call that asked for
// nothing is the one mistake.
@(test)
a_library_template_reaches_only_what_it_could_call :: proc(t: ^testing.T) {
	REACHING :: "// One.\npub fn secret<T>(x: T): string {\n  return match type T {\n    _ => x.secret()\n  }\n}\n\n// Two.\npub fn told<T>(x: T): string {\n  return match type T {\n    has secret => x.secret()\n    _ => \"none\"\n  }\n}\n\n// Three.\npub fn sent<T>(x: T): string {\n  return match type T {\n    Marshal<string> => x.marshal()\n    _ => \"?\"\n  }\n}\n"
	kept := LIBRARIES
	LIBRARIES = slice.concatenate([][]Library{kept, {{name = "reaching", slop = REACHING}}})
	defer LIBRARIES = kept
	file := new(Source_File)
	file.path = "main.slop"
	file.text = "import std/reaching\n\ntype Code: Marshal<string> = { n: int }\nfn Code.marshal(self): string { return \"c\" }\nfn Code.unmarshal(raw: string): Result<Code> { return Ok(Code { n: 1 }) }\nfn Code.secret(self): string { return \"s\" }\n\nfn main() {\n  print(reaching.told(Code { n: 1 }))\n  print(reaching.sent(Code { n: 1 }))\n  print(reaching.secret(Code { n: 1 }))\n}\n"
	check_program(file)
	if !program_has_errors(file) do check_generated_code(file)
	b := strings.builder_make(context.temp_allocator)
	for source in files_with_errors(file) do strings.write_string(&b, format_diagnostics(source))
	got := strings.to_string(b)
	testing.expectf(t, strings.count(got, "error:") == 1 && strings.contains(got, "error: `Code.secret` is private to") && strings.contains(got, "reaching.secret<Code>"), "only the call that asked for nothing:\n%s", got)
}

// A mistake in a library's code, which is only checked once a program calls it, is said in the library's file, at its line, and points at the
// program's call that reached it, through other functions of the library or not. Said at once or once the program's types are settled, it's the same.
@(test)
a_library_mistake_says_where_it_was_reached_from :: proc(t: ^testing.T) {
	REACHED :: "import std/json\n\n// One.\npub fn read<T>(text: string): T? {\n  return json.decode<T>(text).ok()\n}\n\n// Two.\npub fn wrong(): int {\n  return inner()\n}\n\nfn inner(): int {\n  let n: int = \"a\"\n  return n\n}\n"
	kept := LIBRARIES
	LIBRARIES = slice.concatenate([][]Library{kept, {{name = "reached", slop = REACHED}}})
	defer LIBRARIES = kept
	file := new(Source_File)
	file.path = "main.slop"
	file.text = "import std/reached\n\ntype User = { name: string }\n\nfn main() {\n  print(debug(reached.read<User>(\"{}\")))\n  print(\"${reached.wrong()}\")\n}\n"
	check_program(file)
	testing.expectf(t, len(file.diagnostics) == 0, "the program's own file has none of it:\n%s", format_diagnostics(file))
	library: ^Source_File
	for source in files_with_errors(file) do if source.path == "<reached>" do library = source
	if !testing.expect(t, library != nil, "the library's file has them") do return
	want := "<reached>:5:10: error: `json.decode` needs its `T` to be `Marshal`, but `T` isn't declared `T: Marshal`\n" +
		"    return json.decode<T>(text).ok()\n           ^^^^^^^^^^^^^^^^^^^^\n" +
		"  main.slop:6:15: reached from this call\n      print(debug(reached.read<User>(\"{}\")))\n                  ^^^^^^^^^^^^^^^^^^^^^^^^\n" +
		"  help: Write `<T: Marshal>`.\n\n" +
		"<reached>:14:16: error: expected `int`, but this is `string`\n    let n: int = \"a\"\n                 ^^^\n" +
		"  main.slop:7:12: reached from this call\n      print(\"${reached.wrong()}\")\n               ^^^^^^^^^^^^^^^\n\n"
	got := format_diagnostics(library)
	testing.expectf(t, got == want, "expected\n%s\nbut got\n%s", want, got)
}
