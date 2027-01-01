#+build !wasi
package sloppy

import "core:fmt"
import "core:path/filepath"
import "core:strings"

// `check_externs` with the kit beside the compiler, which a build prepares a program's C with. Nothing without one, as there's nothing to
// read the headers with, or with one older than this compiler, which a build refuses.
check_externs_with_kit :: proc() {
	when !LAB_HOST do return
	dir := find_kit()
	if dir == "" do return
	runtime := strings.concatenate({dir, "/runtime"})
	beside, was_dir := kit_beside, kit_dir
	kit_beside, kit_dir = true, dir
	defer kit_beside, kit_dir = beside, was_dir
	kit := lab_kit_open(runtime)
	defer lab_kit_keep(kit)
	if kit.problem != "" do return
	if id, known := lab_kit_stamp(kit, "runtime.id"); !known && !lab_kit_stamp_right(kit, "runtime.id", id, lab_runtime_id()) do return
	if !lab_kit_std_right(kit) do return
	_, _, prepared, _ := lab_ir_imports(runtime, kit)
	// A build says so only where the program needs the file, so here it's said of a package that's checked itself.
	for &p in prepared do if p.pkg == c.root && p.lacks != {} {
		help := tprintf("%snly a program that needs nothing from `%s` can be built here.", p.lacks.header != "" ? INSTALL_HEADER + " Until then, o" : "O", filepath.base(p.source))
		fmt.eprintfln("%s:%d:%d: warning: %s\n  help: %s", path_at(c.root.file, p.link.pos.offset), p.link.pos.line, p.link.pos.col, lab_ir_lacks_said(&p), help)
	}
}
