package sloppy

import "core:fmt"

// Where in the program's own code what's being made was asked for, and where a type took an interface's default: what a diagnostic found while code
// is made points at, as the C generator and the strict lowering both make it.

// What's wrong in code made for one type is said where the code is written, which for an interface's default is the interface's file: the
// same for every type that takes it, and possibly a library's. So an error found while a default is made for a type, or in what that asked
// for, also points at where the type took the default: its declaration, or the interface's list.
note_default_taker :: proc(d: ^Diagnostic, file: ^Source_File) {
	if d == nil do return
	if taker := default_taker(); taker.label != "" do relate_taker(d, file, taker)
}

// Points a diagnostic in `file` at where a type took a default, which `default_taker` found.
relate_taker :: proc(d: ^Diagnostic, file: ^Source_File, taker: Related) {
	if d == nil do return
	for r in d.related do if r.pos.offset == taker.pos.offset && r.label == taker.label do return
	relate(d, taker.pos, taker.end, taker.label, taker.file != file ? taker.file : nil)
}

// Where the type that a default is being made for, or what it asked for, took the default: its declaration, or the interface's list, with
// the file that's in. An empty label when nothing being made is a default.
default_taker :: proc() -> Related {return default_taker_of(gf.emitting)}

// The same for `inst` and what asked for it.
default_taker_of :: proc(inst: ^Instance) -> Related {
	for by := inst; by != nil; by = by.asked_by {
		given := by.f
		if given == nil || given.default_of == nil || len(by.to) == 0 do continue
		taker := prune(by.to[0])
		if taker.kind != .Named && taker.kind != .Prim && taker.kind != .Variant do return {}
		of := given.default_of
		label := fmt.aprintf("made for `%s`, which takes `%s` from `%s` here", type_name(taker), given.name, of.name)
		if of.iface_decl != nil && len(of.listed) == len(of.iface_decl.listed) {
			for listed, i in of.listed {
				if prune(listed).info != taker.info do continue
				at := of.iface_decl.listed[i]
				return Related{at.pos, at.end, label, of.pkg != nil ? of.pkg.file : nil}
			}
		}
		info := taker.info
		if info == nil || info.type_decl == nil || info.pkg == nil || info.pkg.file == nil do return {}
		return Related{info.pos, info.end, label, info.pkg.file}
	}
	return {}
}

// Where in the program's own code what's being generated was asked for: the call that made this instance, or the call that made the one
// that asked for it, and so on, past the prelude and libraries. The start of the file when there's none, as for `main` itself.
nearest_users_place :: proc() -> (file: ^Source_File, pos: Pos, end: int) {return users_place_of(gf.file, gf.at, gf.emitting)}

// The same for `at`, in `file`, in what's being made for `inst`.
users_place_of :: proc(file: ^Source_File, at: ^Expr, inst: ^Instance) -> (^Source_File, Pos, int) {
	if at != nil && is_users(file) do return file, at.pos, at.end
	for by := inst; by != nil; by = by.asked_by {
		if is_users(by.asked_in) && by.asked_end > 0 do return by.asked_in, by.asked_at, by.asked_end
	}
	if inst != nil && inst.f.decl != nil && inst.f.pkg != nil && is_users(inst.f.pkg.file) do return inst.f.pkg.file, inst.f.decl.pos, inst.f.decl.pos.offset + len(inst.f.name)
	return file, Pos{0, 1, 1}, 1
}
