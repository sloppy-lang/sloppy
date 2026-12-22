#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// A kit's portable link recipe finds the kit's ld.lld beside its writer and this machine's C library and GCC where a C compiler's driver
// would, and a recipe written for one machine is used as it is.
@(test)
a_portable_link_recipe_finds_this_machines_files :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux || ODIN_ARCH != .amd64 do return
	kit := "build/kit-link-test"
	_ = os.remove_all(kit)
	_ = os.make_directory_all(kit)
	defer os.remove_all(kit)

	fixed := []string{"/usr/bin/ld.lld", "-o", "@OUTPUT@", "/usr/lib/Scrt1.o", "-L/usr/lib", "@OBJECTS@", "-lc"}
	same, why := kit_link_lines(fixed, "build/kit-link-test/native.so")
	testing.expect_value(t, why, "")
	testing.expect(t, raw_data(same) == raw_data(fixed))

	portable := []string{"@LLD@", "-o", "@OUTPUT@", "@LIBC@/Scrt1.o", "@LIBC@/crti.o", "@GCC@/crtbeginS.o", "@LIBDIRS@", "@OBJECTS@", "-lc",
	                     "@GCC@/crtendS.o", "@LIBC@/crtn.o"}
	_, why = kit_link_lines(portable, "build/kit-link-test/native.so")
	testing.expect(t, strings.has_prefix(why, "the kit's linker, build/kit-link-test/ld.lld, is missing; run prepare29.py"), why)

	testing.expect(t, os.write_entire_file("build/kit-link-test/ld.lld", nil) == nil)
	found: []string
	found, why = kit_link_lines(portable, "build/kit-link-test/native.so")
	if !testing.expect_value(t, why, "") do return
	testing.expect_value(t, found[0], "build/kit-link-test/ld.lld")
	testing.expect_value(t, found[1], "-o")
	for line, i in found {
		testing.expect(t, !strings.contains(line, "@") || line == "@OUTPUT@" || line == "@OBJECTS@", line)
		if strings.has_suffix(line, ".o") {
			testing.expect(t, strings.has_prefix(line, "/") && path_exists(line), line)
		}
		if strings.has_suffix(line, "crtbeginS.o") do testing.expect(t, strings.has_prefix(found[i + 1], "-L") && strings.contains(found[i + 1], "/gcc/" + KIT_GCC_ARCH), found[i + 1])
	}
	testing.expect_value(t, found[len(found) - 1][len(found[len(found) - 1]) - len("/crtn.o"):], "/crtn.o")

	// SLOPPY_LIBC_DIRS is looked in first, and searched first.
	libc := "build/kit-link-test/libc"
	testing.expect(t, os.make_directory_all(libc) == nil)
	for name in ([]string{"Scrt1.o", "crti.o", "crtn.o", "libc.so"}) do testing.expect(t, os.write_entire_file(fmt.tprintf("%s/%s", libc, name), nil) == nil)
	was := os.get_env("SLOPPY_LIBC_DIRS", context.temp_allocator)
	testing.expect(t, os.set_env("SLOPPY_LIBC_DIRS", fmt.tprintf("/nowhere:%s", libc)) == nil)
	defer if was == "" do os.unset_env("SLOPPY_LIBC_DIRS")
	else do os.set_env("SLOPPY_LIBC_DIRS", was)
	found, why = kit_link_lines(portable, "build/kit-link-test/native.so")
	if !testing.expect_value(t, why, "") do return
	testing.expect_value(t, found[3], fmt.tprintf("%s/Scrt1.o", libc))
	testing.expect_value(t, found[len(found) - 1], fmt.tprintf("%s/crtn.o", libc))
	for line, i in found do if strings.has_prefix(line, "-L") {
		testing.expect_value(t, found[i + 1], fmt.tprintf("-L%s", libc))
		break
	}
}
