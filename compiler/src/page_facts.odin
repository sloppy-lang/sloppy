#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"

// `sloppy __page-facts DIR HEADER...`: each system header's facts for wasm32, prepared as a strict build prepares a system header's for this
// machine (kit_prepare_system), for the playground's table (site/c-sigs.sh). It's how the compiler in the page checks a program's own `extern
// "stdlib.h"` and lowers its calls (`emit-ll`, lab_ll_system_prepared) with no C compiler of its own. SLOPPY_CC names wasi-sdk's clang, and
// DIR is laid out as a kit for another target is: runtime/cflags.txt, the flags the page compiles C with, and runtime/libc.functions, what its
// C library defines. Prints each line of each facts.txt as `;facts\tHEADER\tLINE`, in order.
run_page_facts :: proc(args: []string) -> int {
	if len(args) < 2 {
		fmt.eprintln("usage: sloppy __page-facts DIR HEADER...")
		return 2
	}
	lab_target = {triple = "wasm32-wasip1", dir = args[0]}
	base := os.get_env("TMPDIR", context.temp_allocator)
	if base == "" do base = "/tmp"
	template := strings.clone_to_cstring(fmt.tprintf("%s/sloppy-page-facts-XXXXXX", base))
	if posix.mkdtemp(([^]u8)(rawptr(template))) == nil {
		fmt.eprintfln("sloppy: can't make a directory in %s", base)
		return 1
	}
	prepared := string(template)
	defer os.remove_all(prepared)
	out := strings.builder_make()
	for header in args[1:] {
		if why := kit_prepare_system(prepared, header); why != "" {
			fmt.eprintfln("sloppy: %s: %s", header, why)
			return 1
		}
		path := fmt.tprintf("%s/%s/facts.txt", prepared, lab_ir_prepared_key(fmt.tprintf("<%s>", header), "", "", nil))
		text, err := os.read_entire_file(path, context.allocator)
		if err != nil {
			fmt.eprintfln("sloppy: can't read %s", path)
			return 1
		}
		for line in strings.split_lines(strings.trim_right(string(text), "\n")) do fmt.sbprintf(&out, ";facts\t%s\t%s\n", header, line)
	}
	fmt.print(strings.to_string(out))
	return 0
}
