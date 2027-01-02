#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"

// `sloppy __page-facts DIR NAME...`: what a page has prepared of C for its programs, for the playground's table (site/c-sigs.sh), as a build prepares C
// for this machine. It's how the compiler in the page checks an `extern` block and lowers its calls (`emit-ll`) with no C compiler of its own. SLOPPY_CC
// names wasi-sdk's clang, and DIR is laid out as a kit for another target is: runtime/cflags.txt, the flags the page compiles C with, and
// runtime/libc.names, what its C library defines.
//
// A NAME is a system header, as `math.h`, whose facts a program's own `extern "math.h"` is held to (lab_ll_system_prepared). Prints each line of them as
// `;facts\tHEADER\tLINE`, in order. Or it's a library of std's that links C, as `std/time`, whose C is prepared with what the library declares of it
// (lab_ll_prepared_dir), or `sqlite`, for that of a program with a database on SQLite. Prints each line of what's said of that as
// `;std/sl_time.c/facts.txt\tLINE`, and leaves the objects in DIR by the same path.
run_page_facts :: proc(args: []string) -> int {
	if len(args) < 2 {
		fmt.eprintln("usage: sloppy __page-facts DIR NAME...")
		return 2
	}
	dir, err := absolute_path(args[0])
	if err != nil {
		fmt.eprintfln("sloppy: there's no %s", args[0])
		return 1
	}
	lab_target = {triple = LAB_LL_TRIPLE, dir = dir}
	work, made := kit_temporary_dir()
	if !made {
		fmt.eprintln("sloppy: can't make a temporary directory")
		return 1
	}
	defer os.remove_all(work)
	out := strings.builder_make()
	print_file :: proc(out: ^strings.Builder, path, as: string) -> bool {
		text, err := os.read_entire_file(path, context.allocator)
		if err != nil {
			fmt.eprintfln("sloppy: can't read %s", path)
			return false
		}
		for line in strings.split_lines(strings.trim_right(string(text), "\n")) do fmt.sbprintf(out, ";%s\t%s\n", as, line)
		return true
	}
	program := strings.builder_make()
	for name in args[1:] {
		if name == "sqlite" || strings.has_prefix(name, STD) {
			strings.write_string(&program, name == "sqlite" ? kit_schema(name) : fmt.tprintf("import %s\n", name))
			continue
		}
		if why := kit_prepare_system(work, name); why != "" {
			fmt.eprintfln("sloppy: %s: %s", name, why)
			return 1
		}
		if !print_file(&out, fmt.tprintf("%s/%s/facts.txt", work, lab_ir_prepared_key(fmt.tprintf("<%s>", name), "", "", nil)), fmt.tprintf("facts\t%s", name)) do return 1
	}
	if strings.builder_len(program) > 0 {
		if !kit_write_std(work) || posix.chdir(strings.clone_to_cstring(work)) != .OK {
			fmt.eprintfln("sloppy: can't write std's files to %s", work)
			return 1
		}
		prepared, ok := kit_prepare_std(fmt.tprintf("%s/runtime", dir), strings.to_string(program))
		if !ok do return 1
		done := make(map[string]bool) // a file that two packages link is in `prepared` for each
		for p in prepared do if !p.system && !done[p.source] {
			done[p.source] = true
			at := lab_ll_prepared_dir(p.source)
			for name in ([]string{"manifest.txt", "objects.txt", "facts.txt"}) {
				if name != "manifest.txt" && p.lacks != {} do continue
				if !print_file(&out, fmt.tprintf("%s/%s", p.dir, name), fmt.tprintf("%s/%s", at, name)) do return 1
			}
			there := fmt.tprintf("%s/%s", dir, at)
			moved := make_directories(there) == nil
			for o in p.objects do moved &&= os.rename(o.path, fmt.tprintf("%s/%s", there, o.name)) == nil
			if !moved {
				fmt.eprintfln("sloppy: can't write to %s", there)
				return 1
			}
		}
	}
	fmt.print(strings.to_string(out))
	return 0
}
