#+build !wasi
package sloppy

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
	lab_ir_imports(runtime, kit)
}
