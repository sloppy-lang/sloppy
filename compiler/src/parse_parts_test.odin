#+build !wasi
package sloppy

import "core:fmt"
import "core:strings"
import "core:testing"

// A package's files read at once make the tree they make in turn, and what's wrong in them is said the same way.
@(test)
files_read_at_once_make_one_tree :: proc(t: ^testing.T) {
	bump: Bump
	context.allocator = bump_allocator(&bump)
	context.temp_allocator = context.allocator
	old := parse_parts_from
	defer parse_parts_from = old
	read := proc(texts: []string, at_once: bool) -> (^Source_File, ^File_AST) {
		paths := make([]string, len(texts))
		for &path, i in paths do path = fmt.aprintf("f%d.slop", i)
		file := join_files("pkg", paths, texts)
		parse_parts_from = at_once ? 0 : max(int)
		return file, parse_file(file)
	}
	good := []string{
		"link \"m\"\nextern \"a.h\" {\n}\nfn one(db: Db) { db.sql { select 1 }\n db.sql { select 2 } }\n",
		"link \"m\"\nlink \"z\"\nextern \"a.h\" {\n}\nfn two(db: Db) { db.sql { select ${\"x\"} } }\ntype T = { a: int }\n",
		"",
		"// Adds.\n// ```slop\n// assert three() == 3\n// ```\nfn three(): int { return 3 }\ntest \"it\" { assert \"a${\"b${1}\"}\" == \"ab1\" }\n",
		"let k = 4\nfn four(db: Db) { db.sql { select 4 } }\ninterface I { fn f(self) }\nimport std/json\n",
	}
	a_file, a := read(good, false)
	b_file, b := read(good, true)
	testing.expectf(t, len(a_file.diagnostics) == 0, "%s", format_diagnostics(a_file))
	testing.expect(t, parse_parts(join_files("pkg", {"a", "b"}, {"fn a() {}\n", "fn b() {}\n"})) != nil)
	describe := proc(file: ^Source_File, ast: ^File_AST) -> string {
		out := strings.builder_make()
		for f in ast.fns do fmt.sbprintln(&out, "fn", f.name, f.pos, f.end)
		for d in ast.types do fmt.sbprintln(&out, "type", d.name, d.pos)
		for d in ast.interfaces do fmt.sbprintln(&out, "interface", d.name, d.pos)
		for d in ast.tests do fmt.sbprintln(&out, "test", d.name, d.pos)
		for d in ast.consts do fmt.sbprintln(&out, "let", d.name, d.pos)
		for d in ast.imports do fmt.sbprintln(&out, "import", d.pos)
		for d in ast.links do fmt.sbprintln(&out, "link", d.path, d.pos)
		for q in ast.sql.queries do fmt.sbprintln(&out, "query", q.id, q.text, q.pos, q.call.v.(Call).callee.v.(Ident).name)
		fmt.sbprintln(&out, ast.includes, file.samples)
		return strings.to_string(out)
	}
	testing.expectf(t, describe(a_file, a) == describe(b_file, b), "in turn:\n%s\nat once:\n%s", describe(a_file, a), describe(b_file, b))
	testing.expect(t, len(b.sql.queries) == 4 && len(b.links) == 2 && len(b.includes) == 1 && len(b_file.samples) == 1)

	bad := []string{"fn one( {\n", "fn ok() {}\n", "let = 3\n\"never closed\n"}
	c_file, c := read(bad, false)
	d_file, d := read(bad, true)
	testing.expect(t, len(c_file.diagnostics) > 1)
	testing.expectf(t, format_diagnostics(c_file) == format_diagnostics(d_file), "in turn:\n%s\nat once:\n%s", format_diagnostics(c_file), format_diagnostics(d_file))
	testing.expectf(t, describe(c_file, c) == describe(d_file, d), "in turn:\n%s\nat once:\n%s", describe(c_file, c), describe(d_file, d))
	// What's half written is what an editor has most of the time, so it isn't read twice.
	testing.expect(t, parse_parts(join_files("pkg", {"a", "b"}, {"fn a( {\n", "fn b() {}\n"})) != nil)

	// The rest isn't read after one that's too deep, so it's said to be, and nothing of the files after it.
	deep := strings.concatenate({"fn a() { let x = ", strings.repeat("(", 300), "1 }\n"})
	e_file, _ := read({deep, "let = 3\n"}, false)
	f_file, _ := read({deep, "let = 3\n"}, true)
	testing.expect(t, e_file.gave_up && f_file.gave_up && len(e_file.diagnostics) == 1)
	testing.expectf(t, format_diagnostics(e_file) == format_diagnostics(f_file), "in turn:\n%s\nat once:\n%s", format_diagnostics(e_file), format_diagnostics(f_file))
}
