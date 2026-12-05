#+build !wasi
package sloppy

import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
check_manifest :: proc(t: ^testing.T, dir, manifest: string) -> (int, string) {
	write_program(t, dir, {{"sloppy.scoop", manifest}, {"src/main.slop", "fn main() {}\n"}})
	return sloppy_in(dir, "check", "src")
}

@(test)
manifest_says_where_a_project_is :: proc(t: ^testing.T) {
	dir := "build/manifest_tests"
	defer os.remove_all(dir)
	goods := []string{"", "// a note\n", "source: \"src\"\n", "name: \"a/b_c\"\n", "exports: []\n", "source: \"src\", exports: [] // beside\n", "\"source\": \"src\"\n", "test: { reports: [] }\n", "test: { reports: [.Console, .JUnit { path: \"o/j.xml\" }, .Command { run: [\"prog\", \"-x\"] }] }\n", "test: {\n  reports: [\n    .Console,\n    .JUnit { path: \"j.xml\" },\n  ]\n}\n"}
	for good in goods {
		code, output := check_manifest(t, dir, good)
		testing.expectf(t, code == 0, "%q: exit %d:\n%s", good, code, output)
	}
	bads := [][2]string {
		{"source = \"src\"\n", "a setting is written `source: value`, with a `:`"},
		{"source: 1 + 2\n", "this has to be a plain value"},
		{"source: \"${HOME}\"\n", "`${` can't go in its text"},
		{"source: 1\n", "`source` is a directory in double quotes"},
		{"deps: \"../x\"\n", "`deps` is fields in braces"},
		{"deps: [\"../x\"]\n", "`deps` is fields in braces"},
		{"deps: { x: 1 }\n", "a dependency is a directory in double quotes"},
		{"deps: { x: \"a\", x: \"b\" }\n", "this says `x` twice"},
		{"deps: { x: { tag: \"v1\" } }\n", "a dependency in braces says which `git` repository it's in"},
		{"deps: { x: { git: 1 } }\n", "`git` is text in double quotes"},
		{"deps: { x: { git: \"example.org/a\" } }\n", "it has to say how it's fetched"},
		{"deps: { x: { git: \"ext::sh\" } }\n", "`git` can't be `ext::sh`"},
		{"deps: { x: { git: \"ftp://example.org/a\" } }\n", "`ftp` isn't a way to fetch that's allowed"},
		{"deps: { x: { git: \"ssh://-oProxyCommand=x/a\" } }\n", "a host can't start with `-`"},
		{"deps: { x: { git: \"https://example.org/a b\" } }\n", "it has a space"},
		{"deps: { x: { git: \"https://example.org/a\" } }\n", "`x` has no `rev` yet"},
		{"deps: { x: { git: \"https://example.org/a\", rev: \"abc123\" } }\n", "`rev` is a whole commit SHA"},
		{"deps: { x: { git: \"https://example.org/a\", rev: \"-x\" } }\n", "`rev` is a whole commit SHA"},
		{"deps: { x: { git: \"https://example.org/a\", rev: \"0123456789ABCDEF0123456789abcdef01234567\" } }\n", "`rev` is a whole commit SHA"},
		{"deps: { x: { git: \"https://example.org/a\", rev: \"0123456789abcdef0123456789abcdef01234567\" } }\n", "`x` isn't installed"},
		{"deps: { x: { git: \"https://example.org/a\", rev: \"0123456789abcdef0123456789abcdef01234567\", path: \"../b\" } }\n", "`path` is a directory inside the repository"},
		{"deps: { x: { git: \"https://example.org/a\", rev: \"0123456789abcdef0123456789abcdef01234567\", path: \"a/.git\" } }\n", "`path` is a directory inside the repository"},
		{"deps: { x: { git: \"https://example.org/a\", tag: \"-x\" } }\n", "`-x` isn't a tag's or a branch's name"},
		{"deps: { x: { git: \"https://example.org/a\", tag: \"a\", branch: \"b\" } }\n", "this says both"},
		{"deps: { x: { git: \"https://example.org/a\", git: \"https://example.org/b\" } }\n", "this says `git` twice"},
		{"deps: { x: { git: \"https://example.org/a\", sha: \"x\" } }\n", "a git dependency can't say `sha`"},
		{"\"deps\": { \"a b\": \"x\" }\n", "a dependency can't be called `a b`"},
		{"name: 1\n", "`name` is words in double quotes"},
		{"name: \"\"\n", "`name` is words in double quotes"},
		{"name: \"a-b\"\n", "`name` is words in double quotes"},
		{"name: \"a//b\"\n", "`name` is words in double quotes"},
		{"name: \"a\"\nname: \"b\"\n", "this says `name` twice"},
		{"exports: \"a\"\n", "`exports` is a list of packages"},
		{"exports: [1]\n", "`exports` is a list of packages"},
		{"exports: [\"../a\"]\n", "`exports` is a list of packages"},
		{"exports: [\"/a\"]\n", "`exports` is a list of packages"},
		{"exports: [\"a/\"]\n", "`exports` is a list of packages"},
		{"exports: []\nexports: []\n", "this says `exports` twice"},
		{"nonsense: 1\n", "a `sloppy.scoop` can't say `nonsense`"},
		{"source: \"src\"\nsource: \"src\"\n", "this says `source` twice"},
		{"deps: { a: \"b\" }\ndeps: { a: \"b\" }\n", "this says `deps` twice"},
		{"source: \"src\" exports: []\n", "on a line of its own"},
		{"# a note\n", "error"},
		{"bad: { a: f() }\n", "this has to be a plain value"},
		{"test: 1\n", "`test` is fields in braces"},
		{"test: { nope: 1 }\n", "`test` can't say `nope`"},
		{"test: { reports: 1 }\n", "`reports` is a list"},
		{"test: { reports: [1] }\n", "this isn't a report"},
		{"test: { reports: [.Tap] }\n", "this isn't a report"},
		{"test: { reports: [.JUnit { file: \"x\" }] }\n", "this isn't a report"},
		{"test: { reports: [.JUnit { path: 1 }] }\n", "a JUnit report's `path` is a file"},
		{"test: { reports: [.Command { run: [] }] }\n", "a command's `run` is a list"},
		{"test: { reports: [.Command { run: \"sh\" }] }\n", "a command's `run` is a list"},
		{"test: { reports: [] }\ntest: { reports: [] }\n", "this says `test` twice"},
	}
	for bad in bads {
		code, output := check_manifest(t, dir, bad[0])
		testing.expectf(t, code == 1 && strings.contains(output, bad[1]), "%q: exit %d:\n%s", bad[0], code, output)
	}
}

// No project needs these yet, but `import std/config`'s files use the same syntax, and `fmt` reads them with this.
@(test)
data_files_are_formatted_and_stay_data :: proc(t: ^testing.T) {
	dir :: "build/manifest_format_tests"
	defer os.remove_all(dir)
	written := "// a note\nport:    1\n\"orders.http\": \"debug\"\npool: {\n      max: -40, wait: None\n}\nmode: .Prod\nstore: .Postgres { url: `a${b}` }\nhosts: [\"a\",\"b\"]\n"
	write_program(t, dir, {{"app.scoop", written}})
	code, output := sloppy_in(dir, "fmt", "app.scoop")
	testing.expectf(t, code == 0, "exit %d:\n%s", code, output)
	data, err := os.read_entire_file(dir + "/app.scoop", context.allocator)
	testing.expect(t, err == nil)
	text := string(data)
	testing.expectf(t, strings.contains(text, "port: 1\n") && strings.contains(text, "\"orders.http\": \"debug\"\n") && strings.contains(text, "[\"a\", \"b\"]"), "got:\n%s", text)
	code, output = sloppy_in(dir, "fmt", "--check", "app.scoop")
	testing.expectf(t, code == 0 && output == "", "formatting it twice: exit %d:\n%s", code, output)

	write_program(t, dir, {{"bad.scoop", "port: 1 + 2\n"}})
	code, output = sloppy_in(dir, "fmt", "bad.scoop")
	testing.expectf(t, code == 1 && strings.contains(output, "this has to be a plain value"), "exit %d:\n%s", code, output)
}
