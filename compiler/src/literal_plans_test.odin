#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
literal_commands :: proc(t: ^testing.T) {
	dir :: "build/literal_commands"
	write_program(t, dir, {
		{"sloppy.scoop", load_file("tests/literals/sloppy.scoop").text},
		{"sh/command.slop", load_file("tests/literals/sh/command.slop").text},
		{"sh/check.slop", load_file("tests/literals/sh/check.slop").text},
		{"main.slop", load_file("tests/literals/commands/main.slop").text},
	})
	defer os.remove_all(dir)
	code, out := sloppy_in(dir, "test", "--sanitize", ".")
	testing.expectf(t, code == 0 && strings.contains(out, "4 passed"), "arguments and processes: %s", out)
	if code != 0 do return
	cases := [][2]string{
		{`(name)`, "program's name literally"},
		{` { ${name} file }`, "program's name literally"},
		{` { pre${name} }`, "program's name literally"},
		{` { }`, "write one program"},
		{` { cd dir }`, "pass `cwd:`"},
		{` { export PATH }`, "shell builtin"},
		{` { cat $HOME }`, "env.get"},
		{` { cat $(pwd) }`, "substitution"},
		{" { cat `pwd` }", "substitution"},
		{` { cat * }`, "only one program"},
		{` { cat > out }`, "only one program"},
		{` { true && false }`, "only one program"},
		{` { true || false }`, "only one program"},
		{` { cat | cat }`, "only one program"},
		{` { cat ${maybe} }`, "an optional"},
		{` { cat --file=${files} }`, "a list can't be joined"},
		{` { cat ${files}x }`, "a list can't be joined"},
		{` { cat ${files}${name} }`, "a list can't be joined"},
		{` { cat ${[1]} }`, "only a `List<string>`"},
		{` { cat ${sh.value(name)}${name} }`, "`sh.value` needs a whole argument"},
		{`("cat 'oops")`, "close this quote"},
		{`("cat \0")`, "NUL can't be in an argument"},
	}
	program := strings.builder_make()
	strings.write_string(&program, `import sh
fn bad(name: string, maybe: string?, files: List<string>) {
`)
	for pair in cases do fmt.sbprintf(&program, "  let _ = sh.run%s\n", pair[0])
	strings.write_string(&program, "}\nfn main() {}\n")
	write_atomic(dir + "/main.slop", strings.to_string(program))
	code, out = sloppy_in(dir, "check", "--machine", ".")
	testing.expectf(t, code == 1 && strings.count(out, "error\t") == len(cases), "bad commands: %s", out)
	lines := strings.split_lines(out)
	for pair, i in cases {
		found := false
		for line in lines {
			if strings.contains(line, fmt.tprintf("main.slop\t%d\t", i+3)) && strings.contains(line, pair[1]) do found = true
		}
		testing.expectf(t, found, "%s: missing %s", pair[0], pair[1])
	}
}

// Run the same programs and expectations through the library, including the
// skipped/repeated render trace and both specializations of the generic wrapper.
@(test)
literal_html :: proc(t: ^testing.T) {
	dir :: "build/literal_html"
	path :: dir + "/library_html.slop"
	write_program(t, dir, {{"sloppy.scoop", "source: \".\"\n"}})
	defer os.remove_all(dir)
	adapt :: proc(path: string) -> string {
		s := load_file(path).text
		for pair in ([][2]string{
			{"{ fragment, Html }", "{ checked, Html }"},
			{"fragment(", "checked("}, {"html.fragment {", "html.checked {"},
			{"HtmlTemplate", "build.Lazy<html.Fragment>"}, {"${body.text()}", "${html.checked(body).html}"},
			{"http.page(", "page("},
		}) {
			s, _ = strings.replace_all(s, pair[0], pair[1])
		}
		if strings.contains(s, "import std/http") do s = strings.concatenate({s, "\nfn page(body: build.Lazy<html.Fragment>): http.Response { return http.rawHtml(html.checked(body).html) }\n"})
		return strings.concatenate({"import std/build\n", s})
	}
	for name in ([]string{"html_fragments", "html_template_passed_on", "literal_blocks"}) {
		write_atomic(path, adapt(fmt.tprintf("tests/run/%s.slop", name)))
		run_with_expectations(t, path)
	}
	// An ordinary type error prevents sending the batch, so check those
	// separately from the placement and type errors returned by the provider.
	source := adapt("tests/err/html_fragments.slop")
	for early in ([]bool{false, true}) {
		lines := strings.split_lines(source)
		for &line in lines {
			if !strings.contains(line, "// error: ") do continue
			if early != (strings.contains(line, "try wrong()") || strings.contains(line, "x.contains")) do line = ""
		}
		write_atomic(path, strings.join(lines, "\n"))
		code, out := sloppy_in(dir, "check", "--machine", "library_html.slop")
		testing.expectf(t, code == 1, "mistakes: %s", out)
		count := 0
		for line, i in lines {
			_, _, want := strings.partition(line, "// error: ")
			if want == "" do continue
			count += 1
			ok := false
			for message in strings.split_lines(out) {
				if strings.contains(message, fmt.tprintf("library_html.slop\t%d\t", i+1)) && strings.contains(message, want) do ok = true
			}
			testing.expectf(t, ok, "line %d: missing %s", i+1, want)
		}
		testing.expectf(t, strings.count(out, "error\t") == count, "expected %d errors:\n%s", count, out)
	}
	write_atomic(path, `import std/build
import std/html
fn keep(x: build.Lazy<html.Fragment>): build.Lazy<html.Fragment> { return x }
fn capture(x: build.Lazy<html.Fragment>): fn(): html.Html { return () => html.checked(x) }
fn main() {}
`)
	code, out := sloppy_in(dir, "check", "--machine", "library_html.slop")
	testing.expectf(t, code == 1 && strings.count(out, "can't be kept, captured") == 2, "escaping lazy argument: %s", out)
	write_atomic(path, `import std/build
import std/html
fn main() {
  let x = "alert(1)"
  let _ = html.checked { <script></scripture>${x}</script> }
  let _ = html.checked { <a on${html.raw("")}click="${x}"> }
}
`)
	code, out = sloppy_in(dir, "check", "--machine", "library_html.slop")
	testing.expectf(t, code == 1 && strings.contains(out, "read as code") && strings.contains(out, "holds code"), "still inside code: %s", out)
}

@(test)
literal_answers_follow_files :: proc(t: ^testing.T) {
	dir :: "build/literal_reads"
	write_program(t, dir, {{"sloppy.scoop", "source: \".\"\n"}, {"example/code.slop", `import std/build
import std/fs

pub opaque type Checked = { text: string }
pub fn show(x: Checked): string { return x.text }
pub fn begin(s: string): string { return s }
pub fn finish(s: string): string { return s }
pub fn Checked.check(x: build.Literal): Result<build.Plan, build.Problems> {
  let text = x.pieces[0]
  if text == "watched" && fs.readText("blocked").isOk() {
    let p = build.LiteralProblem { kind: "piece", index: 0, start: 0, end: 7, message: "no longer allowed" }
    return Err(build.Problems { items: [p] })
  }
  return Ok(build.Plan { begin: "begin", text, steps: [], finish: "finish" })
}
`}})
	defer os.remove_all(dir)
	root, _ := absolute_path(dir)
	env := []string{fmt.aprintf("XDG_CACHE_HOME=%s/cache", root)}
	// The first site reads a file. Replacing just the second mustn't lose
	// that dependency. Equal requests still have distinct source locations.
	for text in ([]string{"first", "second", "third"}) {
		write_atomic(dir + "/main.slop", fmt.aprintf(`import example
fn main() {{
  print(example.show {{ watched }})
  print(example.show {{ %s }})
  print(example.show {{ watched }})
}}
`, text))
		code, out := sloppy_with_env(dir, env, "check", ".")
		testing.expectf(t, code == 0, "before blocking: %s", out)
		if code != 0 do return
	}
	write_atomic(dir + "/blocked", "yes")
	for _ in 0 ..< 2 {
		code, out := sloppy_with_env(dir, env, "check", "--machine", ".")
		testing.expectf(t, code == 1 && strings.count(out, "no longer allowed") == 2 && strings.contains(out, "\t3\t") && strings.contains(out, "\t5\t"), "both sites: %s", out)
	}
	os.remove(dir + "/blocked")
	code, out := sloppy_with_env(dir, env, "check", ".")
	testing.expectf(t, code == 0, "unblocked: %s", out)
	runners, _ := read_directory(dir + "/cache/sloppy/mapper")
	testing.expect(t, len(runners) == 1)
	for runner in runners {
		files, _ := read_directory(runner.fullpath)
		testing.expectf(t, len(files) == 4, "only the runner, its source, one snapshot and the directory's lock: %v", files)
	}
}

@(test)
literal_plan_calls :: proc(t: ^testing.T) {
	dir :: "build/literal_calls"
	provider :: `import std/build
import std/html { Html }

pub opaque type Checked = { data: Data }
pub type Data = { text: string }
pub fn show(x: Checked): string { return x.data.text }
pub fn begin(text: string): string { return text }
pub fn add(s: string, label: string, n: int): string {
  print("step ${n}")
  return "${s}${label}${n}"
}
pub fn finish(s: string): Data { return Data { text: s } }
pub fn text(s: string, label: string, value: string): string { return "text:${value}" }
pub fn markup(s: string, label: string, value: Html): string { return "markup:${value.html}" }

pub fn Checked.check(x: build.Literal): Result<build.Plan, build.Problems> {
  let key = x.pieces[0]
  if key == "interpolate" { return Ok(build.Plan.interpolation(["begin"])) }
  if key == "pieces" { return Ok(build.Plan.interpolation(["begin"], pieces: ["short"])) }
  if x.pieces == ["", ""] && x.holes.length == 1 {
    let helper = if x.definitions[x.holes[0]].owner == "std/html" { "markup" } else { "text" }
    let step = build.Step { helper, text: "", hole: 0 }
    return Ok(build.Plan { begin: "begin", text: "", steps: [step], finish: "finish" })
  }
  let a = build.Step { helper: "add", text: "a", hole: 0 }
  let b = build.Step { helper: "add", text: "b", hole: 1 }
  let steps = match key {
    "drop" => [a]
    "repeat" => [a, a]
    "range" => [a, b with { hole: 2 }]
    "other" => [a, b with { helper: "outside" }]
    _ => [b, a]
  }
  let end = if key == "wrong" { "begin" } else { "finish" }
  return Ok(build.Plan { begin: "begin", text: key, steps, finish: end })
}
`
	app :: `import example
import std/html
fn value(n: int): int { print("eval ${n}"); return n }
fn wrap<T>(value: T): string { return example.show { ${value} } }
fn main() {
  print(example.show { ok${value(1)}${value(2)} })
  assert wrap("<br>") == "text:<br>"
  assert wrap(html.fragment("<br>")) == "markup:<br>"
  assert example.show("ok".upper()) == "text:OK"
}
`
	write_program(t, dir, {{"sloppy.scoop", "source: \".\"\n"}, {"example/code.slop", provider}, {"main.slop", app}})
	defer os.remove_all(dir)
	code, out := sloppy_in(dir, "run", "--sanitize", ".")
	testing.expectf(t, code == 0 && out == "eval 1\neval 2\nstep 2\nstep 1\nokb2a1\n", "lowering: %s", out)
	if code != 0 do return
	code, out = sloppy_in(dir, "run", "--limited", ".")
	testing.expectf(t, code == 1 && strings.contains(out, "example.Checked.check"), "no checker: %s", out)
	cases := [][2]string{
		{`"drop${1}${2}"`, "drops hole"},
		{`"repeat${1}${2}"`, "repeats hole"},
		{`"range${1}${2}"`, "outside the literal"},
		{`"other${1}${2}"`, "isn't a public helper"},
		{`"wrong${1}${2}"`, "gives `string`"},
		{`"interpolate${1}"`, "a string result"},
		{`"pieces${1}"`, "one more piece than holes"},
		{`"ok${1}${"x"}"`, "doesn't check"},
		{`"ok${1}${None}"`, "concrete type"},
		{`example.finish("unchecked")`, "needs a checked"},
		{`example.Checked { data: example.finish("") }`, "only a checked literal"},
	}
	for each in cases {
		write_atomic(dir + "/main.slop", fmt.aprintf("import example\nfn outside(s: string, label: string, n: int): string {{ return s }}\nfn main() {{ print(example.show(%s)) }}\n", each[0]))
		code, out = sloppy_in(dir, "check", ".")
		testing.expectf(t, code == 1 && strings.contains(out, each[1]), "%s: %s", each[0], out)
	}
	write_atomic(dir + "/main.slop", `import example
import std/json
fn forge(x: example.Checked): example.Checked { return x with { data: example.finish("") } }
fn main() { print(json.decode<example.Checked>("{}").isOk().toString()) }
`)
	code, out = sloppy_in(dir, "check", ".")
	testing.expectf(t, code == 1 && strings.contains(out, "`with` can't change") && strings.contains(out, "is opaque"), "unchecked construction: %s", out)
}

@(test)
literal_graphql_query :: proc(t: ^testing.T) {
	dir :: "build/literal_graphql"
	files := make([dynamic][2]string)
	paths := []string{"main.slop", "sloppy.scoop", "api/shop.slop", "api/shop.graphql", "graphql/check.slop", "graphql/schema.slop", "graphql/client.slop"}
	for path in paths {
		bytes, err := os.read_entire_file(fmt.tprintf("tests/literals/%s", path), context.allocator)
		testing.expect(t, err == nil)
		append(&files, {path, string(bytes)})
	}
	write_program(t, dir, files[:])
	defer os.remove_all(dir)
	code, out := sloppy_in(dir, "run", "--sanitize", ".")
	testing.expectf(t, code == 0 && strings.contains(out, `query($v1: ID!)`) && strings.contains(out, `"variables":{"v1":"a\"b"}`) && strings.has_suffix(out, "Tea: 5 EUR, green\n"), "request and reply: %s", out)
	if code != 0 do return
	original := files[0][1]
	// Only check the declaration and query: changing the result type can
	// separately make main's work with that result ill-typed.
	query := strings.concatenate({original[:strings.index(original, "fn reply")], "fn main() {}\n"})
	cases := [][3]string{
		{"List<string>", "List<int>", "ProductCard.tags needs string, found int"},
		{"ProductCard?", "ProductCard", "CardData.product needs an optional"},
		{"title: name", "title: unknown", "Product has no field unknown"},
		{"title: name", "title: ${id}", "expected a field after the alias"},
		{"title: name", "", "ProductCard.title isn't selected"},
		{"${id}", `${"id"}`, "needs this schema's ID!"},
		{"${id}", `"${id}"`, "needs this schema's ID!"},
		{"type Price =", `fn Price.marshal(self): string { return "" }
fn Price.unmarshal(s: string): Result<Price> { return Err(Error(s)) }
type Price: Marshal<string> =`, "ProductCard.price needs an ordinary record"},
	}
	for each in cases {
		changed, _ := strings.replace_all(query, each[0], each[1])
		write_atomic(dir + "/main.slop", changed)
		code, out = sloppy_in(dir, "check", ".")
		testing.expectf(t, code == 1 && strings.contains(out, each[2]), "%s: %s", each[2], out)
	}
	write_atomic(dir + "/main.slop", original)
	code, out = sloppy_in(dir, "check", ".")
	testing.expectf(t, code == 0, "restored source: %s", out)
	changed, _ := strings.replace_all(files[3][1], "tags: [String!]!", "tags: [Int!]!")
	write_atomic(dir + "/api/shop.graphql", changed)
	code, out = sloppy_in(dir, "check", ".")
	testing.expectf(t, code == 1 && strings.contains(out, "ProductCard.tags needs int, found string"), "schema edit: %s", out)
}

@(test)
literal_named_operation :: proc(t: ^testing.T) {
	dir :: "build/literal_named"
	files := make([dynamic][2]string)
	for path in ([]string{"sloppy.scoop", "api/shop.graphql", "graphql/client.slop", "graphql/schema.slop", "graphql/named.slop", "graphql/check.slop", "named/main.slop", "named/card.graphql"}) {
		bytes, err := os.read_entire_file(fmt.tprintf("tests/literals/%s", path), context.allocator)
		testing.expect(t, err == nil)
		append(&files, {path, string(bytes)})
	}
	write_program(t, dir, files[:])
	defer os.remove_all(dir)
	code, out := sloppy_in(dir, "run", "--sanitize", "named")
	testing.expectf(t, code == 0 && out == "Tea: 5 EUR, green\n", "named request and strict reply: %s", out)
	if code != 0 do return
	query := files[len(files)-1][1]
	for edit in ([][2]string{{"title: missing", "Product has no field missing"}, {"name", "title"}}) {
		changed, _ := strings.replace_all(query, "title: name", edit[0])
		write_atomic(dir + "/named/card.graphql", changed)
		code, out = sloppy_in(dir, "check", "named")
		testing.expectf(t, code == 1 && strings.contains(out, edit[1]), "operation edit: %s", out)
	}
	write_atomic(dir + "/named/card.graphql", query)
	code, out = sloppy_in(dir, "check", "named")
	testing.expectf(t, code == 0, "restored operation: %s", out)
}
