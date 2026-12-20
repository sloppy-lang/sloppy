package sloppy

// Whether a strict build links zstd's encoder for every level, as stock decides it while writing a program's C (`note_zstd_level`,
// `program_zstd_all_levels`): a call to one of the functions that take a level (`zstd_level_param`) with one that isn't written out from 1 to 4
// or left to its default, a level passed on from a parameter that isn't one of theirs, or one of them used as a value. Read from every
// function `walk_concrete` reached, so a body kept from an earlier build counts as one lowered now does. The kit has the level-dependent
// parts both ways, `zstd-all.a` and `zstd-low.a`.
lab_ir_zstd_all_levels :: proc() -> bool {
	Levels :: struct {
		all:    bool,
		takers: [dynamic]^Fn_Info,
		passed: [dynamic]^Binding,
	}
	levels: Levels
	levels.takers = make([dynamic]^Fn_Info, context.temp_allocator)
	levels.passed = make([dynamic]^Binding, context.temp_allocator)
	visit := Tree_Visit{data = &levels, expr = proc(v: ^Tree_Visit, e: ^Expr) {
		levels := (^Levels)(v.data)
		#partial switch res in e.res {
		case Res_Fn:
			if res != nil && zstd_level_param(res.f) >= 0 do levels.all = true
		case Res_Call:
			if res == nil do return
			i := zstd_level_param(res.f)
			if i < 0 do return
			append(&levels.takers, res.f)
			slot := i < len(res.slots) ? res.slots[i] : nil
			if slot == nil do slot = res.f.decl.args[i].default
			if level, written := written_level(slot); written {
				if level < 1 || level > 4 do levels.all = true
			} else if local, is_local := slot.res.(Res_Local); is_local {
				append(&levels.passed, local.binding)
			} else {
				levels.all = true
			}
		}
	}}
	seen := make(map[^Fn_Decl]bool, context.temp_allocator)
	for inst in c.walked {
		if inst == nil || inst.f == nil || inst.f.decl == nil || inst.f.decl in seen do continue
		seen[inst.f.decl] = true
		tree_visit_block(&visit, inst.f.decl.body)
	}
	// And a test program's tests, which `walk_concrete` doesn't start from, as zstd's `for level in 1..=22 { zstd.compress(data, level: level) }`.
	if lab_testing do for root in lab_test_roots do if root.f != nil && root.f.decl != nil do tree_visit_block(&visit, root.f.decl.body)
	if levels.all do return true
	next: for b in levels.passed {
		for f in levels.takers {
			i := zstd_level_param(f)
			if i < len(f.bindings) && f.bindings[i] == b do continue next
		}
		return true
	}
	return false
}
