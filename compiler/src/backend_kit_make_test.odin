#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
KIT_TEST_LINK :: ` "/usr/bin/ld" "-pie" "--hash-style=gnu" "-m" "elf_x86_64" "-dynamic-linker" "/lib64/ld-linux-x86-64.so.2" "-o" "/k/program" ` +
                 `"/lib/x86_64-linux-gnu/Scrt1.o" "/lib/x86_64-linux-gnu/crti.o" "/usr/lib/gcc/x86_64-linux-gnu/12/crtbeginS.o" "-L/usr/lib/gcc/x86_64-linux-gnu/12" "-L/lib" ` +
                 `"/k/runtime.o" "-lm" "-lgcc" "-lc" "/usr/lib/gcc/x86_64-linux-gnu/12/crtendS.o" "/lib/x86_64-linux-gnu/crtn.o"`

// A kit is carried to machines that keep these files elsewhere, so its recipe has words for them: see backend_kit_link.odin.
@(test)
a_recipe_for_other_machines_has_words_for_this_ones_files :: proc(t: ^testing.T) {
	link := kit_quoted_words(KIT_TEST_LINK)
	recipe, from_clang, unknown := kit_recipe_of(link[1:], "/k/runtime.o", "/k/program", portable = true)
	testing.expect_value(t, strings.join(recipe, " "), "-pie --hash-style=gnu -m elf_x86_64 -dynamic-linker /lib64/ld-linux-x86-64.so.2 -o @OUTPUT@ @LIBC@/Scrt1.o " +
	                     "@LIBC@/crti.o @GCC@/crtbeginS.o @LIBDIRS@ @OBJECTS@ -lm -lgcc -lc @GCC@/crtendS.o @LIBC@/crtn.o")
	testing.expect(t, len(from_clang) == 0 && unknown == "")

	// One for this machine has them where they are.
	recipe, _, _ = kit_recipe_of(link[1:], "/k/runtime.o", "/k/program", portable = false)
	here, _ := strings.replace_all(strings.join(link[1:], " "), "/k/runtime.o", "@OBJECTS@")
	here, _ = strings.replace_all(here, "/k/program", "@OUTPUT@")
	testing.expect_value(t, strings.join(recipe, " "), here)

	_, _, unknown = kit_recipe_of({"-o", "/k/program", "/opt/site/startup.o"}, "/k/runtime.o", "/k/program", portable = true)
	testing.expect_value(t, unknown, "/opt/site/startup.o")
}

@(test)
a_recipe_has_the_sanitizers_runtime_in_the_kit :: proc(t: ^testing.T) {
	link := kit_quoted_words(`"--whole-archive" "/clang/22/libclang_rt.tsan.a" "--dynamic-list=/clang/22/libclang_rt.tsan.a.syms" "/k/runtime.o"`)
	for portable in ([]bool{false, true}) {
		recipe, from_clang, unknown := kit_recipe_of(link, "/k/runtime.o", "/k/program", portable)
		testing.expect_value(t, strings.join(recipe, " "), "--whole-archive @RUNTIME@/libclang_rt.tsan.a --dynamic-list=@RUNTIME@/libclang_rt.tsan.a.syms @OBJECTS@")
		testing.expect_value(t, strings.join(from_clang, " "), "/clang/22/libclang_rt.tsan.a /clang/22/libclang_rt.tsan.a.syms")
		testing.expect_value(t, unknown, "")
	}
}

@(test)
a_command_is_read_as_clang_prints_it :: proc(t: ^testing.T) {
	words := kit_quoted_words(` "/a dir/ld" "-L/with \"quotes\"" "\\ and \$" ""`)
	testing.expect_value(t, strings.join(words, "|"), `/a dir/ld|-L/with "quotes"|\ and $|`)
}

// What zig prints when its cache is empty: it links crt1.o and glibc's libraries first, in files that the program is then linked with.
@(test)
a_targets_c_library_is_what_zig_links_the_program_with :: proc(t: ^testing.T) {
	said :: "ld.lld -r -m elf_x86_64 -o /z/1/crt1.o /z/2/crt1.o /z/2/libc_nonshared.a\n" +
	        "ld.lld -shared -m elf_x86_64 -o /z/3/libc.so.6 -soname libc.so.6 /z/4/all.o\n" +
	        "ld.lld -m elf_x86_64 -o /w/c /z/1/crt1.o -dynamic-linker /lib64/ld-linux-x86-64.so.2 /w/o/5/c.o --as-needed /z/3/libm.so.6 /z/3/libc.so.6 /z/6/libcompiler_rt.a\n"
	files := kit_linked_libc(said, "/w/c", "/w", "/lib64/ld-linux-x86-64.so.2")
	testing.expect_value(t, strings.join(files, " "), "/z/1/crt1.o /z/3/libm.so.6 /z/3/libc.so.6 /z/6/libcompiler_rt.a")
	testing.expect_value(t, len(kit_linked_libc("error: unknown target\n", "/w/c", "/w", "")), 0)
}

// The runtime's stamp is of what the compiler was built with, and the runtime's made of what's on disk.
@(test)
a_kit_isnt_made_of_what_the_compiler_wasnt_built_with :: proc(t: ^testing.T) {
	dir :: "build/kit-sources-test"
	_ = os.remove_all(dir)
	defer os.remove_all(dir)
	here, _ := os.get_working_directory(context.allocator)
	testing.expect(t, os.make_directory_all(dir) == nil && os.copy_directory_all(dir + "/rt", "rt") == nil)
	for name in ([]string{"lib", "runtime"}) do testing.expect(t, os.symlink(fmt.tprintf("%s/%s", here, name), fmt.tprintf("%s/%s", dir, name)) == nil)
	testing.expect_value(t, kit_sources_changed(dir), "")

	testing.expect(t, os.write_entire_file(dir + "/rt/core/new_test.odin", "package core\n") == nil) // no part of the runtime
	testing.expect_value(t, kit_sources_changed(dir), "")
	testing.expect(t, os.write_entire_file(dir + "/rt/core/new.odin", "package core\n") == nil)
	testing.expect_value(t, kit_sources_changed(dir), "rt/core")
	_ = os.remove(dir + "/rt/core/new.odin")
	testing.expect(t, os.write_entire_file(dir + "/rt/core/base.odin", "package core\n") == nil)
	testing.expect_value(t, kit_sources_changed(dir), "rt/core/base.odin")
	code, output := sloppy_in(".", KIT_RUNTIME_COMMAND, dir, dir + "/runtime.new")
	testing.expectf(t, code == 1 && strings.contains(output, "rt/core/base.odin isn't as this compiler has it. Build the compiler again, and then the kit."), "exit %d:\n%s", code, output)
	testing.expect(t, !path_exists(dir + "/runtime.new"))
}
