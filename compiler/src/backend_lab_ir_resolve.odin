package sloppy

import "core:hash"
import "core:slice"
import "core:strings"

// These are program code too. In particular the runtime supplies neither a
// main nor wrappers for print, reference operations or checked arithmetic.
lab_ir_main :: proc(p: ^Lab_IR_Program, bodies: map[string]^Lab_Function, entries: ^[dynamic]Lab_Function) -> bool {
	if lab_testing do return lab_ir_tests_main(p, entries)
	entry := bodies[p.entry]
	main := Lab_Con{b = lab_entry_begin("main", 2), into = -1}
	main.g = p.gen
	main.fn.params[1], main.fn.code[1].kind = .Obj, .Obj
	main.fn.frame = "main"
	lab_ir_main_uses(&main, p)
	if len(p.rule_entries) > 0 || program_limited {
		start := len(p.rule_entries) > 0 ? "sl_ir_rules_start" : "sl_ir_limited_start"
		ready := lab_con_words(&main, start, {}, .I64)
		limited := lab_mem_op(&main.b, .Unless, .Void, lab_con_is(&main, ready, 0))
		lab_mem_op(&main.b, .Return, a = lab_mem_const(&main.b, 1))
		lab_mem_land(&main.b, limited)
	}
	lab_ir_main_start(&main, p)
	result := -1
	kind := p.main_result != nil ? Lab_Kind.Obj : Lab_Kind.I64
	if len(p.rule_entries) > 0 {
		// Dispatch only to the checked roots in this build. The transport
		// lends the current row until we ask it for the next one.
		head := lab_mem_op(&main.b, .Loop)
		which := lab_con_words(&main, "sl_ir_rules_next", {}, .I64)
		done := lab_mem_op(&main.b, .When, .Void, lab_con_is(&main, which, -1))
		argc := lab_con_words(&main, "sl_ir_rules_count", {}, .I64)
		argv := lab_con_words(&main, "sl_ir_rules_parts", {}, .Obj)
		args := lab_con_arguments(&main, p.argv, lab_ir_layout(p.gen, t_string), argc, argv)
		if !main.ok do return false
		for name, i in p.rule_entries {
			fn := bodies[name]
			if fn == nil || len(fn.params) != 1 || fn.params[0] != .Obj || fn.result != .Str do return false
			next := lab_mem_op(&main.b, .Unless, .Void, lab_con_is(&main, which, i))
			said := lab_con_words(&main, name, {args}, .Obj)
			if !fn.takes[0] do lab_con_words(&main, "lab_release", {args})
			lab_con_words(&main, "sl_ir_rules_answer", {said})
			lab_con_words(&main, "lab_release", {said})
			back := lab_mem_op(&main.b, .Jump)
			main.fn.code[back].target = head
			lab_mem_land(&main.b, next)
		}
		lab_mem_op(&main.b, .Return, a = lab_mem_const(&main.b, 1))
		lab_mem_land(&main.b, done)
	} else if p.argv == nil {
		result = lab_con_words(&main, p.entry, {}, kind)
	} else {
		if len(entry.params) != 1 || entry.params[0] != .Obj do return false
		argc := lab_mem_op(&main.b, .Extend, .I64, 0, value = 1, width = 4)
		args := lab_con_arguments(&main, p.argv, lab_ir_layout(p.gen, t_string), argc, 1)
		if !main.ok do return false
		result = lab_con_words(&main, p.entry, {args}, kind)
		if !entry.takes[0] do lab_con_words(&main, "lab_release", {args})
	}
	panicking := -1
	if p.gen.tasks do panicking = lab_mem_op(&main.b, .Unless, .Void, lab_con_is(&main, lab_con_unwinding(&main), 0))
	if ct := p.main_result; ct != nil {
		layout, ok := lab_mem_layout(p.gen, ct)
		if !ok do return false
		tag := lab_mem_op(&main.b, .Read, .I64, result, value = 16, width = 1)
		fine := lab_mem_op(&main.b, .When, .Void, lab_con_is(&main, tag, 0))
		err := ct.type.args[1]
		failed := lab_con_load(&main, result, 16 + layout.payload, lab_ir_layout(p.gen, err))
		message := lab_con_failed(&main, err, failed)
		start_stop(&main)
		if !main.ok do return false
		lab_con_words(&main, "lab_release", {result})
		lab_ir_release_globals(&main, p)
		lab_con_words(&main, "sl_out_failed", {message})
		lab_mem_op(&main.b, .Return, a = lab_mem_const(&main.b, 1))
		lab_mem_land(&main.b, fine)
		lab_con_words(&main, "lab_release", {result})
	}
	if panicking >= 0 do lab_mem_land(&main.b, panicking)
	lab_ir_release_globals(&main, p)
	panicked := lab_mem_const(&main.b, 0)
	if p.gen.tasks do panicked = lab_mem_op(&main.b, .And, .I64, lab_con_words(&main, "sl_tasks_finish", {}, .I64), lab_mem_const(&main.b, 0xff))
	lab_ir_library_ends(&main, p)
	status := lab_con_words(&main, "sl_out_end", {panicked}, .I64)
	append(entries, lab_entry_end(&main.b, status))
	return true
}

// What isn't in every program: without these calls the linker leaves the scheduler out, and in a release what says the functions after a panic.
lab_ir_main_uses :: proc(main: ^Lab_Con, p: ^Lab_IR_Program) {
	if p.gen.tasks do lab_con_words(main, "sl_tasks_use", {})
	if p.release && lab_line_tables && lab_sanitizer == "" do lab_con_words(main, "sl_trace_use", {})
}

// What `main` does before the program's own: the collector's and sharing's tables, then each top-level `let` worked out at start.
lab_ir_main_start :: proc(main: ^Lab_Con, p: ^Lab_IR_Program) {
	if len(p.traces) > 0 {
		rows := lab_entry_symbol(&main.b, "sl_cycle_types")
		p.trace_count_at = lab_mem_op(&main.b, .Const, .I64, value = i64(len(p.traces)))
		lab_con_words(main, "sl_cycles_use", {rows, p.trace_count_at})
	}
	if len(p.shares) > 0 {
		rows := lab_entry_symbol(&main.b, "sl_share_types")
		p.share_count_at = lab_mem_op(&main.b, .Const, .I64, value = i64(len(p.shares)))
		lab_con_words(main, "sl_shares_use", {rows, p.share_count_at})
	}
	// A worker can read a global independently of any capture. Mark its
	// full graph before the next initializer can start a worker.
	if len(p.starts) != 0 {
		starting := start_static(main, "sl_starting")
		for binding in p.starts {
			name := p.gen.lets[binding]
			append(&main.texts, binding.name)
			label := lab_mem_op(&main.b, .Text, .I64, len(main.texts)-1)
			lab_mem_op(&main.b, .Write, .Void, starting, label, width = 8)
			value := lab_con_words(main, aprintf("lab_fn_%s", name), {}, .I64)
			start_stop(main)
			lab_mem_op(&main.b, .Write, .Void, start_static(main, name), value, width = 8)
			if p.gen.needs_shares && lab_ir_global_ref(binding.type) {
				lab_con_words(main, "sl_immortal_begin", {})
				lab_con_words(main, "sl_share_add", {value})
				lab_con_words(main, "sl_immortal_end", {})
			}
		}
		lab_mem_op(&main.b, .Write, .Void, starting, lab_mem_const(&main.b, 0), width = 8)
	}
}

lab_ir_release_globals :: proc(main: ^Lab_Con, p: ^Lab_IR_Program) {
	for binding in p.starts {
		if !lab_ir_global_ref(binding.type) do continue
		addr := start_static(main, p.gen.lets[binding])
		lab_con_words(main, "lab_release", {lab_mem_op(&main.b, .Read, .I64, addr, width = 8)})
	}
}

// What the program's libraries do last.
lab_ir_library_ends :: proc(main: ^Lab_Con, p: ^Lab_IR_Program) {
	if "log" in p.bundles do lab_con_words(main, "sl_log_finish", {})
	if "pgparse" in p.bundles do lab_con_words(main, "sl_pgparse_finish", {})
}

// What a test program does after its last test: the `let`s released, then what the libraries do last.
lab_ir_main_finish :: proc(main: ^Lab_Con, p: ^Lab_IR_Program) {
	lab_ir_release_globals(main, p)
	lab_ir_library_ends(main, p)
}

lab_ir_global_ref :: proc(t: ^Type) -> bool {
	return lab_reference(lab_kind(t)) || lab_result_inner(t) || lab_nullable(t) || lab_option_type(t) // the last in the box `lab_started_type` says
}

lab_ir_entries :: proc(p: ^Lab_IR_Program, entries: ^[dynamic]Lab_Function) -> string {
	if !lab_ir_tables(p.gen, entries) do return "unsupported table layout"
	// The query adapter stores a successful cursor in a SlHandle. Its last
	// owner clears the rows with the checked driver call of its engine.
	if driver := lab_ir_sql_driver(); driver != "" {
		for prefix in ([]string{"sl_sqlite_", "sl_pg_"}) {
			clear := aprintf("%sclear", prefix)
			if clear not_in p.bundles[driver] do continue
			drop := lab_con_close(p.gen, aprintf("sl_out_%sdrop_rows", prefix), clear)
			if drop == nil do return "unsupported row cleanup"
			append(entries, drop^)
		}
	}
	for _, order in p.orders do append(entries, order^)
	for _, converter in p.converters do append(entries, converter^)
	// Generate captured-closure walks once task and cycle discovery is complete.
	for e in lab_ir_names(p.method_adapters) {
		name, pair := e.key, e.value
		call := Lab_Call{symbol = name, result = .Obj, params = {.Obj}, takes = {true}}
		adapter := lab_ir_closure_convert(p.gen, &call, pair[0], pair[1], entries)
		if adapter == nil do return aprintf("unsupported callback result for `%s`", name)
		append(entries, adapter^)
	}
	for e in lab_ir_names(p.gen.lab_boxes) {
		box := e.value
		slot := lab_mem_slot_of(box.ct, box.type, "", "")
		shape := Lab_Mem_Shape{kind = .Fields, root = box.root, header = box.root ? 24 : 16, slots = {slot}}
		if !lab_ir_drop(p, entries, box.drop, "", shape, "`var`") do return aprintf("unsupported captured cell for `%s`", type_name(box.type))
	}
	for e in lab_ir_ctypes(p.ready) {
		ct := e.key
		if !e.value do return aprintf("unsupported layout for `%s`", type_name(ct.type))
		if ct.type.kind == .Named && ct.type.info == c.prelude.types["$LocalFrame"] && p.gen.tasks {
			frames := lab_con_frames(p.gen, ct.type, "frames_for_core")
			if frames == nil do return "unsupported task-local frame"
			frames.c_gives_address = true // as rt/tasks' `Frames_For_Core` does
			append(entries, frames^)
		}
		if is_decimal(ct.type) || lab_interface(ct.type) {
			slot := lab_mem_slot_of(ct, ct.type, "", "")
			if !lab_ir_drop(p, entries, ct.held_drop, "", {kind = .Fields, header = 16, slots = {slot}}) do return aprintf("unsupported box for `%s`", type_name(ct.type))
			continue
		}
		if (lab_extern_handle(ct.type) || lab_json_in(ct.type) || lab_json_out(ct.type) || lab_db_handle(ct.type)) && (lab_ir_bundled(ct.type.info.drops) || lab_ir_own_import(p.gen, ct.type.info.drops)) {
			drops := ct.type.info.drops
			// The program's own import is called by the name it was given: a static function's or a macro's entry, as a call of it is.
			drop := lab_con_close(p.gen, ct.drop_fn, lab_ir_own_import(p.gen, drops) ? p.gen.ir_only.imports[drops.decl] : drops.name)
			if drop == nil do return aprintf("unsupported handle cleanup for `%s`", type_name(ct.type))
			append(entries, drop^)
			if p.gen.needs_shares && !is_shared_handle(ct.type.info) {
				append(&p.shares, Lab_Share_Row{ct.drop_fn, "", aprintf("`%s`", type_name(ct.type))})
			}
			continue
		}
		shape, known := lab_con_shape_of(p.gen, ct)
		if !known do continue
		if ct.clone {
			clone := lab_con_clone(p.gen, ct)
			if clone == nil do return aprintf("unsupported clone for `%s`", type_name(ct.type))
			append(entries, clone^)
		}
		refuse := ""
		if shape.kind == .Fields || shape.kind == .Union do refuse = lab_ir_share_refusal(ct.type)
		if !lab_ir_drop(p, entries, ct.drop_fn, type_name(ct.type), shape, refuse) do return aprintf("unsupported memory walk for `%s`", type_name(ct.type))
	}
	for e in lab_ir_ctypes(p.gen.lab_mem_unions) {
		ct := e.key
		if ct.held_drop == "" do continue
		slot := lab_mem_slot_of(ct, ct.type, "", "")
		if !lab_ir_drop(p, entries, ct.held_drop, type_name(ct.type), {kind = .Fields, header = 16, slots = {slot}}) do return aprintf("unsupported union box for `%s`", type_name(ct.type))
	}
	for e in lab_ir_names(p.gen.lab_list_layouts) {
		key, layout := e.key, e.value
		slot := lab_mem_slot_of(layout.item, layout.item.type, "", "[]")
		at := layout.room ? 24 : 16
		shape := Lab_Mem_Shape{kind = .Items, root = layout.owner.root, header = at, slots = {slot}}
		if !lab_ir_drop(p, entries, layout.owner.drop_fn, type_name(layout.owner.type), shape) do return aprintf("unsupported list walk for `%s`", type_name(layout.owner.type))
		p.direct[aprintf("lab_field_%s_f_length", key)] = {kind = .Read, width = 8, value = i64(at)}
	}
	for e in lab_ir_numbers(p.shows) {
		id, t := e.key, e.value
		show := lab_con_show_fn(p.gen, lab_ir_layout(p.gen, t), t, id, "")
		if show == nil do return aprintf("unsupported display for `%s`", type_name(t))
		append(entries, show^)
	}
	print := lab_entry_begin("lab_print", 1)
	lab_entry_call(&print, "sl_print", {0}, .Void)
	append(entries, lab_entry_end(&print, lab_mem_const(&print, 0)))
	length := lab_entry_begin("lab_length", 1)
	length.fn.params[0], length.fn.code[0].kind = .Obj, .Obj
	append(entries, lab_entry_end(&length, lab_mem_op(&length, .Read, .I64, 0, value = 16, width = 8)))
	for name in ([]string{"lab_div", "lab_rem", "lab_byte_at", "lab_panic"}) {
		append(entries, lab_con_helper(p.gen, name)^)
	}
	if p.gen.tasks do append(entries, lab_con_helper(p.gen, "lab_unwound")^)
	// The slow paths implement the same count change for ordinary objects,
	// but the runtime expects the caller to handle a null reference.
	for name in ([]string{"retain", "release"}) {
		b := lab_entry_begin(aprintf("lab_%s", name), 1, .Void)
		b.fn.no_unwind = name == "retain"
		if !p.release {
			empty := lab_mem_op(&b, .When, .Void, lab_mem_op(&b, .Eq, .Bool, 0, lab_mem_const(&b, 0)))
			lab_entry_call(&b, aprintf("sl_%s_slow", name), {0}, .Void)
			lab_mem_land(&b, empty)
			append(entries, lab_entry_end(&b, 0))
			continue
		}
		// An address, as its callers say, to read through.
		b.fn.params[0], b.fn.code[0].kind = .Obj, .Obj
		empty := lab_mem_op(&b, .When, .Void, lab_mem_op(&b, .Eq, .Bool, 0, lab_mem_op(&b, .Const, .Obj)))
		done := lab_ir_count_inline(&b, name == "release")
		lab_entry_call_kinds(&b, aprintf("sl_%s_slow", name), LAB_ONE_ADDRESS[:], {0}, .Void)
		lab_mem_land(&b, empty)
		for branch in done do if branch != 0 do lab_mem_land(&b, branch)
		append(entries, lab_entry_end(&b, 0))
	}
	return ""
}

@(rodata, private = "file")
LAB_ONE_ADDRESS := [1]Lab_Kind{.Obj}

// In an optimized build, an object with no flags has its count changed here,
// as sloppy.h's sl_retain and sl_release do, and LLVM can inline that where
// it's needed. Only one with flags goes on to the slow path that follows.
// An SlObj starts with a 4-byte count and 2 bytes of flags. Gives the
// branches that skip the slow path, for the caller to land after it.
@(private = "file")
lab_ir_count_inline :: proc(b: ^Lab_Mem_Builder, release: bool) -> (done: [2]int) {
	flags := lab_mem_op(b, .Read, .I64, 0, value = 4, width = 2)
	slow := lab_mem_op(b, .Unless, .Void, lab_mem_op(b, .Eq, .Bool, flags, lab_mem_const(b, 0)))
	count := lab_mem_op(b, .Read, .I64, 0, value = 0, width = 4)
	changed := lab_mem_op(b, .Offset, .I64, count, lab_mem_const(b, 1), value = release ? -1 : 1)
	lab_mem_op(b, .Write, .Void, 0, changed, 0, 4)
	if release {
		// Freed when that was the last owner. The count read before the change is compared with 1, which
		// is what `--o->rc == 0` says of a 4-byte count: compared after, as an 8-byte word, LLVM keeps the
		// change in 8 bytes (a load, `dec` and store) where clang writes `decl (%rdi)` for sloppy.h's.
		done[1] = lab_mem_op(b, .Unless, .Void, lab_mem_op(b, .Eq, .Bool, count, lab_mem_const(b, 1)))
		lab_entry_call_kinds(b, "sl_free", LAB_ONE_ADDRESS[:], {0}, .Void)
	}
	done[0] = lab_mem_op(b, .Jump)
	lab_mem_land(b, slow)
	return
}

lab_ir_ref :: proc(name: string) -> Lab_Function {
	b := lab_entry_begin(name, name == "lab_ref_none" ? 0 : 1)
	b.fn.no_unwind = true
	switch name {
	case "lab_ref_none": return lab_entry_end(&b, lab_mem_const(&b, 0))
	case "lab_ref_present":
		zero := lab_mem_const(&b, 0)
		some := lab_mem_op(&b, .Unless, .Void, lab_mem_op(&b, .Eq, .Bool, 0, zero))
		lab_mem_op(&b, .Return, a = zero)
		lab_mem_land(&b, some)
		return lab_entry_end(&b, lab_mem_const(&b, 1))
	case "lab_ref_get_obj", "lab_ref_get_str", "lab_ref_cast":
		lab_entry_call(&b, "lab_retain", {0}, .Void)
	case "lab_ref_some_obj", "lab_ref_some_str":
	case: unreachable()
	}
	return lab_entry_end(&b, 0)
}

lab_ir_shape :: proc(g: ^Gen, call: ^Lab_Call, shape: Lab_Shape, entries: ^[dynamic]Lab_Function) -> ^Lab_Function {
	#partial switch shape.op {
	case .Unit:
		// The data object supplies just the immortal header and tag. Its
		// accessor, like all executable code here, goes through the writer.
		name := lab_ir_const_unit(g, shape.type, shape.index)
		b := lab_entry_begin(call.symbol, 0)
		fn := new(Lab_Function)
		fn^ = lab_entry_end(&b, lab_entry_symbol(&b, name))
		return fn
	case .Equal:
		of := shape.type
		if lab_nullable(of) do of = of.args[0]
		if !lab_ir_equality(g, lab_ir_layout(g, of), entries) do return nil
	case .ClosureConvert:
		return lab_ir_closure_convert(g, call, shape.other, shape.type, entries)
	case .TaskResult, .Compare, .Record, .Batch, .With, .Defaults, .Tag, .FieldTag, .OptionField, .WrappedOptionField,
	     .LiftField, .LiftHeld, .VariantField, .FloatField, .UnionField, .Exchange, .JsonHeld, .JsonWrap, .ReadRecord, .Detach, .Replace, .LetGo,
	     .OptionStoreRef, .OptionStoreInterface, .OptionStoreHeld, .OptionStorePair, .AtomStore, .PoolTokens:
	case: return nil
	}
	return lab_con_shape(g, call, shape, "")
}

// Close every edge before handing anything to a writer. Use the same
// verified logical signatures as the split path; substitute link names
// only when packing the module.
lab_ir_resolve :: proc(p: ^Lab_IR_Program, entries: ^[dynamic]Lab_Function, writer: ^Lab_Writing = nil, object := "",
                       helpers: ^[dynamic][]Lab_Function = nil) -> string {
	p.module.direct = &p.direct
	// A handle is closed while something can still use it only where the program closes it itself, and not by letting go of it.
	for _, site in p.gen.lab_externs do if closes_handle(site.f) do p.gen.lab_closed_by_hand[site.f] = true
	late := lab_testing // whether the writer waits for all of resolution before it packs the bodies
	bodies: map[string]^Lab_Function
	made: map[string]bool
	builtins: map[string]bool
	for &fn in p.module.functions do bodies[fn.name] = &fn
	if p.entry not_in bodies && !(lab_testing && p.entry == "") do return "missing main body"
	// Diagnose the first unsupported use in program order. Several
	// operations can require the same layout; map order isn't stable.
	for fn in p.module.functions {
		for call in fn.calls {
			t: ^Type
			if shape, ok := p.shapes[call.instance]; ok do t = shape.type
			else if part, ok := p.gen.lab_unions[call.instance]; ok do t = part.type
			if t != nil && !lab_ir_require(p.gen, t) do return aprintf("unknown layout for `%s`", type_name(t))
		}
	}
	if why := lab_ir_entries(p, entries); why != "" do return why
	// Stored receivers can occupy several words even when the lowered
	// method takes just one (e.g. a wrapper around an optional pointer).
	shown := make([dynamic]^Instance, 0, len(p.show_methods), context.temp_allocator)
	for _, inst in p.show_methods do append(&shown, inst)
	lab_ir_by_name(shown[:], proc(a: ^Instance) -> string {return a.name})
	for inst in shown {
		if lab_ir_layout(p.gen, inst.params[0]).heap do continue
		name := aprintf("lab_show_entry_%s", inst.name)
		if made[name] do continue
		entry := lab_con_entry(p.gen, inst, name, bodies[aprintf("lab_%s", inst.name)])
		if entry == nil do return aprintf("unsupported display entry for `%s`", type_name(inst.params[0]))
		append(entries, entry^)
		made[name] = true
	}
	for e in lab_ir_ctypes(p.interfaces) {
		ct, iface := e.key, e.value
		for ask in iface.lookups {
			lookup := lab_con_held_as(p.gen, ask.name, ask.cases[:])
			if lookup == nil do return "unsupported interface lookup"
			append(entries, lookup^)
		}
		for table in iface.tables {
			data := &p.const_data[table.data]
			if len(data.refs) != len(iface.slots) do return "incomplete interface table"
			data.bytes = make([]u8, 8*max(1, len(iface.slots)))
		}
	}
	for e in lab_ir_names(p.methods) {
		name, inst := e.key, e.value
		if !lab_ir_method_entry(p.gen, name, inst, bodies[aprintf("lab_%s", inst.name)], entries) {
			return aprintf("unsupported interface entry `%s`", inst.f.name)
		}
	}
	// Name every call first. That's all the program's bodies need of resolution, so they can go to the writer while the helpers their
	// calls reach are built: each once, in the order of the calls, and none of them reads the bodies' code.
	jobs := make([dynamic]Lab_IR_Job, 0, 4096)
	unnamed := "" // the first call that can't be named, which is said if no helper before it fails
	calls: for &fn in p.module.functions {
		job :: proc(jobs: ^[dynamic]Lab_IR_Job, fn: ^Lab_Function, call: ^Lab_Call, site: int, kind: Lab_IR_Job_Kind) -> ^Lab_IR_Job {
			append(jobs, Lab_IR_Job{call = call, site = site, kind = kind, fn = fn})
			return &jobs[len(jobs) - 1]
		}
		for &call, site in fn.calls {
			name := call.instance
			if call.deferred {
				if p.gen.tasks && (name == "fn_scope_cancel" || name == "fn_fixture_scope_cancel" || name == "fn_atom_unlock") {
					call.symbol = aprintf("lab_defer_%s", name)
					if !made[name] {
						job(&jobs, &fn, &call, site, .Runtime_Cleanup)
						made[name] = true
					}
					continue
				}
				body := bodies[aprintf("lab_%s", name)]
				if !strings.has_prefix(name, "fn_cleanup_") || body == nil ||
				   !lab_verify_same_signature({body.result, body.params[:], body.takes[:], body.records},
				                              {.I64, call.params, call.takes, call.records}) {
					unnamed = "unsupported deferred call"
					break calls
				}
				// A cleanup takes borrowed captures and returns a dummy
				// word. The defer site consumes no result.
				call.symbol = aprintf("lab_defer_%s", name)
				job(&jobs, &fn, &call, site, .Cleanup).body = body.name
				continue
			}
			if body := aprintf("lab_%s", name); body in bodies {
				call.symbol = body
			} else if ref := lab_ref_helper(&call); ref != "" {
				call.symbol = aprintf("lab_intrinsic_%s", name)
				if !made[ref] do append(entries, lab_ir_ref(ref))
				made[ref] = true
			} else {
				call.symbol = aprintf("lab_call_%s", name)
				if symbol, ok := p.symbols[name]; ok {
					if call.no_unwind && !lab_c_no_unwind(symbol) {
						unnamed = aprintf("no guard follows a call of `%s`", symbol)
						break calls
					}
					p.direct[call.symbol] = {kind = .Renamed, symbol = strings.clone_to_cstring(symbol)}
				} else if !made[name] {
					// A length read in place is what the writer needs to know now. Only a name that nothing else could be is settled here.
					if strings.has_prefix(name, "fn_bytes_length_") && !lab_ir_helper_known(p, &call) {
						p.direct[call.symbol] = {kind = .Read, width = 8, value = 16}
						continue
					}
					j := job(&jobs, &fn, &call, site, .Helper)
					if strings.has_prefix(name, "fn_bytes_length_") do late = true
					// What's made once for several names is made by the first call in order that needs it, decided here, so a helper
					// built off the main thread knows.
					_, global := p.globals[name]
					_, decimal := p.decimals[name]
					_, fixture := lab_ir_fixture_target(p, name)
					if inst, ok := p.builtins[name]; ok && !global && fixture == "" && name != LAB_COVER_ENTER && !decimal {
						target := inst.lent_name != "" ? inst.lent_name : inst.name
						j.first = !builtins[target]
						builtins[target] = true
					} else if strings.has_prefix(name, "fn_store_add_") || strings.has_prefix(name, "fn_store_sub_") {
						// A checked field store says which field from the body's code.
						if len(call.args) > 1 && call.args[1] >= 0 && call.args[1] < len(fn.code) {
							if at := fn.code[call.args[1]].b; at >= 0 && at < len(fn.fields) do j.field = fn.fields[at]
						}
						if lab_ir_helper_known(p, &call) {
							j.serial = true // a helper of another kind could come first
						} else {
							target := strings.has_prefix(name, "fn_store_sub_") ? "lab_store_sub" : "lab_store_add"
							j.first = !made[target]
							made[target] = true
						}
					} else if ext, ok := p.gen.lab_externs[name]; ok && ext.f.decl.is_blocking && p.gen.tasks && ext.f not_in p.gen.lab_blocking {
						j.serial = true // the first call of a blocking import makes what calls it on the pool, which the others call
					}
					made[name] = true
				}
			}
		}
	}
	// Which fields the bodies read in place. A field whose layout isn't known yet may be by the time its getter would be made, so the
	// writer waits for that, and it's settled last, as it was found.
	unsettled := make([dynamic]struct {fn: ^Lab_Function, field: Lab_Field, name: string}, context.temp_allocator)
	for &fn in p.module.functions {
		for field in fn.fields {
			name := aprintf("lab_field_%s_%s", field.owner, field.member)
			if name in p.direct do continue
			if at, ok := lab_known_field(p.gen, field.owner, field.member, field.result); ok {
				p.direct[name] = {kind = .Read, width = field.result == .Bool ? 1 : 8, value = i64(at)}
			} else {
				append(&unsettled, struct {fn: ^Lab_Function, field: Lab_Field, name: string}{&fn, field, name})
				late = true
			}
		}
	}
	if writer != nil && unnamed == "" do lab_ir_write_early(p, writer, object)
	if why := lab_ir_helpers(p, jobs[:], &bodies, &made, entries, helpers, late ? nil : writer); why != "" do return why
	if unnamed != "" do return unnamed
	if !lab_ir_main(p, bodies, entries) do return "unsupported main entry"
	for e in lab_ir_ctypes(p.interfaces) {
		ct, it := e.key, e.value
		if !it.debug && !it.named do continue
		cases := make([]Lab_Con_Held, len(it.tables), context.temp_allocator)
		for table, i in it.tables do cases[i] = {p.const_data[table.data].name, table.from}
		if it.named {
			body := lab_con_held_name(p.gen, aprintf("lab_held_name_%d", ct.id), cases)
			if body == nil do return "unsupported held type name"
			append(entries, body^)
		}
		if !it.debug do continue
		for limits in ([]bool{false, true}) {
			if limits && !p.gen.cut_used do continue
			name := aprintf("lab_held_%s_%d", limits ? "cut" : "show", ct.id)
			body := lab_con_held_show(p.gen, name, cases, limits)
			if body == nil do return aprintf("unsupported debug for `%s`", type_name(ct.type))
			append(entries, body^)
		}
	}
	for len(p.cuts) != 0 {
		ct := pop(&p.cuts)
		prim := ct.type.kind == .Prim ? prim_shown(ct, ct.type) : ""
		body := lab_con_cut_fn(p.gen, ct.type, aprintf("lab_cut_%d", ct.id), prim)
		if body == nil do return aprintf("unsupported debug limits for `%s`", type_name(ct.type))
		append(entries, body^)
	}
	for u in unsettled {
		field, name := u.field, u.name
		if name in p.direct || made[name] do continue
		if at, ok := lab_known_field(p.gen, field.owner, field.member, field.result); ok {
			p.direct[name] = {kind = .Read, width = field.result == .Bool ? 1 : 8, value = i64(at)}
		} else if getter := lab_con_getter(p.gen, name, field); getter != nil {
			append(entries, getter^)
			made[name] = true
		} else do return aprintf("%s:%d: unknown field layout `%s`", u.fn.file, u.fn.line, name)
	}
	return ""
}

// What resolution builds for a call, once it's named.
Lab_IR_Job_Kind :: enum u8 {Helper, Runtime_Cleanup, Cleanup}

Lab_IR_Job :: struct {
	call:  ^Lab_Call,
	site:  int,
	kind:  Lab_IR_Job_Kind,
	fn:    ^Lab_Function, // whose call it is: its code is read only until the writer packs it, and then
	line:  int, // where the call is, found before then if it's built later, or -1
	placed: bool, // whether `line` is that
	body:  string, // a cleanup's body
	field: Lab_Field, // what a checked field store writes
	first: bool, // whether it makes what a builtin's calls or checked field stores share
	serial: bool, // built on the main thread only, in order
	// Off the main thread: what it made, and whether it was all it would have done.
	made:  [dynamic]Lab_Function,
	err:   string,
	spec:  Lab_IR_Spec,
	ran:   bool,
}

// Where a job's call is, as lab_ir_site says.
@(private = "file")
lab_ir_job_site :: proc(job: ^Lab_IR_Job) -> string {
	if !job.placed do return lab_ir_site(job.fn^, job.site)
	return job.line < 0 ? "" : aprintf("%s:%d", job.fn.file, job.line)
}

// The body whose call it is, for what finds where in it a call is: once its code may be packed, one with only that call.
@(private = "file")
lab_ir_job_place :: proc(job: ^Lab_IR_Job) -> Lab_Function {
	if !job.placed do return job.fn^
	place := Lab_Function{file = job.fn.file}
	if job.line >= 0 {
		place.code = make([dynamic]Lab_Op, 1)
		place.code[0] = {op = .Call, a = job.site, line = job.line}
	}
	return place
}

// Finds where a job's call is while the body's code can be read, for building the helper once it can't.
lab_ir_job_placed :: proc(job: ^Lab_IR_Job) {
	if job.placed do return
	job.line = -1
	for op in job.fn.code do if op.op == .Call && op.a == job.site {
		job.line = op.line
		break
	}
	job.placed = true
}

// Whether a call to a name that's usually a length read could be a helper resolution makes, as `lab_ir_helper` tries those first.
@(private = "file")
lab_ir_helper_known :: proc(p: ^Lab_IR_Program, call: ^Lab_Call) -> bool {
	name := call.instance
	if _, symbol := lab_ir_fixture_target(p, name); symbol != "" do return true
	return name in p.globals || name == LAB_COVER_ENTER || name in p.decimals || name in p.builtins || name in p.gen.lab_shown ||
	       name in p.gen.lab_externs || name in p.gen.lab_dispatches || name in p.gen.lab_closures || name in p.gen.lab_results ||
	       name in p.gen.lab_unions || name in p.shapes || name in p.gen.lab_sums || name in p.gen.lab_lists
}

// Builds what a named call needs: see lab_ir_resolve.
lab_ir_helper :: proc(p: ^Lab_IR_Program, job: ^Lab_IR_Job, bodies: map[string]^Lab_Function, made: ^map[string]bool,
                      entries: ^[dynamic]Lab_Function) -> string {
	call, site, name := job.call, job.site, job.call.instance
	switch job.kind {
	case .Runtime_Cleanup:
		helper := lab_con_little(p.gen, call, lab_ir_job_place(job), site, false)
		if helper == nil do return "unsupported runtime cleanup"
		append(entries, helper^)
		return ""
	case .Cleanup:
		entry := lab_con_deferred(p.gen, call, job.body)
		if entry == nil do return "unsupported cleanup signature"
		append(entries, entry^)
		return ""
	case .Helper:
	}
	shape, known := p.shapes[name]
	helper: ^Lab_Function
	if global, ok := p.globals[name]; ok {
		c := Lab_Con{b = lab_entry_begin(call.symbol, 0)}
		value := -1
		if p.const_objects[global] {
			value = lab_entry_symbol(&c.b, global)
		} else {
			// A `bool`'s function says it in the lowest byte alone, and the start stored the whole word.
			value = lab_mem_op(&c.b, .Read, .I64, start_static(&c, global), width = call.result == .Bool ? 1 : 8)
			if lab_reference(call.result) do lab_entry_call(&c.b, "lab_retain", {value}, .Void)
		}
		helper = new(Lab_Function)
		helper^ = lab_entry_end(&c.b, value)
	} else if fixture, ok := lab_ir_fixture_call(p, call); ok {
		helper = fixture
	} else if name == LAB_COVER_ENTER {
		helper = lab_con_cover_enter(p.gen, call)
	} else if dec, ok := p.decimals[name]; ok {
		helper = lab_ir_decimal(p.gen, call, dec, lab_ir_job_site(job))
	} else if inst, ok := p.builtins[name]; ok {
		key := lab_ir_builtin_key(inst.f)
		placed := lab_bytes_checked(inst.f) || lab_mutlist_checked(inst.f) || lab_float_checked(inst.f) || lab_expect(inst.f)
		at := placed ? lab_ir_job_site(job) : ""
		// A builtin operates on stored values. Adapt the body's
		// nullable, pair and box conventions at the call site.
		if job.first {
			if key == ".debug" {
				write := lab_con_cut_at(p.gen, inst.params[0], aprintf("%s_writes", inst.name), true)
				if write == nil do return aprintf("unsupported debug value: `%s`", type_name(inst.params[0]))
				append(entries, write^)
			}
			body := lab_con_builtin(p.gen, inst, key, lab_ir_layout(p.gen, inst.ret), p.choices[inst])
			if body == nil do return aprintf("no IR builtin for `%s`", key)
			append(entries, body^)
		}
		helper = lab_con_callee(p.gen, call, inst, at)
	} else if strings.has_prefix(name, "fn_weak_new_") || strings.has_prefix(name, "fn_weak_get_") {
		helper = lab_con_weak(p.gen, call)
	} else if strings.has_prefix(name, "fn_assert_show_") {
		helper = lab_con_assert_show(p.gen, call, p.gen.lab_shown[name])
	} else if strings.has_prefix(name, "fn_assert_") {
		helper = lab_con_assert(p.gen, call, lab_ir_job_place(job), site)
	} else if t, ok := p.gen.lab_shown[name]; ok {
		// Discovery can register the formatter of a wrapper's
		// underlying type. lab_con_show checks that exact target.
		helper = lab_con_format(p.gen, call, t)
	} else if ext, ok := p.gen.lab_externs[name]; ok {
		if f := ext.f; f.decl.is_blocking && p.gen.tasks && f not_in p.gen.lab_blocking {
			own := lab_ir_own_import(p.gen, f)
			if !lab_ir_bundled(f) && !own do return "unsupported blocking import"
			// Text C gives back is copied on the thread that called it.
			runtime := !own && f.pkg.lib.lends_strings
			ret := canon(f.ret)
			// What `frees` names frees C's own, so that's what comes back, and it's copied and freed on the task's thread: see lab_con_extern.
			freed := f.decl.c_sig != nil && f.decl.c_sig.frees_fn != nil
			copied := !runtime && !freed && (ret.kind == .Prim && ret.prim == .String ||
			                                 ret.kind == .Named && ret.info == option_info && canon(ret.args[0]).kind == .Prim)
			// `T.f` and `f` can both be the same C function, with a thunk each.
			thunk_name := f.decl.owner != "" ? aprintf("lab_blocking_%s_%s", f.decl.owner, f.name) : aprintf("lab_blocking_%s", f.name)
			thunk := lab_con_blocking(p.gen, thunk_name, f, ext.name, copied, runtime)
			if thunk == nil do return aprintf("unsupported blocking import `%s`", f.name)
			append(entries, thunk^)
			p.gen.lab_blocking[f] = thunk.name
		}
		helper = lab_con_extern(p.gen, call, ext)
	} else if method, ok := p.gen.lab_dispatches[name]; ok {
		helper = method.ask.target != nil ? lab_con_ask(p.gen, call, method) : lab_con_method(p.gen, call, method)
	} else if closure, ok := p.gen.lab_closures[name]; ok {
		if strings.has_prefix(name, "fn_cancel_run_") {
			entry := lab_ir_cancel_work(p.gen, closure)
			if entry == nil do return "unsupported cancellation callback"
			append(entries, entry^)
			helper = lab_con_little(p.gen, call, lab_ir_job_place(job), site, false)
		} else do helper = lab_ir_closure_entry(p, call, closure, bodies, entries)
	} else if part, ok := p.gen.lab_results[name]; ok {
		if part.op == .Indirect {
			if !lab_ir_signature(p.gen, part.signature) do return "unsupported result callback"
			helper = lab_con_through(p.gen, call, part.signature)
		} else do helper = lab_con_result_body(p.gen, call, part)
	} else if part, ok := p.gen.lab_unions[name]; ok {
		helper = lab_con_union(p.gen, call, part)
	} else if known && (shape.op == .Channel && p.gen.tasks || shape.op == .JsonNew || shape.op == .RangeLength) {
		helper = lab_con_shape(p.gen, call, shape, lab_ir_job_site(job))
	} else if known {
		helper = lab_ir_shape(p.gen, call, shape, entries)
	} else if sum, ok := p.gen.lab_sums[name]; ok {
		helper = strings.has_prefix(name, "fn_defer_update_") ? lab_con_defer_update(p.gen, call, sum) : lab_con_sum(p.gen, call, sum)
	} else if list, ok := p.gen.lab_lists[name]; ok && (list.key in p.gen.lab_list_layouts || list.key in p.gen.lab_table_rooms) {
		helper = lab_con_list(p.gen, call, list)
	} else if strings.has_prefix(name, "fn_store_add_") || strings.has_prefix(name, "fn_store_sub_") {
		// A task's checked compound assignment writes back even on overflow.
		field := job.field
		at, ok := lab_known_field(p.gen, field.owner, field.member, .I64)
		if !ok || !field.mutable || field.result != .I64 do return "unsupported checked field store"
		sub := strings.has_prefix(name, "fn_store_sub_")
		target := sub ? "lab_store_sub" : "lab_store_add"
		first := job.first
		if job.serial {
			first = !made[target]
			made[target] = true
		}
		if first do append(entries, lab_con_helper(p.gen, target)^)
		append(entries, lab_store_entry({call.symbol, lab_ir_job_site(job), at, sub}))
		return ""
	} else if strings.has_prefix(name, "fn_panic_string_") {
		helper = lab_con_panic_string(p.gen, call, lab_ir_job_site(job))
	} else if strings.has_prefix(name, "fn_panic_any_") {
		helper = lab_con_panic_any(p.gen, call)
	} else if strings.has_prefix(name, "fn_char_at_") {
		c: Lab_Con
		if !lab_con_adapter(&c, p.gen, call) do return "invalid charAt call"
		lab_con_set_where(&c, lab_ir_job_site(job))
		ch := lab_con_words(&c, "sl_string_char_at", {0, 1}, .I64)
		lab_mem_op(&c.b, .Return, a = lab_mem_op(&c.b, .Extend, .I64, ch, width = 4))
		helper = lab_con_end(&c)
	} else if strings.has_prefix(name, "fn_bytes_at_") {
		helper = lab_con_byte_at(p.gen, call, lab_ir_job_site(job))
	} else if strings.has_prefix(name, LAB_BYTES_CHECK) {
		c: Lab_Con
		if len(call.params) != 2 || !lab_con_adapter(&c, p.gen, call) || c.fn.params[0] != .Obj do return "invalid check of a position in Bytes"
		lab_con_check(&c, "sl_bytes_index_unfit", lab_ir_job_site(job), 1, lab_mem_op(&c.b, .Read, .I64, 0, value = 16, width = 8))
		helper = lab_con_end(&c)
	} else if strings.has_prefix(name, "fn_bytes_set_") {
		helper = lab_con_byte_set(p.gen, call, lab_ir_job_site(job))
	} else if strings.has_prefix(name, "fn_bytes_length_") {
		if lab_ir_may_write() do p.direct[call.symbol] = {kind = .Read, width = 8, value = 16}
		return ""
	} else if name in p.gen.lab_same_panics || strings.has_prefix(name, "fn_text_") || strings.has_prefix(name, "fn_expect_") ||
	          strings.has_prefix(name, "fn_sl_json_") || strings.has_prefix(name, "fn_sl_bytes_") ||
	          strings.has_prefix(name, "fn_caller_") || name == "fn_str_none" ||
	          name == "fn_scope_new" || name == "fn_scope_wait" || name == "fn_fixture_scope_end" || name == "fn_atom_panic_held" ||
	          name == "fn_bytes_wrap" || name == "fn_bytes_equal" || strings.has_prefix(name, "fn_bytes_byte_") ||
	          name == "fn_bytes_raw" || name == "fn_duration_scale" ||
	          name == "fn_peek_char" || name == "fn_char_width" || name == "fn_grapheme_end" || strings.has_prefix(name, "fn_box_") ||
	          name == "fn_bool_equal" || name == "fn_option_equal" ||
	          name == "fn_defer_i64" || name == "fn_defer_i64_get" || name == "fn_defer_i64_set" ||
	          strings.has_prefix(name, "fn_defer_ref") ||
	          name == "fn_sql_flag" || name == "fn_sql_flag_get" || name == "fn_sql_flag_set" ||
	          name == "fn_pool_watch" || name == "fn_pool_watch_get" || name == "fn_pool_watch_set" ||
	          strings.has_prefix(name, "fn_f64_") || strings.has_prefix(name, "fn_f32_") {
		helper = lab_con_little(p.gen, call, lab_ir_job_place(job), site, strings.has_prefix(name, "fn_text_slice_"))
	}
	if helper != nil {
		helper.no_unwind = call.no_unwind
		append(entries, helper^)
	} else if t, shown := p.gen.lab_shown[name]; shown && strings.has_prefix(name, "fn_assert_show_") {
		return aprintf("%s: showing a `%s` in an assertion isn't supported yet", lab_ir_job_site(job), type_name(t))
	} else {
		return aprintf("%s: a part of this isn't supported yet (the compiler's `%s`)", lab_ir_job_site(job), name)
	}
	return ""
}

// Puts what resolution made, here and in `helpers`' parts, in an order of names, so the objects don't depend on where the heap was.
lab_ir_name_order :: proc(entries: ^[dynamic]Lab_Function, helpers: [][]Lab_Function) {
	// Resolution walks maps keyed by addresses. Put what it made in an order
	// of names, so the objects don't depend on where the heap was. What was
	// made on other threads is in their parts, and taken from there.
	made := len(entries^)
	for part in helpers do made += len(part)
	all := make([]^Lab_Function, made)
	for &f, i in entries^ do all[i] = &f
	made = len(entries^)
	for part in helpers {
		for &f in part {
			all[made] = &f
			made += 1
		}
	}
	lab_ir_sorting = all
	// By a hash of the name, which is quick to compare, with the index in
	// the low bits. Two names with the same hash are put in order by name.
	assert(len(all) < 1 << 20)
	order := make([]u64, len(all))
	for f, i in all do order[i] = hash.fnv64a(transmute([]u8)f.name) &~ (1 << 20 - 1) | u64(i)
	lab_radix_sort(order)
	for i in 1 ..< len(order) {
		if order[i] >> 20 != order[i-1] >> 20 do continue
		slice.sort_by(order, proc(a, b: u64) -> bool {
			return a >> 20 < b >> 20 || a >> 20 == b >> 20 && lab_ir_sorting[a & (1 << 20 - 1)].name < lab_ir_sorting[b & (1 << 20 - 1)].name
		})
		break
	}
	sorted := make([dynamic]Lab_Function, len(all))
	for item, i in order do sorted[i] = all[item & (1 << 20 - 1)]^
	entries^ = sorted
}

@(private = "file")
lab_ir_sorting: []^Lab_Function

// core:slice's sort calls back for each comparison, which is slow for many keys.
@(private = "file")
lab_radix_sort :: proc(keys: []u64) {
	other := make([]u64, len(keys), context.temp_allocator)
	from, to := keys, other
	for shift := uint(0); shift < 64; shift += 16 {
		counts := make([]int, 1 << 16 + 1, context.temp_allocator)
		for k in from do counts[(k >> shift) & 0xffff + 1] += 1
		for i in 1 ..< len(counts) do counts[i] += counts[i-1]
		for k in from {
			bucket := (k >> shift) & 0xffff
			to[counts[bucket]] = k
			counts[bucket] += 1
		}
		from, to = to, from
	}
	// Four passes leave the result where it started.
}
