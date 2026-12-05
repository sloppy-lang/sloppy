#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// A value written where a type is expected widens into the unions inside that type however deep they are, as it would into one alone. These are
// made up as a person would write them: `Option`, `Result`, lists, maps, tuples and `| int` around a record, a union and an `int`, up to three
// deep, with each value written the ways that type takes. Every one checks, and the program made of them all prints each as it was written.
@(private = "file")
Widened_Value :: struct {
	code, shown: string,
	bare_int:    bool, // a whole number as it is, which a `| int` around it would take as its `int`
	stays_bare:  bool, // not wrapped where an optional goes: one wrapped already, as a `T` never becomes a `T??`, or `Some(...)` and `None`, which are the outer one
}

@(private = "file")
Widened_Type :: struct {
	written:  string,
	values:   [dynamic]Widened_Value,
	optional: bool,
	or_int:   bool, // a union that has `int` in it already
	is_int:   bool,
}

@(private = "file")
widened_types :: proc(depth: int) -> [dynamic]Widened_Type {
	all := make([dynamic]Widened_Type)
	leaf :: proc(all: ^[dynamic]Widened_Type, written: string, values: []Widened_Value, is_int := false) {
		t := Widened_Type{written = written, is_int = is_int}
		append(&t.values, ..values)
		append(all, t)
	}
	leaf(&all, "N", {{"N { a: 1 }", "N { a: 1 }", false, false}})
	leaf(&all, "M", {{"M.Has(2)", "Has(2)", false, false}, {".Empty", "Empty", false, false}})
	leaf(&all, "int", {{"4", "4", true, false}}, is_int = true)
	from := 0
	for _ in 0 ..< depth {
		to := len(all)
		for i in from ..< to {
			x := all[i]
			// `Option<X>`: `Some(...)`, `None`, and a value as it is, which is wrapped unless `X` is optional already or it was wrapped
			// to be an `X`, since a `T` never becomes a `T??` by itself.
			{
				t := Widened_Type{written = fmt.aprintf("Option<%s>", x.written), optional = true}
				for v in x.values do append(&t.values, Widened_Value{fmt.aprintf("Some(%s)", v.code), fmt.aprintf("Some(%s)", v.shown), false, true})
				if !x.optional {
					for v in x.values do if !v.stays_bare do append(&t.values, Widened_Value{v.code, fmt.aprintf("Some(%s)", v.shown), v.bare_int, true})
				}
				append(&t.values, Widened_Value{"None", "None", false, true})
				append(&all, t)
			}
			{
				t := Widened_Type{written = fmt.aprintf("Result<%s>", x.written)}
				for v in x.values do append(&t.values, Widened_Value{fmt.aprintf("Ok(%s)", v.code), fmt.aprintf("Ok(%s)", v.shown), false, false})
				append(&all, t)
			}
			{
				t := Widened_Type{written = fmt.aprintf("List<%s>", x.written)}
				for v in x.values do append(&t.values, Widened_Value{fmt.aprintf("[%s]", v.code), fmt.aprintf("[%s]", v.shown), false, false})
				append(&t.values, Widened_Value{"[]", "[]", false, false})
				append(&all, t)
			}
			{
				t := Widened_Type{written = fmt.aprintf("Map<string, %s>", x.written)}
				for v in x.values do append(&t.values, Widened_Value{fmt.aprintf("Map.empty().put(\"k\", %s)", v.code), fmt.aprintf("{{\"k\": %s}}", v.shown), false, false})
				append(&all, t)
			}
			{
				t := Widened_Type{written = fmt.aprintf("(%s, int)", x.written)}
				for v in x.values do append(&t.values, Widened_Value{fmt.aprintf("(%s, 5)", v.code), fmt.aprintf("(%s, 5)", v.shown), false, false})
				append(&all, t)
			}
			if !x.is_int && !x.or_int {
				t := Widened_Type{written = fmt.aprintf("%s | int", x.written), or_int = true}
				for v in x.values do if !v.bare_int do append(&t.values, v)
				append(&t.values, Widened_Value{"6", "6", true, false})
				append(&all, t)
			}
		}
		from = to
	}
	return all
}

@(private = "file")
WIDENING_HEADER :: "import std/collections { Map }\n\ntype N = { a: int }\ntype M =\n  | Has(int)\n  | Empty\n\n"

@(test)
values_widen_into_nested_unions :: proc(t: ^testing.T) {
	types := widened_types(3)
	program := strings.builder_make()
	strings.write_string(&program, WIDENING_HEADER)
	shown := make([dynamic]string)
	parts := 0
	PER_PART :: 60
	n := 0
	for ty in types {
		for v in ty.values {
			if n % PER_PART == 0 {
				if n > 0 do strings.write_string(&program, "}\n\n")
				fmt.sbprintf(&program, "fn part%d() {{\n", parts)
				parts += 1
			}
			fmt.sbprintf(&program, "  let x%d: %s = %s\n  print(debug(x%d))\n", n, ty.written, v.code, n)
			append(&shown, v.shown)
			n += 1
		}
	}
	strings.write_string(&program, "}\n\nfn main() {\n")
	for i in 0 ..< parts do fmt.sbprintf(&program, "  part%d()\n", i)
	strings.write_string(&program, "}\n")
	text := strings.to_string(program)

	file := new(Source_File)
	file.path = "widening.slop"
	file.text = text
	check_program(file)
	for d in file.diagnostics {
		line := 1
		for ch in text[:d.pos.offset] do if ch == '\n' do line += 1
		lines := strings.split_lines(text, context.temp_allocator)
		testing.expectf(t, false, "%s\n  %s\n  help: %s", lines[line - 1], d.message, d.help)
	}
	if len(file.diagnostics) > 0 do return
	testing.expectf(t, n > 1000, "only %d values were made", n)

	// What a program makes of them, under the sanitizers, as what's widened is converted.
	when TEST_TIER == "quick" do return
	dir := "build/widening"
	write_program(t, dir, {{"main.slop", text}})
	code, output := sloppy_in(dir, "build", "--sanitize", "-o", "widening", "main.slop")
	if !testing.expectf(t, code == 0, "didn't build:\n%s", output) do return
	state, stdout, stderr, err := os.process_exec(os.Process_Desc{command = {"timeout", "-s", "KILL", "120", fmt.aprintf("%s/widening", dir)}}, context.allocator)
	testing.expectf(t, err == nil && state.exit_code == 0, "exit %d (%v):\n%s", state.exit_code, err, string(stderr))
	got := strings.split_lines(strings.trim_right(string(stdout), "\n"))
	testing.expectf(t, len(got) == len(shown), "%d lines, wanted %d", len(got), len(shown))
	for want, i in shown {
		if i >= len(got) do break
		if got[i] != want {
			testing.expectf(t, false, "x%d printed %q, wanted %q", i, got[i], want)
			return
		}
	}
}

// Where a union has two members a value could be made as, nothing says which, so that's an error that says how to say it. Where only one of
// them can hold what it's made of, that's the one.
@(test)
ambiguous_members_are_refused :: proc(t: ^testing.T) {
	Case :: struct {
		type, value: string,
		error:       string, // "" if it checks
	}
	cases := []Case {
		{"string? | int?", "None", "this could be `string?` or `int?`, and nothing says which"},
		{"List<int> | List<string>", "[]", "this could be `List<int>` or `List<string>`, and nothing says which"},
		{"Option<N | int> | Option<N | string>", "Some(N { a: 1 })", "this could be `(N | int)?` or `(N | string)?`, and nothing says which"},
		{"Result<N | int> | Result<N | string>", "Ok(N { a: 1 })", "this could be `Result<N | int>` or `Result<N | string>`, and nothing says which"},
		{"List<N | int> | List<N | string>", "[N { a: 1 }]", "this could be `List<N | int>` or `List<N | string>`, and nothing says which"},
		{"N? | Option<N | int>", "N { a: 1 }", "this could be `N?` or `(N | int)?`, and nothing says which"},
		{"Option<N | int> | Option<string>", "Some(N { a: 1 })", ""},
		{"Option<N | int> | Option<string>", "Some(\"a\")", ""},
		{"int? | string?", "Some(1)", ""},
		{"int? | string?", "1", ""},
		{"int? | string?", "\"a\"", ""},
		{"List<N> | List<string>", "[\"a\"]", ""},
		{"List<M | int> | List<string>", "[.Empty]", ""},
		{"Result<M?> | Result<string>", "Ok(.Has(1))", ""},
		{"M? | int", "Some(M.Has(1))", ""},
		{"M? | int", "M.Has(1)", ""},
		{"M? | int", ".Empty", ""},
		{"(N | int, M?) | int", "(N { a: 1 }, M.Has(1))", ""},
	}
	for c in cases {
		file := new(Source_File)
		file.path = "x.slop"
		file.text = fmt.aprintf("%sfn main() {{\n  let x: %s = %s\n  print(debug(x))\n}}\n", WIDENING_HEADER, c.type, c.value)
		check_program(file)
		if c.error == "" {
			testing.expectf(t, len(file.diagnostics) == 0, "`%s` as `%s` gave %v", c.value, c.type, file.diagnostics)
			continue
		}
		if !testing.expectf(t, len(file.diagnostics) == 1, "`%s` as `%s` gave %v", c.value, c.type, file.diagnostics) do continue
		d := file.diagnostics[0]
		testing.expectf(t, d.message == c.error, "`%s` as `%s` said %q", c.value, c.type, d.message)
		testing.expectf(t, strings.has_prefix(d.help, "Say which with a `let` first"), "`%s` as `%s` helped with %q", c.value, c.type, d.help)
	}
}
