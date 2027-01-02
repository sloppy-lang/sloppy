#+build !wasi
package sloppy

import "core:slice"
import "core:strings"

// What the kit's runtime.id says of a runtime built from this compiler's sources: the machine it's for, the headers that C is compiled against, and the
// runtime's own source. kit/prepare.py works out the same (runtime_id).
lab_runtime_id :: proc() -> string {
	lines := make([dynamic]string, context.temp_allocator)
	for each in RUNTIME_PACKAGES do for file in each.files {
		if strings.has_suffix(file.name, "_test.odin") || !strings.has_suffix(file.name, ".odin") && !strings.has_suffix(file.name, ".s") do continue
		append(&lines, aprintf("%s/%s %s\n", each.name, file.name, sha256_hex(file.data)))
	}
	slice.sort(lines[:])
	source := strings.concatenate(lines[:], context.temp_allocator)
	return aprintf("%s:%s:%s", lab_runtime_prefix(), lab_headers_id(), sha256_hex(transmute([]u8)source))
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
