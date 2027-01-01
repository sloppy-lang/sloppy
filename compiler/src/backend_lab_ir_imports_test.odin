#+build linux
package sloppy

import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

@(test)
lab_ir_imports_check_current_headers :: proc(t: ^testing.T) {
	dir :: "build/lab_ir_imports"
	defer os.remove_all(dir)
	include :: "#include <stdint.h>\n"
	good :: include + "int64_t native_bump(int64_t x);\n"
	write_program(t, dir, {
		{"main.slop", `extern "api.h" checked {
  fn native_bump(x: int): int
}
extern "more.h" checked {
  fn answer(): int
  fn six(a: int, b: int, c: int, d: int, e: int, f: int): int
}
link "one.a"
link "two.a"
fn main() {}
`},
		{"api.h", "#pragma once\n" + good},
		{"more.h", include + "extern int64_t answer(void);\nint64_t six(int64_t, int64_t, int64_t, int64_t, int64_t, int64_t);\n"},
		{"one.a", "!<arch>\n"}, {"two.a", "!<arch>\n"},
	})
	file := load_file(dir + "/main.slop")
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	names, built, _, err := lab_ir_imports()
	testing.expectf(t, err == "" && len(names) == 3, "%s", err)
	for d in c.user_ast.fns do if d.is_extern do testing.expect(t, names[d] == d.name)
	root, _ := absolute_path(dir)
	testing.expect(t, len(built) == 1 && built[0].pkg == c.root && slice.equal(built[0].args, []Lab_IR_Arg{{text = tprintf("%s/one.a", root), link = "one.a"}, {text = tprintf("%s/two.a", root), link = "two.a"}}))
	for header in ([]string{
		"int64_t native_bump(int64_t x);", good + "#define native_bump(x) (x)\n",
		include + "static inline int64_t native_bump(int64_t x) { return x; }",
		include + "int64_t native_bump(int64_t) asm(\"other\");",
		include + "int32_t native_bump(int64_t);", include + "int64_t native_bump(uint64_t);",
		include + "int64_t native_bump(int64_t long);", include + "int64_t native_bump(int64_t, ...);",
		include + "int64_t native_bump(int64_t,);", include + "int64_t native_bump();",
		include + "int64_t native_bump(void);", good + "\x00", good + "int64_t native_bump(int64_t);",
	}) {
		testing.expect(t, os.write_entire_file(dir + "/api.h", header) == nil)
		_, _, _, why := lab_ir_imports()
		testing.expectf(t, strings.contains(why, "main.slop:2:"), "%s: %s", header, why)
	}
	testing.expect(t, os.write_entire_file(dir + "/api.h", good) == nil)
	testing.expect(t, os.write_entire_file(dir + "/stdint.h", "typedef int int64_t;") == nil)
	_, _, _, shadow := lab_ir_imports()
	testing.expectf(t, strings.contains(shadow, "stdint.h"), "%s", shadow)
}

@(test)
lab_ir_imports_refuse_unsupported_declarations :: proc(t: ^testing.T) {
	dir :: "build/lab_ir_import_decls"
	defer os.remove_all(dir)
	for decl in ([]string{
		"", `extern "api.h" { fn bump(x: int): int }`,
		`extern "api.h" checked {}`,
		`extern "api.h" checked { fn bump(x: cuint): int }`,
		`extern "api.h" checked { fn bump(x: int): clong }`,
		`extern "api.h" checked { blocking fn bump(x: int): int }`,
		`extern "api.h" checked { type Handle }`,
		`extern "api.h" checked { const N: int }`,
		`link "bump.c"`, `link "fake.a"`,
	}) {
		link := strings.has_prefix(decl, "extern") ? "link \"one.a\"\n" : ""
		source := aprintf("%s\nfn main() {{}}\n%s", decl, link)
		write_program(t, dir, {
			{"main.slop", source}, {"api.h", "#include <stdint.h>\nint64_t bump(int64_t);\n"},
			{"one.a", "!<arch>\n"}, {"fake.a", "INPUT(other.o)"}, {"bump.c", ""},
		})
		file := load_file(dir + "/main.slop")
		check_program(file)
		testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
		_, _, _, why := lab_ir_imports()
		testing.expectf(t, decl == "" ? why == "" : strings.contains(why, "main.slop:1:"), "%s: %s", decl, why)
	}
}

@(test)
lab_ir_imports_distinguish_cint :: proc(t: ^testing.T) {
	dir :: "build/lab_ir_import_cint"
	defer os.remove_all(dir)
	head :: "#include <stdint.h>\n"
	write_program(t, dir, {
		{"main.slop", `extern "api.h" checked { fn bump(x: cint, y: int): cint }
link "one.a"
fn main() {}
`},
		{"api.h", head + "int bump(signed int x, int64_t y);\n"},
		{"one.a", "!<arch>\n"},
	})
	file := load_file(dir + "/main.slop")
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	names, _, _, err := lab_ir_imports()
	testing.expectf(t, err == "" && len(names) == 1, "%s", err)
	for item in ([]struct {header, want: string}{
		{"int64_t bump(int, int64_t);", "returns int64_t; expected int"},
		{"int bump(int64_t, int64_t);", "argument 1 is int64_t; expected int"},
		{"int bump(int, int);", "argument 2 is int; expected int64_t"},
		{"int bump(unsigned int, int64_t);", "expected #include <stdint.h>"},
	}) {
		testing.expect(t, os.write_entire_file(dir + "/api.h", tprintf("%s%s", head, item.header)) == nil)
		_, _, _, why := lab_ir_imports()
		testing.expectf(t, strings.contains(why, item.want), "%s -> %s", item.header, why)
	}
}

// A package other than the root links what's built already as the root does: a missing one is the package's mistake.
@(test)
lab_ir_imports_take_dependency_links :: proc(t: ^testing.T) {
	dir :: "build/lab_ir_import_package"
	defer os.remove_all(dir)
	write_program(t, dir, {
		{"sloppy.scoop", "source: \".\"\n"},
		{"main.slop", "import helper\nfn main() { helper.run() }\n"},
		{"helper/lib.slop", "link \"lib.a\"\nlink \"z\"\npub fn run() {}\n"},
	})
	file := load_file(dir + "/main.slop")
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	_, _, _, why := lab_ir_imports()
	testing.expectf(t, strings.contains(why, "lib.slop:1:") && strings.contains(why, "no such file"), "%s", why)
	testing.expect(t, os.write_entire_file(dir + "/helper/lib.a", "!<arch>\n") == nil)
	_, built, _, err := lab_ir_imports()
	root, _ := absolute_path(dir)
	testing.expectf(t, err == "" && len(built) == 1 && built[0].pkg != c.root && slice.equal(built[0].args, []Lab_IR_Arg{{text = tprintf("%s/helper/lib.a", root), link = "lib.a"}, {text = "-lz", link = "z"}}), "%s %v", err, built)
}

@(test)
lab_ir_imports_check_void_and_nullable_results :: proc(t: ^testing.T) {
	dir :: "build/lab_ir_import_void"
	defer os.remove_all(dir)
	write_program(t, dir, {
		{"main.slop", `extern "api.h" checked {
  fn native_clear(x: int)
  fn native_clear_explicit(x: int): void
  fn native_maybe(x: int): string?
  fn native_text(x: string): string
}
link "one.a"
fn main() {}
`},
		{"api.h", "#pragma once\n#include <stdint.h>\nvoid native_clear(int64_t x);\nvoid native_clear_explicit(int64_t x);\nconst char *native_maybe(int64_t x);\nconst char *native_text(const char *x);\n"},
		{"one.a", "!<arch>\n"},
	})
	file := load_file(dir + "/main.slop")
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	names, _, _, err := lab_ir_imports()
	testing.expectf(t, err == "" && len(names) == 4, "%s", err)
	for d in c.user_ast.fns do if d.is_extern do testing.expect(t, names[d] == d.name)
	head :: "#pragma once\n#include <stdint.h>\n"
	ok_clear :: "void native_clear(int64_t x);\n"
	ok_explicit :: "void native_clear_explicit(int64_t x);\n"
	ok_maybe :: "const char *native_maybe(int64_t x);\n"
	ok_text :: "const char *native_text(const char *x);\n"
	bad :: []struct {header, want: string}{
		{head + "int64_t native_clear(int64_t x);\n" + ok_explicit + ok_maybe + ok_text, "returns int64_t; expected void"},
		{head + ok_clear + "const char *native_clear_explicit(int64_t x);\n" + ok_maybe + ok_text, "returns const char *; expected void"},
		{head + ok_clear + ok_explicit + "void native_maybe(int64_t x);\n" + ok_text, "returns void; expected const char *"},
		{head + ok_clear + ok_explicit + ok_maybe + "int64_t native_text(const char *x);\n", "returns int64_t; expected const char *"},
		{head + ok_clear + ok_explicit + ok_maybe + "const char *native_text(char *x);\n", "expected #include <stdint.h>"},
		{head + "void *native_clear(int64_t x);\n" + ok_explicit + ok_maybe + ok_text, "expected #include <stdint.h>"},
		{head + "void native_clear(int64_t x, void);\n" + ok_explicit + ok_maybe + ok_text, "expected #include <stdint.h>"},
		{head + "void native_clear();\n" + ok_explicit + ok_maybe + ok_text, "expected #include <stdint.h>"},
	}
	for item in bad {
		testing.expect(t, os.write_entire_file(dir + "/api.h", item.header) == nil)
		_, _, _, why := lab_ir_imports()
		testing.expectf(t, strings.contains(why, item.want), "%s -> %s", item.header, why)
	}
	testing.expect(t, os.write_entire_file(dir + "/api.h", head + ok_clear + ok_explicit + ok_maybe + ok_text) == nil)
}
