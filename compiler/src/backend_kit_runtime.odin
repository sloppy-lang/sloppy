#+build !wasi
package sloppy

import "core:slice"
import "core:strings"

// What the kit's runtime.id says of a runtime built from this compiler's sources: the machine it's for, the headers that C is compiled against, and the
// runtime's own source.
lab_runtime_id :: proc() -> string {
	lines := make([dynamic]string, context.temp_allocator)
	for each in RUNTIME_PACKAGES do for file in each.files do if lab_runtime_source(file.name) {
		append(&lines, aprintf("%s/%s %s\n", each.name, file.name, sha256_hex(file.data)))
	}
	slice.sort(lines[:])
	source := strings.concatenate(lines[:], context.temp_allocator)
	return aprintf("%s:%s:%s", lab_runtime_prefix(), lab_headers_id(), sha256_hex(transmute([]u8)source))
}

// Whether the runtime is made from a file with this name in one of its packages.
lab_runtime_source :: proc(name: string) -> bool {
	return strings.has_suffix(name, ".s") || strings.has_suffix(name, ".odin") && !strings.has_suffix(name, "_test.odin")
}

// What C that's compiled against the runtime's headers depends on of them. The stamp of std's C starts with it too.
lab_headers_id :: proc() -> string {
	return aprintf("%s:%s", sha256_hex(transmute([]u8)RUNTIME_H), sha256_hex(transmute([]u8)TASKS_H))
}

// What `std/id` in a kit's runtime says of std's C, prepared from this compiler's files: see backend_kit_std.odin.
lab_std_id :: proc() -> string {
	lines := make([dynamic]string, context.temp_allocator)
	each_std_file(&lines, proc(lines: ^[dynamic]string, path, text: string) {append(lines, aprintf("%s %s\n", path, sha256_hex(transmute([]u8)text)))})
	slice.sort(lines[:])
	return aprintf("%s:%s", lab_headers_id(), sha256_hex(transmute([]u8)strings.concatenate(lines[:], context.temp_allocator)))
}
