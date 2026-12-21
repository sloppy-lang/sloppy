package sloppy

import "core:fmt"
import "core:mem"
import "core:os"
import "core:reflect"

// SLOPPY_LAB_STATE_CHECK=1 checks, in a strict pass, that lowering one function leaves nothing of its own behind for the next (see
// `lab_state_after`), and writes nothing into the checker's tree (see `lab_tree_write`) or into an instance or a layout other than
// through a door (`Lab_Door`). It's for finding what still has to change before functions can be lowered side by side.
// SLOPPY_LAB_STATE_CHECK=2 checks the same and then says, for each of the program's tables and each door, how many functions' lowering
// wrote to it, and the most by any one function.
lab_state_check: bool

// The fields of `Gen` that lowering a function may change. Each is the program's, shared by every function a pass lowers: what's been
// made and named (instances, types, layouts, literals, helpers), what's been worked out once and kept, and what something reached needs.
// Anything else that's different after a function than it was before is that function's own, and belongs in `Gen_Fn`.
LAB_SHARED_FIELDS :: []string{
	// what the program is made of, added to as it's reached
	"lab", "lab_data", "lab_ids", "lab_dispatches", "lab_externs", "lab_handle_owners", "lab_same_panics", "lab_lists", "lab_list_layouts",
	"lab_table_rooms", "lab_mem_unions", "lab_mem_layouts", "lab_mem_shapes", "lab_math", "lab_sums", "lab_shown", "lab_fixtures", "lab_unions",
	"lab_closures", "lab_boxes", "lab_units", "lab_results", "lab_cover", "lab_cover_lambdas", "constants_laid_out", "refusals", "marks",
	// instances, and the work still to do
	"instances", "plain_instances", "instance_of", "made_of", "work", "let_work", "lets", "let_of", "lets_reached", "needs", "node_names",
	"dispatches", "dispatch_of", "protos", "specializations_said",
	// types, their numbers and names
	"interned", "intern_slots", "interned_keys", "ctype_of", "lab_ir_ids",
	"ids_taken", "instance_ids", "shifted_ids",
	// what's been worked out once, by function or type
	"changes_nothing_of", "sees_of", "droppable_of", "drop_facts", "called_ways", "as_it_was", "made_without", "on_cycle", "reachable",
	"both_said",
	// what something reached needs, which only ever goes one way
	"needs_tasks", "needs_shares", "cut_used", "uses_decimal", "shown_declared", "locals_declared", "absent_declared", "retry_known", "grew_said",
	"lab_ref_runtime", "has_roots",
	// the main thread's storage kept for the next function to reuse, which `gf.worker` points at, and empty between functions: see
	// `lab_recycle`
	"worker",
}

// Of those, the ones only publishing a function's log may write (`Lab_Fn_Log`): lowering leaves them as they were, until a taint
// publishes the log so far (`lab_log_taint`). Then the program's fields `LAB_PUBLISHED_PROGRAM` names.
LAB_PUBLISHED_FIELDS :: []string{
	"lab", "lab_data", "lab_ids", "lab_dispatches", "lab_externs", "lab_same_panics", "lab_lists", "lab_sums", "lab_shown", "lab_unions",
	"lab_closures", "lab_results", "lab_math", "instances", "plain_instances", "instance_of", "work", "needs", "node_names", "instance_ids", "specializations_said",
}
LAB_PUBLISHED_PROGRAM :: []string{"shapes", "globals", "decimals", "lambdas", "lambdas_in"}

// And the ones only a tainted function's lowering may write (`Lab_Taint`): what's numbered in order.
LAB_TAINTED_FIELDS :: []string{"lets", "let_of", "let_work", "lets_reached", "constants_laid_out", "refusals", "lab_units"}
LAB_TAINTED_PROGRAM :: []string{"const_data", "const_objects", "const_bindings"}

Lab_State_Check :: struct {
	before: ^Gen,
	lowering: ^Gen, // as it was when the function's lowering started, or its log was last published
	program_lowering: ^Lab_IR_Program,
	published, tainted: []bool, // by field of `Gen`
	program_published, program_tainted: []bool,
	taints: [Lab_Taint]int, // how many functions were tainted by each
	stale: int,
	redos: [Lab_Redo]int, // functions lowered ahead, stopped and lowered again, by why
	ahead: int, // functions lowered ahead
	fields: #soa[]reflect.Struct_Field,
	shared: []bool,
	said:   map[string]bool,
	failed: bool,
	tree:   Lab_Tree_Check,
	memo:   Lab_Memo_Check,
	counts: bool, // SLOPPY_LAB_STATE_CHECK=2
	// What the program's tables and the doors were written by: for each, how many functions' lowering wrote to it.
	program_before: ^Lab_IR_Program,
	program_fields: #soa[]reflect.Struct_Field,
	gen_written, program_written: []int,
	door_functions, door_entries, door_most, door_now: [Lab_Door]int,
	functions: int,
}

lab_state_start :: proc(check: ^Lab_State_Check) {
	check.before = new(Gen)
	check.fields = reflect.struct_fields_zipped(Gen)
	check.shared = make([]bool, len(check.fields))
	for field, i in check.fields do for name in LAB_SHARED_FIELDS do if field.name == name do check.shared[i] = true
	check.program_before = new(Lab_IR_Program)
	check.program_fields = reflect.struct_fields_zipped(Lab_IR_Program)
	check.lowering = new(Gen)
	check.program_lowering = new(Lab_IR_Program)
	check.published = make([]bool, len(check.fields))
	check.tainted = make([]bool, len(check.fields))
	for field, i in check.fields {
		for name in LAB_PUBLISHED_FIELDS do if field.name == name do check.published[i] = true
		for name in LAB_TAINTED_FIELDS do if field.name == name do check.tainted[i] = true
	}
	check.program_published = make([]bool, len(check.program_fields))
	check.program_tainted = make([]bool, len(check.program_fields))
	for field, i in check.program_fields {
		for name in LAB_PUBLISHED_PROGRAM do if field.name == name do check.program_published[i] = true
		for name in LAB_TAINTED_PROGRAM do if field.name == name do check.program_tainted[i] = true
	}
	check.gen_written = make([]int, len(check.fields))
	check.program_written = make([]int, len(check.program_fields))
	check.memo.instance_fields = reflect.struct_fields_zipped(Instance)
	check.memo.layout_fields = reflect.struct_fields_zipped(C_Type)
	// Every function the walk reached, which is nearly all a pass lowers. Each other is tracked when it's taken from the worklist.
	for inst in c.walked do lab_state_track(check, inst.f)
}

lab_state_before :: proc(check: ^Lab_State_Check, g: ^Gen) {
	mem.copy(check.before, g, size_of(Gen))
	if g.ir_only != nil do mem.copy(check.program_before, g.ir_only, size_of(Lab_IR_Program))
	check.door_now = {}
}

// After lowering `inst` with `state`: every field of `Gen` that isn't the program's is as it was, and `gf` still points at `state`. Then
// `state` is filled with a pattern no pointer, length or flag has, so anything that kept it and reads it later fails there.
lab_state_after :: proc(check: ^Lab_State_Check, g: ^Gen, state: ^Gen_Fn, inst: ^Instance) {
	if gf != state {
		fmt.eprintfln("strict state check: lowering `%s` left gf pointing elsewhere", inst.name)
		check.failed = true
	}
	check.functions += 1
	for kind in Lab_Door {
		if check.door_now[kind] == 0 do continue
		check.door_functions[kind] += 1
		check.door_entries[kind] += check.door_now[kind]
		check.door_most[kind] = max(check.door_most[kind], check.door_now[kind])
	}
	if g.ir_only != nil {
		for field, i in check.program_fields {
			a := rawptr(uintptr(check.program_before) + field.offset)
			b := rawptr(uintptr(g.ir_only) + field.offset)
			if mem.compare_ptrs(a, b, field.type.size) != 0 do check.program_written[i] += 1
		}
	}
	for field, i in check.fields {
		a := rawptr(uintptr(check.before) + field.offset)
		b := rawptr(uintptr(g) + field.offset)
		if mem.compare_ptrs(a, b, field.type.size) == 0 do continue
		check.gen_written[i] += 1
		if check.shared[i] do continue
		if field.name in check.said do continue
		check.said[field.name] = true
		check.failed = true
		fmt.eprintfln("strict state check: lowering `%s` changed Gen.%s, which isn't one of the program's tables", inst.name, field.name)
	}
	mem.set(state, 0xA5, size_of(Gen_Fn))
}

// As a function's lowering starts, and again after a taint publishes its log so far.
lab_state_republished :: proc(check: ^Lab_State_Check, g: ^Gen) {
	mem.copy(check.lowering, g, size_of(Gen))
	if g.ir_only != nil do mem.copy(check.program_lowering, g.ir_only, size_of(Lab_IR_Program))
}

// Before a function's log is published: what only publishing may write is as it was when its lowering started, and what only a taint may
// write is too, unless the function's tainted.
lab_state_published :: proc(check: ^Lab_State_Check, g: ^Gen, inst: ^Instance) {
	log := gf.log
	for kind in Lab_Taint do if kind in log.taint do check.taints[kind] += 1
	if log.stale do check.stale += 1
	say :: proc(check: ^Lab_State_Check, inst: ^Instance, what, name: string, tainted: bool) {
		check.failed = true
		key := fmt.aprintf("published %s.%s", what, name)
		if key in check.said do return
		check.said[key] = true
		why := tainted ? "which only a function tainted by what it numbers may write" : "which only publishing its log may write"
		fmt.eprintfln("strict state check: lowering `%s` changed %s.%s, %s", inst.name, what, name, why)
	}
	for field, i in check.fields {
		if !check.published[i] && !(check.tainted[i] && log.taint == {}) do continue
		a := rawptr(uintptr(check.lowering) + field.offset)
		b := rawptr(uintptr(g) + field.offset)
		if mem.compare_ptrs(a, b, field.type.size) != 0 do say(check, inst, "Gen", field.name, check.tainted[i])
	}
	if g.ir_only == nil do return
	for field, i in check.program_fields {
		if !check.program_published[i] && !(check.program_tainted[i] && log.taint == {}) do continue
		a := rawptr(uintptr(check.program_lowering) + field.offset)
		b := rawptr(uintptr(g.ir_only) + field.offset)
		if mem.compare_ptrs(a, b, field.type.size) != 0 do say(check, inst, "program", field.name, check.program_tainted[i])
	}
}

lab_state_end :: proc(check: ^Lab_State_Check) {
	if check.counts {
		for kind in Lab_Taint do if check.taints[kind] > 0 do fmt.eprintfln("lab state\ttaint %v\t%d\t%d", kind, check.taints[kind], check.functions)
		if check.stale > 0 do fmt.eprintfln("lab state\tstale\t%d\t%d", check.stale, check.functions)
		if check.ahead > 0 do fmt.eprintfln("lab state\tlowered ahead\t%d\t%d", check.ahead, check.functions)
		for why in Lab_Redo do if check.redos[why] > 0 do fmt.eprintfln("lab state\tredo %v\t%d\t%d", why, check.redos[why], check.functions)
		// One line each, `lab state` first, for adding up over programs: what, how many functions wrote it, of how many.
		for field, i in check.fields do if check.gen_written[i] > 0 do fmt.eprintfln("lab state\tGen.%s\t%d\t%d", field.name, check.gen_written[i], check.functions)
		for field, i in check.program_fields do if check.program_written[i] > 0 do fmt.eprintfln("lab state\tprogram.%s\t%d\t%d", field.name, check.program_written[i], check.functions)
		for kind in Lab_Door do if check.door_functions[kind] > 0 {
			fmt.eprintfln("lab state\tdoor %v\t%d\t%d\tentries %d\tmost %d", kind, check.door_functions[kind], check.functions, check.door_entries[kind], check.door_most[kind])
		}
	}
	if check.failed {
		fmt.eprintln("strict state check: failed")
		os.exit(3)
	}
}

// What a function's lowering may not write: the checker's tree. Lowering reads it, and two functions can be lowered from one tree, as
// two instances of one generic function are. What's written into it is analysis (`analyze_fn`, `infer_borrows`), which a strict pass
// does for each function before lowering it, when the function is taken from the worklist (`lab_ir_analyze_ahead`), or behind a door
// (`lab_door`), as when an instance is made.
//
// The check finds a write two ways:
// - at each place that writes, through `lab_tree_write`, which fails while a function is being lowered (`gf.lowering`) with no door open;
// - by keeping what lowering used to write, of every function the pass can reach (`Expr.moves`, a binding's marks, a function's borrows
//   and whether it's analyzed), before each function is lowered, and comparing after. This finds a write left behind by any code, not only
//   at the places above, but not one put back before the function ends.

Lab_Binding_Marks :: struct {
	no_move, lent_item:    bool,
	read_walk, read_index: int,
	live_walk, live_slot:  int,
}

Lab_Fn_Marks :: struct {
	analyzed:     bool,
	borrow_state: Fn_State,
	borrows:      []bool,
}

Lab_Tree_Check :: struct {
	tracked:       map[^Fn_Info]bool,
	seen_exprs:    map[^Expr]bool,
	seen_bindings: map[^Binding]bool,
	owner:         ^Fn_Info, // whose tree is being tracked
	exprs:         [dynamic]^Expr,
	expr_owners:   [dynamic]^Fn_Info,
	moves:         [dynamic]bool,
	bindings:      [dynamic]^Binding,
	binding_owners: [dynamic]^Fn_Info,
	marks:         [dynamic]Lab_Binding_Marks,
	fns:           [dynamic]^Fn_Info,
	fn_marks:      [dynamic]Lab_Fn_Marks,
	in_door:       map[^Fn_Info]bool, // analyzed behind a door while this function was lowered
}

// Each write into the checker's tree that a strict pass can come to goes through here, with the function whose tree it is.
lab_tree_write :: #force_inline proc(what: string, f: ^Fn_Info) {
	if gf == nil || gf.check == nil do return
	// Publishing a log is done in order, by the pass's own thread, which may write anything: see `lab_log_publish`.
	if gf.publishing {
		gf.check.tree.in_door[f] = true
		return
	}
	if !gf.lowering do return
	lab_state_tree_write(gf.check, what, f)
}

lab_state_tree_write :: proc(check: ^Lab_State_Check, what: string, f: ^Fn_Info) {
	if gf.doors > 0 {
		check.tree.in_door[f] = true
		return
	}
	check.failed = true
	key := fmt.aprintf("%s %p", what, f)
	if key in check.said do return
	check.said[key] = true
	fmt.eprintfln("strict state check: lowering `%s` wrote the checker's tree: %s of `%s`", gf.node, what, f != nil ? f.name : "?")
}

// A door counts where it's the outermost one: the borrows of a function an instance is made for are the instance's.
lab_state_door :: proc(check: ^Lab_State_Check, kind: Lab_Door, what: rawptr, outermost: bool) {
	if outermost do check.door_now[kind] += 1
	if what != nil do check.memo.through_door[what] = true
}

// Keeps track of `f`'s tree: its body's names, their bindings and the function's own marks.
lab_state_track :: proc(check: ^Lab_State_Check, f: ^Fn_Info) {
	t := &check.tree
	if f == nil || f in t.tracked do return
	t.tracked[f] = true
	t.owner = f
	append(&t.fns, f)
	append(&t.fn_marks, Lab_Fn_Marks{})
	if f.self_binding != nil do lab_state_binding(t, f.self_binding)
	for b in f.bindings do if b != nil do lab_state_binding(t, b)
	if f.decl == nil || f.decl.body == nil do return
	visit := Tree_Visit{data = t}
	visit.stmt = proc(v: ^Tree_Visit, s: ^Stmt) {
		t := (^Lab_Tree_Check)(v.data)
		if b, ok := c.bindings[s]; ok && b != nil do lab_state_binding(t, b)
	}
	visit.expr = proc(v: ^Tree_Visit, e: ^Expr) {
		t := (^Lab_Tree_Check)(v.data)
		if e in t.seen_exprs do return
		t.seen_exprs[e] = true
		append(&t.exprs, e)
		append(&t.expr_owners, t.owner)
		append(&t.moves, false)
		if b, ok := c.bindings[e]; ok && b != nil do lab_state_binding(t, b)
		if res, ok := e.res.(Res_Local); ok && res.binding != nil do lab_state_binding(t, res.binding)
		if x, ok := e.v.(If_Expr); ok {
			for clause in if_clauses(x) do if clause.pattern != nil do if b, ok := c.bindings[clause.pattern]; ok && b != nil do lab_state_binding(t, b)
		}
	}
	tree_visit_block(&visit, f.decl.body)
}

@(private = "file")
lab_state_binding :: proc(t: ^Lab_Tree_Check, b: ^Binding) {
	if b in t.seen_bindings do return
	t.seen_bindings[b] = true
	append(&t.bindings, b)
	append(&t.binding_owners, t.owner)
	append(&t.marks, Lab_Binding_Marks{})
}

@(private = "file")
binding_marks :: #force_inline proc(b: ^Binding) -> Lab_Binding_Marks {
	return {b.no_move, b.lent_item, b.read_walk, b.read_index, b.live_walk, b.live_slot}
}

@(private = "file")
fn_marks :: #force_inline proc(f: ^Fn_Info) -> Lab_Fn_Marks {
	return {f.analyzed, f.borrow_state, f.borrows}
}

// What the tracked trees, the instances and the layouts hold now, before a function is lowered.
lab_state_mark :: proc(check: ^Lab_State_Check, g: ^Gen) {
	t := &check.tree
	for e, i in t.exprs do t.moves[i] = e.moves
	for b, i in t.bindings do t.marks[i] = binding_marks(b)
	for f, i in t.fns do t.fn_marks[i] = fn_marks(f)
	clear(&t.in_door)
	lab_memo_mark(&check.memo, g)
	lab_state_republished(check, g)
}

// And whether they hold the same after it.
lab_state_compare :: proc(check: ^Lab_State_Check, g: ^Gen, inst: ^Instance) {
	t := &check.tree
	say :: proc(check: ^Lab_State_Check, inst: ^Instance, what: string, pos: Pos) {
		check.failed = true
		key := fmt.aprintf("%s %d:%d", what, pos.line, pos.col)
		if key in check.said do return
		check.said[key] = true
		fmt.eprintfln("strict state check: lowering `%s` left the checker's tree changed: %s at %d:%d", inst.name, what, pos.line, pos.col)
	}
	for e, i in t.exprs do if e.moves != t.moves[i] && t.expr_owners[i] not_in t.in_door do say(check, inst, "Expr.moves", e.pos)
	for b, i in t.bindings {
		if binding_marks(b) != t.marks[i] && t.binding_owners[i] not_in t.in_door do say(check, inst, tprintf("the marks of binding `%s`", b.name), b.pos)
	}
	for f, i in t.fns {
		was, now := t.fn_marks[i], fn_marks(f)
		if f in t.in_door do continue
		if was.analyzed != now.analyzed || was.borrow_state != now.borrow_state || raw_data(was.borrows) != raw_data(now.borrows) {
			say(check, inst, tprintf("the analysis of `%s`", f.name), f.decl != nil ? f.decl.pos : {})
		}
	}
	lab_memo_compare(check, g, inst)
}

// The instances and layouts that were there before a function was lowered, and their fields, compared after: a field that changed is
// one worked out once and kept, which goes through a door that names what it writes (`Lab_Door.Instance_Memo`, `.Layout_Memo`).
Lab_Memo_Check :: struct {
	instance_fields, layout_fields: #soa[]reflect.Struct_Field,
	instances:    [dynamic]^Instance,
	instance_was: [dynamic]Instance,
	layouts:      [dynamic]^C_Type,
	layout_was:   [dynamic]C_Type,
	through_door: map[rawptr]bool,
}

@(private = "file")
lab_memo_mark :: proc(m: ^Lab_Memo_Check, g: ^Gen) {
	clear(&m.instances)
	clear(&m.instance_was)
	clear(&m.layouts)
	clear(&m.layout_was)
	clear(&m.through_door)
	for _, inst in g.instances {
		append(&m.instances, inst)
		append(&m.instance_was, inst^)
	}
	for _, inst in g.plain_instances {
		append(&m.instances, inst)
		append(&m.instance_was, inst^)
	}
	if g.ir_only == nil do return
	for _, ct in g.ir_only.layouts {
		append(&m.layouts, ct)
		append(&m.layout_was, ct^)
	}
}

@(private = "file")
lab_memo_compare :: proc(check: ^Lab_State_Check, g: ^Gen, inst: ^Instance) {
	m := &check.memo
	differs :: proc(check: ^Lab_State_Check, fields: #soa[]reflect.Struct_Field, was, now: rawptr, kind, name: string, lowering: ^Instance) {
		for field in fields {
			a := rawptr(uintptr(was) + field.offset)
			b := rawptr(uintptr(now) + field.offset)
			if mem.compare_ptrs(a, b, field.type.size) == 0 do continue
			check.failed = true
			key := fmt.aprintf("%s.%s", kind, field.name)
			if key in check.said do continue
			check.said[key] = true
			fmt.eprintfln("strict state check: lowering `%s` changed %s.%s of `%s`, with no door open that names it", lowering.name, kind, field.name, name)
		}
	}
	for x, i in m.instances {
		if rawptr(x) in m.through_door || mem.compare_ptrs(x, &m.instance_was[i], size_of(Instance)) == 0 do continue
		differs(check, m.instance_fields, &m.instance_was[i], x, "Instance", x.name, inst)
	}
	for ct, i in m.layouts {
		if rawptr(ct) in m.through_door || mem.compare_ptrs(ct, &m.layout_was[i], size_of(C_Type)) == 0 do continue
		differs(check, m.layout_fields, &m.layout_was[i], ct, "C_Type", ct.lab_id, inst)
	}
}
