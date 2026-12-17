package sloppy

import "core:hash"
import "core:strings"

// The database drivers, and the little of `http` that's in its header, for IR to call. They're headers, where each function is `static`, so a program's C has its own copy of what it calls and
// there's no name for anything else to link to. A native build compiles them once, with their functions given names, and keeps that as it does the
// runtime. What C the program still has goes on using its own copies: what the two must share is `weak` in the headers already.

// The drivers' C for this build, or nothing if it has none.
lab_drivers: string

@(private = "file")
HTTP_HEADER :: #load("../lib/http.h", string)

@(private = "file")
RANDOM_HEADER :: #load("../lib/sl_random.h", string)

@(private = "file")
LAB_DROPS :: `
void sl_out_ENGINEdrop_rows(SlObj *o) { ENGINEclear(((SlHandle *)o)->handle); }
`

// `includes` is what the program's C starts with, as what it defines there changes the drivers.
lab_drivers_source :: proc(includes: string) -> string {
	Driver :: struct {header, text, prefix: string}
	drivers := []Driver{{"sloppy_pg.h", RUNTIME_PG_H, "sl_pg_"}, {"sloppy_sqlite.h", RUNTIME_SQLITE_H, "sl_sqlite_"}, {"sloppy_db.h", RUNTIME_DB_H, ""}, {"http.h", HTTP_HEADER, ""}, {"sl_random.h", RANDOM_HEADER, ""}}
	out, ends := strings.builder_make(), strings.builder_make(context.temp_allocator)
	engines := 0
	had: [5]bool // a library can include one again
	rest := includes
	for line in strings.split_lines_iterator(&rest) {
		if strings.has_prefix(line, "#define SLOPPY_USES_") || strings.has_prefix(line, "#define SL_SQLITE_DECIMAL") {
			sbprintf(&out, "%s\n", line)
			continue
		}
		for d, i in drivers {
			if had[i] do continue
			if line != tprintf("#include \"%s\"", d.header) && line != tprintf("#include <%s>", d.header) do continue
			// The program's own file by that name is its own.
			if line[len("#include ")] == '"' && path_exists(tprintf("%s/%s", root_package_dir(), d.header)) do return ""
			// What a program's C has before them.
			if engines == 0 do strings.write_string(&out, "#include <math.h>\n#include <stdio.h>\n#include <stdlib.h>\n#include <string.h>\n#include \"sloppy.h\"\n")
			// Use the same exported header entries as the prebuilt IR driver.
			if d.header == "http.h" do strings.write_string(&out, "#define SLOPPY_HTTP_PREBUILT\n")
			// What's inside a function is indented, so only the functions and what's beside them start a line with it.
			text, _ := strings.replace_all(tprintf("\n%s", d.text), "\nstatic ", "\n", context.temp_allocator)
			text, _ = strings.replace_all(text, "\ninline ", "\n", context.temp_allocator)
			sbprintf(&out, "#line 1 \"%s\"%s\n", d.header, text)
			if d.prefix != "" {
				drop, _ := strings.replace_all(LAB_DROPS, "ENGINE", d.prefix, context.temp_allocator)
				strings.write_string(&ends, drop)
			}
			had[i] = true
			engines += 1
		}
	}
	if engines == 0 do return ""
	strings.write_string(&out, strings.to_string(ends))
	return strings.to_string(out)
}

// Whether the drivers' object has a function by this name, when what the headers say of it is that it's `static` and has a body.
lab_driver_has :: proc(name: string) -> bool {
	if lab_drivers == "" || !(strings.has_prefix(name, "sl_pg_") || strings.has_prefix(name, "sl_sqlite_") || strings.has_prefix(name, "sl_db_") || strings.has_prefix(name, "sl_http_") || strings.has_prefix(name, "sl_random_")) do return false
	for before in ([]string{" ", "*"}) do if strings.contains(lab_drivers, tprintf("%s%s(", before, name)) do return true
	return false
}

// Compiles them. The linker drops what nothing calls.
lab_drivers_object :: proc(cc: C_Compiler, flags: []string) -> string {
	all := make([dynamic]string)
	append(&all, "-fwrapv")
	if program_uses_tasks() do append(&all, "-fstack-clash-protection") // it runs on a task's small stack
	append(&all, ..flags)
	said := strings.concatenate({lab_drivers, "\x00", strings.join(all[:], "\x00", context.temp_allocator)}, context.temp_allocator)
	stem := aprintf("%s/lab-drivers-%016x", cc.cache, hash.fnv64a(transmute([]u8)said))
	source := aprintf("%s.c", stem)
	write_once(source, lab_drivers)
	return compile_once(cc, source, aprintf("%s.o", stem), all[:])
}
