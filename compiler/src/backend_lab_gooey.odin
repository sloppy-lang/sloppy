package sloppy

import "core:os"
import "core:strings"

// What the compiler writes beside gooey.c in a stock build: Clay, NanoSVG,
// the layer-shell protocol and the embedded fonts. prepare29.py hashes the
// same files in the same order into gooey.id.
lab_gooey_sources_digest :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	for part in ([]string{CLAY_H, NANOSVG_H, NANOSVGRAST_H, LAYER_SHELL_XML}) do strings.write_string(&b, part)
	for font in GOOEY_FONTS do strings.write_string(&b, font[1])
	return sha256_hex(transmute([]u8)strings.to_string(b))
}

// The system libraries gooey.o needs, as pkg-config named them when the
// runtime was prepared. Only plain `-lNAME` lines from the checked manifest.
lab_ir_gooey_libs :: proc(runtime: string, artifacts: map[string]string) -> (libs: []string, why: string) {
	data, err := os.read_entire_file(aprintf("%s/gooey.link", runtime), context.temp_allocator)
	if err != nil || sha256_hex(data) != artifacts["gooey.link"] do return nil, "missing or stale gooey.link; run prepare29.py"
	out: [dynamic]string
	for line in strings.split_lines(string(data), context.temp_allocator) {
		if line == "" do continue
		if !strings.has_prefix(line, "-l") || len(line) == 2 do return nil, "invalid gooey.link; run prepare29.py"
		for ch in line[2:] {
			if !(ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z' || ch >= '0' && ch <= '9' || ch == '_' || ch == '-' || ch == '.' || ch == '+') {
				return nil, "invalid gooey.link; run prepare29.py"
			}
		}
		append(&out, aprintf("%s", line))
	}
	if len(out) == 0 do return nil, "invalid gooey.link; run prepare29.py"
	return out[:], ""
}

// The stamp prepare29.py writes for a PostgreSQL or mixed driver: the
// shared runtime, then each engine's header and Sloppy prelude.
lab_ir_sql_stamp :: proc(key, expected: string) -> string {
	pg := aprintf("%s:%s:%s", sha256_hex(transmute([]u8)RUNTIME_PG_H), sha256_hex(transmute([]u8)PRELUDE_PG),
	              sha256_hex(transmute([]u8)PRELUDE_PG_CONSTRAINTS))
	shared := aprintf("%s:%s", sha256_hex(transmute([]u8)PRELUDE_SQL), sha256_hex(transmute([]u8)PRELUDE_ENGINE))
	if key == "pg" do return aprintf("%s:%s:%s:%s", expected, sha256_hex(transmute([]u8)RUNTIME_DB_H), shared, pg)
	sqlite := aprintf("%s:%s:%s:%s:%s", sha256_hex(transmute([]u8)RUNTIME_SQLITE_H), sha256_hex(transmute([]u8)RUNTIME_DB_H), shared,
	                  sha256_hex(transmute([]u8)PRELUDE_SQLITE), sha256_hex(transmute([]u8)SQLITE_DECIMAL_C))
	return aprintf("%s:%s:%s", expected, sqlite, pg)
}

// The driver object and system libraries for PostgreSQL alone or both engines.
lab_ir_sql_objects :: proc(key, runtime: string, tasks: bool) -> []string {
	out: [dynamic]string
	decimal := key == "pg-sqlite" && c.sqlite_decimal
	notify := key == "pg" && c.libraries_imported["notify"]
	append(&out, aprintf("%s/%s%s%s%s.o", runtime, key, tasks ? "-tasks" : "", notify ? "-notify" : "", decimal ? "-decimal" : ""))
	if decimal do append(&out, aprintf("%s/sqlite-extension.o", runtime))
	append(&out, "-lpq")
	if key == "pg-sqlite" do append(&out, "-lsqlite3")
	return out[:]
}
