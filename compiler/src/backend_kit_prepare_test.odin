#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// Preparing a package's C reads what an object defines and needs itself, with no binutils. It's what `nm` says, checked here where there is one.
@(test)
preparing_reads_symbols_as_nm_does :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux || ODIN_ARCH != .amd64 do return
	if kit_find_program("clang") == "" || kit_find_program("nm") == "" do return
	dir :: "build/kit-elf-test"
	_ = os.remove_all(dir)
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)
	source :: "#include <string.h>\n" +
	          "int counter; static int hidden(void) { return counter; } int twice(int x) { return hidden() + 2 * x; }\n" +
	          "__attribute__((weak)) int maybe(void) { return 1; } extern int elsewhere(void); __attribute__((weak)) extern int optional(void);\n" +
	          "int calls(const char *s) { return elsewhere() + (optional ? optional() : 0) + (int)strlen(s); } const char *name = \"x\";\n"
	testing.expect(t, os.write_entire_file(dir + "/a.c", source) == nil)
	run := run_child({"clang", "-O2", "-ffunction-sections", "-fdata-sections", "-c", dir + "/a.c", "-o", dir + "/a.o"}, capture = true)
	if !testing.expectf(t, run.code == 0, "clang: %s", string(run.stderr)) do return
	nm_says :: proc(args: []string) -> (rows: []string) {
		out := make([dynamic]string)
		run := run_child(args, capture = true)
		for line in strings.split_lines(string(run.stdout)) {
			words := strings.fields(line)
			if len(words) < 2 do continue
			name, _, _ := strings.partition(words[0], "@")
			switch words[1] {
			case "U", "w", "v": append(&out, fmt.aprintf("needs\t%s", name))
			case "W", "V": append(&out, fmt.aprintf("weak\t%s", name))
			case "T", "D", "B", "R", "i", "A": append(&out, fmt.aprintf("defines\t%s", name))
			}
		}
		// A versioned name is listed once for each version.
		slice.sort(out[:])
		return slice.unique(out[:])
	}
	system := make(map[string]bool)
	system["strlen"] = true
	rows, why := kit_object_facts(dir + "/a.o", system)
	testing.expect_value(t, why, "")
	wanted := nm_says({"nm", "-P", dir + "/a.o"})
	for &row in wanted do if row == "needs\tstrlen" do row = "system\tstrlen"
	slice.sort(rows)
	slice.sort(wanted)
	testing.expectf(t, slice.equal(rows, wanted), "an object: read %v, nm says %v", rows, wanted)
	// A shared library's dynamic symbols, as the C library's are read.
	libc_name := path_exists("/etc/alpine-release") ? "libc.so" : "libc.so.6"
	libc := strings.trim_space(string(run_child({"clang", fmt.tprintf("-print-file-name=%s", libc_name)}, capture = true).stdout))
	found: map[string]bool
	testing.expect(t, kit_each_name(libc, &found, proc(found: ^map[string]bool, name: string, defined: bool) -> bool {
		if defined do found[strings.clone(name)] = true
		return false
	}))
	defined := nm_says({"nm", "-D", "-P", "--defined-only", libc})
	missing := 0
	for row in defined do missing += row[strings.index_byte(row, '\t') + 1:] in found ? 0 : 1
	testing.expectf(t, len(defined) > 1000 && missing == 0 && len(found) >= len(defined), "%s: read %d names, nm says %d, and %d of those weren't read", libc, len(found), len(defined), missing)
}

// Why an object is in a program that names nothing in it, which is asked of each as it's compiled for a sanitizer too: clang gives those one of their own.
@(test)
what_runs_by_itself_is_seen_in_its_object :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux do return
	if kit_find_program("clang") == "" do return
	dir :: "build/kit-stays-test"
	_ = os.remove_all(dir)
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)
	system := make(map[string]bool)
	system["malloc"] = true
	for one in ([]struct {source, stays: string} {
		{"int n = 3; static const char *const names[] = {\"a\", \"b\"}; const char *name(int i) { return names[i] + n; }", ""},
		// One that only sets what it has is no constructor by then, as the C compiler runs it.
		{"int n; __attribute__((constructor)) static void start(void) { n = 3; }", ""},
		{"int n; int from(void); __attribute__((constructor)) static void start(void) { n = from(); }", "which runs by itself"},
		{"int n; int from(void); __attribute__((constructor(101))) static void early(void) { n = from(); }", "which runs by itself"},
		{"int n; int from(void); __attribute__((destructor)) static void stop(void) { n = from(); }", "which runs by itself"},
		{"__attribute__((section(\"commands\"))) int command = 1;", "it has commands, which the linker keeps"},
		{"__asm__(\".pushsection .data.kept,\\\"awR\\\",@progbits; .long 7; .popsection\"); int n;", "it has .data.kept, which the linker keeps"},
		{"__asm__(\".pushsection .note.owner,\\\"a\\\",@note; .long 2, 0, 7; .ascii \\\"me\\0\\0\\\"; .popsection\"); int n;", "it has .note.owner, which the linker keeps"},
		{"void *malloc(unsigned long n) { return 0; }", "it defines `malloc`, which the C library has"},
	}) {
		testing.expect(t, os.write_entire_file(dir + "/a.c", one.source) == nil)
		for sanitizer in ([]string{"", "-fsanitize=address,undefined", "-fsanitize=thread"}) {
			command := []string{"clang", "-O2", "-ffunction-sections", "-fdata-sections", "-c", dir + "/a.c", "-o", dir + "/a.o", sanitizer}
			run := run_child(sanitizer == "" ? command[:len(command) - 1] : command, capture = true)
			if !testing.expectf(t, run.code == 0, "clang: %s", string(run.stderr)) do continue
			rows, why := kit_object_facts(dir + "/a.o", system)
			testing.expect_value(t, why, "")
			stays := len(rows) > 0 && strings.has_prefix(rows[0], "stays\t") ? rows[0][len("stays\t"):] : ""
			testing.expectf(t, (stays == "") == (one.stays == "") && strings.contains(stays, one.stays), "%q %s: %q", one.source, sanitizer, stays)
		}
	}
}
