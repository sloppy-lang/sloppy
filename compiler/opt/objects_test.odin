#+build linux
package opt

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// What objects.odin says of the runtime's structs is how they are. Those are C, so it takes a C compiler to say it.
@(test)
the_runtime_has_it_where_a_pass_looks :: proc(t: ^testing.T) {
	Place :: struct {
		of, name: string,
		at, size: int,
	}
	places := [?]Place {
		{"SlObj", "rc", OBJECT_COUNT, 4},
		{"SlObj", "flags", OBJECT_FLAGS, 2},
		{"SlObj", "size_class", OBJECT_CLASS, 2},
		{"SlObj", "drop", OBJECT_DROP, 8},
		{"SlString", "len", STRING_LENGTH, 8},
		{"SlString", "bytes", STRING_BYTES, 8},
		{"SlBuilder", "bytes", BUILDER_TEXT, 8},
		{"SlBuilder", "len", BUILDER_END, 8},
		{"SlBuilder", "cap", BUILDER_ROOM, 8},
		{"SlBuilder", "showing", BUILDER_SHOWING, 8},
		{"SlBuilder", "small", BUILDER_SMALL, BUILDER_SMALL_SIZE},
	}
	b := strings.builder_make()
	fmt.sbprintln(&b, "#include \"sloppy.c\"\n#include <stddef.h>")
	for is in places {
		fmt.sbprintfln(&b, `_Static_assert(offsetof(%s, %s) == %d && sizeof(((%s *)0)->%s) == %d, "%s.%s");`, is.of, is.name, is.at, is.of, is.name, is.size, is.of, is.name)
	}
	fmt.sbprintfln(&b, `_Static_assert(sizeof(SlObj) == %d, "where what's in an object starts");`, OBJECT_START)
	fmt.sbprintfln(&b, `_Static_assert(SL_IMMORTAL == %d, "SL_IMMORTAL");`, OBJECT_IMMORTAL)
	fmt.sbprintfln(&b, `_Static_assert(SL_SIZE_CLASSES == %d, "SL_SIZE_CLASSES");`, SIZE_CLASSES)

	dir := must_make(os.make_directory_temp("", "sloppy-opt-*", context.allocator))
	defer os.remove_all(dir)
	source := fmt.aprintf("%s/objects.c", dir)
	testing.expect(t, os.write_entire_file(source, strings.to_string(b)) == nil, "the C can't be written")
	command := []string{"clang", "-std=gnu11", "-D_GNU_SOURCE", "-fsyntax-only", "-I" + #directory + "/../runtime", source}
	state, _, said, problem := os.process_exec({command = command}, context.allocator)
	testing.expectf(t, problem == nil, "clang can't be run: %s", os.error_string(problem))
	testing.expectf(t, state.exit_code == 0, "%s", string(said))
}

@(private = "file")
must_make :: proc(dir: string, problem: os.Error) -> string {
	if problem != nil do panic(os.error_string(problem))
	return dir
}
