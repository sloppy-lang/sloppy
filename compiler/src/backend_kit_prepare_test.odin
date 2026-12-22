#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// Preparing a package's C reads an object's symbols and writes its archive itself, with no binutils: what it reads is what `nm` says, and the
// archive is the one `ar rcsD` writes. Checked here against them, where they are.
@(test)
preparing_reads_symbols_and_archives_as_binutils_do :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux || ODIN_ARCH != .amd64 do return
	if kit_find_program("clang") == "" || kit_find_program("nm") == "" || kit_find_program("ar") == "" do return
	dir :: "build/kit-elf-test"
	_ = os.remove_all(dir)
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)
	source :: "int counter; static int hidden(void) { return counter; } int twice(int x) { return hidden() + 2 * x; }\n" +
	          "__attribute__((weak)) int maybe(void) { return 1; } extern int elsewhere(void); __attribute__((weak)) extern int optional(void);\n" +
	          "int calls(void) { return elsewhere() + (optional ? optional() : 0); } const char *name = \"x\";\n"
	testing.expect(t, os.write_entire_file(dir + "/a.c", source) == nil)
	run := run_child({"clang", "-O2", "-ffunction-sections", "-fdata-sections", "-c", dir + "/a.c", "-o", dir + "/a.o"}, capture = true)
	if !testing.expectf(t, run.code == 0, "clang: %s", string(run.stderr)) do return
	nm_says :: proc(args: []string) -> (defined, undefined: [dynamic]string) {
		run := run_child(args, capture = true)
		for line in strings.split_lines(string(run.stdout)) {
			words := strings.fields(line)
			if len(words) < 2 do continue
			name, _, _ := strings.partition(words[0], "@")
			switch words[1] {
			case "T", "W", "i": append(&defined, name)
			case "U": append(&undefined, name)
			}
		}
		// A versioned name is listed once for each version.
		slice.sort(defined[:])
		slice.sort(undefined[:])
		defined_unique := slice.unique(defined[:])
		undefined_unique := slice.unique(undefined[:])
		resize(&defined, len(defined_unique))
		resize(&undefined, len(undefined_unique))
		return
	}
	read_back :: proc(path: string, shared: bool) -> (defined, undefined: [dynamic]string, why: string) {
		d, u: map[string]bool
		why = kit_elf_symbols(path, shared, &d, &u)
		for k in d do append(&defined, k)
		for k in u do append(&undefined, k)
		slice.sort(defined[:])
		slice.sort(undefined[:])
		return
	}
	want_d, want_u := nm_says({"nm", "-P", dir + "/a.o"})
	got_d, got_u, why := read_back(dir + "/a.o", false)
	testing.expect_value(t, why, "")
	testing.expectf(t, slice.equal(got_d[:], want_d[:]) && slice.equal(got_u[:], want_u[:]), "an object: read %v %v, nm says %v %v", got_d, got_u, want_d, want_u)
	// A shared library's dynamic symbols, as preparing a system header reads the C library's.
	libc_name := path_exists("/etc/alpine-release") ? "libc.so" : "libc.so.6"
	libc := strings.trim_space(string(run_child({"clang", fmt.tprintf("-print-file-name=%s", libc_name)}, capture = true).stdout))
	want_d, _ = nm_says({"nm", "-D", "-P", "--defined-only", libc})
	got_d, _, why = read_back(libc, true)
	testing.expect_value(t, why, "")
	testing.expectf(t, len(want_d) > 1000 && slice.equal(got_d[:], want_d[:]), "%s: read %d functions, nm says %d", libc, len(got_d), len(want_d))
	// The archive, byte for byte.
	ar := run_child({"ar", "rcsD", dir + "/by-ar.a", dir + "/a.o"}, capture = true)
	testing.expect(t, ar.code == 0)
	// As kit_archive_add makes one: the object, and the symbols it defines in its table's order.
	object, _ := os.read_entire_file(dir + "/a.o", context.allocator)
	d, u: map[string]bool
	listed: [dynamic]string
	testing.expect_value(t, kit_elf_symbols(dir + "/a.o", false, &d, &u, &listed), "")
	ours := kit_archive({{name = "a.o", bytes = object, symbols = listed[:]}})
	theirs, _ := os.read_entire_file(dir + "/by-ar.a", context.allocator)
	testing.expect(t, len(theirs) > 0 && slice.equal(ours, theirs), "the archive is the one `ar rcsD` writes")
}
