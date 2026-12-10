#+build !wasi
package sloppy

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

// A standard library that belongs to another is under its name, as `std/queue/admin`, and is a package of its own, as a project's nested one is. No
// library ships nested yet, so these are only in the registry while a test here runs: `nest`, and under it `nest/http`, whose last part is `std/http`'s
// too, and `nest/http/deep` under that, `nest/peek`, which reaches for what `nest` keeps to itself, and `nest/store`, which has a part for each
// database engine. Each has an add-on for
// another library, by its whole name: `nest`'s with `nest/http`, and `nest/http`'s with `json`.
@(private = "file")
NESTED_FOR_TESTS := []Library {
	{
		name = "nest",
		slop = "// What `nest/http`, `nest/peek` and `nest/store` belong to, only in the compiler's tests.\n\npub type Box = { n: int }\n\npub fn box(n: int): Box { return Box { n } }\n\nfn secret(): int { return 7 }\n",
		with = {{"nest/http", "\n// Only with `import std/nest/http` too.\npub fn withHttp(): string { return \"nest with nest/http\" }\n"}},
	},
	{
		name = "nest/http",
		slop = "// Filters, only in the compiler's tests. It ends in the same word as `std/http`.\n\n// A word to look for.\npub type Filter = { word: string }\n\n// A filter for one word.\npub fn filter(word: string): Filter { return Filter { word } }\n\npub fn count(): int { return 1 }\n",
		with = {{"json", "\n// Only with `import std/json` too.\npub fn withJson(): string { return \"nest/http with json\" }\n"}},
	},
	{name = "nest/http/deep", slop = "// Three levels down, only in the compiler's tests.\n\npub fn depth(): int { return 3 }\n"},
	{name = "nest/peek", slop = "// Reaches for what `nest` keeps to itself, only in the compiler's tests.\nimport std/nest\n\npub fn peek(): int { return nest.secret() }\n"},
	{
		name = "nest/store",
		slop = "// A part for each engine, only in the compiler's tests.\n",
		sqlite = "\npub fn engine(): string { return \"sqlite\" }\n",
		postgres = "\npub fn engine(): string { return \"postgres\" }\n",
	},
}

// The registry with those in it, until the returned one is put back.
@(private = "file")
with_nested_libraries :: proc() -> []Library {
	saved := LIBRARIES
	all := make([dynamic]Library, context.allocator)
	append(&all, ..LIBRARIES)
	append(&all, ..NESTED_FOR_TESTS)
	LIBRARIES = all[:]
	return saved
}

// What `sloppy check` says of a file or a package directory, as one text.
@(private = "file")
checked :: proc(path: string) -> string {
	file := load_file(path)
	check_program(file)
	if !program_has_errors(file) do check_generated_code(file)
	b := strings.builder_make()
	for source in files_with_errors(file) do strings.write_string(&b, format_diagnostics(source))
	return strings.to_string(b)
}

// A program in a project of its own, checked.
@(private = "file")
checked_project :: proc(t: ^testing.T, dir: string, main: string, packages: ..[2]string) -> string {
	files := make([dynamic][2]string)
	append(&files, [2]string{"sloppy.scoop", "source: \".\"\n"}, [2]string{"main.slop", main})
	append(&files, ..packages)
	write_program(t, dir, files[:])
	return checked(dir)
}

// Each name is words of small letters and digits, one of a library's own or one under another's, which comes before it with nothing else
// between but what's under it too. And each `with` names a library by its whole name.
@(test)
library_names_are_paths :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	saved := with_nested_libraries()
	defer LIBRARIES = saved
	for lib, i in LIBRARIES {
		words := strings.split(lib.name, "/")
		for word in words {
			ok := word != ""
			for ch in word do ok = ok && (ch >= 'a' && ch <= 'z' || ch >= '0' && ch <= '9')
			testing.expectf(t, ok, "`%s` isn't words of small letters and digits with a `/` between", lib.name)
		}
		testing.expectf(t, !strings.contains_rune(lib.c_name, '/'), "`%s`'s C is `%s`, and a file of C can't be named with a `/` in it", lib.name, lib.c_name)
		for each in lib.with do testing.expectf(t, find_library(each.library) != nil, "`%s` has a `with` for `%s`, which isn't a library", lib.name, each.library)
		if len(words) == 1 do continue
		parent := lib.name[:strings.last_index_byte(lib.name, '/')]
		testing.expectf(t, find_library(parent) != nil, "`%s` is under `%s`, which isn't a library: a library is nested only under the one it belongs to", lib.name, parent)
		before := i > 0 ? LIBRARIES[i - 1].name : ""
		testing.expectf(t, before == parent || strings.has_prefix(before, strings.concatenate({parent, "/"})), "`%s` comes after `%s`, and its entry goes right after `%s`'s, or after another under it", lib.name, before, parent)
	}
}

// `import std/nest/http` is the library `nest/http`, called `http` unless `as` names it, and a package apart from `nest`: importing one brings
// nothing of the other, and `nest/peek` can't reach what `nest` keeps to itself. A program can have both, and each one's add-on for the other.
@(test)
a_nested_library_is_a_package_of_its_own :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	saved := with_nested_libraries()
	defer LIBRARIES = saved
	dir :: "build/nested_libraries"
	defer os.remove_all(dir)

	said := checked_project(t, dir, "import std/nest/http\n\nfn main() {\n  print(\"${http.filter(\"a\").word} ${http.count()}\")\n}\n")
	testing.expectf(t, said == "", "called by its last part:\n%s", said)
	said = checked_project(t, dir, "import std/nest/http as filters\nimport std/http\n\nfn main() {\n  let _ = http.app()\n  print(filters.filter(\"a\").word)\n}\n")
	testing.expectf(t, said == "", "with `as`, beside `std/http`:\n%s", said)
	said = checked_project(t, dir, "import std/nest\nimport std/nest/http\nimport std/json\n\nfn main() {\n  print(\"${nest.box(1).n} ${http.count()} ${nest.withHttp()} ${http.withJson()}\")\n}\n")
	testing.expectf(t, said == "", "both, and each one's add-on:\n%s", said)
	said = checked_project(t, dir, "import std/nest/http/deep\n\nfn main() {\n  print(\"${deep.depth()}\")\n}\n")
	testing.expectf(t, said == "", "three levels down:\n%s", said)

	// Neither brings the other.
	said = checked_project(t, dir, "import std/nest/http\n\nfn main() {\n  print(\"${nest.box(1).n}\")\n}\n")
	testing.expectf(t, strings.contains(said, "Write `import std/nest` at the top."), "`nest` without its import:\n%s", said)
	said = checked_project(t, dir, "import std/nest\n\nfn main() {\n  print(\"${nest.withHttp()}\")\n}\n")
	testing.expectf(t, strings.contains(said, "`nest` has nothing public called `withHttp`") && strings.contains(said, "`nest.withHttp` comes with `import std/nest/http`."), "the add-on without `nest/http`:\n%s", said)
	said = checked_project(t, dir, "import std/nest\n\nfn main() {\n  print(\"${filters.count()}\")\n}\n")
	testing.expectf(t, strings.contains(said, "`filters`"), "a name nothing gives:\n%s", said)
	said = checked_project(t, dir, "import std/nest/peek\n\nfn main() {\n  print(\"${peek.peek()}\")\n}\n")
	testing.expectf(t, strings.contains(said, "`secret` is private to `nest`"), "what `nest` keeps to itself:\n%s", said)
	said = checked_project(t, dir, "fn main() {\n  print(\"${http.count()}\")\n}\n")
	testing.expectf(t, strings.contains(said, "Write `import std/http` at the top.") && strings.contains(said, "`std/nest/http` is called `http` too."), "`http` with no import:\n%s", said)
	said = checked_project(t, dir, "fn main() {\n  print(\"${peek.peek()}\")\n}\n")
	testing.expectf(t, strings.contains(said, "There's `std/nest/peek`, which this file doesn't import."), "`peek` with no import:\n%s", said)

	// A path that isn't one, which says what is.
	said = checked_project(t, dir, "import std/nest/htp\n\nfn main() {}\n")
	testing.expectf(t, strings.contains(said, "there's no standard library called `nest/htp`") && strings.contains(said, "Did you mean `std/nest/http`?"), "a slip:\n%s", said)
	said = checked_project(t, dir, "import std/nest/nothing\n\nfn main() {}\n")
	testing.expectf(t, strings.contains(said, "`std/nest` is a standard library, and none under it is called `nothing`. Under it there's `std/nest/http` and `std/nest/peek` and `std/nest/store`."), "nothing under it by that name:\n%s", said)
	said = checked_project(t, dir, "import std/peek\n\nfn main() {}\n")
	testing.expectf(t, strings.contains(said, "Did you mean `std/nest/peek`?"), "only its last part:\n%s", said)
	said = checked_project(t, dir, "import std/nope\n\nfn main() {}\n")
	testing.expectf(t, strings.contains(said, "`nest`, `nest/http`, `nest/http/deep`, `nest/peek`, `nest/store`"), "the list:\n%s", said)
	said = checked_project(t, dir, "import nest/http\n\nfn main() {}\n")
	testing.expectf(t, strings.contains(said, "`nest/http` is a standard library, so write `import std/nest/http`."), "without `std/`:\n%s", said)

	// A part for the program's engine.
	said = checked_project(t, dir, "import std/nest/store\n\nschema sqlite {\n  create table things (id integer primary key);\n}\n\nfn main() {\n  print(store.engine())\n}\n")
	testing.expectf(t, said == "", "the SQLite part:\n%s", said)
}

// Two imports a file calls by one name are one error, at the second, whichever are a standard library's and whichever a project's, and then
// nothing about using it. `as` settles it, and a list in braces doesn't, as the import still names the package.
@(test)
two_imports_by_one_name_are_one_error :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	saved := with_nested_libraries()
	defer LIBRARIES = saved
	dir :: "build/one_name_two_imports"
	defer os.remove_all(dir)
	ops := [2]string{"ops/http/http.slop", "pub fn hello(): string { return \"ops\" }\n"}
	web := [2]string{"web/http/http.slop", "pub fn hello(): string { return \"web\" }\n"}
	Case :: struct {
		main, says, help: string,
	}
	cases := []Case {
		{"import std/http\nimport std/nest/http\n", "this file has two imports called `http`: `std/http` and `std/nest/http`", "as in `import std/nest/http as nesthttp`"},
		{"import std/nest/http\nimport ops/http\n", "this file has two imports called `http`: `std/nest/http` and `ops/http`", "as in `import ops/http as opshttp`"},
		{"import ops/http\nimport web/http\n", "this file has two imports called `http`: `ops/http` and `web/http`", "as in `import web/http as webhttp`"},
		{"import ops/http\nimport std/http\n", "this file has two imports called `http`: `ops/http` and `std/http`", "as in `import ops/http as opshttp`"},
		{"import std/nest/http { Filter }\nimport std/http\n", "this file has two imports called `http`: `std/nest/http` and `std/http`", "as in `import std/nest/http as nesthttp`"},
		{"import std/json as http\nimport ops/http\n", "this file has two imports called `http`: `std/json as http` and `ops/http`", "as in `import ops/http as opshttp`"},
		{"import std/nest/http.*\nimport std/http\n", "this file has two imports called `http`: `std/nest/http` and `std/http`", "as in `import std/nest/http as nesthttp`"},
	}
	for each in cases {
		said := checked_project(t, dir, fmt.aprintf("%s\nfn main() {{\n  print(http.hello())\n  print(http.hello())\n}}\n", each.main), ops, web)
		testing.expectf(t, strings.count(said, "error:") == 1 && strings.contains(said, fmt.aprintf("main.slop:2:8: error: %s", each.says)) && strings.contains(said, each.help) && strings.contains(said, "A package is called by the last part of its path unless `as` names it."), "%swanted one error, at the second import:\n%s", each.main, said)
	}
	// The name it suggests is one nothing else has: not a keyword, as `for` for `f/or`, nor one the file already uses, and if there's none, `...`.
	said := checked_project(t, dir, "import std/json as opshttp\nimport web/http\nimport ops/http\n\nfn main() {\n  print(opshttp.encode(1))\n}\n", ops, web)
	testing.expectf(t, strings.count(said, "error:") == 1 && strings.contains(said, "main.slop:3:8: error: this file has two imports called `http`") && strings.contains(said, "as in `import web/http as webhttp`."), "a name the file has:\n%s", said)
	fOr := [2]string{"f/or/or.slop", "pub fn hello(): string { return \"f\" }\n"}
	xOr := [2]string{"x/or/or.slop", "pub fn hello(): string { return \"x\" }\n"}
	said = checked_project(t, dir, "import f/or\nimport x/or\n\nfn main() {\n  let xor = \"x\"\n  print(xor)\n}\n", fOr, xOr)
	testing.expectf(t, strings.count(said, "error:") == 1 && strings.contains(said, "as in `import x/or as ...`."), "a keyword and a name the file has:\n%s", said)
	said = checked_project(t, dir, "import std/http\nimport ops/http as ops\nimport std/nest/http as filters { Filter }\n\nfn main() {\n  let f: Filter = filters.filter(ops.hello())\n  let _ = http.app()\n  print(f.word)\n}\n", ops)
	testing.expectf(t, said == "", "each with a name of its own:\n%s", said)
	// The same package twice is one package.
	said = checked_project(t, dir, "import std/nest/http\nimport std/nest/http { Filter }\n\nfn main() {\n  let f: Filter = http.filter(\"a\")\n  print(f.word)\n}\n")
	testing.expectf(t, said == "", "one package twice:\n%s", said)
}

// A type is shown as the file it's about calls its package, as `filters.Filter` with `as filters`, and by its whole path where its last part would
// read as another package's.
@(test)
messages_name_a_package_as_the_file_does :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	saved := with_nested_libraries()
	defer LIBRARIES = saved
	dir :: "build/nested_names_in_messages"
	defer os.remove_all(dir)
	said := checked_project(t, dir, "import std/nest/http\n\nfn main() {\n  let n: int = http.filter(\"a\")\n  print(\"${n}\")\n}\n")
	testing.expectf(t, strings.contains(said, "`http.Filter`") && !strings.contains(said, "nest/http.Filter"), "by its last part:\n%s", said)
	said = checked_project(t, dir, "import std/nest/http as filters\nimport std/http\n\nfn main() {\n  let n: http.Request = filters.filter(\"a\")\n  print(\"${n}\")\n}\n")
	testing.expectf(t, strings.contains(said, "`filters.Filter`") && strings.contains(said, "`http.Request`"), "by its `as`:\n%s", said)
	// `ops.make()` gives a `nest/http` type, which this file doesn't import, and it calls `std/http` `http`.
	ops := [2]string{"ops/ops.slop", "import std/nest/http\n\npub fn make(): http.Filter { return http.filter(\"a\") }\n"}
	said = checked_project(t, dir, "import std/http\nimport ops\n\nfn main() {\n  let n: http.Request = ops.make()\n  print(\"${n}\")\n}\n", ops)
	testing.expectf(t, strings.contains(said, "`std/nest/http.Filter`") && strings.contains(said, "`http.Request`"), "by its whole path:\n%s", said)
	// Code in a hint is as the file would write it.
	said = checked_project(t, dir, "import std/nest/http as filters\n\nfn main() {\n  print(filters.withJson())\n}\n")
	testing.expectf(t, strings.contains(said, "`nest/http` has nothing public called `withJson`") && strings.contains(said, "`filters.withJson` comes with `import std/json`."), "an add-on:\n%s", said)
	// `http.app()` here may be `std/http`, not imported, or the `nest/http` this file calls `filters`.
	said = checked_project(t, dir, "import std/nest/http as filters\n\nfn main() {\n  let _ = http.app()\n}\n")
	testing.expectf(t, strings.contains(said, "This file imports `std/nest/http` as `filters`: if that's what's meant, write `filters` here. If it's the standard library `http`, write `import std/http` at the top."), "the hint for `as`:\n%s", said)
	// A hint that says to run `sloppy doc` names the type as `sloppy doc` finds it, whatever the file calls its package.
	said = checked_project(t, dir, "import std/http as web\n\nfn main() {\n  let _ = web.app().qqqqqqqq()\n}\n")
	testing.expectf(t, strings.contains(said, "`sloppy doc http.App`") && !strings.contains(said, "sloppy doc web."), "`sloppy doc` with `as web`:\n%s", said)
	said = checked_project(t, dir, "import std/nest/http as filters\n\nfn main() {\n  print(filters.filter(\"a\").qqqqqqqq())\n}\n")
	testing.expectf(t, strings.contains(said, "`sloppy doc nest/http.Filter`"), "`sloppy doc` of a nested library's type:\n%s", said)
}

// `nameOf`, which a document's names come from, gives two packages that end in one word their paths, and a library and a project's package with one
// path the library's whole import.
@(test)
two_packages_by_one_name_have_two_names_in_a_document :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	saved := with_nested_libraries()
	defer LIBRARIES = saved
	dir :: "build/nested_names_in_documents"
	defer os.remove_all(dir)
	write_program(t, dir, {
		{"sloppy.scoop", "source: \".\"\n"},
		{"main.slop", "import std/shape\nimport std/nest/http as filters\nimport ops/http as ops\nimport nest/http as mine\n\nfn main() {\n  print(shape.nameOf<filters.Filter>())\n  print(shape.nameOf<ops.Filter>())\n  print(shape.nameOf<mine.Filter>())\n}\n"},
		{"ops/http/http.slop", "pub type Filter = { word: string }\n"},
		{"nest/http/http.slop", "pub type Filter = { word: string }\n"},
	})
	file := load_file(dir)
	check_program(file)
	for source in files_with_errors(file) do testing.expectf(t, false, "%s", format_diagnostics(source))
	c_source := generate_c(file, .Program)
	for name in ([]string{"\"std/nest/http.Filter\"", "\"ops/http.Filter\"", "\"nest/http.Filter\""}) do testing.expectf(t, strings.contains(c_source, name), "no %s in the C", name)
}

// A program is named for its file, so `http.slop` with `import std/http` has two packages called `http`. Only one of them is ever written with that name,
// so the library's types are still `http.HttpConn` in the C, as they are for a `main.slop`, and nothing a program built before changes.
@(test)
a_program_named_like_a_library_it_imports_names_it_as_before :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	dir :: "build/named_like_a_library"
	defer os.remove_all(dir)
	program :: "import std/http\n\nfn main(): Result<void> {\n  let server = try http.bind(\"127.0.0.1\", 0)\n  http.api().serve(server)\n  return Ok()\n}\n"
	for name in ([]string{"main.slop", "http.slop"}) {
		write_program(t, dir, {{name, program}})
		file := load_file(fmt.aprintf("%s/%s", dir, name))
		check_program(file)
		for source in files_with_errors(file) do testing.expectf(t, false, "%s", format_diagnostics(source))
		c_source := generate_c(file, .Program)
		testing.expectf(t, strings.contains(c_source, "\"`http.HttpConn`\"") && !strings.contains(c_source, "std/http."), "%s: the C names http's types `std/http.` or not at all", name)
		_ = os.remove_all(dir)
	}
}

// `sloppy doc`, `library-files` and an editor's questions, of a nested library: shown as a program writes it, `http.filter`, and written out under its
// parent's name, `nest/http.slop`.
@(test)
a_nested_library_in_doc_and_an_editor :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	saved := with_nested_libraries()
	defer LIBRARIES = saved
	dir :: "build/nested_in_doc"
	defer os.remove_all(dir)
	_ = os.remove_all(dir)
	testing.expect(t, os.make_directory_all(dir) == nil)

	// What `sloppy doc` prints, from here.
	printed :: proc(dir: string, args: ..string) -> string {
		out_path := fmt.aprintf("%s/doc.out", dir)
		out, err := os.create(out_path)
		if err != nil do return ""
		was, was_machine := os.stdout, machine
		os.stdout, machine = out, false
		_ = run_doc(args)
		os.stdout, machine = was, was_machine
		os.close(out)
		data, _ := os.read_entire_file(out_path, context.allocator)
		return string(data)
	}
	said := printed(dir, "nest/http")
	testing.expectf(t, strings.has_prefix(said, "import std/nest/http\n") && strings.contains(said, "fn http.filter(word: string): Filter") && !strings.contains(said, "nest/http."), "the package:\n%s", said)
	said = printed(dir, "nest/http.filter")
	testing.expectf(t, strings.has_prefix(said, "fn http.filter(word: string): Filter"), "one thing in it:\n%s", said)
	said = printed(dir, "std/nest/http.count")
	testing.expectf(t, strings.has_prefix(said, "fn http.count(): int"), "under `std/`:\n%s", said)
	said = printed(dir, "http.filter")
	testing.expectf(t, strings.has_prefix(said, "fn http.filter(word: string): Filter"), "as a program writes it:\n%s", said)
	said = printed(dir)
	testing.expectf(t, strings.contains(said, "\n  nest: What `nest/http`") && strings.contains(said, "\n  nest/http: Filters, only in the compiler's tests."), "the index:\n%s", said)
	said = printed(dir, "--machine", "nest/http.filter")
	testing.expectf(t, strings.contains(said, "doc\tfn\thttp.filter\t") && strings.contains(said, "/nest/http.slop\t"), "for an editor:\n%s", said)

	// The libraries' text, written out to read, with this one under its parent's name.
	query_reset()
	lines, code := query_answer_lines("library-files", "")
	testing.expectf(t, code == 0 && len(lines) == 1, "library-files: %d %v", code, lines)
	if len(lines) != 1 do return
	written := strings.split(lines[0], "\t")[1]
	text, err := os.read_entire_file(fmt.aprintf("%s/nest/http.slop", written), context.allocator)
	testing.expectf(t, err == nil && strings.has_prefix(string(text), "// Filters, only in the compiler's tests."), "nest/http.slop in %s: %v", written, err)
	text, err = os.read_entire_file(fmt.aprintf("%s/nest/http/deep.slop", written), context.allocator)
	testing.expectf(t, err == nil && strings.has_prefix(string(text), "// Three levels down"), "nest/http/deep.slop in %s: %v", written, err)

	// Hover and going to it, from a program.
	main := "import std/nest/http as filters\n\nfn main() {\n  let f = filters.filter(\"a\")\n  print(f.word)\n}\n"
	write_program(t, dir, {{"main.slop", main}})
	place := fmt.aprintf("%s/main.slop:4:19", dir)
	query_reset()
	lines, code = query_answer_lines("hover", place)
	hover := strings.join(lines, "\n")
	testing.expectf(t, code == 0 && strings.contains(hover, "\tfunction\tfilter\tfn filter(word: string): Filter\tA filter for one word."), "hover:\n%s", hover)
	query_reset()
	lines, code = query_answer_lines("hover", fmt.aprintf("%s/main.slop:4:7", dir))
	hover = strings.join(lines, "\n")
	testing.expectf(t, code == 0 && strings.contains(hover, "let f: filters.Filter"), "hover on a local:\n%s", hover)
	query_reset()
	lines, code = query_answer_lines("definition", place)
	definition := strings.join(lines, "\n")
	testing.expectf(t, code == 0 && strings.contains(definition, "/nest/http.slop\t"), "definition:\n%s", definition)
	query_reset()
	lines, code = query_answer_lines("references", place)
	references := strings.join(lines, "\n")
	// As for a library that isn't nested, its declaration isn't one of a program's.
	testing.expectf(t, code == 0 && strings.contains(references, "main.slop\t4\t19\t"), "references:\n%s", references)
	// And from inside it, where the editor has it as the file written out.
	inside := fmt.aprintf("%s/nest/http.slop:4:10", written)
	query_reset()
	lines, code = query_answer_lines("hover", inside)
	hover = strings.join(lines, "\n")
	testing.expectf(t, code == 0 && strings.contains(hover, "Filter"), "hover inside it:\n%s", hover)
	query_reset()
	lines, code = query_answer_lines("symbols", fmt.aprintf("%s/nest/http.slop", written))
	symbols := strings.join(lines, "\n")
	testing.expectf(t, code == 0 && strings.contains(symbols, "\tfilter\t") && strings.contains(symbols, "\tFilter\t"), "symbols:\n%s", symbols)
	query_reset()
}

// A nested library is what the same file would be as a project's nested package: the program that imports `std/nest/http` and the one that imports its
// copy in `nest/http` print the same, and say the same of the same mistake.
@(test)
a_nested_library_is_what_a_users_nested_package_would_be :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	saved := with_nested_libraries()
	defer LIBRARIES = saved
	dir :: "build/nested_as_a_users"
	defer os.remove_all(dir)
	library := find_library("nest/http")
	// As a user would write it: a directory for each part of the path, and the file named for the last.
	copy := [2]string{fmt.aprintf("nest/http/%s.slop", last_segment(library.name)), library.slop}
	program :: "import %s as filters\nimport std/http\n\nfn main() {{\n  let _ = http.app()\n  print(\"${{filters.filter(\"a\").word}} ${{filters.count()}}\")\n}}\n"
	outputs: [2]string
	for path, i in ([]string{"std/nest/http", "nest/http"}) {
		write_program(t, dir, {{"sloppy.scoop", "source: \".\"\n"}, {"main.slop", fmt.aprintf(program, path)}, copy})
		file := load_file(dir)
		check_program(file)
		for source in files_with_errors(file) do testing.expectf(t, false, "%s:\n%s", path, format_diagnostics(source))
		if program_has_errors(file) do return
		c_source := generate_c(file, .Program)
		binary: string
		{
			// `compile` keeps what it read of C headers for the rest of the process, past this test's arena: see `c_files_read`.
			context.allocator = runtime.heap_allocator()
			binary = compile(dir, c_source, Options{output = fmt.aprintf("%s/built", dir)})
		}
		state, stdout, stderr, err := exec_through_signals(os.Process_Desc{command = {binary}})
		testing.expectf(t, err == nil && state.exit_code == 0, "%s ran: %v %d\n%s", path, err, state.exit_code, string(stderr))
		outputs[i] = string(stdout)
	}
	testing.expectf(t, outputs[0] == "a 1\n" && outputs[0] == outputs[1], "the library printed %q, and the package %q", outputs[0], outputs[1])
	mistake :: "import %s as filters\n\nfn main() {{\n  let n: int = filters.filter(\"a\")\n  print(\"${{n}} ${{filters.cuont()}}\")\n}}\n"
	said: [2]string
	for path, i in ([]string{"std/nest/http", "nest/http"}) {
		said[i] = checked_project(t, dir, fmt.aprintf(mistake, path), copy)
	}
	testing.expectf(t, strings.contains(said[0], "expected `int`, but this is `filters.Filter`") && strings.contains(said[0], "Did you mean `count`?"), "the library:\n%s", said[0])
	testing.expectf(t, said[0] == said[1], "the library said:\n%s\nand the package:\n%s", said[0], said[1])
}
