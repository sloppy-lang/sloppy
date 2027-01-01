#+build !wasi
package sloppy

import "core:slice"
import "core:testing"

// An object for WebAssembly with only the sections that are read, as clang writes them.
@(test)
the_names_in_a_webassembly_object_are_read :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	sized :: proc(out: ^[dynamic]u8, bytes: string) {
		append(out, u8(len(bytes) & 0x7f | 0x80), u8(len(bytes) >> 7)) // a number can have more bytes than it needs
		append(out, bytes)
	}
	part :: proc(out: ^[dynamic]u8, kind: u8, bytes: string) {
		append(out, kind)
		sized(out, bytes)
	}
	starts, symbols, linking, object: [dynamic]u8
	append(&starts, "\x01\xff\xff\x03\x00") // one, with its priority and its symbol
	append(&symbols, "\x09")
	append(&symbols, "\x00\x00\x01\x04made") // a function of its own
	append(&symbols, "\x00\x10\x01") // one it imports, by the name it has there
	append(&symbols, "\x00\x50\x00\x07renamed") // and by another
	append(&symbols, "\x00\x02\x02\x06hidden") // a `static` one
	append(&symbols, "\x01\x01\x04held\x00\x00\x04") // data, weakly
	append(&symbols, "\x01\x10\x09elsewhere")
	append(&symbols, "\x01\x00\x06stdout\x00\x00\x04") // what the C library has
	append(&symbols, "\x02\x10\x00") // the stack's pointer
	append(&symbols, "\x03\x02\x00") // a section
	append(&linking, "\x07linking\x02")
	part(&linking, 8, string(symbols[:]))
	no_start := len(linking)
	part(&linking, 6, string(starts[:]))
	build :: proc(object: ^[dynamic]u8, linking: []u8) {
		clear(object)
		append(object, "\x00asm\x01\x00\x00\x00")
		part(object, 2, "\x04\x03env\x06memory\x02\x01\x00\x01\x03env\x03one\x00\x00\x03env\x06callee\x00\x01\x03env\x05stack\x03\x7f\x01")
		part(object, 0, string(linking))
	}
	system := make(map[string]bool)
	system["stdout"] = true

	build(&object, linking[:no_start])
	found := Kit_Object_Names{system = system}
	testing.expect(t, kit_wasm_names(object[:], &found))
	testing.expect(t, slice.equal(found.defines[:], []string{"made", "stdout"}))
	testing.expect(t, slice.equal(found.needs[:], []string{"callee", "renamed", "elsewhere"}))
	testing.expect(t, slice.equal(found.weak[:], []string{"held"}))
	testing.expect_value(t, found.stays, "it defines `stdout`, which the C library has")

	build(&object, linking[:])
	found = {system = system}
	testing.expect(t, kit_wasm_names(object[:], &found))
	testing.expect_value(t, found.stays, "it has a constructor, which runs by itself")

	// One that's cut short, anywhere in a section, isn't read as a whole one.
	after_imports := 8 + 3 + int(object[9] & 0x7f)
	for n in 0 ..< len(object) {
		cut := Kit_Object_Names{system = system}
		testing.expect_value(t, kit_wasm_names(object[:n], &cut), n == 8 || n == after_imports)
	}
}
