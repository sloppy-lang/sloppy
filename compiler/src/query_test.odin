#+build !wasi
package sloppy

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:testing"

@(private = "file")
QUERY_PROJECT :: PROJECTS + "/query"

// Words that mean something in only one place (names to the lexer), and what a name can't be declared as. `toString` is the one method the compiler makes up on the spot.
@(private = "file")
is_contextual_word :: proc(word: string) -> bool {
	switch word {
	case "component", "alias", "test", "sim", "step", "skip", "timeout", "fixture", "provide", "use", "lifetime", "Test", "Run", "link", "defines", "drops", "blocking", "schema", "sqlite", "column", "as", "where", "view", "changes", "Invalid", "sql", "_", "self", "scope", "void", "never", "toString", "inline", "comptime", "into", "fieldsOf", "variantsOf", "typeArgsOf", "unionOf", "has", "record", "union", "tuple", "checked", "const", "out", "inout", "pointer", "lengthOf", "frees", "struct":
		return true
	}
	// C's own number types, which are types only in an `extern` block.
	for pair in C_NUMBER_TYPES {
		if pair[0] == word do return true
	}
	return false
}

// If this fails, a rename would refuse working code as something it can't be sure of, or `references` would miss it.
@(test)
every_name_in_the_samples_is_known :: proc(t: ^testing.T) {
	paths := make([dynamic]string)
	append(&paths, ..list_slop(TESTS_DIR + "/ok"))
	append(&paths, ..list_slop(TESTS_DIR + "/run"))
	append(&paths, "../examples/chat", "../examples/spa/src", "../examples/events/src/events", "../examples/redis/redis", "../examples/window/window.slop", "../examples/gallery")
	append(&paths, QUERY_PROJECT + "/main.slop", QUERY_PROJECT + "/shapes", QUERY_PROJECT + "/store")
	missing := 0
	// The compiler frees nothing, which is right for one program. Here it's three hundred, and the test runner's own allocator looks
	// through what it has for each thing asked of it, which was four fifths of this test's time. So each program has an arena, emptied after it.
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	for path in paths {
		// A package made when a program is built is made by the compiler running itself, and this isn't the compiler.
		if strings.has_suffix(path, "/openapi_client.slop") || strings.has_suffix(path, "/openapi_client_required.slop") || strings.has_suffix(path, "/openapi_client_answers.slop") || strings.has_suffix(path, "/openapi_client_held.slop") || strings.has_suffix(path, "/openapi_client_several.slop") || strings.has_suffix(path, "/openapi_client_beside.slop") || strings.has_suffix(path, "/openapi_client_order.slop") || strings.has_suffix(path, "/openapi_client_codes.slop") || strings.has_suffix(path, "/openapi_client_located.slop") || strings.has_suffix(path, "/csv_table.slop") || strings.has_suffix(path, "/csv_table_kinds.slop") do continue
		context.allocator = virtual.arena_allocator(&arena)
		defer {
			query_reset()
			free_all(context.allocator)
		}
		for word in unknown_words_of(path) {
			if is_contextual_word(word[strings.last_index_byte(word, ' ') + 1:]) do continue
			fmt.println(word)
			missing += 1
		}
	}
	testing.expectf(t, missing == 0, "%d words weren't worked out", missing)
}

// `file:line:column` of the `nth` place this is written, or of `into` bytes further on.
@(private = "file")
place_in :: proc(dir, file, needle: string, nth := 0, into := 0) -> string {
	data, err := os.read_entire_file(fmt.tprintf("%s/%s", dir, file), context.allocator)
	assert(err == nil, file)
	text := string(data)
	at := 0
	for n := 0; ; n += 1 {
		next := strings.index(text[at:], needle)
		if next < 0 do fmt.panicf("`%s` isn't written %d times in %s", needle, n + 1, file)
		at += next
		if n == nth do break
		at += len(needle)
	}
	source := Source_File{text = text}
	line, column := line_and_column(&source, at + into)
	return fmt.aprintf("%s:%d:%d", file, line, column)
}

@(private = "file")
fields_of_answer :: proc(output: string, verb: string) -> []string {
	for line in strings.split_lines(output) {
		fields := strings.split(line, "\t")
		if fields[0] == verb do return fields
	}
	return nil
}

// Where a definition landed, as `name of file:line`, and its kind.
@(private = "file")
landed :: proc(dir: string, place: string) -> (where_it_is: string, kind: string, output: string) {
	_, output = sloppy_in(dir, "definition", "--machine", place)
	fields := fields_of_answer(output, "definition")
	if len(fields) < 8 do return "", "", output
	return fmt.aprintf("%s:%s", filepath.base(fields[1]), fields[2]), fields[5], output
}

@(private = "file")
line_of :: proc(dir, file, needle: string, nth := 0) -> string {
	place := place_in(dir, file, needle, nth)
	parts := strings.split(place, ":")
	return fmt.aprintf("%s:%s", filepath.base(file), parts[1])
}

@(test)
definitions_land_where_things_are_declared :: proc(t: ^testing.T) {
	dir := QUERY_PROJECT
	Case :: struct {
		from_file, from:   string,
		from_nth:          int,
		into:              int,
		to_file, to:       string,
		to_nth:            int,
		kind:              string,
	}
	cases := []Case {
		// Locals and parameters.
		{"main.slop", "return value * 2", 0, 7, "main.slop", "value: int", 0, "parameter"},
		{"main.slop", "return count\n", 0, 7, "main.slop", "count, label: _", 0, "local"},
		{"main.slop", "{ count, label: _", 0, 2, "main.slop", "count: int, label", 0, "field"}, // a shorthand is the field it reads
		{"main.slop", "seen += at", 0, 8, "main.slop", "at, name in", 0, "local"},
		{"main.slop", "last.isEmpty", 0, 0, "main.slop", "last = names", 0, "local"},
		{"main.slop", "problem.message", 0, 0, "main.slop", "problem {", 0, "local"},
		{"main.slop", "return first", 0, 7, "main.slop", "first, _)", 0, "local"},
		// Package-level names here and in other packages, with and without `as`.
		{"main.slop", "> LIMIT", 0, 2, "main.slop", "LIMIT = 10", 0, "constant"},
		{"main.slop", "twice(1)", 0, 0, "main.slop", "twice(value", 0, "function"},
		{"main.slop", "area(shape", 0, 0, "shapes/shapes.slop", "area(shape", 0, "function"},
		{"main.slop", "UNIT)", 0, 0, "shapes/shapes.slop", "UNIT = 1", 0, "constant"},
		{"main.slop", "origin()", 0, 0, "shapes/shapes.slop", "origin()", 0, "function"},
		{"main.slop", "origin()", 1, 0, "other/shapes/shapes.slop", "origin()", 0, "function"},
		{"main.slop", "shapes { Shape", 0, 9, "shapes/shapes.slop", "Shape =", 0, "type"},
		{"main.slop", "area, UNIT", 0, 0, "shapes/shapes.slop", "area(shape", 0, "function"},
		// Types, methods, fields and variants, in every way of writing them.
		{"main.slop", "Tally { count, label }", 0, 0, "main.slop", "Tally = {", 0, "type"},
		{"main.slop", "shape: Shape", 0, 7, "shapes/shapes.slop", "Shape =", 0, "type"},
		{"main.slop", "counter.add", 0, 8, "main.slop", "add(self", 0, "method"},
		{"main.slop", "self.total", 0, 5, "main.slop", "total: int", 0, "field"},
		{"main.slop", "counter.total", 0, 8, "main.slop", "total: int", 0, "field"},
		{"main.slop", "point.x", 0, 6, "shapes/shapes.slop", "x: int", 0, "field"},
		{"main.slop", "far.x", 0, 4, "other/shapes/shapes.slop", "x: float", 0, "field"},
		{"main.slop", "point?.x", 0, 7, "shapes/shapes.slop", "x: int", 0, "field"},
		{"main.slop", "=> number", 0, 3, "main.slop", "number) | .Two", 0, "local"},
		{"main.slop", "label: \"copy\"", 0, 0, "main.slop", "label: string }", 0, "field"},
		{"main.slop", ".Dot, ", 0, 1, "shapes/shapes.slop", "Dot\n", 0, "variant"},
		{"main.slop", ".Circle { radius }", 0, 1, "shapes/shapes.slop", "Circle {", 0, "variant"},
		{"main.slop", ".Circle { radius }", 0, 10, "shapes/shapes.slop", "radius: int", 0, "field"},
		{"main.slop", "radius > LIMIT", 0, 0, "main.slop", "radius }", 0, "local"},
		{"main.slop", "Shape.Dot", 0, 6, "shapes/shapes.slop", "Dot\n", 0, "variant"},
		{"main.slop", "Shape.Square {", 0, 6, "shapes/shapes.slop", "Square {", 0, "variant"},
		{"main.slop", "side: 1", 0, 0, "shapes/shapes.slop", "side: int", 0, "field"},
		{"main.slop", "amount: 3", 0, 0, "main.slop", "amount: int", 0, "parameter"},
		{"main.slop", "scale: UNIT", 0, 0, "shapes/shapes.slop", "scale: int", 0, "parameter"},
		// Generics.
		{"main.slop", "kept: T", 0, 6, "main.slop", "T>(item", 0, "type-parameter"},
		{"shapes/shapes.slop", "other: T", 0, 7, "shapes/shapes.slop", "T> = {", 0, "type-parameter"},
		// Inside a string's `${...}`.
		{"main.slop", "${twice", 0, 2, "main.slop", "twice(value", 0, "function"},
		// What's in `${...}` in SQL, including one that's only there once to the parser.
		{"store/store.slop", "= ${wanted} or", 0, 4, "store/store.slop", "wanted: string", 0, "parameter"},
		{"store/store.slop", "note = ${wanted}", 0, 9, "store/store.slop", "wanted: string", 0, "parameter"},
		{"store/store.slop", "${people", 0, 2, "store/store.slop", "people: List", 0, "parameter"},
		{"store/store.slop", "(person.id", 0, 1, "store/store.slop", "person =>", 0, "local"},
		{"store/store.slop", "person.id", 0, 7, "store/store.slop", "id: int", 0, "field"},
		// What's generated goes to the query or the schema it came from.
		{"store/store.slop", "row.name", 0, 4, "store/store.slop", "name from users\n", 0, "generated"},
		{"store/store.slop", "from users where", 0, 5, "store/store.slop", "users (", 0, "sql"},
		{"store/store.slop", "db.sql {", 0, 3, "store/store.slop", "schema sqlite", 0, "sql"},
	}
	for test_case in cases {
		place := place_in(dir, test_case.from_file, test_case.from, test_case.from_nth, test_case.into)
		got, kind, output := landed(dir, place)
		want := line_of(dir, test_case.to_file, test_case.to, test_case.to_nth)
		testing.expectf(t, got == want && kind == test_case.kind, "from %s: wanted %s as %s, and got:\n%s", place, want, test_case.kind, output)
	}
}

// What's embedded is a real file: it can be read, the same questions work in it, and it can't be written to.
@(test)
gd_on_gooey_lands_somewhere_readable :: proc(t: ^testing.T) {
	dir := QUERY_PROJECT
	check_it :: proc(t: ^testing.T, dir, place, file, name, kind: string) {
		_, output := sloppy_in(dir, "definition", "--machine", place)
		fields := fields_of_answer(output, "definition")
		if !testing.expectf(t, len(fields) >= 8, "from %s:\n%s", place, output) do return
		testing.expectf(t, filepath.base(fields[1]) == file && fields[5] == kind && fields[7] == "readonly", "from %s:\n%s", place, output)
		data, err := os.read_entire_file(fields[1], context.allocator)
		if !testing.expectf(t, err == nil, "can't read %s", fields[1]) do return
		lines := strings.split_lines(string(data))
		line, _ := strconv.parse_int(fields[2])
		testing.expectf(t, name == "" || strings.contains(lines[line - 1], name), "%s:%d says `%s`", fields[1], line, lines[line - 1])
		info, stat_err := os.stat(fields[1], context.allocator)
		testing.expectf(t, stat_err == nil && .Write_User not_in info.mode, "%s can be written to", fields[1])
	}
	check_it(t, dir, place_in(dir, "main.slop", "import std/gooey", 0, 11), "gooey.slop", "", "package")
	check_it(t, dir, place_in(dir, "main.slop", "gooey.Direction", 0, 0), "gooey.slop", "", "package")
	check_it(t, dir, place_in(dir, "main.slop", "gooey.Direction", 0, 6), "gooey.slop", "Direction", "type")
	check_it(t, dir, place_in(dir, "main.slop", "Direction.Column", 0, 10), "gooey.slop", "Column", "variant")
	check_it(t, dir, place_in(dir, "main.slop", "print(\"${twice", 0, 0), "prelude.slop", "fn print", "function")
	check_it(t, dir, place_in(dir, "main.slop", ".map(s", 0, 1), "prelude.slop", "List.map", "method")
	check_it(t, dir, place_in(dir, "main.slop", "others.first", 0, 7), "prelude.slop", "first", "method")
	check_it(t, dir, place_in(dir, "main.slop", "math.PI", 0, 5), "math.slop", "PI", "constant")
	check_it(t, dir, place_in(dir, "main.slop", "value: int", 0, 7), "prelude.slop", "int", "builtin")
	check_it(t, dir, place_in(dir, "main.slop", "Result<int", 0, 0), "prelude.slop", "Result", "type")
	check_it(t, dir, place_in(dir, "main.slop", "Ok(parsed)", 0, 0), "prelude.slop", "Ok", "variant")
	check_it(t, dir, place_in(dir, "store/store.slop", "db: Db", 0, 4), "prelude_engine.slop", "Db", "type")

	// And from inside it: the same questions, on a file in no project.
	_, output := sloppy_in(dir, "definition", "--machine", place_in(dir, "main.slop", "gooey.Direction", 0, 6))
	file := fields_of_answer(output, "definition")[1]
	library := filepath.dir(file)
	data, _ := os.read_entire_file(file, context.allocator)
	source := Source_File{text = string(data)}
	uses_it := strings.index(source.text, ": Direction")
	line, column := line_and_column(&source, uses_it + 2)
	inside := fmt.aprintf("%s:%d:%d", file, line, column)
	_, output = sloppy_in(dir, "definition", "--machine", inside)
	fields := fields_of_answer(output, "definition")
	testing.expectf(t, len(fields) >= 8 && fields[1] == file && fields[5] == "type" && fields[7] == "readonly", "inside gooey.slop:\n%s", output)
	code: int
	code, output = sloppy_in(dir, "rename", "--machine", inside, "Way")
	testing.expectf(t, code == 1 && strings.has_prefix(output, "refused\t") && strings.contains(output, "libraries"), "renaming in a library, exit %d:\n%s", code, output)
	_, output = sloppy_in(dir, "symbols", "--machine", file)
	testing.expectf(t, strings.contains(output, "symbol\ttype\tDirection\t"), "symbols of a library:\n%s", output)
	_, output = sloppy_in(dir, "library-files", "--machine")
	testing.expectf(t, output == fmt.aprintf("library-files\t%s\n", library), "library-files:\n%s", output)

	// In the prelude too.
	_, output = sloppy_in(dir, "definition", "--machine", place_in(dir, "main.slop", ".map(s", 0, 1))
	prelude := fields_of_answer(output, "definition")[1]
	data, _ = os.read_entire_file(prelude, context.allocator)
	source = Source_File{text = string(data)}
	line, column = line_and_column(&source, strings.index(source.text, "fn List.map") + 3)
	_, output = sloppy_in(dir, "definition", "--machine", fmt.aprintf("%s:%d:%d", prelude, line, column))
	fields = fields_of_answer(output, "definition")
	testing.expectf(t, len(fields) >= 8 && fields[5] == "type", "inside prelude.slop:\n%s", output)
}

@(test)
an_extern_also_says_where_its_c_is :: proc(t: ^testing.T) {
	dir := QUERY_PROJECT
	_, output := sloppy_in(dir, "definition", "--machine", place_in(dir, "main.slop", "query_helper(1)"))
	testing.expectf(t, strings.contains(output, "\tfunction\tquery_helper\t\n") && strings.contains(output, "/helper.c\t3\t11\t12\tquery_helper\t\n"), "a C file of the program's own:\n%s", output)
	// A library's lands in the extracted files, which can still be read.
	data, _ := os.read_entire_file("lib/gooey.slop", context.allocator)
	text := string(data)
	at := strings.index(text, "extern \"")
	extern_at := at + strings.index(text[at:], "fn ") + 3
	source := Source_File{text = text}
	line, column := line_and_column(&source, extern_at)
	_, output = sloppy_in(dir, "definition", "--machine", place_in(dir, "main.slop", "gooey.Direction", 0, 6))
	inside := fields_of_answer(output, "definition")[1]
	_, output = sloppy_in(dir, "definition", "--machine", fmt.aprintf("%s:%d:%d", inside, line, column))
	fields := fields_of_answer(output, "c")
	testing.expectf(t, len(fields) >= 7 && fields[6] == "readonly" && (strings.has_suffix(fields[1], ".c") || strings.has_suffix(fields[1], ".h")), "an extern in gooey:\n%s", output)
}

@(private = "file")
reference_places :: proc(output: string) -> []string {
	out := make([dynamic]string)
	for line in strings.split_lines(output) {
		fields := strings.split(line, "\t")
		if fields[0] == "reference" do append(&out, fmt.aprintf("%s:%s:%s:%s", filepath.base(fields[1]), fields[2], fields[3], fields[5]))
	}
	return out[:]
}

@(test)
references_cross_packages_and_tests :: proc(t: ^testing.T) {
	dir := QUERY_PROJECT
	// A package's own test counts, and so do imports and the declaration.
	_, output := sloppy_in(dir, "references", "--machine", place_in(dir, "main.slop", "area(shape"))
	places := reference_places(output)
	testing.expectf(t, len(places) == 4, "wanted the declaration, the import, a call and a test:\n%s", output)
	testing.expect(t, strings.contains(output, "\tdefinition\tpub fn area(shape"), output)
	testing.expect(t, strings.contains(output, "assert area(Shape.Square"), output)
	// `${x}` written twice is two references, though it's one parameter.
	_, output = sloppy_in(dir, "references", "--machine", place_in(dir, "store/store.slop", "wanted: string"))
	testing.expectf(t, len(reference_places(output)) == 3, "both `${wanted}`, and its declaration:\n%s", output)
	// `A(x) | B(x)` and every value of a list of rows' `.map(...)` are one name.
	_, output = sloppy_in(dir, "references", "--machine", place_in(dir, "store/store.slop", "person.id"))
	testing.expectf(t, len(reference_places(output)) == 3, "`person` in a list of rows' `.map(...)`:\n%s", output)
	// Field from where it's used, in both forms of a shorthand.
	_, output = sloppy_in(dir, "references", "--machine", place_in(dir, "main.slop", "count: int"))
	testing.expectf(t, strings.contains(output, "Tally { count, label }") && strings.contains(output, "tally.count, label") && strings.contains(output, "let Tally { count, label: _ }"), "the field's shorthands:\n%s", output)
	// One of the same name in another package isn't it.
	_, output = sloppy_in(dir, "references", "--machine", place_in(dir, "other/shapes/shapes.slop", "x: float"))
	testing.expectf(t, len(reference_places(output)) == 3 && !strings.contains(output, "x: int"), "the other `x`:\n%s", output)
	code: int
	code, output = sloppy_in(dir, "references", "--machine", place_in(dir, "main.slop", "// What uses", 0, 5))
	testing.expectf(t, code == 0 && strings.has_prefix(output, "none\t"), "a comment, exit %d:\n%s", code, output)
}

@(test)
hover_says_what_things_are :: proc(t: ^testing.T) {
	dir := QUERY_PROJECT
	Case :: struct {
		from:      string,
		nth, into: int,
		file:      string,
		kind:      string,
		says:      string,
	}
	cases := []Case {
		{"area(shape", 0, 0, "main.slop", "function", "fn area(shape: Shape, scale: int = 1): int"},
		{"area(shape", 0, 0, "main.slop", "function", "How much room it takes."},
		{"let count", 0, 4, "main.slop", "local", "let count: int"},
		{"seen += at", 0, 0, "main.slop", "local", "var seen: int"},
		{"value: int", 0, 0, "main.slop", "parameter", "parameter value: int"},
		{"self.total", 0, 5, "main.slop", "field", "Counter.total: int"},
		{"Tally { count, label }", 0, 0, "main.slop", "type", "type Tally = { count: int, label: string }"},
		{"Shape.Square {", 0, 6, "main.slop", "variant", "Shape.Square { side: int }"},
		{"Shape.Square {", 0, 0, "main.slop", "type", "A shape someone can measure."},
		{"T>(item", 0, 0, "main.slop", "type-parameter", "type parameter T"},
		{"shapes as geometry", 0, 10, "main.slop", "import-alias", "import shapes as geometry"},
		{".map(s", 0, 1, "main.slop", "method", "here: List<int>"},
		{"[\"a\", \"bb\"]", 0, 0, "main.slop", "expression", "List<string>"},
		{"named(db", 0, 0, "store/store.slop", "function", "fn named(db: Db, wanted: string): Result<List<Person>, DbError>"},
		{"select id, name, note", 0, 0, "store/store.slop", "sql", "List<Person>"},
		{"row.name", 0, 4, "store/store.slop", "field", "\tname: string\tA column of a query's row: { id: int, name: string }"},
	}
	for test_case in cases {
		_, output := sloppy_in(dir, "hover", "--machine", place_in(dir, test_case.file, test_case.from, test_case.nth, test_case.into))
		fields := fields_of_answer(output, "hover")
		testing.expectf(t, len(fields) >= 5 && fields[1] == test_case.kind && strings.contains(output, test_case.says), "`%s`, wanted %s saying `%s`:\n%s", test_case.from, test_case.kind, test_case.says, output)
	}
}

// Every bound a type parameter has, where it's declared, where it's used, and on its type.
@(test)
hover_shows_every_bound :: proc(t: ^testing.T) {
	dir := "build/hover_bounds"
	write_program(t, dir, {{"main.slop", "interface Shown { fn label(self): string }\ntype Ranked<T: Ord + Shown> = { items: List<T> }\nfn top<T: Ord + Shown>(x: T): string { return x.label() }\nfn main() { print(\"${Ranked { items: [1] }.items.length}\") }\n"}})
	cases := [][3]string{{"T: Ord + Shown>(x", "type-parameter", "type parameter T: Ord + Shown"}, {"T): string", "type-parameter", "type parameter T: Ord + Shown"}, {"Ranked {", "type", "type Ranked<T: Ord + Shown> = { items: List<T> }"}, {"Shown>(x", "type", "interface Shown"}}
	for each in cases {
		_, output := sloppy_in(dir, "hover", "--machine", place_in(dir, "main.slop", each[0]))
		fields := fields_of_answer(output, "hover")
		testing.expectf(t, len(fields) >= 5 && fields[1] == each[1] && strings.contains(output, each[2]), "`%s`, wanted %s saying `%s`:\n%s", each[0], each[1], each[2], output)
	}
}

// An interface method's default is the interface's method, wherever it's met: its body's names are found, a call of it on a type that took
// it goes to the default and says whose it is, and a rename that would quietly swap a type's own method for the default is refused.
@(test)
a_default_is_its_interfaces_method :: proc(t: ^testing.T) {
	dir := "build/query_defaults"
	write_program(t, dir, {
		{"sloppy.scoop", "source: \".\"\n"},
		{"kinds/kinds.slop", "fn frame(text: string): string { return \"[${text}]\" }\n\npub interface Kind {\n  fn name(self): string\n  fn framed(self, times: int): string { return frame(self.name()).repeat(times) }\n}\n"},
		{"main.slop", "import kinds\n\ntype Cat: kinds.Kind = { lives: int }\nfn Cat.name(self) { return \"cat\" }\n\ntype Dog: kinds.Kind = { tricks: int }\nfn Dog.name(self) { return \"dog\" }\nfn Dog.framed(self, times) { return \"dog\".repeat(times) }\n\nfn main() {\n  print(Cat { lives: 9 }.framed(2))\n  print(Dog { tricks: 1 }.framed(2))\n}\n"},
	})
	// Hover on a call of what a type took says it's the default, and whose.
	_, output := sloppy_in(dir, "hover", "--machine", place_in(dir, "main.slop", "framed(2)"))
	testing.expectf(t, strings.contains(output, "hover\tmethod\tframed\tfn framed(self, times: int): string\tThe default of `kinds.Kind`, taken by `Cat`."), "hover on a taken default:\n%s", output)
	_, output = sloppy_in(dir, "hover", "--machine", place_in(dir, "main.slop", "framed(2)", 1))
	testing.expectf(t, strings.contains(output, "fn Dog.framed(self, times)") && !strings.contains(output, "default"), "hover on a type's own:\n%s", output)
	// Going to it lands on the default, in the interface's file.
	_, output = sloppy_in(dir, "definition", "--machine", place_in(dir, "main.slop", "framed(2)"))
	testing.expectf(t, strings.contains(output, "kinds/kinds.slop\t5\t6\t"), "the definition of a taken default:\n%s", output)
	// A default's body has names as any body does: its parameter, its `self`, and a private function of its file, which it uses.
	_, output = sloppy_in(dir, "hover", "--machine", place_in(dir, "kinds/kinds.slop", "repeat(times)", 0, 7))
	testing.expectf(t, strings.contains(output, "hover\tparameter\ttimes\tparameter times: int"), "a default's parameter:\n%s", output)
	_, output = sloppy_in(dir, "references", "--machine", place_in(dir, "kinds/kinds.slop", "fn frame", 0, 3))
	testing.expectf(t, strings.count(output, "reference\t") == 2 && strings.contains(output, "kinds/kinds.slop\t5\t"), "what a default calls is used:\n%s", output)
	// Every use of the method, in the default's own file and where a type that took it calls it.
	_, output = sloppy_in(dir, "references", "--machine", place_in(dir, "kinds/kinds.slop", "fn framed", 0, 3))
	testing.expectf(t, strings.contains(output, "main.slop\t11\t") && strings.contains(output, "kinds/kinds.slop\t5\t6\t"), "the uses of a default:\n%s", output)
	// The outline has the method once, under its interface.
	_, output = sloppy_in(dir, "symbols", "--machine", "kinds/kinds.slop")
	testing.expectf(t, strings.count(output, "framed") == 1 && strings.contains(output, "symbol\tmethod\tframed\t5\t6\t6\t1"), "the outline:\n%s", output)
	// Renaming the interface's method alone would leave `Dog` with the default and its own `framed` beside it, with nothing said.
	code: int
	code, output = sloppy_in(dir, "rename", "--machine", place_in(dir, "kinds/kinds.slop", "fn framed", 0, 3), "boxed")
	testing.expectf(t, code == 1 && strings.has_prefix(output, "refused\t") && strings.contains(output, "`Dog` writes its own `framed`"), "parting a default from what's written over it, exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "rename", "--machine", place_in(dir, "main.slop", "Dog.framed", 0, 4), "boxed")
	testing.expectf(t, code == 1 && strings.has_prefix(output, "refused\t") && strings.contains(output, "written in place of its default"), "renaming what's written over a default, exit %d:\n%s", code, output)
	// A method with a default that nothing writes over renames everywhere it's called.
	write_program(t, dir, {
		{"main.slop", "interface Kind {\n  fn name(self): string\n  fn framed(self): string { return \"[${self.name()}]\" }\n  fn twice(self): string { return \"${self.framed()}${self.framed()}\" }\n}\ntype Cat: Kind = { lives: int }\nfn Cat.name(self) { return \"cat\" }\n\nfn main() {\n  print(Cat { lives: 9 }.framed())\n}\n"},
	})
	code, output = sloppy_in(dir, "rename", "--machine", place_in(dir, "main.slop", "fn framed", 0, 3), "boxed")
	testing.expectf(t, code == 0 && strings.contains(output, "rename\tframed\tboxed\t4\t1"), "a default nothing writes over, exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
}

@(test)
symbols_are_an_outline_even_of_a_broken_file :: proc(t: ^testing.T) {
	dir := QUERY_PROJECT
	_, output := sloppy_in(dir, "symbols", "--machine", "main.slop")
	for want in ([]string{"symbol\tconstant\tLIMIT\t15\t5\t5\t0", "symbol\ttype\tTally\t17\t6\t5\t0", "symbol\tfield\tcount\t17\t16\t5\t1", "symbol\tmethod\tCounter.add\t21\t4\t11\t0", "symbol\ttest\ttwice is more\t"}) {
		testing.expectf(t, strings.contains(output, want), "wanted %s in:\n%s", want, output)
	}
	code: int
	code, output = sloppy_with_input(dir, "fn whole(): int { return 1 }\nfn half(x: int", "symbols", "--machine", "--stdin-as", "main.slop", "main.slop")
	testing.expectf(t, code == 0 && strings.contains(output, "symbol\tfunction\twhole\t1\t") && strings.contains(output, "symbol\tfunction\thalf\t2\t"), "half-typed, exit %d:\n%s", code, output)
}

// The answers are about the unsaved text, and a half-typed part doesn't stop the rest from working.
@(test)
half_typed_code_still_gets_answers :: proc(t: ^testing.T) {
	dir := QUERY_PROJECT
	text := "import shapes { area, Shape }\n\nfn used(shape: Shape): int {\n  let kept = area(shape)\n  let broken: int = \"nope\"\n  return kept +\n}\n\nfn half(shape: Shape) {\n  let other = shape.\n"
	_, output := sloppy_with_input(dir, text, "definition", "--machine", "--stdin-as", "main.slop", "main.slop:4:14")
	fields := fields_of_answer(output, "definition")
	testing.expectf(t, len(fields) >= 8 && strings.has_suffix(fields[1], "shapes/shapes.slop"), "a call:\n%s", output)
	_, output = sloppy_with_input(dir, text, "definition", "--machine", "--stdin-as", "main.slop", "main.slop:6:10")
	testing.expectf(t, strings.contains(output, "\t4\t7\t4\tlocal\tkept\t"), "a local, past a mistake:\n%s", output)
	_, output = sloppy_with_input(dir, text, "hover", "--machine", "--stdin-as", "main.slop", "main.slop:4:7")
	testing.expectf(t, strings.contains(output, "let kept: int"), "a local's type:\n%s", output)
	code: int
	code, output = sloppy_with_input(dir, text, "rename", "--machine", "--stdin-as", "main.slop", "main.slop:4:7", "held")
	testing.expectf(t, code == 0 && strings.has_prefix(output, "rename\tkept\theld\t2\t1\n"), "renaming past a mistake, exit %d:\n%s", code, output)
}

// Copies the fixture so a rename can be applied to it for real.
@(private = "file")
copy_project :: proc(t: ^testing.T, name: string) -> string {
	dir := fmt.aprintf("build/query/%s", name)
	_ = os.remove_all(dir)
	copy_tree(QUERY_PROJECT, dir)
	return dir
}

@(private = "file")
copy_tree :: proc(from, to: string) {
	_ = os.make_directory_all(to)
	entries, err := os.read_all_directory_by_path(from, context.allocator)
	assert(err == nil)
	for e in entries {
		target := fmt.aprintf("%s/%s", to, e.name)
		if e.type == .Directory {
			copy_tree(e.fullpath, target)
		} else {
			data, read_err := os.read_entire_file(e.fullpath, context.allocator)
			assert(read_err == nil)
			_ = os.write_entire_file(target, string(data))
		}
	}
}

// Applies `edit` lines as an editor would: by line and column, from the end of each file backwards.
@(private = "file")
apply_edits :: proc(output: string) {
	Edit_Line :: struct {
		path:                 string,
		line, column, length: int,
		text:                 string,
	}
	edits := make([dynamic]Edit_Line)
	for line in strings.split_lines(output) {
		fields := strings.split(line, "\t")
		if fields[0] != "edit" do continue
		l, _ := strconv.parse_int(fields[2])
		col, _ := strconv.parse_int(fields[3])
		length, _ := strconv.parse_int(fields[4])
		append(&edits, Edit_Line{fields[1], l, col, length, fields[5]})
	}
	slice.stable_sort_by(edits[:], proc(a, b: Edit_Line) -> bool {
		if a.path != b.path do return a.path < b.path
		if a.line != b.line do return a.line > b.line
		return a.column > b.column
	})
	for e in edits {
		data, err := os.read_entire_file(e.path, context.allocator)
		assert(err == nil, e.path)
		text := string(data)
		at := 0
		for l := 1; l < e.line; l += 1 do at += strings.index_byte(text[at:], '\n') + 1
		at += e.column - 1
		_ = os.write_entire_file(e.path, strings.concatenate({text[:at], e.text, text[at + e.length:]}))
	}
}

@(private = "file")
everything_checks :: proc(t: ^testing.T, dir, what: string) {
	for package_path in ([]string{"main.slop", "shapes", "other/shapes", "store"}) {
		code, output := sloppy_in(dir, "check", package_path)
		testing.expectf(t, code == 0, "%s: %s doesn't check after it:\n%s", what, package_path, output)
	}
}

@(test)
renames_that_work_leave_a_program_that_checks :: proc(t: ^testing.T) {
	Case :: struct {
		name, file, from: string,
		nth, into:        int,
		new_name:         string,
		edits, files:     int,
		wanted:           []string, // file, then what it now has to say
	}
	cases := []Case {
		{"local", "main.slop", "let count =", 0, 4, "amount", 2, 1, {"main.slop", "let amount = area(shape, scale: UNIT)", "main.slop", "Tally { count: amount, label }"}},
		{"parameter", "main.slop", "amount: int", 0, 0, "by", 3, 1, {"main.slop", "fn Counter.add(self, by: int)", "main.slop", "self.total += by", "main.slop", "counter.add(by: 3)"}},
		{"parameter_across_packages", "shapes/shapes.slop", "scale: int", 0, 0, "factor", 4, 2, {"main.slop", "area(shape, factor: UNIT)", "shapes/shapes.slop", "radius * radius * 3 * factor"}},
		{"field_in_shorthands", "main.slop", "count: int", 0, 0, "total", 10, 1, {"main.slop", "Summary { count: tally.total }", "main.slop", "Tally { total: count, label }", "main.slop", "Tally { tally.total, label: \"copy\" }", "main.slop", "let Tally { total: count, label: _ } = tally", "main.slop", "Tally { total: 1, label: \"x\" }).total"}},
		{"variant_across_packages", "shapes/shapes.slop", "Square {", 0, 0, "Tile", 5, 2, {"shapes/shapes.slop", "| Tile { side: int }", "shapes/shapes.slop", "Shape.Tile { side: width }", "main.slop", ".Tile { side: _ }", "main.slop", "Shape.Tile { side: 1 }"}},
		{"field_of_a_variant", "shapes/shapes.slop", "radius: int", 0, 0, "reach", 4, 2, {"shapes/shapes.slop", ".Circle { reach: radius }", "main.slop", ".Circle { reach: radius } if radius > LIMIT", "main.slop", ".Circle { reach: _ }"}},
		{"field_taken_from_another", "main.slop", "count: int }", 0, 0, "size", 3, 1, {"main.slop", "Summary { size: tally.count }", "main.slop", "}).size}"}},
		{"both_options_of_a_pattern", "main.slop", ".One(number)", 0, 5, "picked", 3, 1, {"main.slop", ".One(picked) | .Two(picked) => picked"}},
		{"bound_by_a_shorthand", "main.slop", ".Circle { radius }", 0, 10, "size", 2, 1, {"main.slop", ".Circle { radius: size } if size > LIMIT"}},
		{"method", "main.slop", "add(self", 0, 0, "bump", 2, 1, {"main.slop", "fn Counter.bump(self", "main.slop", "counter.bump(amount: 3)"}},
		{"pub_function_across_packages", "shapes/shapes.slop", "area(shape", 0, 0, "size", 4, 2, {"main.slop", "import shapes { Shape, size, UNIT }", "main.slop", "size(shape, scale: UNIT)", "shapes/shapes.slop", "assert size(Shape.Square"}},
		{"pub_function_through_as", "shapes/shapes.slop", "origin()", 0, 0, "start", 2, 2, {"main.slop", "geometry.start()", "main.slop", "elsewhere.origin()"}},
		{"same_name_elsewhere_left_alone", "other/shapes/shapes.slop", "origin()", 0, 0, "start", 2, 2, {"main.slop", "geometry.origin()", "main.slop", "elsewhere.start()"}},
		{"import_as", "main.slop", "as geometry", 0, 3, "shapeland", 3, 1, {"main.slop", "import shapes as shapeland", "main.slop", "shapeland.origin()"}},
		{"import_as_from_a_use", "main.slop", "elsewhere.origin", 0, 0, "otherly", 2, 1, {"main.slop", "import other/shapes as otherly", "main.slop", "otherly.origin()"}},
		{"type_across_packages", "shapes/shapes.slop", "Shape =", 0, 0, "Figure", 9, 2, {"main.slop", "import shapes { Figure, area, UNIT }", "main.slop", "fn describe(shape: Figure, label", "main.slop", "Figure.Dot", "shapes/shapes.slop", "Figure.Square { side: 2 }"}},
		{"type_parameter", "main.slop", "T>(item", 0, 0, "Item", 5, 1, {"main.slop", "fn generic<Item>(item: Item, others: List<Item>): Item", "main.slop", "let kept: Item = item"}},
		{"type_parameter_of_a_type", "shapes/shapes.slop", "T> = {", 0, 0, "Held", 4, 1, {"shapes/shapes.slop", "pub type Box<Held> = { held: Held", "shapes/shapes.slop", "other: Held): Held"}},
		{"type_parameter_named_across_packages", "shapes/shapes.slop", "Kept =", 0, 0, "Held", 3, 2, {"shapes/shapes.slop", "emptyOf<Held = int>(): List<Held>", "main.slop", "emptyOf<Held = string>()"}},
		{"constant_across_packages", "shapes/shapes.slop", "UNIT = 1", 0, 0, "ONE", 4, 2, {"main.slop", "shapes { Shape, area, ONE }", "shapes/shapes.slop", "return ONE"}},
		{"inside_interpolation", "main.slop", "twice(value", 0, 0, "doubled", 3, 1, {"main.slop", "\"${doubled(1)} ", "main.slop", "assert doubled(2) == 4"}},
		{"both_sql_parameters", "store/store.slop", "wanted: string", 0, 0, "asked", 3, 1, {"store/store.slop", "name = ${asked} or note = ${asked}"}},
		{"a_map_in_sql", "store/store.slop", "person =>", 0, 0, "someone", 3, 1, {"store/store.slop", "${people.map(someone => (someone.id, someone.name))}"}},
		{"type_in_a_query", "store/store.slop", "Person = {", 0, 0, "Human", 4, 1, {"store/store.slop", "db.sql<Human> {", "store/store.slop", "Result<List<Human>, DbError>"}},
		{"while_let", "main.slop", "last = names", 0, 0, "latest", 2, 1, {"main.slop", "while let latest = names.get(seen)", "main.slop", "latest.isEmpty()"}},
		{"else_binding", "main.slop", "problem {", 0, 0, "why", 2, 1, {"main.slop", "else why {", "main.slop", "print(why.message)"}},
		{"for_index", "main.slop", "seen += at", 0, 8, "index", 2, 1, {"main.slop", "for index, name in names", "main.slop", "seen += index"}},
		{"method_a_has_arm_asks_for", "main.slop", "shown(self", 0, 0, "seen", 3, 1, {"main.slop", "fn Badge.seen(self", "main.slop", "has seen => value.seen()"}},
	}
	for test_case in cases {
		dir := copy_project(t, test_case.name)
		code, output := sloppy_in(dir, "rename", "--machine", place_in(dir, test_case.file, test_case.from, test_case.nth, test_case.into), test_case.new_name)
		testing.expectf(t, code == 0, "%s: exit %d:\n%s", test_case.name, code, output)
		fields := fields_of_answer(output, "rename")
		if !testing.expectf(t, len(fields) == 5, "%s:\n%s", test_case.name, output) do continue
		testing.expectf(t, fields[3] == fmt.tprintf("%d", test_case.edits) && fields[4] == fmt.tprintf("%d", test_case.files), "%s: wanted %d edits in %d files:\n%s", test_case.name, test_case.edits, test_case.files, output)
		apply_edits(output)
		everything_checks(t, dir, test_case.name)
		for i := 0; i + 1 < len(test_case.wanted); i += 2 {
			data, _ := os.read_entire_file(fmt.tprintf("%s/%s", dir, test_case.wanted[i]), context.allocator)
			testing.expectf(t, strings.contains(string(data), test_case.wanted[i + 1]), "%s: %s doesn't say `%s`:\n%s", test_case.name, test_case.wanted[i], test_case.wanted[i + 1], string(data))
		}
	}
	_ = os.remove_all("build/query")
}

// A `has` arm asks for a method of whatever type the template is made for, so where it's written, which method it means isn't known.
// Renaming a method of that name renames the arm and the calls in it, and says so, since that renames it for every type. `references` finds them.
@(test)
a_has_arm_goes_with_a_method_of_its_name :: proc(t: ^testing.T) {
	dir := QUERY_PROJECT
	_, output := sloppy_in(dir, "references", "--machine", place_in(dir, "main.slop", "shown(self"))
	testing.expectf(t, len(reference_places(output)) == 3 && strings.count(output, "has shown => value.shown()") == 2, "the method, its `has` arm and the call in it:\n%s", output)
	_, output = sloppy_in(dir, "rename", "--machine", place_in(dir, "main.slop", "shown(self"), "seen")
	testing.expectf(t, strings.contains(output, "note\t") && strings.contains(output, "`has shown` asks any type for a method of that name"), "the rename should say what it does to the arm:\n%s", output)
}

// Each of these must be refused with why, and change nothing.
@(test)
what_a_rename_refuses :: proc(t: ^testing.T) {
	Case :: struct {
		name, file, from: string,
		nth, into:        int,
		new_name:         string,
		says:             string,
	}
	dir := QUERY_PROJECT
	cases := []Case {
		{"built_in", "main.slop", "value: int", 0, 7, "number", "built in"},
		{"in_the_prelude", "main.slop", ".map(s", 0, 1, "mapped", "libraries"},
		{"in_a_library", "main.slop", "gooey.Direction", 0, 6, "Way", "libraries"},
		{"a_package", "main.slop", "gooey.Direction", 0, 0, "ui", "package"},
		{"extern", "main.slop", "query_helper(1)", 0, 0, "helper", "what C calls it"},
		{"main", "main.slop", "fn main", 0, 3, "start", "looks for"},
		{"to_main", "main.slop", "twice(value", 0, 0, "toString", "looks for"},
		{"self", "main.slop", "self.total", 0, 0, "me", "`self`"},
		{"generated_column", "store/store.slop", "row.name", 0, 4, "title", "generated"},
		{"nothing_there", "main.slop", "// What uses", 0, 5, "x", "no name"},
		{"a_keyword", "main.slop", "twice(value", 0, 0, "match", "keyword"},
		{"not_a_name", "main.slop", "twice(value", 0, 0, "two words", "isn't a name"},
		{"not_a_name_either", "main.slop", "twice(value", 0, 0, "1x", "isn't a name"},
		{"an_underscore", "main.slop", "twice(value", 0, 0, "_", "`_`"},
		{"the_preludes_c_name", "main.slop", "twice(value", 0, 0, "sl_json_new", "part of the prelude"},
		{"loses_its_capital", "main.slop", "Tally = {", 0, 0, "tally", "capital"},
		{"gains_a_capital", "main.slop", "let count =", 0, 4, "Count", "capital"},
		{"the_same", "main.slop", "twice(value", 0, 0, "twice", "already called"},
		// Clashes, which only checking again can find.
		{"clashes_with_a_function", "main.slop", "twice(value", 0, 0, "describe", "already declared"},
		{"clashes_with_a_type", "main.slop", "Tally = {", 0, 0, "Counter", "already declared"},
		{"clashes_with_a_field", "main.slop", "count: int", 0, 0, "label", "declared twice"},
		{"clashes_with_a_variant", "shapes/shapes.slop", "Dot\n", 0, 0, "Circle", "declared twice"},
		{"clashes_with_a_parameter", "main.slop", "label: string): Tally", 0, 0, "shape", "already declared"},
		{"takes_a_prelude_name", "main.slop", "twice(value", 0, 0, "print", "prelude"},
		{"imports_both", "main.slop", "as geometry", 0, 3, "elsewhere", "two imports called `elsewhere`"},
	}
	for test_case in cases {
		code, output := sloppy_in(dir, "rename", "--machine", place_in(dir, test_case.file, test_case.from, test_case.nth, test_case.into), test_case.new_name)
		testing.expectf(t, code == 1 && strings.has_prefix(output, "refused\t") && strings.contains(output, test_case.says), "%s: wanted a refusal saying `%s`, exit %d:\n%s", test_case.name, test_case.says, code, output)
	}
}

// A rename that changes what a name means without any error: the compiler is happy afterwards, so only comparing what each use means can catch it.
@(test)
a_rename_refuses_what_would_quietly_change_meaning :: proc(t: ^testing.T) {
	dir := "build/query_quiet"
	write_program(t, dir, {
		{"quiet.slop", "fn seen(): int {\n  return 1\n}\n\nfn inner(): int {\n  let held = 2\n  let got = seen()\n  return held + got\n}\n\nfn shadowed(limit: int): int {\n  let other = 3\n  if limit > 0 {\n    let limit2 = 4\n    return limit2 + limit + other\n  }\n  return limit\n}\n\nfn main() {\n  print(\"${inner()} ${shadowed(1)}\")\n}\n"},
	})
	// `held` becoming `got` is an error, and the local below it couldn't be told from it.
	code, output := sloppy_in(dir, "rename", "--machine", place_in(dir, "quiet.slop", "let held", 0, 4), "got")
	testing.expectf(t, code == 1 && strings.has_prefix(output, "refused\t"), "two names, exit %d:\n%s", code, output)
	// The inner `limit2` as `limit`: the `limit` beside it would start meaning that one, and it all still checks.
	code, output = sloppy_in(dir, "rename", "--machine", place_in(dir, "quiet.slop", "let limit2", 0, 4), "limit")
	testing.expectf(t, code == 1 && strings.has_prefix(output, "refused\t") && strings.contains(output, "mean"), "shadowing what it sits next to, exit %d:\n%s", code, output)
	// A function called inside what's renamed, whose call would become the local's.
	code, output = sloppy_in(dir, "rename", "--machine", place_in(dir, "quiet.slop", "let held", 0, 4), "seen")
	testing.expectf(t, code == 1 && strings.has_prefix(output, "refused\t"), "capturing a call, exit %d:\n%s", code, output)
	_ = os.remove_all(dir)

	// An interface's method on a type that's used as that interface.
	write_program(t, dir, {
		{"shown.slop", "interface Shown {\n  fn show(self): string\n}\n\ntype Thing: Shown = { name: string }\n\nfn Thing.show(self): string {\n  return self.name\n}\n\nfn say(it: Shown): string {\n  return it.show()\n}\n\nfn main() {\n  print(say(Thing { name: \"a\" }))\n}\n"},
	})
	code, output = sloppy_in(dir, "rename", "--machine", place_in(dir, "shown.slop", "Thing.show", 0, 6), "display")
	testing.expectf(t, code == 1 && strings.has_prefix(output, "refused\t") && strings.contains(output, "error"), "a method an interface wants, exit %d:\n%s", code, output)
	_ = os.remove_all(dir)

	// A field every variant shares, read without saying which.
	write_program(t, dir, {
		{"shared.slop", "type Both =\n  | A { name: string }\n  | B { name: string }\n\nfn read(it: Both): string {\n  return it.name\n}\n\nfn main() {\n  print(read(Both.A { name: \"a\" }))\n}\n"},
	})
	code, output = sloppy_in(dir, "rename", "--machine", place_in(dir, "shared.slop", "name: string"), "title")
	testing.expectf(t, code == 1 && strings.has_prefix(output, "refused\t"), "a field another variant shares, exit %d:\n%s", code, output)
	_ = os.remove_all(dir)

	// What's on the wire would change, and everything would still check.
	write_program(t, dir, {
		{"wire.slop", "type Order: Marshal = { id: int }\n\ntype Mood: Marshal =\n  | Fine\n  | Bad\n\ntype Plain = { id: int }\n\nfn main() {\n  print(\"${Order { id: 1 }.id} ${Plain { id: 2 }.id} ${Mood.Fine == .Bad}\")\n}\n"},
	})
	code, output = sloppy_in(dir, "rename", "--machine", place_in(dir, "wire.slop", "id: int"), "number")
	testing.expectf(t, code == 1 && strings.contains(output, "Marshal"), "a field of a `Marshal` type, exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "rename", "--machine", place_in(dir, "wire.slop", "Fine\n"), "Good")
	testing.expectf(t, code == 1 && strings.contains(output, "Marshal"), "a variant of a `Marshal` type, exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "rename", "--machine", place_in(dir, "wire.slop", "id: int", 1), "number")
	testing.expectf(t, code == 0, "a type that isn't `Marshal`, exit %d:\n%s", code, output)
	_ = os.remove_all(dir)

	// A field a query fills in by name.
	write_program(t, dir, {
		{"row.slop", "import std/sql { Db, DbError }\n\nschema sqlite {\n  create table users (id integer primary key, name text not null);\n}\n\ntype Person = { id: int, name: string }\n\nfn all(db: Db): Result<List<Person>, DbError> {\n  return db.sql<Person> {\n    select id, name from users\n  }\n}\n\nfn main() {\n  let _ = all\n}\n"},
	})
	code, output = sloppy_in(dir, "rename", "--machine", place_in(dir, "row.slop", "name: string"), "title")
	testing.expectf(t, code == 1 && strings.has_prefix(output, "refused\t") && strings.contains(output, "error"), "a field a query fills in, exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
}

// A record in one package, and views and a change of it in another, for renaming what they list.
@(private = "file")
DERIVED_PEOPLE :: "pub type Home = { city: string, street: string }\n\npub type User = { id: int, name: string, nickname: string?, home: Home }\npub fn User.label(self): string { return self.nickname ?? self.name }\n"

@(private = "file")
DERIVED_MAIN :: `import std/json
import people { User, Home }

type HomeCard: Marshal = view Home { city }
type UserCard: Marshal = view User { id, name, shown = label, called = nickname, home: HomeCard }
type Card = view User { id, name, home: HomeCard, aka = nickname }
type UpdateUser: Marshal = changes User { name, nickname, home { city } }

fn show(user: User): string {
  let card = Card.from(user)
  return "${json.encode(UserCard.from(user))} ${card.name} ${card.home.city} ${card.aka ?? "-"}"
}

fn main() {
  let ada = User { id: 1, name: "Ada", nickname: None, home: Home { city: "Oslo", street: "Main" } }
  print(show(ada))
  let patch = UpdateUser { name: .Set("Bo"), home: UpdateUserHome { city: .Set("Bergen") } }
  let inner: UpdateUserHome = patch.home
  print("${json.encode(patch)} ${patch.name.isSet()} ${inner.city.isSet()} ${patch.setFields().join(",")}")
  match patch.applyTo(ada) {
    Ok(changed) => print(show(changed))
    Err(found) => print(found.toString())
  }
}
`

// What it prints. A rename must leave this as it is, except for what a change is sent as.
@(private = "file")
DERIVED_PRINTS :: `{"id":1,"name":"Ada","shown":"Ada","called":null,"home":{"city":"Oslo"}} Ada Oslo -
{"name":"Bo","home":{"city":"Bergen"}} true true name,home.city
{"id":1,"name":"Bo","shown":"Bo","called":null,"home":{"city":"Bergen"}} Bo Bergen -
`

@(private = "file")
write_derived :: proc(t: ^testing.T, dir: string, more := "") {
	write_program(t, dir, {{"sloppy.scoop", "source: \".\"\n"}, {"people/people.slop", DERIVED_PEOPLE}, {"main.slop", strings.concatenate({DERIVED_MAIN, more})}})
}

// Renaming a record's field or method follows what a view or a change lists of it. A view keeps its own field's name, and so what a client sees,
// by saying what it's of: `{ name }` becomes `{ name = fullName }`. A change can't do that, so its field and every use of it are renamed with the
// record's, and a note says what a client sends has changed. A change written inside one is named after its field, so that name follows too.
// From a name in a list, what it's of is renamed; from the left of `=`, the view's own field.
@(test)
renaming_follows_what_views_and_changes_list :: proc(t: ^testing.T) {
	Case :: struct {
		name, file, from: string,
		nth, into:        int,
		new_name:         string,
		edits, files:     int,
		wanted:           []string, // file, then what it now has to say
		prints:           []string, // what's printed that changes, and what to
		noted:            bool,
	}
	fullName := []string {
		"main.slop", "view User { id, name = fullName, shown = label",
		"main.slop", "view User { id, name = fullName, home: HomeCard",
		"main.slop", "changes User { fullName, nickname, home { city } }",
		"main.slop", "UpdateUser { fullName: .Set(\"Bo\")",
		"main.slop", "${patch.fullName.isSet()}",
		"people/people.slop", "?? self.fullName",
	}
	sent := []string{`{"name":"Bo"`, `{"fullName":"Bo"`, "name,home.city", "fullName,home.city"}
	cases := []Case {
		{"record_field_across_packages", "people/people.slop", "name: string", 0, 0, "fullName", 8, 2, fullName, sent, true},
		{"record_field_from_a_view", "main.slop", "view User { id, name, shown", 0, 17, "fullName", 8, 2, fullName, sent, true},
		{"record_field_from_a_change", "main.slop", "changes User { name", 0, 15, "fullName", 8, 2, fullName, sent, true},
		{"change_field_from_its_use", "main.slop", "patch.name", 0, 6, "fullName", 8, 2, fullName, sent, true},
		{"field_inside_a_change_inside_one", "main.slop", "home { city", 0, 7, "town", 6, 2, {"main.slop", "view Home { city = town }", "main.slop", "home { town } }", "main.slop", "UpdateUserHome { town: .Set", "main.slop", "${inner.town.isSet()}", "main.slop", "${card.home.city}"}, {`"home":{"city":"Bergen"}} true`, `"home":{"town":"Bergen"}} true`, "name,home.city", "name,home.town"}, true},
		{"field_holding_a_change_inside_one", "people/people.slop", "home: Home }", 0, 0, "house", 9, 2, {"main.slop", "called = nickname, home: HomeCard = house }", "main.slop", "view User { id, name, home: HomeCard = house, aka", "main.slop", "house { city } }", "main.slop", "house: UpdateUserHouse { city", "main.slop", "let inner: UpdateUserHouse = patch.house"}, {`{"name":"Bo","home":`, `{"name":"Bo","house":`, "name,home.city", "name,house.city"}, true},
		{"method_on_the_right", "main.slop", "= label", 0, 2, "tag", 2, 2, {"main.slop", "shown = tag,", "people/people.slop", "fn User.tag(self)"}, nil, false},
		{"views_own_field_from_its_use", "main.slop", "card.name", 0, 5, "title", 2, 1, {"main.slop", "view User { id, title = name, home", "main.slop", "${card.title}"}, nil, false},
		{"views_own_field_through_a_view", "main.slop", "card.home", 0, 5, "place", 3, 1, {"main.slop", "place: HomeCard = home, aka", "main.slop", "${card.place.city}"}, nil, false},
		{"views_own_field_on_the_left", "main.slop", "aka =", 0, 0, "nick", 2, 1, {"main.slop", "nick = nickname }", "main.slop", "${card.nick ??"}, nil, false},
		{"change_and_the_one_inside_it", "main.slop", "UpdateUser:", 0, 0, "ChangeUser", 4, 1, {"main.slop", "type ChangeUser: Marshal = changes", "main.slop", "ChangeUser { name: .Set(\"Bo\"), home: ChangeUserHome {", "main.slop", "let inner: ChangeUserHome ="}, nil, false},
		// What's generated for a view goes by the view's name, and is renamed with it.
		{"view_with_its_from", "main.slop", "Card = view", 0, 0, "Badge", 2, 1, {"main.slop", "type Badge = view User", "main.slop", "let card = Badge.from(user)"}, nil, false},
	}
	for test_case in cases {
		dir := fmt.aprintf("build/query_derived/%s", test_case.name)
		write_derived(t, dir)
		code, output := sloppy_in(dir, "rename", "--machine", place_in(dir, test_case.file, test_case.from, test_case.nth, test_case.into), test_case.new_name)
		testing.expectf(t, code == 0, "%s: exit %d:\n%s", test_case.name, code, output)
		fields := fields_of_answer(output, "rename")
		if !testing.expectf(t, len(fields) == 5, "%s:\n%s", test_case.name, output) do continue
		testing.expectf(t, fields[3] == fmt.tprintf("%d", test_case.edits) && fields[4] == fmt.tprintf("%d", test_case.files), "%s: wanted %d edits in %d files:\n%s", test_case.name, test_case.edits, test_case.files, output)
		testing.expectf(t, strings.contains(output, "\nnote\t") == test_case.noted && (!test_case.noted || strings.contains(output, "so a client sends")), "%s: a note, or none:\n%s", test_case.name, output)
		apply_edits(output)
		for i := 0; i + 1 < len(test_case.wanted); i += 2 {
			data, _ := os.read_entire_file(fmt.tprintf("%s/%s", dir, test_case.wanted[i]), context.allocator)
			testing.expectf(t, strings.contains(string(data), test_case.wanted[i + 1]), "%s: %s doesn't say `%s`:\n%s", test_case.name, test_case.wanted[i], test_case.wanted[i + 1], string(data))
		}
		// And it means what it did: a view still shows what it showed, by the names it had.
		prints := DERIVED_PRINTS
		for i := 0; i + 1 < len(test_case.prints); i += 2 do prints, _ = strings.replace_all(prints, test_case.prints[i], test_case.prints[i + 1])
		code, output = sloppy_in(dir, "run", "main.slop")
		testing.expectf(t, code == 0 && output == prints, "%s: exit %d, wanted:\n%s\ngot:\n%s", test_case.name, code, prints, output)
	}
	_ = os.remove_all("build/query_derived")
}

// What a rename of something a list names would get wrong, each with why.
@(test)
a_rename_refuses_what_a_list_would_get_wrong :: proc(t: ^testing.T) {
	Case :: struct {
		name, file, from: string,
		nth, into:        int,
		new_name:         string,
		says:             string,
	}
	dir := "build/query_derived_refused"
	write_derived(t, dir, "\ntype UpdateUserPlace = { n: int }\n")
	cases := []Case {
		// Two of a view's fields with one name.
		{"a_views_field_another_has", "main.slop", "aka =", 0, 0, "id", "`id` is listed twice"},
		// `shown = label` would mean the field, which is looked for first.
		{"a_field_a_method_is_named", "people/people.slop", "name: string", 0, 0, "label", "would then mean something else"},
		// A view's own field is what a client sees.
		{"a_marshal_views_own_field", "main.slop", "shown =", 0, 0, "display", "`shown` is part of what `UserCard: Marshal` reads and writes"},
		{"the_name_of_a_change_inside_one", "main.slop", "UpdateUserHome {", 0, 0, "Inner", "`UpdateUserHome` is named after the change it's in and its field `home`"},
		{"a_name_a_change_inside_one_would_take", "people/people.slop", "home: Home }", 0, 0, "place", "would be called `UpdateUserPlace`, which is taken"},
	}
	for test_case in cases {
		code, output := sloppy_in(dir, "rename", "--machine", place_in(dir, test_case.file, test_case.from, test_case.nth, test_case.into), test_case.new_name)
		testing.expectf(t, code == 1 && strings.has_prefix(output, "refused\t") && strings.contains(output, test_case.says), "%s: wanted a refusal saying `%s`, exit %d:\n%s", test_case.name, test_case.says, code, output)
	}
	_ = os.remove_all(dir)
}

// To an editor, as to a rename, a name a view or a change lists is the field or method of what it's of: hover shows that one, a definition
// goes there, and the references are its. A change's field is its record's, so a use of it is one of those references.
@(test)
a_name_in_a_list_is_what_its_of_has :: proc(t: ^testing.T) {
	dir := "build/query_derived_asked"
	write_derived(t, dir)
	ask :: proc(dir, command, needle: string, into := 0) -> string {
		_, output := sloppy_in(dir, command, "--machine", place_in(dir, "main.slop", needle, 0, into))
		return output
	}
	output := ask(dir, "hover", "view User { id, name, shown", 17)
	testing.expectf(t, strings.contains(output, "hover\tfield\tname\tUser.name: string"), "a view's name alone:\n%s", output)
	output = ask(dir, "hover", "= label", 2)
	testing.expectf(t, strings.contains(output, "fn User.label(self): string"), "what's after `=`:\n%s", output)
	output = ask(dir, "hover", "shown =")
	testing.expectf(t, strings.contains(output, "UserCard.shown: string"), "and before it, the view's own:\n%s", output)
	output = ask(dir, "hover", "home { city", 7)
	testing.expectf(t, strings.contains(output, "Home.city: string"), "a change's, inside another:\n%s", output)
	output = ask(dir, "hover", "patch.name", 6)
	testing.expectf(t, strings.contains(output, "UpdateUser.name: FieldChange<string>"), "a use of a change's field is still the change's:\n%s", output)

	lands, kind, said := landed(dir, place_in(dir, "main.slop", "changes User { name", 0, 15))
	testing.expectf(t, lands == "people.slop:3" && kind == "field", "a change's name goes to the record's field:\n%s", said)
	lands, kind, said = landed(dir, place_in(dir, "main.slop", "view Home { city", 0, 12))
	testing.expectf(t, lands == "people.slop:1" && kind == "field", "a view's too:\n%s", said)
	lands, kind, said = landed(dir, place_in(dir, "main.slop", "UpdateUserHome {"))
	testing.expectf(t, lands == "main.slop:7" && kind == "type", "a change inside one goes to where it's listed:\n%s", said)

	output = ask(dir, "references", "changes User { name", 15)
	places := reference_places(output)
	testing.expectf(t, len(places) == 8 && strings.contains(output, "patch.name.isSet()") && strings.contains(output, "?? self.name"), "the record's field, its uses, what lists it and the change's field's uses:\n%s", output)
	output = ask(dir, "references", "card.name", 5)
	testing.expectf(t, len(reference_places(output)) == 2, "a view's own field is its own:\n%s", output)
	_ = os.remove_all(dir)
}

// Where the compiler couldn't work out what something is, a word spelled the same might be what's being renamed.
@(test)
a_rename_refuses_what_it_cant_be_sure_of :: proc(t: ^testing.T) {
	dir := "build/query_unsure"
	write_program(t, dir, {{"sloppy.scoop", ""}, {"a.slop", "pub type Thing = { size: int }\n"}})
	_ = os.make_directory_all(fmt.tprintf("%s/use", dir))
	_ = os.write_entire_file(fmt.tprintf("%s/use/use.slop", dir), "import a\n\nfn f(x: Nope): int {\n  return x.size\n}\n\nfn g(t: a.Thing): int {\n  return t.size\n}\n")
	_ = os.write_entire_file(fmt.tprintf("%s/use/more.slop", dir), "fn main() {\n  print(\"${f}\")\n}\n")
	code, output := sloppy_in(dir, "rename", "--machine", place_in(dir, "a.slop", "size"), "extent")
	testing.expectf(t, code == 1 && strings.contains(output, "can't be sure") && strings.contains(output, "/use/use.slop\t4\t"), "a field of what isn't known, exit %d:\n%s", code, output)
	// And inside a broken query, which never gets far enough to be looked at.
	_ = os.remove_all(dir)
	write_program(t, dir, {{"bad.slop", "import std/sql { Db, DbError }\n\nschema sqlite {\n  create table users (id integer primary key);\n}\n\nfn f(db: Db, wanted: int): Result<int, DbError> {\n  let rows = try db.sql {\n    select nothing_like_this from users where id = ${wanted}\n  }\n  return Ok(wanted)\n}\n\nfn main() {\n  let _ = f\n}\n"}})
	code, output = sloppy_in(dir, "rename", "--machine", place_in(dir, "bad.slop", "wanted: int"), "asked")
	testing.expectf(t, code == 1 && strings.contains(output, "can't be sure"), "a name in a query with a mistake, exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
}

// A name declared in two files of a package: the second is ignored, so the uses in its own file mean the first. Renaming the second renames
// those uses with it and changes no other file. Its fields become its own, and a function ignored the same way is what to rename first.
@(test)
renaming_the_second_of_two_declarations_changes_only_its_file :: proc(t: ^testing.T) {
	dir := "build/query_clash"
	write_program(t, dir, {
		{"sloppy.scoop", ""},
		{"grid.slop", "type Slot = { a: int }\nlet PITCH = 1\nfn shortName(): string { return \"g${PITCH}\" }\n\nfn main() {\n  print(\"${Slot { a: PITCH }.a} ${shortName()} ${toolbarSize()}\")\n}\n"},
		{"toolbar.slop", "// Slot, in a comment\ntype Slot = { a: int, b: int }\nlet PITCH = 2\nfn shortName(): string { return \"t${PITCH}\" }\n\nfn toolbarSize(): int {\n  let slot = Slot { a: 1, b: 2 }\n  return slot.a + slot.b\n}\n"},
	})
	code, output := sloppy_in(dir, "check", ".")
	testing.expectf(t, code == 1 && strings.contains(output, "toolbar.slop:2:6: error: `Slot` is declared here and in grid.slop\n") && strings.contains(output, "  grid.slop:1:6: first declared here, and what every use means\n") && strings.contains(output, "help: Only toolbar.slop writes this one, so renaming it changes nothing else: `sloppy rename toolbar.slop:2:6 ToolbarSlot`.\n"), "the error, exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "rename", "--machine", place_in(dir, "toolbar.slop", "Slot ="), "ToolbarSlot")
	testing.expectf(t, code == 0 && strings.has_prefix(output, "rename\tSlot\tToolbarSlot\t2\t1\n"), "the type, exit %d:\n%s", code, output)
	for line in strings.split_lines(output) {
		if strings.has_prefix(line, "edit\t") do testing.expectf(t, strings.has_suffix(strings.split(line, "\t")[1], "/toolbar.slop"), "only its own file:\n%s", output)
	}
	code, output = sloppy_in(dir, "rename", "--machine", place_in(dir, "toolbar.slop", "PITCH ="), "TOOLBAR_PITCH")
	testing.expectf(t, code == 1 && strings.contains(output, "the `shortName` that's declared in two files") && strings.contains(output, "Rename that `shortName` first."), "in what's ignored, exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "rename", "--machine", place_in(dir, "toolbar.slop", "shortName"), "toolbarShortName")
	testing.expectf(t, code == 0 && strings.has_prefix(output, "rename\tshortName\ttoolbarShortName\t1\t1\n"), "the function, exit %d:\n%s", code, output)
	// The first is an ordinary rename, of everything that means it.
	code, output = sloppy_in(dir, "rename", "--machine", place_in(dir, "grid.slop", "Slot ="), "GridSlot")
	testing.expectf(t, code == 0 && strings.has_prefix(output, "rename\tSlot\tGridSlot\t3\t2\n"), "the first, exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
}

// Answering an editor must never crash, so the broken programs are asked every question, wherever the cursor is, each in a fork, as `sloppy lsp` answers one.
@(test)
broken_code_gets_answers_or_nothing_but_no_crash :: proc(t: ^testing.T) {
	if test_tier() != "all" do return
	Question :: struct {
		command, whole, text: string,
		cursor:               int,
	}
	ask :: proc(q: Question) {
		line, column := 1, 1
		for i in 0 ..< min(q.cursor, len(q.text)) {
			if q.text[i] == '\n' {
				line += 1
				column = 1
			} else if q.text[i] & 0xC0 != 0x80 {
				column += 1
			}
		}
		source_overrides[q.whole] = q.text
		_, _ = query_answer_lines(q.command, q.command == "symbols" ? q.whole : fmt.tprintf("%s:%d:%d", q.whole, line, column), "renamed")
	}
	paths := slice.concatenate([][]string{list_slop(TESTS_DIR + "/ok"), list_slop(TESTS_DIR + "/err"), {QUERY_PROJECT + "/main.slop", QUERY_PROJECT + "/shapes/shapes.slop", QUERY_PROJECT + "/store/store.slop"}})
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	runs := 0
	for path, i in paths {
		if !sweep_takes(i) || path_is_dir(path) do continue
		whole, _ := absolute_path(path, context.allocator)
		data, err := os.read_entire_file(path, context.allocator)
		if err != nil do continue
		{
			context.allocator = virtual.arena_allocator(&arena)
			check_imports_for_forks(&arena, load_file(target_of_file(whole).path))
		}
		defer {
			query_reset()
			forget_imports(&arena)
		}
		original := string(data)
		step := max(len(original) / 12, 1)
		for cut := 0; cut < len(original); cut += step {
			// Cut short with the cursor at the cut, and with a piece missing and the cursor somewhere before it.
			for to, k in ([]int{len(original), min(cut + 7, len(original))}) {
				text := strings.concatenate({original[:cut], original[to:]})
				defer delete(text)
				for command in ([]string{"definition", "hover", "complete", "references", "rename", "symbols"}) {
					wrong := in_a_fork(Question{command, whole, text, k == 0 ? cut : cut / 2}, ask)
					if wrong != "" do testing.expectf(t, false, "asking for the %s in %s without its bytes %d to %d %s", command, path, cut, to, wrong)
				}
				runs += 1
			}
		}
	}
	fmt.printfln("asked %d broken programs everything", runs)
}

// What's passed for a `StringTemplate` might never run, so hovering in it says so, and so does hovering on what takes one.
@(test)
hover_says_a_template_might_not_run :: proc(t: ^testing.T) {
	dir := "build/hover_template"
	_ = os.remove_all(dir)
	testing.expect(t, os.make_directory_all(dir) == nil)
	text := "import std/log\n\nlet logger = log.Logger(\"x\")\n\nfn expensive(): int { return 1 }\n\nfn main() {\n  logger.debug(\"${expensive()}\")\n  print(\"${expensive()}\")\n}\n"
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/a.slop", dir), text) == nil)
	_, output := sloppy_in(dir, "hover", "--machine", "a.slop:8:20")
	testing.expectf(t, strings.contains(output, "function\texpensive") && strings.contains(output, "runs only if it's needed"), "in the argument:\n%s", output)
	_, output = sloppy_in(dir, "hover", "--machine", "a.slop:8:11")
	testing.expectf(t, strings.contains(output, "What's passed for `message` is a `StringTemplate`"), "on what takes it:\n%s", output)
	_, output = sloppy_in(dir, "hover", "--machine", "a.slop:9:13")
	testing.expectf(t, strings.contains(output, "function\texpensive") && !strings.contains(output, "StringTemplate"), "where it does run:\n%s", output)
}

// A step of `@NewOrder.lines[i].productId` is the field it leads to, so an editor finds a field's paths among its other uses, and hover on a
// step says what the path is so far. A field of a `Marshal` type is on the wire, so renaming it is refused, as it is without a path.
@(test)
a_step_of_a_path_is_its_field :: proc(t: ^testing.T) {
	dir := "build/query_paths"
	_ = os.remove_all(dir)
	testing.expect(t, os.make_directory_all(dir) == nil)
	text := "import std/format\n\ntype NewLine: Marshal = { productId: int }\ntype NewOrder: Marshal = { lines: List<NewLine> }\n\nfn main() {\n  let found = format.problemAt(@NewOrder.lines[0].productId, \"a\", \"b\")\n  print(found.code)\n}\n"
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/a.slop", dir), text) == nil)
	_, output := sloppy_in(dir, "references", "--machine", "a.slop:3:27")
	testing.expectf(t, strings.contains(output, "\t7\t51\t9\tuse"), "a field's uses include the path to it:\n%s", output)
	_, output = sloppy_in(dir, "references", "--machine", "a.slop:4:28")
	testing.expectf(t, strings.contains(output, "\t7\t42\t5\tuse"), "and a list's include the step before its item:\n%s", output)
	_, output = sloppy_in(dir, "definition", "--machine", "a.slop:7:52")
	testing.expectf(t, strings.contains(output, "\t3\t27\t9\tfield\tproductId"), "a step goes to its field:\n%s", output)
	_, output = sloppy_in(dir, "definition", "--machine", "a.slop:7:42")
	testing.expectf(t, strings.contains(output, "\t4\t28\t5\tfield\tlines"), "and so does one before an item:\n%s", output)
	_, output = sloppy_in(dir, "definition", "--machine", "a.slop:7:33")
	testing.expectf(t, strings.contains(output, "\t4\t6\t8\ttype\tNewOrder"), "where it starts goes to the type:\n%s", output)
	_, output = sloppy_in(dir, "hover", "--machine", "a.slop:7:52")
	testing.expectf(t, strings.contains(output, "NewLine.productId: FieldPath<NewOrder, int>"), "hover says what the path is:\n%s", output)
	_, output = sloppy_in(dir, "hover", "--machine", "a.slop:7:42")
	testing.expectf(t, strings.contains(output, "NewOrder.lines: FieldPath<NewOrder, List<NewLine>>"), "and what it is at each step:\n%s", output)
	_, output = sloppy_in(dir, "rename", "--machine", "a.slop:3:27", "sku")
	testing.expectf(t, strings.contains(output, "refused") && strings.contains(output, "is part of what `NewLine: Marshal` reads and writes"), "a field on the wire isn't renamed from here:\n%s", output)
}

// `into` copies fields that nothing names where it's written, so a field's references list the `into` that copies it, at the word `into`, of
// what's made and of the source. A rename never edits it: a record copied from by name has a field that no longer matches, which the check
// refuses, and a view says what each of its fields is of, so a rename through it keeps working. Hover on `into` says what it makes.
@(test)
an_into_is_where_the_fields_it_copies_are_used :: proc(t: ^testing.T) {
	dir := "build/query_into"
	_ = os.remove_all(dir)
	testing.expect(t, os.make_directory_all(dir) == nil)
	defer os.remove_all(dir)
	text := "type User = { id: int, name: string, locale: string = \"en\" }\ntype NewUser = { name: string, locale: string }\ntype Part = view User { name, locale, .. }\n\nfn make(body: NewUser): User {\n  return body into User { id: 1 }\n}\n\nfn part(body: Part): User {\n  return body into User { id: 2 }\n}\n\nfn main() {\n  let u = make(NewUser { name: \"a\", locale: \"nb\" })\n  print(part(Part.from(u)).locale)\n}\n"
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/a.slop", dir), text) == nil)
	_, output := sloppy_in(dir, "references", "--machine", "a.slop:1:38")
	testing.expectf(t, strings.contains(output, "\t6\t15\t4\tuse") && strings.contains(output, "\t10\t15\t4\tuse"), "a field's uses include each `into` that copies it:\n%s", output)
	_, output = sloppy_in(dir, "references", "--machine", "a.slop:2:32")
	testing.expectf(t, strings.contains(output, "\t6\t15\t4\tuse") && !strings.contains(output, "\t10\t15"), "and the source's field's, of the `into` that copies from it:\n%s", output)
	_, output = sloppy_in(dir, "references", "--machine", "a.slop:5:9")
	testing.expectf(t, strings.contains(output, "\t6\t10\t4\tuse"), "the source is a use where it's written:\n%s", output)
	_, output = sloppy_in(dir, "hover", "--machine", "a.slop:6:15")
	testing.expectf(t, strings.contains(output, "hover\texpression\t\tUser"), "hover on `into` says what it makes:\n%s", output)
	_, output = sloppy_in(dir, "definition", "--machine", "a.slop:6:15")
	testing.expectf(t, strings.has_prefix(output, "none"), "`into` stands for no field in particular:\n%s", output)
	// `NewUser` is matched by name, and its `locale` would then have no place.
	_, output = sloppy_in(dir, "rename", "--machine", "a.slop:1:38", "lang")
	testing.expectf(t, strings.has_prefix(output, "refused") && strings.contains(output, "`User.lang`"), "a rename that breaks an `into` is refused:\n%s", output)
	_, output = sloppy_in(dir, "rename", "--machine", "a.slop:2:32", "lang")
	testing.expectf(t, strings.has_prefix(output, "refused") && strings.contains(output, "this would cause an error"), "from either side:\n%s", output)
	// Renaming the source is renaming a name, where it's written.
	_, output = sloppy_in(dir, "rename", "--machine", "a.slop:5:9", "dto")
	testing.expectf(t, strings.contains(output, "rename\tbody\tdto\t2\t1"), "the source is renamed where it's written:\n%s", output)
	// With only the view copying it, a rename goes through, the view says what its field is of, and the program means what it did.
	text, _ = strings.replace(text, "  return body into User { id: 1 }", "  return User { id: 1, name: body.name, locale: body.locale }", 1)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/a.slop", dir), text) == nil)
	_, output = sloppy_in(dir, "rename", "--machine", "a.slop:1:38", "lang")
	testing.expectf(t, strings.contains(output, "rename\tlocale\tlang\t"), "through a view it's renamed:\n%s", output)
	apply_edits(output)
	data, _ := os.read_entire_file(fmt.aprintf("%s/a.slop", dir), context.allocator)
	testing.expectf(t, strings.contains(string(data), "view User { name, locale = lang, .. }") && strings.contains(string(data), "return body into User { id: 2 }"), "the view keeps its name, and `into` is as it was:\n%s", string(data))
	code, ran := sloppy_in(dir, "run", "a.slop")
	testing.expectf(t, code == 0 && ran == "nb\n", "and it does what it did. exit %d:\n%s", code, ran)
}

// A path that starts at a generic type goes on into what it holds: a step there is that type's field, and hover says what the path is into.
// A record that doesn't say `Marshal` is renamed, paths and all.
@(test)
a_path_through_a_generic_type_is_its_fields :: proc(t: ^testing.T) {
	dir := "build/query_generic_path"
	_ = os.remove_all(dir)
	testing.expect(t, os.make_directory_all(dir) == nil)
	text := "import std/format { FieldPath }\n\ntype Job = { title: string }\ntype Page<T> = { items: List<T>, total: int }\n\nfn main() {\n  let jobs = format.ProblemsIn.none<Page<Job>>()\n  jobs.add(@.items[0].title, \"a\", \"b\")\n  let total: FieldPath<Page<Job>, int> = @Page.total\n  print(jobs.freeze().toString())\n  print(format.problemAt(total, \"a\", \"b\").code)\n}\n"
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/a.slop", dir), text) == nil)
	ask :: proc(dir, command, needle: string, nth := 0, into := 0) -> string {
		_, output := sloppy_in(dir, command, "--machine", place_in(dir, "a.slop", needle, nth, into))
		return output
	}
	output := ask(dir, "hover", "title,", 0)
	testing.expectf(t, strings.contains(output, "Job.title: FieldPath<Page<Job>, string>"), "a step into what it holds is that type's field:\n%s", output)
	output = ask(dir, "hover", "total\n", 0)
	testing.expectf(t, strings.contains(output, "Page.total: FieldPath<Page<Job>, int>"), "and what it holds is worked out:\n%s", output)
	output = ask(dir, "definition", "total\n", 0)
	testing.expectf(t, strings.contains(output, "\t4\t34\t5\tfield\ttotal"), "and goes to it:\n%s", output)
	output = ask(dir, "references", "title", 0)
	testing.expectf(t, strings.count(output, "\tuse\t") == 1, "the field's use in the path is found:\n%s", output)
	_, output = sloppy_in(dir, "rename", "--machine", place_in(dir, "a.slop", "title", 0, 0), "name")
	testing.expectf(t, strings.count(output, "\nedit\t") == 2 && strings.contains(output, "a.slop\t8\t23\t5\tname"), "renaming the field renames the step:\n%s", output)
}

// A column of a `cases` table is a local, like a loop's variable: hover says what it holds, written or inferred, a use goes to the header, and
// a rename changes the header and every use.
@(test)
a_column_of_a_table_is_a_local :: proc(t: ^testing.T) {
	dir := "build/query_cases"
	_ = os.remove_all(dir)
	testing.expect(t, os.make_directory_all(dir) == nil)
	text := "type Age(years: int) where self >= 0\n\ntest \"ages\" {\n  cases {\n    text | want | age: Age?\n    \"41\" | 41   | Age(41)\n    \"x\"  | None | None\n  }\n  assert text.toInt() == want\n  assert age?.years == want\n}\n\ntest \"one\" {\n  cases {\n    n\n    1\n  }\n  assert n == 1\n}\n"
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/a.slop", dir), text) == nil)
	ask :: proc(dir, command, needle: string, nth := 0, into := 0) -> string {
		_, output := sloppy_in(dir, command, "--machine", place_in(dir, "a.slop", needle, nth, into))
		return output
	}
	output := ask(dir, "hover", "text | want")
	testing.expectf(t, strings.contains(output, "\tlocal\ttext\tlet text: string"), "a header's name:\n%s", output)
	output = ask(dir, "hover", "want | age")
	testing.expectf(t, strings.contains(output, "\tlocal\twant\tlet want: int?"), "what `41` and `None` made it:\n%s", output)
	output = ask(dir, "hover", "age: Age?")
	testing.expectf(t, strings.contains(output, "\tlocal\tage\tlet age: Age?"), "what its header says:\n%s", output)
	output = ask(dir, "hover", "Age?")
	testing.expectf(t, strings.contains(output, "type Age(years: int)"), "the type in a header:\n%s", output)
	output = ask(dir, "hover", "== want", 0, 3)
	testing.expectf(t, strings.contains(output, "\tlocal\twant\tlet want: int?"), "a use:\n%s", output)
	output = ask(dir, "hover", "\"41\" |")
	testing.expectf(t, strings.contains(output, "\texpression\t\tstring"), "a cell:\n%s", output)
	output = ask(dir, "hover", "n\n")
	testing.expectf(t, strings.contains(output, "\tlocal\tn\tlet n: int"), "the only column:\n%s", output)

	output = ask(dir, "definition", "== want", 0, 3)
	testing.expectf(t, strings.contains(output, "\t5\t12\t4\tlocal\twant"), "a use goes to the header:\n%s", output)
	output = ask(dir, "definition", "Age?")
	testing.expectf(t, strings.contains(output, "\t1\t6\t3\ttype\tAge"), "and a header's type to the type:\n%s", output)
	output = ask(dir, "references", "want | age")
	testing.expectf(t, len(reference_places(output)) == 3, "the header and two uses:\n%s", output)
	output = ask(dir, "references", "n == 1")
	testing.expectf(t, len(reference_places(output)) == 2, "the header and its use:\n%s", output)
	_, output = sloppy_in(dir, "symbols", "--machine", "a.slop")
	testing.expectf(t, strings.contains(output, "symbol\ttest\tages\t3\t1\t4\t0") && !strings.contains(output, "want"), "an outline has the test, and not its columns, as it has no locals:\n%s", output)

	_, output = sloppy_in(dir, "rename", "--machine", place_in(dir, "a.slop", "== want", 0, 3), "expected")
	testing.expectf(t, strings.contains(output, "rename\twant\texpected\t3\t1") && strings.contains(output, "\t5\t12\t4\texpected"), "the header and both uses:\n%s", output)
	_, output = sloppy_in(dir, "rename", "--machine", place_in(dir, "a.slop", "n\n"), "number")
	testing.expectf(t, strings.contains(output, "rename\tn\tnumber\t2\t1"), "the only column:\n%s", output)
	// `cases` is a keyword only there, so renaming something else called `cases` isn't blocked by it.
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/a.slop", dir), strings.concatenate({text, "\nfn cases(n: int): int { return n }\ntest \"named\" { assert cases(1) == 1 }\n"})) == nil)
	_, output = sloppy_in(dir, "rename", "--machine", place_in(dir, "a.slop", "cases(n"), "rows")
	testing.expectf(t, strings.contains(output, "rename\tcases\trows\t2\t1"), "a function called `cases`:\n%s", output)
	_, output = sloppy_in(dir, "rename", "--machine", place_in(dir, "a.slop", "text | want"), "want")
	testing.expectf(t, !strings.contains(output, "rename\ttext\twant"), "not to another column's name:\n%s", output)
	_ = os.remove_all(dir)
}

// Once named, what a type of one value holds is a field to an editor: hover says it, a use goes to where the type names it, and a rename
// changes both. It isn't on the wire, so a `Marshal` type's can be renamed. In the type's rule, `self` is what it holds, and a member the type
// doesn't have is the held value's.
@(test)
a_held_values_name_is_a_field :: proc(t: ^testing.T) {
	dir := "build/query_held"
	_ = os.remove_all(dir)
	testing.expect(t, os.make_directory_all(dir) == nil)
	text := "type Age(years: int): Marshal where self >= 0 && self.years < 150\ntype Email(string) where self.contains(\"@\") && self.isShort()\n\nfn Email.isShort(self): bool { return self.value.length < 40 }\n\nfn main() {\n  let age = Age(41)\n  print(\"${age.years} ${Email(\"a@b\").value}\")\n}\n"
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/a.slop", dir), text) == nil)
	hover :: proc(dir, file, needle: string, nth := 0, into := 0) -> string {
		_, output := sloppy_in(dir, "hover", "--machine", place_in(dir, file, needle, nth, into))
		return output
	}
	output := hover(dir, "a.slop", "years: int")
	testing.expectf(t, strings.contains(output, "\tfield\tyears\tAge.years: int"), "where it's named:\n%s", output)
	output = hover(dir, "a.slop", "age.years", 0, 4)
	testing.expectf(t, strings.contains(output, "\tfield\tyears\tAge.years: int"), "where it's read:\n%s", output)
	output = hover(dir, "a.slop", "Age(years")
	testing.expectf(t, strings.contains(output, "type Age(years: int)"), "the type says it:\n%s", output)
	output = hover(dir, "a.slop", "self >= 0")
	testing.expectf(t, strings.contains(output, "self: int"), "`self` in the rule is what it holds:\n%s", output)
	output = hover(dir, "a.slop", "self.years")
	testing.expectf(t, strings.contains(output, "self: Age"), "and the type's own value where its own name is asked of it:\n%s", output)
	output = hover(dir, "a.slop", "self.contains", 0, 5)
	testing.expectf(t, strings.contains(output, "fn string.contains(self, part: string): bool"), "a member the type doesn't have is what it holds' one:\n%s", output)
	output = hover(dir, "a.slop", "self.isShort", 0, 5)
	testing.expectf(t, strings.contains(output, "fn Email.isShort(self): bool"), "and one it has is its own:\n%s", output)

	_, output = sloppy_in(dir, "definition", "--machine", place_in(dir, "a.slop", "age.years", 0, 4))
	testing.expectf(t, strings.contains(output, "\t1\t10\t5\tfield\tyears"), "a use goes to its name:\n%s", output)
	_, output = sloppy_in(dir, "definition", "--machine", place_in(dir, "a.slop", "self.contains", 0, 5))
	testing.expectf(t, strings.contains(output, "prelude.slop") && strings.contains(output, "\tmethod\tcontains"), "and what fell through to what it holds goes there:\n%s", output)
	_, output = sloppy_in(dir, "references", "--machine", place_in(dir, "a.slop", "years: int"))
	testing.expectf(t, len(reference_places(output)) == 3, "its name, the rule and the read:\n%s", output)
	_, output = sloppy_in(dir, "symbols", "--machine", "a.slop")
	testing.expectf(t, strings.contains(output, "symbol\tfield\tyears\t1\t10\t5\t1"), "an outline has it under its type:\n%s", output)

	code: int
	code, output = sloppy_in(dir, "rename", place_in(dir, "a.slop", "age.years", 0, 4), "age")
	testing.expectf(t, code == 0, "exit %d:\n%s", code, output)
	_, output = sloppy_in(dir, "rename", "--machine", place_in(dir, "a.slop", "age.years", 0, 4), "age")
	// A refusal is a line of its own, and the word alone could be in the checkout's path.
	refused :: proc(output: string) -> bool { return strings.has_prefix(output, "refused\t") || strings.contains(output, "\nrefused\t") }
	testing.expectf(t, strings.count(output, "\nedit\t") + (strings.has_prefix(output, "edit\t") ? 1 : 0) == 3 && !refused(output), "three edits, and it isn't on the wire to be refused:\n%s", output)
	_, output = sloppy_in(dir, "rename", "--machine", place_in(dir, "a.slop", "age.years", 0, 4), "isOld")
	testing.expectf(t, !refused(output), "a free name is fine:\n%s", output)
}

// Only an opaque type's own package can read its held value by name, a primitive as much as anything else.
@(test)
an_opaque_types_held_value_is_refused_by_name :: proc(t: ^testing.T) {
	dir := "build/query_held_opaque"
	write_program(t, dir, {
		{"sloppy.scoop", "source: \".\"\n"},
		{"thing/thing.slop", "pub type Tags = { all: List<string> }\npub opaque type Kept(tags: Tags)\npub opaque type Token(text: string)\npub fn Kept.new(): Kept { return Kept(Tags { all: [] }) }\npub fn Kept.count(self): int { return self.tags.all.length + self.tags.all.length }\npub fn Token.new(): Token { return Token(\"t\") }\npub type Age(years: int)\n"},
		{"a.slop", "import thing\n\nfn main() {\n  let kept = thing.Kept.new()\n  print(\"${kept.count()} ${thing.Token.new().text}\")\n  print(\"${kept.tags.all.length}\")\n  print(\"${kept.tags.all.length}\")\n}\n"},
	})
	code, output := sloppy_in(dir, "check", ".")
	said := "`thing.Kept` is opaque, so only `thing` can see what it holds"
	primitive := "a.slop:5:46: error: `thing.Token` is opaque, so only `thing` can see what it holds"
	testing.expectf(t, code == 1 && strings.contains(output, fmt.tprintf("a.slop:6:17: error: %s", said)) && strings.contains(output, "also at a.slop:7:17") && strings.contains(output, primitive) && strings.count(output, "error:") == 2, "each read by name, and nothing else. exit %d:\n%s", code, output)
	// `sloppy doc` lists the name as a field of a type that shows what it holds, but not of one that doesn't.
	code, output = sloppy_in(dir, "doc", "thing.Age.years")
	testing.expectf(t, code == 0 && strings.contains(output, "field thing.Age.years: int"), "exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "doc", "thing.Age")
	testing.expectf(t, code == 0 && strings.contains(output, "type thing.Age(years: int)"), "exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "doc", "thing.Kept.tags")
	testing.expectf(t, code != 0 && !strings.contains(output, "field"), "exit %d:\n%s", code, output)
}

// A line of a `.feature` file goes to the step it runs, and a step says the lines that run it, though nothing in a line is a name.
@(test)
a_line_of_a_feature_goes_to_its_step :: proc(t: ^testing.T) {
	dir :: "build/gherkin_goes_to"
	_ = os.remove_all(dir)
	testing.expect(t, os.make_directory_all(dir) == nil)
	defer os.remove_all(dir)
	testing.expect(t, os.write_entire_file(dir + "/shelf_test.slop", "import std/gherkin\n\nstep \"a shelf of {n} books\" (n: int) {\n  assert n > 0\n}\n\nstep \"{n} is more than one\" (n: int) {\n  assert n > 1\n}\n") == nil)
	testing.expect(t, os.write_entire_file(dir + "/shelf_test.feature", "Feature: Shelf\n  Background:\n    Given a shelf of 3 books\n\n  Scenario: One\n    Then 2 is more than one\n\n  Scenario: Two\n    Then 3 is more than one\n") == nil)
	// From the line's words and from a value in it, and not from its `Given`.
	for place in ([]string{"shelf_test.feature:3:11", "shelf_test.feature:3:20"}) {
		_, output := sloppy_in(dir, "definition", "--machine", place)
		fields := fields_of_answer(output, "definition")
		if !testing.expectf(t, len(fields) >= 7, "from %s:\n%s", place, output) do continue
		testing.expectf(t, filepath.base(fields[1]) == "shelf_test.slop" && fields[2] == "3" && fields[3] == "7" && fields[5] == "function", "from %s:\n%s", place, output)
	}
	_, keyword := sloppy_in(dir, "definition", "--machine", "shelf_test.feature:3:6")
	testing.expectf(t, strings.has_prefix(keyword, "none"), "from `Given`:\n%s", keyword)
	// A background's line is bound for each scenario, and is one use.
	_, uses := sloppy_in(dir, "references", "--machine", "shelf_test.slop:3:8")
	testing.expectf(t, strings.count(uses, "shelf_test.feature\t3\t") == 1 && strings.count(uses, "shelf_test.") == 2, "the first step's:\n%s", uses)
	_, both := sloppy_in(dir, "references", "--machine", "shelf_test.feature:6:12")
	testing.expectf(t, strings.contains(both, "shelf_test.feature\t6\t") && strings.contains(both, "shelf_test.feature\t9\t") && strings.contains(both, "shelf_test.slop\t7\t"), "the second step's, from a line:\n%s", both)
	// A sentence isn't a name, so there's nothing to rename, from either side.
	for place in ([]string{"shelf_test.feature:6:12", "shelf_test.slop:7:8"}) {
		_, refused := sloppy_in(dir, "rename", "--machine", place, "other")
		testing.expectf(t, strings.has_prefix(refused, "refused\ta step has a sentence, not a name"), "renaming from %s:\n%s", place, refused)
	}
}

// `Db.sql { unique users (email) }`: hover says the text on its database's engine, definition goes to what made the constraint, into a
// migration, or to its table's `create table` under the name it had before a rename, references to a database's type find its use before
// `.sql`, and completion in it offers what the schema has there.
@(test)
a_constraints_name_is_known_to_the_editor :: proc(t: ^testing.T) {
	dir := "build/constraint_names_query"
	_ = os.remove_all(dir)
	write_program(t, dir, {
		{"main.slop", "import std/sql { Db }\n\nschema sqlite {\n  create table users (id integer primary key, email text not null unique, age int constraint adult check (age >= 18));\n}\n\nschema sqlite {\n  alter table users rename to people;\n}\n\nschema Notes \"notes\"\n\nfn main() {\n  print(Db.sql { check people adult })\n  print(Notes.sql { unique notes (body) })\n  print(Db.sql { unique people (email) })\n}\n"},
		{"notes/1.sql", "create table notes (id int primary key, body text);\nalter table notes add constraint notes_body unique (body);\n"},
	})
	_, output := sloppy_in(dir, "hover", "--machine", place_in(dir, "main.slop", "check people adult"))
	testing.expectf(t, strings.contains(output, "Db.sql { check people adult }: string") && strings.contains(output, "On SQLite, what a violation's `constraint` says: `adult`."), "hover on SQLite:\n%s", output)
	_, output = sloppy_in(dir, "hover", "--machine", place_in(dir, "main.slop", "unique notes"))
	testing.expectf(t, strings.contains(output, "On PostgreSQL, its name, which a violation's `constraint` is: `notes_body`."), "hover on PostgreSQL:\n%s", output)
	// On the receiver, it's the type.
	_, output = sloppy_in(dir, "hover", "--machine", place_in(dir, "main.slop", "Notes.sql"))
	testing.expectf(t, !strings.contains(output, "notes_body"), "hover on the type:\n%s", output)
	where_it_is: string
	where_it_is, _, output = landed(dir, place_in(dir, "main.slop", "unique notes"))
	testing.expectf(t, where_it_is == "1.sql:2", "a migration's constraint: %s\n%s", where_it_is, output)
	where_it_is, _, output = landed(dir, place_in(dir, "main.slop", "unique people"))
	testing.expectf(t, where_it_is == "main.slop:4", "a renamed SQLite table's: %s\n%s", where_it_is, output)
	_, output = sloppy_in(dir, "references", "--machine", place_in(dir, "main.slop", "Notes \"notes\"", into = 1))
	testing.expectf(t, slice.contains(reference_places(output), "main.slop:15:9:use"), "a database's type before `.sql`:\n%s", output)
	Completing :: struct {
		written, at, wanted: string,
	}
	for each in ([]Completing{{"check people adult", "check peo", "people"}, {"unique people (email)", "unique people (em", "email"}, {"check people adult", "check people ad", "adult"}}) {
		_, output = sloppy_in(dir, "complete", "--machine", place_in(dir, "main.slop", each.written, into = len(each.at)))
		testing.expectf(t, strings.contains(output, fmt.tprintf("complete\tsql\t%s\t", each.wanted)), "completing `%s`:\n%s", each.at, output)
	}
}

// What a refusal's help says can be done, or that what's refused isn't offered: each help of the review's that couldn't be followed.
@(test)
a_refused_constraints_help_can_be_followed :: proc(t: ^testing.T) {
	Case :: struct {
		schema, form, message, help, not_in_help: string,
	}
	wide := strings.builder_make()
	strings.write_string(&wide, "create table w (id int primary key")
	for i in 0 ..< 20 do fmt.sbprintf(&wide, ", c%d int unique", i)
	strings.write_string(&wide, ");")
	long := strings.repeat("x", 300)
	cases := []Case {
		// Two checks called `n2` were offered as what to write, twice.
		{"schema sqlite {\n  create table accounts (b int constraint n2 check (b > 0) check (b < 10));\n}", "check accounts (b)", "on SQLite a check is named by its name", "Give it a name of its own", "check accounts n2"},
		// `alter constraint` isn't followed, so a deferred foreign key stays refused after it.
		{"schema {\n  create table c (id int primary key, pid int references c deferrable initially deferred);\n}", "foreign key c (pid)", "initially deferred", "drop it and add it again", "alter constraint"},
		// An index on an expression whose name isn't known: a rename from the stand-in isn't followed.
		{"schema {\n  create table x (a int);\n  create unique index on x ((json_object('a' : a)::text));\n}", "unique x x_idx", "isn't known when the program is built", "a rename from it isn't followed", "alter index"},
		// A numbered name, which may be another: the help says what's left where it is.
		{"schema {\n  create table t (a int, b int, check (a > b), check (a < b + 10));\n}", "check t t_check1", "", "match the violation without comparing", ""},
		{"schema {\n  create table base (id int primary key, email text unique);\n  create table t (like base including all);\n}", "unique t (email)", "has no unique key", "`like ... including`", ""},
		{"schema {\n  create table par (x int check (x > 0));\n  create table kid () inherits (par);\n}", "check kid (x)", "has no check", "inherits another table", ""},
		// A dozen of a table's forms at most.
		{fmt.tprintf("schema {{\n  %s\n}}", strings.to_string(wide)), "unique w w_nothing", "has no constraint named", "and 9 more", "c19"},
		// A long name is cut.
		{"schema sqlite {\n  create table t (a int unique);\n}", fmt.tprintf("unique %s (a)", long), "has no table", "", long[:100]},
	}
	for each, i in cases {
		dir := fmt.tprintf("build/constraint_helps/%d", i)
		_ = os.remove_all(dir)
		write_program(t, dir, {{"main.slop", fmt.tprintf("import std/sql {{ Db }}\n\n%s\n\nfn main() {{\n  print(Db.sql {{ %s }})\n}}\n", each.schema, each.form)}})
		_, output := sloppy_in(dir, "check", "--machine", ".")
		message, help: string
		for row in strings.split_lines(output) {
			fields := strings.split(row, "\t")
			if len(fields) >= 7 && fields[0] == "error" do message, help = fields[5], fields[6]
		}
		testing.expectf(t, message != "" && strings.contains(message, each.message), "%s: message %q\n%s", each.form, message, output)
		testing.expectf(t, strings.contains(help, each.help), "%s: help %q", each.form, help)
		if each.not_in_help != "" do testing.expectf(t, !strings.contains(help, each.not_in_help) && !strings.contains(message, each.not_in_help), "%s: offers %q: %q %q", each.form, each.not_in_help, message, help)
	}
}

// Typing a constraint's name left to right, something's offered at each word, and nothing for a form that's refused whatever's in it; and
// its references, on the table, on a column, and on the rest of the form.
@(test)
a_constraint_is_completed_as_its_typed_and_found_where_its_named :: proc(t: ^testing.T) {
	SCHEMA :: "import std/sql { Db }\n\nschema sqlite {\n  create table people (id integer primary key, email text not null unique, age int constraint adult check (age >= 18));\n}\n\n"
	typing := "build/constraint_typing"
	Typed :: struct {
		written, wanted: string,
	}
	for each in ([]Typed{{"uni", "unique"}, {"unique peo", "people"}, {"unique people (em", "email"}, {"check people ad", "adult"}, {"check people (a", ""}, {"foreign key peo", ""}}) {
		_ = os.remove_all(typing)
		write_program(t, typing, {{"main.slop", fmt.tprintf("%sfn main() {{\n  print(Db.sql {{ %s }})\n}}\n", SCHEMA, each.written)}})
		_, output := sloppy_in(typing, "complete", "--machine", place_in(typing, "main.slop", strings.concatenate({"{ ", each.written}), into = len(each.written) + 2))
		if each.wanted == "" do testing.expectf(t, !strings.contains(output, "complete\tsql\t"), "nothing for `%s`:\n%s", each.written, output)
		else do testing.expectf(t, strings.contains(output, fmt.tprintf("complete\tsql\t%s\t", each.wanted)), "completing `%s`:\n%s", each.written, output)
	}
	dir := "build/constraint_references"
	write_program(t, dir, {{"main.slop", strings.concatenate({SCHEMA, "fn main() {\n  print(Db.sql { unique people (email) })\n  print(Db.sql { unique people (email) })\n  print(Db.sql { check people adult })\n}\n"})}})
	Asked :: struct {
		at:     string,
		into:   int,
		wanted: []string,
	}
	for each in ([]Asked {
		{"unique people (email)", 1, {"main.slop:4:3:definition", "main.slop:8:9:use", "main.slop:9:9:use"}},
		{"unique people (email)", len("unique people (em"), {"main.slop:8:9:use", "main.slop:9:9:use"}},
		{"check people adult", len("check peo"), {"main.slop:8:25:use", "main.slop:9:25:use", "main.slop:10:24:use"}},
		{"check people adult", len("check people ad"), {"main.slop:4:3:definition", "main.slop:10:9:use"}},
	}) {
		_, output := sloppy_in(dir, "references", "--machine", place_in(dir, "main.slop", each.at, into = each.into))
		places := reference_places(output)
		testing.expectf(t, slice.equal(places, each.wanted), "references at `%s`, %d in: %v\n%s", each.at, each.into, places, output)
	}
}
