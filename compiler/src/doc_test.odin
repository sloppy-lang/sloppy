#+build !wasi
package sloppy

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// A ` ```slop ` block in a document must compile as it stands (with an empty `main` if it has none), because readers will copy it.
// A fragment or a design that can't is marked ` ```ts `.
DOCUMENTS := []string{"docs/language.md", "docs/grammar.md", "docs/internals.md", "../CONTRIBUTING.md"}

@(private = "file")
Sample :: struct {
	path: string,
	line: int,
	text: string,
}

samples_in :: proc(path: string, text: string) -> []Sample {
	samples := make([dynamic]Sample)
	lines := strings.split_lines(text)
	for i := 0; i < len(lines); i += 1 {
		if strings.trim_space(lines[i]) != "```slop" do continue
		first := i + 1
		i = first
		for i < len(lines) && !strings.has_prefix(strings.trim_space(lines[i]), "```") do i += 1
		append(&samples, Sample{path, first + 1, strings.join(lines[first:i], "\n")})
	}
	return samples[:]
}

@(test)
samples_in_documents_compile :: proc(t: ^testing.T) {
	total := 0
	for path in DOCUMENTS {
		data, err := os.read_entire_file(path, context.allocator)
		testing.expectf(t, err == nil, "can't read %s", path)
		for sample in samples_in(path, string(data)) {
			total += 1
			text := strings.contains(sample.text, "fn main") ? sample.text : fmt.tprintf("%s\nfn main() {{}}\n", sample.text)
			sample_compiles(t, fmt.tprintf("%s:%d", sample.path, sample.line), text)
		}
	}
	testing.expectf(t, total >= 8, "only %d samples in the documents", total)
	fmt.printfln("%d samples in documents compile", total)
}

// Each file in `tests/samples` is a whole program that shows one thing. It's checked as a document's sample is, and not run.
@(test)
samples_in_tests_samples_compile :: proc(t: ^testing.T) {
	paths := list_slop(TESTS_DIR + "/samples")
	for path in paths {
		data, err := os.read_entire_file(path, context.temp_allocator)
		testing.expectf(t, err == nil, "can't read %s", path)
		sample_compiles(t, path, string(data))
	}
	testing.expectf(t, len(paths) >= 90, "only %d samples in tests/samples", len(paths))
	fmt.printfln("%d samples in tests/samples compile", len(paths))
}

@(private = "file")
sample_compiles :: proc(t: ^testing.T, path: string, text: string) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	file := new(Source_File)
	file.path = strings.clone(path)
	file.text = strings.clone(text)
	check_program(file)
	if !program_has_errors(file) do check_as_built(file)
	for source in files_with_errors(file) {
		testing.expectf(t, false, "the sample at %s doesn't compile:\n%s", file.path, format_diagnostics(source))
	}
}

// A ```slop fence in a library's comment that starts with its imports is what a program using the library writes: the imports, and then
// lines of a function or a program's declarations. Each compiles as that, so `sloppy doc` can't show one that has stopped being true.
@(test)
fenced_samples_in_libraries_compile :: proc(t: ^testing.T) {
	total := 0
	for lib in LIBRARIES {
		lines := strings.split_lines(lib.slop)
		for i := 0; i < len(lines); i += 1 {
			if strings.trim_space(lines[i]) != "// ```slop" do continue
			first := i + 1
			imports := strings.builder_make()
			body := strings.builder_make()
			whole := strings.builder_make()
			declares, has_main := false, false
			for i = first; i < len(lines) && strings.trim_space(lines[i]) != "// ```"; i += 1 {
				line := strings.trim_prefix(strings.trim_prefix(strings.trim_space(lines[i]), "//"), " ")
				fmt.sbprintln(&whole, line)
				if strings.has_prefix(line, "import ") {
					fmt.sbprintln(&imports, line)
					continue
				}
				fmt.sbprintfln(&body, "// %s", line)
				for word in ([]string{"fn ", "pub ", "type ", "test ", "mutable ", "opaque ", "interface ", "schema ", "fixture ", "alias ", "view "}) {
					if strings.has_prefix(line, word) do declares = true
				}
				if strings.has_prefix(line, "fn main") do has_main = true
			}
			if strings.builder_len(imports) == 0 do continue
			total += 1
			arena: virtual.Arena
			testing.expect(t, virtual.arena_init_growing(&arena) == nil)
			defer virtual.arena_destroy(&arena)
			context.allocator = virtual.arena_allocator(&arena)
			file := new(Source_File)
			file.path = fmt.aprintf("lib/%s.slop:%d", lib.name, first + 1)
			// One that declares things is a program as it stands. Any other is lines of a function, read as a sample in a program's own comment is.
			if declares {
				file.text = fmt.aprintf("%s%s", strings.to_string(whole), has_main ? "" : "\nfn main() {}\n")
			} else {
				file.text = fmt.aprintf("%s\n// ```slop\n%s// ```\nfn main() {{}}\n", strings.to_string(imports), strings.to_string(body))
			}
			check_program(file)
			if !program_has_errors(file) do check_as_built(file)
			for source in files_with_errors(file) {
				testing.expectf(t, false, "the sample at %s doesn't compile, as the program this is:\n%s\n%s", file.path, file.text, format_diagnostics(source))
			}
		}
	}
	testing.expectf(t, total >= 25, "only %d fenced samples in the libraries", total)
	fmt.printfln("%d fenced samples in libraries compile", total)
}

@(test)
the_reference_stays_a_page :: proc(t: ^testing.T) {
	// Words and not lines: a cap on lines is kept by making each one longer, which is how it came to have paragraphs nobody could read.
	// The number isn't worked out from anything. It's there so that a line added to the page is weighed against the ones on it.
	words := len(strings.fields(REFERENCE, context.temp_allocator))
	testing.expectf(t, words <= 5000, "the reference is %d words: it's meant to be loaded whole at the start of a task, so something has to go", words)
	testing.expect(t, strings.contains(REFERENCE, "{{GENERATED}}"), "the reference ends with what `sloppy doc` has, so that can't go out of date")
}

@(private = "file")
doc_says :: proc(t: ^testing.T, query: string, wants: ..string) {
	args := make([dynamic]string)
	append(&args, "doc")
	if query != "" do append(&args, query)
	code, output := sloppy_in(".", ..args[:])
	testing.expectf(t, code == 0, "sloppy doc %s: exit %d:\n%s", query, code, output)
	for want in wants {
		testing.expectf(t, strings.contains(output, want), "sloppy doc %s should say %q:\n%s", query, want, output)
	}
}

@(test)
version_says_which_compiler_this_is :: proc(t: ^testing.T) {
	code, output := sloppy_in(".", "version")
	testing.expectf(t, code == 0 && strings.has_prefix(output, "sloppy " + VERSION), "sloppy version: exit %d:\n%s", code, output)
	dashes, same := sloppy_in(".", "--version")
	testing.expectf(t, dashes == 0 && same == output, "sloppy --version: exit %d:\n%s", dashes, same)
}

@(test)
doc_covers_the_prelude_the_libraries_and_your_own :: proc(t: ^testing.T) {
	// The index, and what it can be asked next.
	doc_says(t, "", "`sloppy reference`", "Always there", "types: ", "print", "Standard libraries", "time: ", "http: ")
	// In the prelude, with the comment on its own line.
	doc_says(t, "string.slice", "fn string.slice(self, from: int, to: int? = None): string", "panics in the middle of a character", "prelude.slop:")
	// `chars` and `graphemes` start a walk, so a bad `from:` panics, where `indexOf` gives `None`: the comment says which.
	doc_says(t, "string.chars", "panics in the middle of a character or past the end", "gives `None` there")
	doc_says(t, "string.graphemes", "panics where that does")
	doc_says(t, "Set", "type collections.Set<T> = { length: int }", "fn collections.Set.has(self, item: T): bool")
	doc_says(t, "print", "fn print(text: string)")
	doc_says(t, "string", "fn string.lower(self, ascii: bool = false): string")
	// What's built in has no declaration to show, but still says what it is.
	doc_says(t, "int", "type int\n  A whole number of 64 bits")
	doc_says(t, "prelude", "\ntype string  // Text, which is always valid UTF-8")
	// A type that only groups functions is shown as that name.
	doc_says(t, "fs", "import std/fs\n", "\nfs  // files and directories, by path\n  fn fs.readText(")
	doc_says(t, "fs.readText", "fn fs.readText(path: string)")
	doc_says(t, "fs.Info.dangling", "fn fs.Info.dangling(self): bool\n  a link with nothing at its end")
	// A built-in type is that type, though a library has a method of the same name.
	for name in ([]string{"i8", "u8", "f32"}) {
		code, output := sloppy_in(".", "doc", name)
		testing.expectf(t, code == 0 && strings.has_prefix(output, fmt.tprintf("type %s\n", name)) && !strings.contains(output, "binary.") && !strings.contains(output, "grpc."), "sloppy doc %s: exit %d:\n%s", name, code, output)
	}
	// A parameter, by the name `--machine` lists it under.
	doc_says(t, "http.App.listen.ready", "param http.App.listen.ready: Option<fn(Server)> = None\n  runs once bound")
	doc_says(t, "gooey.Box.corners", "param gooey.Box.corners: Corners? = None")
	// A comment above a group of declarations is the group's, and not the first one's.
	doc_says(t, "Char.code", "fn Char.code(self): int\n  its Unicode number")
	doc_says(t, "Duration.totalNanos", "fn Duration.totalNanos(self): int\n  in nanoseconds\n")
	doc_says(t, "i8.toString", "fn i8.toString(self): string\n  in decimal\n")
	doc_says(t, "regex.Regex", "opaque type regex.Regex\n  A compiled pattern")
	// What surprises people who know another language.
	doc_says(t, "Channel.bounded", "at least 1, and panics for less")
	doc_says(t, "tasks.Weak", "until its last use, not until the end of its block")
	doc_says(t, "config", "from the directory it was started in", "reports it on stderr, with the directory it looked in")
	doc_says(t, "build", "The clock, randomness and environment variables can change between checks", "each check runs it again")
	doc_says(t, "io.stdout.write", "fn io.stdout.write(text: string)")
	doc_says(t, "catchPanic", "fn tasks.catchPanic<T>(")
	doc_says(t, "", "\n  fs: Files and directories, by path", "\n  tasks: What tasks share and how they stop")
	doc_says(t, "string.length", "field string.length: int")
	doc_says(t, "Option.Some", "variant Option.Some(T)")
	// In the libraries, by package and by name, with what makes one.
	doc_says(t, "http", "import std/http", "fn http.text(body: string): Response", "An HTTP/1.1 and HTTP/2 server")
	doc_says(t, "http.Response", "status: Status", "fn http.Response.header(self, name: string, value: string): Response", "made by: http.text, http.json")
	doc_says(t, "http.Response.status", "field http.Response.status: Status")
	doc_says(t, "http.Status.NotFound", "variant http.Status.NotFound(code: 404, title: \"Not Found\")")
	doc_says(t, "http.Status", "type http.Status(code: int, title: string) = | SwitchingProtocols(101, \"Switching Protocols\") | Ok(200, \"OK\")")
	doc_says(t, "fetch.Response.known", "fn fetch.Response.known(self): Status?")
	doc_says(t, "Instant", "type time.Instant")
	doc_says(t, "time.Instant.add", "fn time.Instant.add(self, amount: Duration): Instant")
	// Another package's type says which package it's from, though the library imports it by name.
	doc_says(t, "yaml.parse", "): Result<json.Value, ")
	doc_says(t, "zip.Archive.entries", "fn zip.Archive.entries(self): List<archive.EntryInfo>")
	doc_says(t, "math.PI", "let math.PI")
	doc_says(t, "json.decode", "fn json.decode<T: Marshal>")
	doc_says(t, "Db.open", "fn sql.Db.open(path: string, statementTimeout: Duration? = None, lockTimeout: Duration? = None, wal: bool = true): Result<Db, DbError>")
	// A package's sample keeps its shape, and a type parameter's default is part of what it takes.
	doc_says(t, "http", "\n  import std/http\n", "\n      .get(\"/\", req => \"hello\")\n")
	doc_says(t, "http.Api.route", "Body: Marshal = void", "R: Marshal, E>")
	doc_says(t, "Result", "Result<T, E = Error>")
	doc_says(t, "http.Stream", "Stream<Event = string>")
	// A caller has to know that what's passed for a `StringTemplate` might not run.
	doc_says(t, "log.Logger.debug", "What's passed for `message` is a `StringTemplate`, so it runs only if it's needed.")
	// A comment's wrapped lines join into one paragraph, an empty line still separates two, and a sample or a list keeps its lines.
	doc_says(t, "resilience", "They stack by nesting, retry outermost", "fn resilience.breaker(name: string")
	doc_says(t, "cache", "tasks that miss the same key at the same time run one load between them", "opaque type cache.Cache<K, V, E = Error>", "fn cache.Cache.getOrLoad(self, key: K, load: mutable fn(): Result<V, E>")
	doc_says(t, "", "  resilience: Keeps a program working when what it calls doesn't: retries, a circuit breaker, a bulkhead and rate limiters.\n")
	doc_says(t, "fs.copy", "for a directory.\n\n  It's made under a hidden name", "\n\n    let stop = Cancel.new()\n    let done = stop.run(")
	doc_says(t, "time.PlainDateTime.toZonedDateTime", "is the one at +02:00.\n  - A time that's skipped")
	// What's behind an opaque type stays there, unless it's `pub`, as an `Error`'s `message` is: a field, with no method for it.
	code, hidden := sloppy_in(".", "doc", "Error")
	testing.expectf(t, code == 0 && strings.contains(hidden, "opaque type Error(message: string)\n") && !strings.contains(hidden, "fn Error.message"), "exit %d:\n%s", code, hidden)
	code, hidden = sloppy_in(".", "doc", "Error.message")
	testing.expectf(t, code == 0 && strings.contains(hidden, "field Error.message: string"), "exit %d:\n%s", code, hidden)
	code, hidden = sloppy_in(".", "doc", "Duration")
	testing.expectf(t, code == 0 && strings.contains(hidden, "opaque type Duration\n"), "exit %d:\n%s", code, hidden)
	code, hidden = sloppy_in(".", "doc", "http.Tls")
	testing.expectf(t, code == 0 && !strings.contains(hidden, "= {"), "exit %d:\n%s", code, hidden)

	// A project's own packages. Their private things can be asked about; no other package's can.
	dir := "build/doc_project"
	_ = os.remove_all(dir)
	testing.expect(t, os.make_directory_all(fmt.aprintf("%s/shapes", dir)) == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/sloppy.scoop", dir), "source: \".\"\n") == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/main.slop", dir), "fn main() {}\n") == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/shapes/shapes.slop", dir), "// Things with corners.\n\n// A corner count.\npub type Square = { side: int }\ntype Tucked = { side: int }\nfn hidden(): int { return 1 }\npub fn Square.area(self): int { return self.side * self.side } // how much it covers\npub opaque type Tag(pub label: string)\npub opaque type Key(code: string)\n") == nil)
	own: string
	code, own = sloppy_in(dir, "doc")
	testing.expectf(t, code == 0 && strings.contains(own, "Packages in this project") && strings.contains(own, "shapes: Things with corners."), "exit %d:\n%s", code, own)
	code, own = sloppy_in(dir, "doc", "shapes.Square")
	testing.expectf(t, code == 0 && strings.contains(own, "A corner count.") && strings.contains(own, "fn shapes.Square.area(self): int  // how much it covers") && strings.contains(own, "shapes/shapes.slop:4"), "exit %d:\n%s", code, own)
	code, own = sloppy_in(dir, "doc", "shapes")
	testing.expectf(t, code == 0 && !strings.contains(own, "hidden") && !strings.contains(own, "Tucked"), "what's private isn't on the page. exit %d:\n%s", code, own)
	// An opaque type of one value shows what it holds where that's `pub`, by its name, and only then.
	testing.expectf(t, strings.contains(own, "opaque type shapes.Tag(label: string)\n") && strings.contains(own, "opaque type shapes.Key\n") && !strings.contains(own, "code: string"), "exit %d:\n%s", code, own)
	code, own = sloppy_in(dir, "doc", "shapes.Tag.label")
	testing.expectf(t, code == 0 && strings.contains(own, "field shapes.Tag.label: string"), "exit %d:\n%s", code, own)
	code, own = sloppy_in(dir, "doc", "shapes.hidden")
	testing.expectf(t, code == 0 && strings.contains(own, "private to its package"), "exit %d:\n%s", code, own)
	// A package's own `__` names are its own, and on its page as any other: only a standard library's are its business.
	testing.expect(t, os.make_directory_all(fmt.aprintf("%s/wires", dir)) == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/wires/wires.slop", dir), "pub type __Wire: Marshal = { a: int }\npub type Thing = { __id: int, w: __Wire }\npub fn Thing.__marshal(self): string { return \"own\" }\npub let __limit = 1\npub fn __helper(): string { return \"a helper\" }\npub fn makeWire(): __Wire { return __Wire { a: 1 } }\npub fn withDefault(n: int = __limit): int { return n }\n") == nil)
	code, own = sloppy_in(dir, "doc", "wires")
	for want in ([]string{"type wires.__Wire = { a: int }", "type wires.Thing = { __id: int, w: __Wire }", "fn wires.Thing.__marshal(self): string", "let wires.__limit = 1", "fn wires.__helper(): string", "fn wires.makeWire(): __Wire", "fn wires.withDefault(n: int = __limit): int"}) {
		testing.expectf(t, code == 0 && strings.contains(own, want), "a package's own `__` names are on its page: no %q. exit %d:\n%s", want, code, own)
	}
}

// An interface shows each default with its method, and a type shows what it took from one beside what it wrote, saying whose default it is.
@(test)
doc_says_which_methods_a_type_took_from_a_default :: proc(t: ^testing.T) {
	dir := "build/doc_defaults"
	write_program(t, dir, {
		{"sloppy.scoop", "source: \".\"\n"},
		{"kinds/kinds.slop", "import std/json\n\npub interface Kind {\n  fn name(self): string\n  // In brackets.\n  fn framed(self): string { return \"[${self.name()}]\" }\n  fn sent(self): string {\n    let text = json.encode(self)\n    return text\n  }\n}\n\npub type Bird: Kind = { wings: int }\npub fn Bird.name(self) { return \"bird\" }\n"},
		{"main.slop", "import kinds\n\ntype Cat: kinds.Kind = { lives: int }\nfn Cat.name(self) { return \"cat\" }\nfn Cat.sent(self) { return \"a cat\" } // its own\n\nfn main() { print(Cat { lives: 9 }.framed()) }\n"},
	})
	code, own := sloppy_in(dir, "doc", "kinds")
	// A short default is shown whole, and a longer one as that there is one.
	testing.expectf(t, code == 0 && strings.contains(own, "interface kinds.Kind { name(self): string; framed(self): string { return \"[${self.name()}]\" }; sent(self): string { ... } }"), "an interface's defaults, exit %d:\n%s", code, own)
	testing.expectf(t, strings.contains(own, "type kinds.Bird: Kind = { wings: int }\n  fn kinds.Bird.name(self): string\n  fn kinds.Bird.framed(self): string  // From `kinds.Kind`'s default. In brackets.\n  fn kinds.Bird.sent(self): string  // From `kinds.Kind`'s default.\n"), "what a public type took:\n%s", own)
	testing.expectf(t, strings.count(own, "framed(self)") == 2, "a default is in its interface and on the type that took it, and nowhere else:\n%s", own)
	// A type in another package: what it took and not what it wrote over.
	code, own = sloppy_in(dir, "doc", "Cat")
	testing.expectf(t, code == 0 && strings.contains(own, "  fn doc_defaults.Cat.sent(self): string  // its own\n  fn doc_defaults.Cat.framed(self): string  // From `kinds.Kind`'s default. In brackets.\n") && !strings.contains(own, "Cat.sent(self): string  // From"), "a type of another package, exit %d:\n%s", code, own)
	// For a machine, a taken method is a line of its own, at the default.
	code, own = sloppy_in(dir, "doc", "--machine", "kinds")
	testing.expectf(t, code == 0 && strings.contains(own, "doc\tfn\tkinds.Bird.framed\tfn kinds.Bird.framed(self): string\t") && strings.contains(own, "\t6\t6\tFrom `kinds.Kind`'s default. In brackets."), "for a machine, exit %d:\n%s", code, own)
	_ = os.remove_all(dir)
}

// A method that's what an interface its type says asks for, with no comment of its own, has what the interface says of it, and the types
// it leaves out are what the interface says, of what the type gives it. The interface is the one the type's package means by the name:
// imported by name, under the name it's imported as, or its own.
@(test)
doc_says_what_an_interface_says_of_a_method_for_it :: proc(t: ^testing.T) {
	dir := "build/doc_fulfilled"
	write_program(t, dir, {
		{"sloppy.scoop", "source: \".\"\n"},
		{"kinds/kinds.slop", "pub interface Kind<T> {\n  // What it's called.\n  fn name(self): T\n}\n"},
		{"beasts/beasts.slop", "import std/http { Answer }\nimport kinds as k\n\npub interface Kind { fn name(self): int } // another, of this package\n\npub type Made: Answer = { n: int }\npub fn Made.status(self) { return .Created }\npub fn Made.headers(self) { return [] }\n\npub type Bird: k.Kind<string> = { wings: int }\npub fn Bird.name(self) { return \"bird\" }\n\n// Its own.\npub fn Bird.sing(self): string { return \"tweet\" }\n"},
		{"main.slop", "import beasts\n\nfn main() { print(beasts.Bird { wings: 2 }.name()) }\n"},
	})
	code, own := sloppy_in(dir, "doc", "beasts")
	testing.expectf(t, code == 0 && strings.contains(own, "  fn beasts.Made.status(self): http.Status  // For `Answer`: the response's status;"), "an interface imported by name, exit %d:\n%s", code, own)
	testing.expectf(t, strings.contains(own, "  fn beasts.Made.headers(self): List<(string, string)>  // For `Answer`: headers after `Content-Type`"), "and its other method:\n%s", own)
	testing.expectf(t, strings.contains(own, "  fn beasts.Bird.name(self): string  // For `k.Kind<string>`: What it's called.\n  fn beasts.Bird.sing(self): string  // Its own.\n"), "an interface of a package imported as another name:\n%s", own)
	_ = os.remove_all(dir)
}

@(test)
doc_says_what_to_do_when_there_is_nothing :: proc(t: ^testing.T) {
	expect_nothing :: proc(t: ^testing.T, query, want: string) {
		code, output := sloppy_in(".", "doc", query)
		testing.expectf(t, code == 1 && strings.contains(output, want), "sloppy doc %s should fail and say %q. exit %d:\n%s", query, want, code, output)
	}
	expect_nothing(t, "null", "Write `None`, in a type written `T?`")
	expect_nothing(t, "string.len", "Try `sloppy doc string.length`")
	expect_nothing(t, "time.Instnt", "Did you mean `time.Instant`?")
	expect_nothing(t, "time.Nope", "It has `Duration`")
	expect_nothing(t, "match", "`sloppy reference`")
	expect_nothing(t, "zzzzzzzz", "`sloppy doc` lists what's there")
	// A library's private function isn't found.
	expect_nothing(t, "http.serveConnection", "It has ")
	code, _ := sloppy_in(".", "doc", "a", "b")
	testing.expect_value(t, code, 2)
	code, _ = sloppy_in(".", "doc", "--nope")
	testing.expect_value(t, code, 2)
}

@(test)
doc_for_a_machine_is_one_result_to_a_line :: proc(t: ^testing.T) {
	code, output := sloppy_in(".", "doc", "--machine", "string.indexOf")
	testing.expect_value(t, code, 0)
	fields := strings.split(strings.trim_space(output), "\t")
	testing.expectf(t, len(fields) == 8, "%v", fields)
	if len(fields) == 8 {
		testing.expect_value(t, fields[0], "doc")
		testing.expect_value(t, fields[1], "fn")
		testing.expect_value(t, fields[2], "string.indexOf")
		// A real file to open, read-only, as `sloppy library-files` says.
		testing.expectf(t, strings.has_suffix(fields[4], "/prelude.slop") && path_exists(fields[4]), "%s", fields[4])
		testing.expect(t, strings.contains(fields[7], "in bytes"))
	}
	code, output = sloppy_in(".", "doc", "--machine")
	testing.expect_value(t, code, 0)
	testing.expectf(t, strings.contains(output, "doc\tfn\thttp.text\t") && strings.contains(output, "doc\ttype\ttime.Instant\t") && strings.contains(output, "doc\tlet\tmath.PI\t"), "%s", output)
	code, output = sloppy_in(".", "doc", "--machine", "zzzzzzzz")
	testing.expect_value(t, code, 1)
	testing.expectf(t, strings.has_prefix(output, "refused\tnothing called"), "%s", output)
}

// A comment on the line above a parameter or field, or after it on its own line, says what it's for, and `doc` shows it with it. A comment on a
// line it shares, with another or with what it's in, belongs to that instead.
@(test)
doc_has_what_each_parameter_and_field_says :: proc(t: ^testing.T) {
	doc_says(t, "http.Limits", "\n  maxBody: int  // a body over this gets a 413, and a chunked one as soon as a chunk's size says it will be\n")
	dir := "build/doc_parts"
	_ = os.remove_all(dir)
	testing.expect(t, os.make_directory_all(fmt.aprintf("%s/shapes", dir)) == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/sloppy.scoop", dir), "source: \".\"\n") == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/main.slop", dir), "fn main() {}\n") == nil)
	shapes := `// Things with corners.

// A box.
pub type Box = { // what it holds
  side: int, // how long each side is
  // what colour it is
  colour: string,
  x: int, y: int, // where it is
}

// Draws it.
pub fn Box.draw(
  self,
  // how many times
  times: int = 1,
  thick: bool, // a heavier line
  a: int, b: int, // what both are
): int { return times + a + b }

pub fn plain(n: int): int { return n } // what the function does
`
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/shapes/shapes.slop", dir), shapes) == nil)
	code, box := sloppy_in(dir, "doc", "shapes.Box")
	testing.expectf(t, code == 0 && strings.contains(box, "  side: int  // how long each side is\n") && strings.contains(box, "  colour: string  // what colour it is\n") && !strings.contains(box, "x: int  //"), "exit %d:\n%s", code, box)
	draw: string
	code, draw = sloppy_in(dir, "doc", "shapes.Box.draw")
	testing.expectf(t, code == 0 && strings.contains(draw, "  times: int = 1  // how many times\n") && strings.contains(draw, "  thick: bool  // a heavier line\n") && !strings.contains(draw, "a: int  //"), "exit %d:\n%s", code, draw)
	machine: string
	code, machine = sloppy_in(dir, "doc", "--machine", "shapes")
	testing.expect_value(t, code, 0)
	testing.expectf(t, strings.contains(machine, "doc\tparam\tshapes.Box.draw.times\ttimes: int = 1\t") && strings.contains(machine, "\t15\t3\thow many times\n"), "%s", machine)
	testing.expectf(t, strings.contains(machine, "doc\tfield\tshapes.Box.side\tside: int\t"), "%s", machine)
	testing.expectf(t, !strings.contains(machine, "shapes.plain.n") && !strings.contains(machine, "shapes.Box.x") && !strings.contains(machine, "shapes.Box.draw.a"), "a comment on a shared line is taken for a part's:\n%s", machine)
}

// The library everyone reads: everything in it, new things included, says what it's for, and nothing in it is the compiler's own.
@(test)
the_library_surface_says_what_it_does :: proc(t: ^testing.T) {
	code, output := sloppy_in(".", "doc", "--machine")
	testing.expect_value(t, code, 0)
	total := 0
	rest := output
	for line in strings.split_lines_iterator(&rest) {
		fields := strings.split(line, "\t", context.temp_allocator)
		if len(fields) != 8 do continue
		total += 1
		testing.expectf(t, fields[7] != "", "`%s` has no comment, so `sloppy doc` has nothing to say of it: %s", fields[2], fields[3])
		testing.expectf(t, !strings.contains(fields[2], "__") && !strings.contains(fields[3], "__"), "`sloppy doc` lists a name that starts with `__`, which is the compiler's own: %s", fields[3])
	}
	testing.expectf(t, total > 1000, "only %d things in the library", total)
	fmt.printfln("library surface: all %d have a comment", total)
	// A package's line in the index is a whole sentence.
	index: string
	code, index = sloppy_in(".", "doc")
	testing.expect_value(t, code, 0)
	listed := 0
	rest = index[max(strings.index(index, "Standard libraries"), 0):]
	for line in strings.split_lines_iterator(&rest) {
		if !strings.has_prefix(line, "  ") do continue
		listed += 1
		testing.expectf(t, strings.has_suffix(line, "."), "a package's summary should be a whole sentence: %s", line)
	}
	testing.expectf(t, listed > 20, "only %d libraries in the index", listed)
}

@(test)
doc_keeps_what_is_the_compilers_own_to_itself :: proc(t: ^testing.T) {
	// An `opaque` record shows only its public fields, which are what a client is told.
	doc_says(t, "format.ProblemIn", "opaque type format.ProblemIn<Root>: SaysWhere = { code: string, message: string }\n", "made by: format.problemAt, format.located")
	doc_says(t, "FieldPath", "type format.FieldPath<Root, T>: Located<Root, T>\n")
	doc_says(t, "http.HttpError", "interface http.HttpError: Marshal { status(self): Status; code(self): string; headers(self): List<(string, string)> { return [] } }")
	doc_says(t, "resilience.RetryPolicy.wait", "draw: float = ...)")
	// What's written for one is escaped HTML, which a program can take and pass on itself, so it's shown as what it is.
	doc_says(t, "html.fragment", "fn html.fragment(html: HtmlTemplate): Html")
	doc_says(t, "http.page", "fn http.page(html: HtmlTemplate): Response")
	doc_says(t, "http.page", "What's passed for `html` is an `HtmlTemplate`, so it runs only if it's needed.")
	for query in ([]string{"format.ProblemIn.__at", "json.Value.marshal", "FieldPath.__steps"}) {
		code, output := sloppy_in(".", "doc", query)
		testing.expectf(t, code == 1, "sloppy doc %s should have nothing. exit %d:\n%s", query, code, output)
	}
	code, sql := sloppy_in(".", "doc", "sql")
	testing.expectf(t, code == 0 && !strings.contains(sql, ".slop"), "the `sql` page names a source file:\n%s", sql)
	// What C function closes a handle, and the handles a library's own types hold, are its business.
	_, db := sloppy_in(".", "doc", "Db")
	testing.expectf(t, strings.has_prefix(db, "mutable type sql.Db\n") && !strings.contains(db, "sl_"), "%s", db)
	_, gooey := sloppy_in(".", "doc", "gooey")
	testing.expectf(t, !strings.contains(gooey, "GooeyPixels") && !strings.contains(gooey, "GooeyTest") && strings.contains(gooey, "opaque type gooey.Pixels = { w: int, h: int }"), "%s", gooey)
	// A status is `http.Status`, and `fetch.Status` for a program with only a client. What declares it is no library of its own.
	status: string
	code, status = sloppy_in(".", "doc", "http.Status")
	testing.expectf(t, code == 0 && strings.contains(status, "type http.Status("), "exit %d:\n%s", code, status)
	code, status = sloppy_in(".", "doc", "fetch.Status")
	testing.expectf(t, code == 0 && strings.contains(status, "alias fetch.Status = http.Status"), "exit %d:\n%s", code, status)
	code, status = sloppy_in(".", "doc", "httpstatus")
	testing.expectf(t, code != 0, "exit %d:\n%s", code, status)
}

@(test)
reference_ends_with_what_doc_has :: proc(t: ^testing.T) {
	code, output := sloppy_in(".", "reference")
	testing.expect_value(t, code, 0)
	testing.expectf(t, strings.contains(output, "## Not in Sloppy, and what to write") && strings.contains(output, "## What's there to use") && strings.contains(output, "Standard libraries, by `import std/NAME`") && !strings.contains(output, "{{GENERATED}}"), "%s", output)
}

// Each command says what it does and what each of its flags is for, with nothing else to read.
@(test)
each_command_says_what_its_flags_do :: proc(t: ^testing.T) {
	code, output := sloppy_in(".", "test", "--help")
	testing.expectf(t, code == 0 && strings.has_prefix(output, "usage: sloppy test") && strings.contains(output, "--layer NAME") && strings.contains(output, "--no-skips") && strings.contains(output, "--seeds N") && strings.contains(output, "--events FILE") && strings.contains(output, "--repeat N"), "exit %d:\n%s", code, output)
	testing.expectf(t, code == 0 && strings.has_prefix(output, "usage: sloppy test") && strings.contains(output, "--layer NAME") && strings.contains(output, "--no-skips") && strings.contains(output, "--seeds N") && strings.contains(output, "--events FILE") && strings.contains(output, "--since REV") && strings.contains(output, "--no-untested"), "exit %d:\n%s", code, output)
	// What `--since` starts for itself isn't for people.
	testing.expectf(t, !strings.contains(output, "--since-identities"), "%s", output)
	code, output = sloppy_in(".", "help", "install")
	testing.expectf(t, code == 0 && strings.contains(output, "--max-mb N"), "exit %d:\n%s", code, output)
	code, output = sloppy_in(".", "check", "-h")
	testing.expectf(t, code == 0 && strings.contains(output, "--stdin-as FILE"), "exit %d:\n%s", code, output)
	code, output = sloppy_in(".", "help", "nope")
	testing.expectf(t, code == 2 && strings.contains(output, "no command called `nope`"), "exit %d:\n%s", code, output)
	// What follows a program's path is the program's, `--help` too.
	code, output = sloppy_in(".", "run", "build/nowhere.slop", "--help")
	testing.expectf(t, code != 0 && !strings.contains(output, "usage: sloppy run"), "exit %d:\n%s", code, output)
	// `--limited` is for what a build runs, not for people.
	_, output = sloppy_in(".", "help")
	testing.expectf(t, !strings.contains(output, "--limited"), "%s", output)
	_, output = sloppy_in(".", "run", "--help")
	testing.expectf(t, !strings.contains(output, "--limited"), "%s", output)
	// A report is for a run someone reads, and `--machine` for an editor.
	code, output = sloppy_in(".", "test", "--report", "console", "--machine", "tests/ok/cases.slop")
	testing.expectf(t, code == 2 && strings.count(output, "\n") == 1 && strings.contains(output, "`--report` and `--machine` don't go together"), "exit %d:\n%s", code, output)
}

// A mistake on the command line is named in a line, with what was most likely meant, and not answered with the whole usage or taken for a path.
@(test)
command_line_mistakes_say_what_was_meant :: proc(t: ^testing.T) {
	cases := [][2]string {
		{"buidl x.slop", "sloppy: there's no command called `buidl`. Did you mean `build`? `sloppy help` lists them."},
		{"run", "sloppy: `run` needs a PATH: a .slop file, or a directory whose .slop files are one program. `sloppy help run` says what it takes."},
		{"check --bogus", "sloppy: `check` has no flag `--bogus`. `sloppy help check` lists its flags."},
		{"run --relase hello.slop", "sloppy: `run` has no flag `--relase`. Did you mean `--release`? `sloppy help run` lists its flags."},
		{"help tst", "sloppy: there's no command called `tst`. Did you mean `test`? `sloppy help` lists them."},
		{"test --jobs 0 x.slop", "sloppy: `--jobs` is how many at once, 1 or more, and not `0`. `sloppy help test` says what it takes."},
		{"test --repeat 0 x.slop", "sloppy: `--repeat` is how many times to run each test, 1 or more, and not `0`. `sloppy help test` says what it takes."},
		{"test --repeat 3000000000 x.slop", "sloppy: `--repeat` is at most 2147483647, and not `3000000000`. `sloppy help test` says what it takes."},
		{"test --repeat twice x.slop", "sloppy: `--repeat` is how many times to run each test, 1 or more, and not `twice`. `sloppy help test` says what it takes."},
		{"run --repeat 2 x.slop", "sloppy: `run` has no flag `--repeat`. `sloppy help run` lists its flags."},
		{"test --repeat 3 --watch x.slop", "sloppy: `--watch` runs each test once for each change, so it doesn't go with `--repeat`."},
		{"test --bench --repeat 3 x.slop", "sloppy: `--bench` runs each `bench` many times already, and measures them in this process, so it doesn't go with `--repeat`."},
		{"test --repeat 3 --counters x.slop", "sloppy: `--counters` counts what each test does in this process, and each run of one is a process of its own, so it doesn't go with `--repeat`."},
		{"test --since", "sloppy: `--since` needs what to compare with after it, as `--since master`. `sloppy help test` says what it takes."},
		{"check --since master x.slop", "sloppy: `check` has no flag `--since`. `sloppy help check` lists its flags."},
		{"test --no-untested x.slop", "sloppy: `--no-untested` goes with `--since`, which says what to look for changes since, as `--since master --no-untested`."},
		{"test --since master --watch x.slop", "sloppy: `--since` is for a run of the tests, and doesn't go with `--watch`, which already runs only what an edit affects."},
		{"build --target sparc-solaris x.slop", "sloppy: `--target` is one of `aarch64-macos`, `aarch64-linux-musl`, `aarch64-linux-gnu`, `x86_64-linux-musl`, `x86_64-macos`, `wasm32-wasi`, and not `sparc-solaris`. `sloppy help build` says more."},
	}
	for each in cases {
		code, output := sloppy_in(".", ..strings.fields(each[0]))
		testing.expectf(t, code == 2 && strings.trim_space(output) == each[1], "sloppy %s: exit %d:\n%s", each[0], code, output)
	}
	code, output := sloppy_in(".", "help", "help")
	testing.expectf(t, code == 0 && strings.has_prefix(output, "usage: sloppy help [COMMAND]"), "exit %d:\n%s", code, output)
	// What the system says is in words, not the name of Odin's error.
	code, output = sloppy_in(".", "check", "build/nowhere.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "can't read build/nowhere.slop: file does not exist"), "exit %d:\n%s", code, output)
	// `sql` given a PostgreSQL server uses a network too.
	_, output = sloppy_in(".", "help", "install")
	testing.expectf(t, strings.contains(output, "with `sql` given a PostgreSQL server"), "%s", output)
}

// A program with no C of its own is built with the kit alone, and needs no C compiler. What one with C of its own needs is
// what_a_programs_own_c_needs_is_named, in strict_links_test.odin.
@(test)
missing_tools_are_named :: proc(t: ^testing.T) {
	dir :: "build/missing_tools"
	_ = os.remove_all(dir)
	_ = os.make_directory_all(dir + "/bin")
	testing.expect(t, os.write_entire_file(dir + "/hello.slop", "fn main() {\n  print(\"hi\")\n}\n") == nil)
	testing.expect(t, os.write_entire_file(dir + "/rows.slop", "import std/sql { Db, DbError }\n\nschema sqlite {\n  create table users (id integer primary key, name text not null);\n}\n\nfn main(): Result<void, DbError> {\n  let db = try Db.open(\":memory:\")\n  try db.migrate()\n  return Ok()\n}\n") == nil)
	here, _ := os.get_working_directory(context.allocator)
	sloppy := fmt.tprintf("%s/build/sloppy", here)
	cache := fmt.tprintf("XDG_CACHE_HOME=%s/build/xdg", here)
	run :: proc(sloppy, cache, path, file: string, backend := "c") -> (int, string) {
		command := backend == "" ? []string{sloppy, "build", "-o", "build/missing_tools/out", file} : []string{sloppy, "build", "--backend", backend, "-o", "build/missing_tools/out", file}
		state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = command, env = {path, cache}})
		return state.exit_code, strings.concatenate({string(stdout), string(stderr)})
	}
	// The default, with the kit beside the compiler, needs none of them: a program with no C of its own is built with the kit alone.
	when ODIN_OS == .Linux && ODIN_ARCH == .amd64 {
		if os.exists("build/kit/native.so") {
			code, output := run(sloppy, cache, fmt.tprintf("PATH=%s/%s/bin", here, dir), dir + "/hello.slop", backend = "")
			testing.expectf(t, code == 0 && output == "", "the default needs no C compiler: exit %d:\n%s", code, output)
		}
	}
	// goes with the C path: with no clang, or no pkg-config, it says which is missing and what to install, before anything else goes wrong.
	if has_c_path() {
		code, output := run(sloppy, cache, fmt.tprintf("PATH=%s/%s/bin", here, dir), dir + "/hello.slop")
		testing.expectf(t, code == 1 && strings.contains(output, "there's no `clang` on the PATH to compile the program's C with. Install clang, or set SLOPPY_CC to another C compiler, as in `SLOPPY_CC=gcc`."), "exit %d:\n%s", code, output)
		// clang alone, and no pkg-config.
		clang := ""
		for each in strings.split(os.get_env("PATH", context.temp_allocator), ":", context.temp_allocator) do if clang == "" && os.exists(fmt.tprintf("%s/clang", each)) do clang = fmt.tprintf("%s/clang", each)
		if clang == "" {
			_ = os.remove_all(dir)
			return
		}
		_ = os.symlink(clang, dir + "/bin/clang")
		code, output = run(sloppy, cache, fmt.tprintf("PATH=%s/%s/bin", here, dir), dir + "/rows.slop")
		testing.expectf(t, code == 1 && strings.contains(output, "a program with an SQLite database needs SQLite's C library, which pkg-config calls `sqlite3`, and there's no `pkg-config` to find it with") && strings.contains(output, "Install pkg-config, or pkgconf"), "exit %d:\n%s", code, output)
	}
	_ = os.remove_all(dir)
}

// A standard library's name with no import says to import it, though other libraries have something called that too, as `http` has `json`.
@(test)
a_library_not_imported_says_to_import_it :: proc(t: ^testing.T) {
	dir :: "build/import_hint"
	_ = os.make_directory_all(dir)
	testing.expect(t, os.write_entire_file(dir + "/a.slop", "type U = { a: int }\n\nfn main() {\n  print(json.encode(U { a: 1 }))\n  print(\"${time.now()}\")\n}\n") == nil)
	code, output := sloppy_in(dir, "check", "a.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "`json` is a standard library, which this file doesn't import. Write `import std/json` at the top.") && strings.contains(output, "Write `import std/time` at the top."), "exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
}

// A package's examples make `Bytes` from text the way `sloppy doc Bytes` says, with `toBytes()`.
@(test)
package_examples_make_bytes_as_bytes_says :: proc(t: ^testing.T) {
	for name in ([]string{"binary", "tar", "zip", "zstd"}) {
		code, output := sloppy_in(".", "doc", name)
		testing.expectf(t, code == 0 && strings.contains(output, ".toBytes()") && !strings.contains(output, "Bytes(\""), "sloppy doc %s. exit %d:\n%s", name, code, output)
	}
}

// A library's page starts with an example, which readers copy. Whatever in it needs an import has one there: a name the prelude keeps behind
// a library's import, as `Atom` or `fs`, and another library used by its name, as `json.encode`. An example can still be a fragment.
@(test)
library_examples_import_what_they_use :: proc(t: ^testing.T) {
	checked := 0
	for lib in LIBRARIES {
		text := lib.name == "sql" ? PRELUDE_SQL : lib.slop
		if text == "" || lib.shown_as != "" do continue
		// The comment at the top, and the lines in it that are indented past its one space.
		sample := strings.builder_make(context.temp_allocator)
		first_ends := -1
		rest := text
		fenced := false
		for line in strings.split_lines_iterator(&rest) {
			trimmed := strings.trim_space(line)
			if !strings.has_prefix(trimmed, "//") do break
			if strings.has_prefix(trimmed, "// ```") {
				// A fence's end is an example's end.
				if fenced && first_ends < 0 do first_ends = strings.builder_len(sample)
				fenced = !fenced
			} else if fenced {
				fmt.sbprintln(&sample, strings.trim_prefix(trimmed[2:], " "))
			} else if strings.has_prefix(trimmed, "//  ") {
				fmt.sbprintln(&sample, trimmed[3:])
			} else if trimmed != "//" && strings.builder_len(sample) > 0 && first_ends < 0 {
				first_ends = strings.builder_len(sample)
			}
		}
		example := strings.to_string(sample)
		if strings.trim_space(example) == "" do continue
		checked += 1
		// The first example, where it's a whole program, compiles as it stands. Most leave out the types they use, as `User`.
		first := example[:first_ends < 0 ? len(example) : first_ends]
		if slice.contains([]string{"cache", "gooey", "otel", "resilience"}, lib.name) {
			arena: virtual.Arena
			testing.expect(t, virtual.arena_init_growing(&arena) == nil)
			defer virtual.arena_destroy(&arena)
			context.allocator = virtual.arena_allocator(&arena)
			whole := new(Source_File)
			whole.path = fmt.aprintf("<%s's example>", lib.name)
			whole.text = first
			check_program(whole)
			for source in files_with_errors(whole) {
				testing.expectf(t, false, "`sloppy doc %s`'s example doesn't compile:\n%s", lib.name, format_diagnostics(source))
			}
		}
		// What its imports give: libraries by the name they're used under, and names each lists, or all of a library's with `.*`.
		given := make(map[string]bool, context.temp_allocator)
		listed := make(map[string]bool, context.temp_allocator)
		starred := make(map[string]bool, context.temp_allocator)
		lines := example
		for line in strings.split_lines_iterator(&lines) {
			trimmed := strings.trim_space(line)
			if !strings.has_prefix(trimmed, "import ") do continue
			path := strings.fields(trimmed[len("import "):], context.temp_allocator)[0]
			path = strings.trim_prefix(path, STD)
			if strings.has_suffix(path, ".*") {
				path = path[:len(path) - 2]
				starred[path] = true
			}
			given[path] = true
			if at := strings.index(trimmed, " as "); at >= 0 do given[strings.fields(trimmed[at + 4:], context.temp_allocator)[0]] = true
			if open := strings.index_byte(trimmed, '{'); open >= 0 {
				for name in strings.split(strings.trim(trimmed[open:], "{} "), ",", context.temp_allocator) do listed[strings.trim_space(name)] = true
			}
		}
		file := new(Source_File, context.temp_allocator)
		file.text = example
		tokens := tokenize(file, example)
		for tok, i in tokens {
			if tok.kind != .Ident || (i > 0 && (tokens[i - 1].kind == .Dot || tokens[i - 1].kind == .Question_Dot)) do continue
			// A field's name in a record, as `{ env: ... }`, is no use of a name.
			if i + 1 < len(tokens) && tokens[i + 1].kind == .Colon do continue
			dotted := i + 1 < len(tokens) && tokens[i + 1].kind == .Dot
			from := prelude_library(tok.text)
			if from != "" && (from != tok.text || dotted) {
				ok := from == tok.text ? given[from] : (listed[tok.text] || starred[from])
				testing.expectf(t, ok, "`sloppy doc %s`'s example uses `%s` with no import for it: `import std/%s%s`", lib.name, tok.text, from, from == tok.text ? "" : fmt.tprintf(" {{ %s }}", tok.text))
			} else if dotted && find_library(tok.text) != nil && !given[tok.text] {
				testing.expectf(t, false, "`sloppy doc %s`'s example uses `%s.` with no `import std/%s`", lib.name, tok.text, tok.text)
			}
		}
	}
	testing.expectf(t, checked > 30, "only %d libraries have an example", checked)
}
