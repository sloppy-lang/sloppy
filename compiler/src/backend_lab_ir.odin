#+build !wasi
package sloppy

import "core:fmt"
import "core:hash"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"

lab_runtime_id :: proc() -> string {
	// The optional debug cut library has its own stamp.
	return aprintf("%s:%s:%s:%s:%s:%s", lab_runtime_prefix(), sha256_hex(transmute([]u8)RUNTIME_PARTS[0]),
	               sha256_hex(transmute([]u8)RUNTIME_H), sha256_hex(transmute([]u8)RUNTIME_VECTOR_H),
	               sha256_hex(transmute([]u8)UNICODE_LIB.c), sha256_hex(transmute([]u8)UNICODE_LIB.h))
}

// These are program code too. In particular the runtime supplies neither a
// main nor wrappers for print, reference operations or checked arithmetic.
lab_ir_main :: proc(p: ^Lab_IR_Program, bodies: map[string]^Lab_Function, entries: ^[dynamic]Lab_Function) -> bool {
	if lab_testing do return lab_ir_tests_main(p, entries)
	entry := bodies[p.entry]
	main := Lab_Con{b = lab_entry_begin("main", 2), into = -1}
	main.g = p.gen
	main.fn.params[1], main.fn.code[1].kind = .Obj, .Obj
	main.fn.frame = "main"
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

// What `main` does before the program's own: the collector's and sharing's tables, then each top-level `let` worked out at start.
lab_ir_main_start :: proc(main: ^Lab_Con, p: ^Lab_IR_Program) {
	if len(p.traces) > 0 {
		lab_con_words(main, "sl_cycles_use", {lab_entry_symbol(&main.b, "sl_cycle_types"), lab_mem_const(&main.b, len(p.traces))})
	}
	if len(p.shares) > 0 {
		lab_con_words(main, "sl_shares_use", {lab_entry_symbol(&main.b, "sl_share_types"), lab_mem_const(&main.b, len(p.shares))})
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
	return lab_reference(lab_kind(t)) || is_decimal(t) || lab_interface(t) || lab_nullable(t)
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
			append(entries, frames^)
		}
		if is_decimal(ct.type) || lab_interface(ct.type) {
			slot := lab_mem_slot_of(ct, ct.type, "", "")
			if !lab_ir_drop(p, entries, ct.held_drop, "", {kind = .Fields, header = 16, slots = {slot}}) do return aprintf("unsupported box for `%s`", type_name(ct.type))
			continue
		}
		if (lab_extern_handle(ct.type) || lab_json_in(ct.type) || lab_json_out(ct.type) || lab_db_handle(ct.type)) && (lab_ir_bundled(ct.type.info.drops) || lab_ir_own_import(p.gen, ct.type.info.drops)) {
			drops := ct.type.info.drops
			drop := lab_con_close(p.gen, ct.drop_fn, drops.decl != nil && drops.decl.drops_only ? p.gen.ir_only.imports[drops.decl] : drops.name)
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
		if lab_ref_option(of) do of = of.args[0]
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

// Starts writing the program's bodies, once every call in them is named. The writer has the literals as they are now: a helper can add
// more, which are checked on their own once all are made. It packs the bodies once it's told nothing else reads their code: see
// lab_ir_helpers.
@(private = "file")
lab_ir_write_early :: proc(p: ^Lab_IR_Program, w: ^Lab_Writing, object: string) {
	w.module = p.module
	w.module.data = slice.clone(p.gen.lab_data[:])
	w.wait = true
	lab_write(w, object, true, true)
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
			value = lab_mem_op(&c.b, .Read, .I64, start_static(&c, global), width = 8)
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
			// As blocking_extern_call: text C gives back is copied on the thread that called it.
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
		lab_entries(entries, nil, nil, nil, nil, {{call.symbol, lab_ir_job_site(job), at, sub}}, nil)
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
	} else if strings.has_prefix(name, "fn_bytes_set_") {
		helper = lab_con_byte_set(p.gen, call, lab_ir_job_site(job))
	} else if strings.has_prefix(name, "fn_bytes_length_") {
		if lab_ir_may_write() do p.direct[call.symbol] = {kind = .Read, width = 8, value = 16}
		return ""
	} else if name in p.gen.lab_same_panics || strings.has_prefix(name, "fn_text_") || strings.has_prefix(name, "fn_expect_") ||
	          strings.has_prefix(name, "fn_sl_json_") || strings.has_prefix(name, "fn_sl_bytes_") ||
	          strings.has_prefix(name, "fn_caller_") || name == "fn_str_none" ||
	          name == "fn_scope_new" || name == "fn_scope_wait" || name == "fn_fixture_scope_end" || name == "fn_atom_panic_held" ||
	          name == "fn_bytes_wrap" || name == "fn_bytes_equal" || name == "fn_bytes_byte" ||
	          name == "fn_bytes_raw" || name == "fn_option_recast" || name == "fn_duration_scale" ||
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
		append(entries, helper^)
	} else if t, shown := p.gen.lab_shown[name]; shown && strings.has_prefix(name, "fn_assert_show_") {
		return aprintf("%s: no IR implementation for showing a `%s` in an assertion", lab_ir_job_site(job), type_name(t))
	} else {
		return aprintf("%s: no IR implementation for `%s`", lab_ir_job_site(job), name)
	}
	return ""
}

lab_ir_ask :: proc(file: ^Source_File, runtime, plugin: string, release: bool, checking := false) -> string {
	base := os.get_env("TMPDIR", context.temp_allocator)
	if base == "" do base = "/tmp"
	template := strings.clone_to_cstring(aprintf("%s/sloppy-eval-XXXXXX", base))
	if posix.mkdtemp(([^]u8)(rawptr(template))) == nil do return "can't create evaluator directory"
	defer os.remove_all(string(template))
	names, staged := rule_root_names, lab_stage_on
	defer rule_root_names, lab_stage_on = names, staged
	// A check goes on with the program as it was, as it does after the C rule runner's: see `ask_instance_rules`.
	kept: Kept_Gen
	if checking do kept = keep_gen()
	defer if kept.g != nil do restore_gen(kept)
	lab_stage_on = false
	runner := Lab_IR_Runner{runtime = runtime, plugin = plugin, release = release, binary = aprintf("%s/ask", string(template)), checking = checking}
	run_pending_rules(file, &runner)
	return runner.problem
}

// Discovery usually reaches the state the last build's final pass started
// from. Start there, while a copy of this process makes the passes before it
// from scratch. The pass counts only if it is stable and the copy reaches
// exactly that state, without a question or a diagnostic on the way. Then it
// is the pass a walk from scratch ends with. Otherwise it is dropped.
// A stable pass is used at once, and `copy` says where the copy will answer:
// lab_ir_confirm reads that answer before anything is linked.
lab_ir_ahead :: proc(file: ^Source_File, p: ^Lab_IR_Program, copy: ^Lab_IR_Copy) -> (problem: string, taken: bool) {
	data, err := os.read_entire_file(lab_ir_passes_path, context.temp_allocator)
	if err != nil do return
	remembered := string(data)
	rest := remembered
	start := Lab_IR_Start{once = true}
	marks: [dynamic]string
	first := strings.split_lines_iterator(&rest) or_return
	switch first {
	case "tasks true": start.tasks = true
	case "tasks false":
	case: return
	}
	for line in strings.split_lines_iterator(&rest) {
		if !strings.has_prefix(line, "mark ") do return
		append(&marks, line[len("mark "):])
	}
	start.marks = marks[:]
	if len(pending_rules) != 0 || len(comptime_uses) != 0 || program_has_errors(file) do return
	// What the pass analyzes it writes all over memory. Done before the fork, the child's copy and ours still share those pages, rather than
	// each being copied as the pass writes it. A build that doesn't fork analyzes each function as the pass reaches it, while it's at hand.
	lab_ir_analyze_walked(file)
	lab_stage("analyze")
	ends: [2]posix.FD
	if posix.pipe(&ends) != .OK do return
	pid := posix.fork()
	if pid == 0 {
		posix.close(ends[0])
		if quiet := posix.open("/dev/null", {.WRONLY}); quiet >= 0 {
			posix.dup2(quiet, 1)
			posix.dup2(quiet, 2)
		}
		lab_stage_on = false
		copy := Lab_IR_Program{imports = p.imports, facts = p.facts}
		walk := Lab_IR_Start{until = remembered}
		lab_ir_program(file, &copy, nil, &walk)
		if walk.reached do posix.write(ends[1], raw_data(remembered), len(remembered))
		posix._exit(0)
	}
	posix.close(ends[1])
	if pid < 0 {
		posix.close(ends[0])
		return
	}
	posix.fcntl(ends[0], .SETFD, posix.FD_CLOEXEC)
	problem = lab_ir_program(file, p, nil, &start)
	taken = start.stable && start.state == remembered && len(pending_rules) == 0 && len(comptime_uses) == 0 && !program_has_errors(file)
	if taken {
		copy^ = {pid = pid, answer = ends[0], remembered = remembered}
		return
	}
	posix.kill(pid, .SIGKILL)
	for posix.waitpid(pid, nil, {}) < 0 && posix.errno() == .EINTR {}
	posix.close(ends[0])
	// Diagnostics from the dropped pass come again from scratch, as in
	// generate_c. A question it raised stays and is asked as usual.
	for source in files_with_errors(file) do resize(&source.diagnostics, 0)
	lab_stage("dropped")
	return "", false
}

// The copy of this process walking from scratch, whose answer is still to come.
Lab_IR_Copy :: struct {
	pid:        posix.pid_t,
	answer:     posix.FD,
	remembered: string,
}

// Whether the copy reached the state the pass was made from. Until it
// says so, nothing made from that pass is linked or reported.
lab_ir_confirm :: proc(copy: ^Lab_IR_Copy) -> bool {
	if copy.pid <= 0 do return true
	reached := make([dynamic]u8, context.temp_allocator)
	buffer: [4096]u8
	for {
		n := posix.read(copy.answer, &buffer[0], len(buffer))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 do break
		append(&reached, ..buffer[:n])
	}
	for posix.waitpid(copy.pid, nil, {}) < 0 && posix.errno() == .EINTR {}
	posix.close(copy.answer)
	copy.pid = 0
	if string(reached[:]) == copy.remembered {
		posix.utimes(strings.clone_to_cstring(lab_ir_passes_path, context.temp_allocator), nil)
		lab_stage("confirmed")
		return true
	}
	lab_stage("dropped")
	return false
}

// The copy didn't reach the state this build started from, after the build
// went on as if it would. What was made from it is thrown away by building
// again in a fresh process that walks from scratch, as a build that drops
// the guess at once does; it remembers the state it ends with.
lab_ir_start_over :: proc(dir: string) -> string {
	if dir != "" do os.remove_all(dir)
	argv := make([]cstring, len(os.args) + 1)
	for arg, i in os.args do argv[i] = strings.clone_to_cstring(arg)
	posix.setenv(LAB_IR_FROM_SCRATCH, "1", true)
	// What a watcher hears the build on is for this process and so for its next image, which `--watch-inputs` names again: it's closed on
	// exec only for the runs of itself that a project's packages start.
	if watch_inputs_fd >= 0 do posix.fcntl(watch_inputs_fd, .SETFD, 0)
	posix.execv("/proc/self/exe", raw_data(argv))
	return "can't build again from scratch"
}

// Set only for the process lab_ir_start_over starts.
@(private = "file")
LAB_IR_FROM_SCRATCH :: "SLOPPY_LAB_FROM_SCRATCH"

// Keeps the state the final pass started from, for the next build.
lab_ir_remember :: proc(state: string) {
	if state == "tasks false\n" {
		os.remove(lab_ir_passes_path)
		return
	}
	if make_directories(filepath.dir(lab_ir_passes_path)) == nil do try_write_atomic(lab_ir_passes_path, state)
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

// Where a linked evaluator is kept, or nothing without a cache. The key
// covers the compiler, the linker, each argument, and the contents of each
// object and archive it reads: what the writer wrote, and what of the kit's
// runtime and prepared C it links, but not the rest of the kit.
lab_ir_kept_link :: proc(command: []string, dir, output, linker: string, kit: ^Lab_Kit) -> string {
	runtime := kit.runtime
	base, compiler := cache_dir(context.temp_allocator), compiler_identity()
	if base == "" || compiler == "" do return ""
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "strict-link-2\x00")
	strings.write_string(&b, compiler)
	info, err := os.stat(linker, context.temp_allocator)
	if err != nil do return ""
	fmt.sbprintf(&b, "\x00%d:%v", info.size, info.modification_time)
	// A kit's own ld.lld is a small program, and lld itself is in llvm.so beside it: see backend_kit_link.odin. It's known by those two, wherever the kit is.
	own_linker := false
	if slash := strings.last_index_byte(linker, '/'); slash >= 0 {
		if lld, lld_err := os.stat(tprintf("%s/llvm.so", linker[:slash]), context.temp_allocator); lld_err == nil {
			fmt.sbprintf(&b, "\x00%d:%v", lld.size, lld.modification_time)
			own_linker = true
		}
	}
	for arg in command {
		strings.write_byte(&b, 0)
		if arg == output || own_linker && arg == linker {
			strings.write_string(&b, arg == output ? "@OUTPUT@" : "@LINKER@")
			continue
		}
		// The objects of this build are in a directory with a new name each time, and the kit is known by what's in it, wherever it is.
		in_kit := strings.has_prefix(arg, runtime) && len(arg) > len(runtime) && arg[len(runtime)] == '/'
		strings.write_string(&b, strings.has_prefix(arg, dir) ? arg[len(dir):] : in_kit ? tprintf("@KIT@%s", arg[len(runtime):]) : arg)
		digest: string
		if in_kit {
			// Checked against the manifest earlier in this build, or a package's own C prepared into the kit, against its own.
			digest = kit.manifest[arg[len(runtime)+1:]]
			if digest == "" do digest, _ = lab_kit_file_digest(kit, arg)
		} else if strings.has_prefix(arg, dir) {
			data, read_err := os.read_entire_file(arg, context.temp_allocator)
			if read_err != nil do return ""
			digest = sha256_hex(data)
		} else if strings.has_prefix(arg, "/") && (strings.has_suffix(arg, ".o") || strings.has_suffix(arg, ".a")) {
			// A package's prepared archive, checked earlier in this build, or the system's startup files.
			found, ok := lab_kit_file_digest(kit, arg)
			if !ok do return ""
			digest = found
		} else do continue
		if digest == "" do return ""
		strings.write_byte(&b, ':')
		strings.write_string(&b, digest)
	}
	return fmt.aprintf("%s/rule-runner/strict-%s", base, sha256_hex(transmute([]u8)strings.to_string(b))[:32])
}

// Copies an executable, through a name of its own so a reader never sees
// part of one.
lab_ir_copy :: proc(from, to: string) -> bool {
	data, err := os.read_entire_file(from, context.temp_allocator)
	if err != nil do return false
	if make_directories(filepath.dir(to)) != nil do return false
	unfinished := private_name(to)
	if os.write_entire_file(unfinished, data) != nil do return false
	if posix.chmod(strings.clone_to_cstring(unfinished, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP, .IROTH, .IXOTH}) != .OK || os.rename(unfinished, to) != nil {
		os.remove(unfinished)
		return false
	}
	posix.utimes(strings.clone_to_cstring(from, context.temp_allocator), nil)
	return true
}

lab_ir_build :: proc(file: ^Source_File, runtime, plugin, output: string, show_time, release: bool, roots: []Rule_Root = nil) -> (problem: string) {
	// A build-time evaluator a test program asks for is a program of its own.
	testing, tests := lab_testing, lab_test_roots
	if len(roots) > 0 do lab_testing, lab_test_roots = false, nil
	defer lab_testing, lab_test_roots = testing, tests
	// An evaluator is built plain, with the plain runtime's packages, whatever the program is built with.
	sanitizer, sim := lab_sanitizer, lab_sim
	if len(roots) > 0 do lab_sanitizer, lab_sim = "", false
	defer lab_sanitizer, lab_sim = sanitizer, sim
	// And for this machine, with its runtime, whatever the program is built for: it runs here, while the program builds.
	target, static := lab_target, lab_static
	if len(roots) > 0 do lab_target, lab_static = {}, false
	defer lab_target, lab_static = target, static
	ask_runtime, ask_plugin := runtime, plugin
	if lab_target.triple != "" do ask_runtime, ask_plugin = lab_target.host_runtime, lab_target.host_plugin
	from_scratch := false
	if len(roots) == 0 && os.get_env(LAB_IR_FROM_SCRATCH, context.temp_allocator) == "1" {
		from_scratch = true
		posix.unsetenv(LAB_IR_FROM_SCRATCH)
	}
	// Until the copy that walks from scratch agrees, a problem found since
	// may be one a walk from scratch wouldn't have.
	copy: Lab_IR_Copy
	defer if copy.pid > 0 && !lab_ir_confirm(&copy) do problem = lab_ir_start_over("")
	if len(roots) == 0 && (len(pending_rules) > 0 || len(comptime_uses) > 0) {
		if why := lab_ir_ask(file, ask_runtime, ask_plugin, release); why != "" do return why
		stop_on_errors(file)
		lab_stage("ask")
	}
	if len(pending_rules) != 0 do return aprintf("unsupported: compile-time evaluations need IR: rule of `%s`", pending_rules[0].info.name)
	if len(comptime_uses) != 0 do return aprintf("unsupported: compile-time evaluations need IR: inline for in `%s`", comptime_uses[0].f.name)
	if !strings.has_prefix(runtime, "/") do return "SLOPPY_LAB_IR_ONLY must name an absolute runtime directory"
	// A sanitized build reads the kit's sanitized runtime and writes through LLVM; what it asks of an evaluator is built plain.
	runtime, plugin := runtime, plugin
	sanitized := lab_sanitizer != ""
	if lab_kit_variant() != "" {
		variant, writer, why := lab_sanitized_kit(runtime, plugin)
		if why != "" do return why
		runtime, plugin = variant, writer
	}
	// Source stamps identify the compiler's runtime. The manifest catches
	// a partial deployment or a recipe or object from another preparation.
	// What this compiler checked of the kit before is taken on trust: see backend_lab_kit.odin.
	kit := lab_kit_open(runtime)
	defer lab_kit_keep(kit)
	if id, known := lab_kit_stamp(kit, "runtime.id"); !known && !lab_kit_stamp_right(kit, "runtime.id", id, lab_runtime_id()) {
		return "missing or stale runtime; run prepare29.py for this compiler"
	}
	if kit.problem != "" do return kit.problem
	if !path_exists(plugin) do return aprintf("missing writer %s; set SLOPPY_LAB_PLUGIN to the kit's %s", plugin, release ? "llvm.so" : "native.so")
	artifacts := kit.manifest
	// `--static` links this machine's runtime as link-static.txt says.
	recipe := lab_static ? "link-static.txt" : "link.txt"
	text, read_err := os.read_entire_file(aprintf("%s/%s", runtime, recipe), context.temp_allocator)
	if read_err != nil do return aprintf("missing %s; run prepare29.py", recipe)
	if sha256_hex(text) != artifacts[recipe] do return aprintf("stale %s; run prepare29.py", recipe)
	lines := strings.split_lines(strings.trim_space(string(text)))
	// A kit carried from another machine names this one's linker inputs by words a build replaces: see backend_kit_link.odin.
	found_lines, link_why := kit_link_lines(lines, plugin)
	if link_why != "" do return link_why
	lines = found_lines
	if len(lines) == 0 || !strings.has_prefix(lines[0], "/") ||
	   !(strings.has_suffix(lines[0], "/ld.lld") || strings.has_suffix(lines[0], "/ld")) {return "expected an absolute linker in link.txt"}
	imports, archives, prepared, err := lab_ir_imports(runtime, kit)
	if err != "" do return strings.has_prefix(err, LAB_IR_WRONG) ? err : aprintf("unsupported: %s", err)
	// A test program's results depend on all it links, which `--since` keeps its records by and a watcher watches.
	if lab_testing {
		since_kit = lab_kit_identity(kit, plugin, prepared)
		note_kit_inputs(lab_kit_watched(kit, plugin, prepared))
	}
	facts := len(prepared) > 0 ? prepared[0].read : nil
	p := Lab_IR_Program{imports = imports, facts = facts}
	if len(roots) > 0 || program_limited {
		if stamp, known := lab_kit_stamp(kit, "rules.id"); !known {
			expected := aprintf("%s:%s:%s:%s", sha256_hex(transmute([]u8)RUNTIME_H), sha256_hex(transmute([]u8)RULES_LIMITS),
			                    sha256_hex(#load("../runtime/sl_rules_ir.c")), sha256_hex(transmute([]u8)LIMITED_READS))
			if !lab_kit_stamp_right(kit, "rules.id", stamp, expected) do return "missing or stale rules runtime; run prepare29.py"
		}
	}
	// Instantiating a template can make another, now concrete rule
	// question. Answer it and rediscover from the checked instances:
	// a proved construction no longer needs a runtime predicate. Do
	// not recursively evaluate an evaluator or repeat a question.
	asked: map[^Expr]bool
	lab_stage("stamps")
	ahead := len(roots) == 0 && lab_ir_passes_path != "" && !from_scratch
	for {
		why: string
		taken := false
		if ahead {
			ahead = false
			why, taken = lab_ir_ahead(file, &p, &copy)
			if !taken do p = {imports = imports, facts = facts}
		}
		start: Lab_IR_Start
		if !taken do why = lab_ir_program(file, &p, roots, &start)
		if len(pending_rules) == 0 && len(comptime_uses) == 0 {
			if why != "" do return aprintf("unsupported: %s", why)
			if len(roots) == 0 && !taken do lab_ir_remember(start.state)
			break
		}
		if len(roots) != 0 do return "unsupported: nested build-time evaluator"
		site := len(pending_rules) > 0 ? pending_rules[0].expr : comptime_uses[0].e
		if site in asked do return "unsupported: repeated build-time evaluation"
		asked[site] = true
		lab_stage("discover")
		if problem := lab_ir_ask(file, ask_runtime, ask_plugin, release); problem != "" do return problem
		stop_on_errors(file)
		lab_stage("ask")
		p = {imports = imports, facts = facts}
	}
	stop_on_errors(file)
	lab_stage("discover")
	// SLOPPY_LAB_DEBUG_PARTS=1 makes a debug build in parts too, with a writer
	// that has lab_emit_debug_parts (LLVM unoptimized), to measure it.
	debug_parts := !release && (ir_only_symbols || backend == .LLVM || os.get_env("SLOPPY_LAB_DEBUG_PARTS", context.temp_allocator) != "") &&
	               lab_release_parts_entry(plugin, "lab_emit_debug_parts")
	if ir_only_symbols && !debug_parts && !sanitized do return "`-g` needs a writer with lab_emit_debug_parts"
	parts := release && lab_release_parts_entry(plugin) || debug_parts || sanitized
	part_count := release && !sanitized ? LAB_RELEASE_PARTS : LAB_DEBUG_PARTS
	early: Lab_Early_Verify
	if !parts do lab_verify_early_start(&early, p.module)
	defer lab_verify_early_end(&early)
	entries: [dynamic]Lab_Function
	p.release = release
	// program.o is written from the moment its calls are named: see lab_ir_resolve. Its writer verifies and packs on threads and writes on
	// one, while this thread builds the helpers and then writes entries.o. Nothing reads the bodies' instructions after their calls are
	// named, so packing may write over them.
	dir := ""
	base := os.get_env("TMPDIR", context.temp_allocator)
	if base == "" do base = "/tmp"
	template := strings.clone_to_cstring(aprintf("%s/sloppy-ir-XXXXXX", base))
	made_dir := posix.mkdtemp(([^]u8)(rawptr(template))) != nil
	if made_dir do dir = string(template)
	defer if made_dir do os.remove_all(dir)
	w := Lab_Writing{plugin = plugin, show_time = show_time, release = release, consume_code = true, early = &early}
	defer lab_write_stop(&w)
	early_data := len(p.gen.lab_data) // literals the writer has, if it starts early
	helpers: [dynamic][]Lab_Function
	if why := lab_ir_resolve(&p, &entries, !parts && made_dir ? &w : nil, aprintf("%s/program.o", dir), &helpers); why != "" do return aprintf("unsupported: %s", why)
	if w.worker != nil do early_data = len(w.module.data)
	// Resolution walks maps keyed by addresses. Put what it made in an order
	// of names, so the objects don't depend on where the heap was. What was
	// made on other threads is in their parts, and taken from there.
	made := len(entries)
	for part in helpers do made += len(part)
	all := make([]^Lab_Function, made)
	for &f, i in entries do all[i] = &f
	made = len(entries)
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
	entries = sorted
	lab_ir_by_name(p.traces[:], proc(a: Lab_IR_Trace) -> string {return a.drop})
	lab_ir_by_name(p.shares[:], proc(a: Lab_Share_Row) -> string {return a.drop})
	lab_stage("resolve", aprintf("%d helpers, %d off the main thread, %d of those again", p.helpers[0], p.helpers[1], p.helpers[2]))
	if lab_testing {
		lab_cover_finish(&p, entries[:])
		// The child `--since` starts for what each function is needs nothing written.
		if since_identities_out != "" do since_write_found(file, since_identities_out)
	}
	sqlite_driver := aprintf("sqlite%s%s", p.gen.tasks ? "-tasks" : "", c.libraries_imported["notify"] ? "-notify" : "")
	// Entry construction can discover additional imports such as drops.
	// Validate the complete set before either object reaches the writer.
	if parts {
		if why := lab_ir_stamps(&p, kit, sqlite_driver); why != "" do return why
	}
	// The entry for main may have interned error type and variant names.
	p.module.data = p.gen.lab_data[:]
	// For the lab, built with -define:LAB_IR_DUMP=true: the module as the writers are given it, into SLOPPY_LAB_IR_DUMP, to compare what
	// one target's build gives them with another's.
	when #config(LAB_IR_DUMP, false) do if path := os.get_env("SLOPPY_LAB_IR_DUMP", context.temp_allocator); path != "" && len(roots) == 0 {
		_ = os.write_entire_file(path, transmute([]u8)lab_json(p.module))
	}
	if w.wait do sync.one_shot_event_signal(&w.ready)

	if !made_dir {
		if !parts {
			if why := lab_ir_stamps(&p, kit, sqlite_driver); why != "" do return why
		}
		return "can't create a directory for IR objects"
	}
	if parts do lab_stage("bundles")
	objects: [dynamic]string
	if parts {
		// The program and the functions made from layouts go together, in
		// parts that the writer makes on threads and may keep between builds.
		// They're written once the rest of the link is known: see below.
		for i in 0 ..< part_count do append(&objects, aprintf("%s/part-%02d.o", dir, i))
	} else {
		append(&objects, aprintf("%s/program.o", dir), aprintf("%s/entries.o", dir))
		if w.worker == nil {
			w.module = p.module
			lab_write(&w, objects[0], true, true)
		}
		// The literals helpers added since the writer started, checked as the writer checks its own.
		literals := lab_verify_literals(p.module.data, early_data)
		// What's checked next doesn't read the module or the entries, so it's
		// done on threads of its own while both are written. Its mistakes
		// still come first, in the order they did on one thread.
		checks := Lab_IR_Checks{p = &p, runtime = runtime, kit = kit, prepared = prepared, sqlite_driver = sqlite_driver,
		                        release = release, evaluator = len(roots) > 0}
		lab_ir_checks_start(&checks)
		entries_err := lab_emit_memory(entries[:], plugin, objects[1], release)
		lab_stage("entries.o")
		later := lab_ir_data_objects(&p, dir, &objects)
		lab_stage("data")
		stamps := lab_ir_checks_end(&checks, &later, &objects)
		lab_stage("hash")
		thread.join(w.worker)
		thread.destroy(w.worker)
		w.worker = nil
		lab_stage("program.o")
		if stamps != "" do return stamps
		if literals != "" do return literals
		if w.err != "" do return w.err
		if entries_err != "" do return entries_err
		if later != "" do return later
	}
	if parts {
		if why := lab_ir_data_objects(&p, dir, &objects); why != "" do return why
		lab_stage("data")
		if why := lab_ir_runtime_objects(&p, runtime, kit, prepared, sqlite_driver, release, len(roots) > 0, &objects); why != "" do return why
		lab_stage("hash")
	}
	// What the program links that's built already: objects and archives by path, libraries by name. Where to look for the libraries goes
	// before the recipe's own places, as clang's driver puts it. A release build keeps a library only if something calls it, as stock's
	// `--as-needed` does.
	searched := make([dynamic]string)
	libraries := false
	for arg in archives {
		if strings.has_prefix(arg, "-L") do append(&searched, arg)
		else if strings.has_prefix(arg, "-l") do libraries = true
	}
	if release && libraries do append(&objects, "--as-needed")
	for arg in archives do if !strings.has_prefix(arg, "-L") do append(&objects, arg)
	if release && libraries do append(&objects, "--no-as-needed")
	if parts {
		// The runtime as bitcode, when it was prepared so, lets an optimizing
		// writer inline its small functions; the rest of the link says what
		// must stay visible outside the part that defines it.
		bitcode := ""
		if digest, found := artifacts["runtime-release.bc"]; found && release && !sanitized {
			bitcode = aprintf("%s/runtime-release.bc", runtime)
			if found, ok := lab_kit_file_digest(kit, bitcode); !ok || found != digest do return "missing or stale runtime-release.bc; run prepare29.py"
		}
		others: [dynamic]string
		for path in objects[part_count:] do if !strings.has_prefix(path, "-") do append(&others, path)
		if ir_only_symbols {
			if why := lab_ir_debug_script(&p, dir, &objects); why != "" do return why
		}
		kept := ""
		if base := cache_dir(context.temp_allocator); base != "" do kept = aprintf("%s/strict-objects", base)
		// `sloppy loops` reads what LLVM says as it optimizes each part, so none is kept from before, and what the lines do, before packing
		// writes over it.
		if loop_remarks != "" {
			kept = ""
			loops_ir_text = loops_text_of_ir(p.module.functions, entries[:])
		}
		if err := lab_write_release_parts(p.module, entries[:], plugin, kept, objects[:part_count], show_time,
		                                  sanitized ? lab_sanitized_entry() : release ? "lab_emit_release_parts" : "lab_emit_debug_parts", bitcode, others[:]); err != "" do return err
		lab_stage("objects")
	}
	command: [dynamic]string
	input, out := false, false
	for line, i in lines {
		switch line {
		case "@OBJECTS@":
			if input do return "duplicate @OBJECTS@ in link.txt"
			append(&command, ..objects[:])
			input = true
		case "@OUTPUT@":
			if out || lines[i-1] != "-o" do return "invalid @OUTPUT@ in link.txt"
			append(&command, strings.has_prefix(output, "/") ? output : aprintf("./%s", output))
			out = true
		case:
			arg, ok := lab_link_argument(line, runtime)
			if line == "" || !ok || strings.has_prefix(arg, "@") do return "invalid linker argument"
			// libm only where something is used from it, as with stock's `--as-needed`.
			if release && arg == "-lm" {
				append(&command, "--as-needed", arg, "--no-as-needed")
				continue
			}
			if strings.has_prefix(arg, "-L") {
				append(&command, ..searched[:])
				clear(&searched)
			}
			append(&command, arg)
		}
	}
	if !input || !out do return "missing @OBJECTS@ or @OUTPUT@ in link.txt"
	append(&command, ..searched[:])
	// A release build without `-g` or a sanitizer, which stock strips, is linked as stock's is: what nothing uses goes, as does every
	// library nothing is used from, and the symbols with it.
	stripped := release && !lab_line_tables
	if release do append(&command, "--gc-sections")
	if stripped do append(&command, "--strip-all")
	// As an ordinary release build does (see packs_relocations): pack relative relocations when lld links against a glibc that has
	// GLIBC_ABI_DT_RELR, which lld then makes the program need, so an older glibc refuses to start it rather than run it wrong.
	// One with `-g` or a sanitizer isn't packed, as stock's isn't, nor with `--no-packed-relocs`.
	// Not for another target: as stock's `--target`, which zig's linker links without.
	if stripped && !lab_unpacked && lab_target.triple == "" && strings.has_suffix(lines[0], "/ld.lld") && lab_libc_packs(lines) do append(&command, "-z", "pack-relative-relocs")
	if !lab_ir_confirm(&copy) do return lab_ir_start_over(dir)
	// A build-time evaluator is linked again on every build, though it
	// rarely changes. Keep the linked evaluator under a hash of everything
	// the link reads. It still runs on every build.
	kept := len(roots) > 0 ? lab_ir_kept_link(command[:], dir, output, lines[0], kit) : ""
	if kept == "" || !lab_ir_copy(kept, output) {
		if !exec(command[:]) do return "link failed"
		if kept != "" do lab_ir_copy(output, kept)
	}
	lab_stage("link")
	// The watcher hands listening sockets to programs that reached HTTP,
	// even though no C walk ran to record their library dependencies.
	for key in p.bundles do p.gen.libraries_reached[key] = true
	return ""
}

// Whether the prepared runtime has what this program's bundles need, as it was prepared from this compiler's sources.
@(private = "file")
lab_ir_stamps :: proc(p: ^Lab_IR_Program, kit: ^Lab_Kit, sqlite_driver: string) -> string {
	runtime, artifacts := kit.runtime, kit.manifest
	// What every part's stamp starts with: the runtime's and the scheduler's sources. Like each stamp, worked out only for one this compiler
	// hasn't found right before.
	tasks_stamp :: proc() -> string {
		return aprintf("%s:%s:%s:%s:%s", sha256_hex(transmute([]u8)RUNTIME_PARTS[0]),
		               sha256_hex(transmute([]u8)RUNTIME_H), sha256_hex(transmute([]u8)RUNTIME_VECTOR_H),
		               sha256_hex(transmute([]u8)TASKS_LIB.c), sha256_hex(transmute([]u8)TASKS_LIB.h))
	}
	if p.gen.tasks || len(p.bundles) != 0 {
		if p.gen.tasks {
			if stamp, known := lab_kit_stamp(kit, "tasks.id"); !known && !lab_kit_stamp_right(kit, "tasks.id", stamp, tasks_stamp()) {
				return "missing or stale tasks runtime; run prepare29.py"
			}
		}
		for key, signatures in p.bundles {
			abi := key
			// A target's kit leaves out what needs one of this machine's libraries, which stock's `--target` can't link either.
			if lab_target.triple != "" && key != "prelude" && !path_exists(aprintf("%s/%s.abi", runtime, key)) do return aprintf("%s%s", LAB_IR_WRONG, lab_target_lacks(strings.has_prefix(key, "sqlite") ? "A program with an SQLite database" : strings.has_prefix(key, "pg") && key != "pgparse" ? "A program with a PostgreSQL database" : aprintf("`import std/%s`", key)))
			if key == "sqlite" {
				stamp := key
				notify := c.libraries_imported["notify"]
				if notify do stamp, abi = "sqlite-notify", sqlite_driver
				name := aprintf("%s.id", stamp)
				if found, known := lab_kit_stamp(kit, name); !known {
					wanted := aprintf("%s:%s:%s:%s:%s:%s:%s", tasks_stamp(), sha256_hex(transmute([]u8)RUNTIME_SQLITE_H),
					                  sha256_hex(transmute([]u8)RUNTIME_DB_H), sha256_hex(transmute([]u8)PRELUDE_SQL),
					                  sha256_hex(transmute([]u8)PRELUDE_ENGINE), sha256_hex(transmute([]u8)PRELUDE_SQLITE),
					                  sha256_hex(transmute([]u8)SQLITE_DECIMAL_C))
					if notify {
						lib := find_library("notify")
						wanted = aprintf("%s:%s:%s:%s", wanted, sha256_hex(transmute([]u8)PRELUDE_SQLITE_NOTIFY),
						                 sha256_hex(transmute([]u8)lib.slop), sha256_hex(transmute([]u8)lib.sqlite))
					}
					if !lab_kit_stamp_right(kit, name, found, wanted) do return aprintf("missing or stale %s runtime; run prepare29.py", stamp)
				}
			} else if key == "pg" || key == "pg-sqlite" {
				stamp := key
				notify := key == "pg" && c.libraries_imported["notify"]
				// Its listening connection is only in the driver built with tasks and notify.
				if notify do stamp, abi = "pg-notify", "pg-tasks-notify"
				name := aprintf("%s.id", stamp)
				if found, known := lab_kit_stamp(kit, name); !known {
					wanted := lab_ir_sql_stamp(key, tasks_stamp())
					if notify {
						lib := find_library("notify")
						wanted = aprintf("%s:%s:%s", wanted, sha256_hex(transmute([]u8)lib.slop), sha256_hex(transmute([]u8)lib.postgres))
					}
					if !lab_kit_stamp_right(kit, name, found, wanted) do return aprintf("missing or stale %s runtime; run prepare29.py", stamp)
				}
			} else if key != "prelude" {
				lib, stamp := find_library(key), key
				pg := key == "dynamicsql" && lab_ir_dynamic_engine() == "postgres"
				if pg do stamp = "dynamicsql-postgres"
				name := aprintf("%s.id", stamp)
				found, known := lab_kit_stamp(kit, name)
				if key == "pgparse" && known {
					// The parser's archive is embedded in the compiler, and its digest is the last part of a stamp found right.
					digest := found[strings.last_index_byte(found, ':') + 1:]
					if artifacts["libpg_query_runtime.a"] != digest do return "missing or stale libpg_query_runtime.a; run prepare29.py"
				}
				if !known {
					wanted := aprintf("%s:%s:%s:%s", tasks_stamp(), sha256_hex(transmute([]u8)lib.slop),
					                  sha256_hex(transmute([]u8)lib.c), sha256_hex(transmute([]u8)lib.h))
					if key == "crypto" || key == "http" || key == "fetch" do wanted = aprintf("%s:%s", wanted, sha256_hex(transmute([]u8)SHA1_H))
					if key == "crypto" do wanted = aprintf("%s:%s:%s", wanted, sha256_hex(transmute([]u8)CRYPTO_OPENSSL_LIB.c), sha256_hex(transmute([]u8)CRYPTO_ARGON2_LIB.c))
					if key == "http" || key == "fetch" do wanted = aprintf("%s:%s", wanted, sha256_hex(transmute([]u8)WEBSOCKET_H))
					if key == "fetch" || key == "net" do wanted = aprintf("%s:%s", wanted, sha256_hex(transmute([]u8)DIAL_H))
					if key == "http" || key == "fetch" {
						endpoint := key == "http" ? HTTP_H2_LIB.c : FETCH_H2_C
						for part in ([]string{H2_C, H2_H, HPACK_C, HPACK_H, endpoint}) do wanted = aprintf("%s:%s", wanted, sha256_hex(transmute([]u8)part))
					}
					if key == "http" || key == "fetch" || key == "net" {
						tls := key == "http" ? TLS_LIB.c : key == "fetch" ? FETCH_TLS_LIB.c : NET_TLS_LIB.c
						header := key == "http" ? KTLS_H : TLS_CLIENT_H
						wanted = aprintf("%s:%s:%s", wanted, sha256_hex(transmute([]u8)tls), sha256_hex(transmute([]u8)header))
					}
					if key == "binary" || key == "gzip" do wanted = aprintf("%s:%s", wanted, sha256_hex(transmute([]u8)CRC32_H))
					if key == "zstd" do wanted = aprintf("%s:%s", wanted, zstd_sources_digest())
					if key == "brotli" do wanted = aprintf("%s:%s", wanted, brotli_sources_digest())
					if key == "gooey" do wanted = aprintf("%s:%s", wanted, lab_gooey_sources_digest())
					if key == "dynamicsql" {
						wanted = aprintf("%s:%s:%s:%s", wanted, sha256_hex(transmute([]u8)(pg ? lib.postgres : lib.sqlite)),
						                 sha256_hex(transmute([]u8)(pg ? lib.postgres_c : lib.sqlite_c)), sha256_hex(transmute([]u8)(pg ? RUNTIME_PG_H : RUNTIME_SQLITE_H)))
					}
					if key == "pgparse" {
						digest := sha256_hex(transmute([]u8)PG_QUERY_A)
						if artifacts["libpg_query_runtime.a"] != digest do return "missing or stale libpg_query_runtime.a; run prepare29.py"
						wanted = aprintf("%s:%s", wanted, digest)
					}
					if !lab_kit_stamp_right(kit, name, found, wanted) do return aprintf("missing or stale %s runtime; run prepare29.py", stamp)
				}
			}
			facts, read_err := os.read_entire_file(aprintf("%s/%s.abi", runtime, abi), context.temp_allocator)
			if read_err != nil do return aprintf("missing %s.abi; run prepare29.py", abi)
			prototypes: map[string]string
			for line in strings.split_lines(string(facts)) {
				if line == "" do continue
				at := strings.index_byte(line, ' ')
				if at <= 0 || line[:at] in prototypes do return aprintf("invalid %s.abi; run prepare29.py", abi)
				prototypes[line[:at]] = line[at+1:]
			}
			for name, sig in signatures {
				// What OpenSSL does in crypto isn't in a target's kit, as kit/prepare.py has it.
				if lab_target.triple != "" && name not_in prototypes && strings.has_prefix(name, CRYPTO_OPENSSL_PREFIX) do return aprintf("%s%s", LAB_IR_WRONG, lab_target_lacks("What `import std/crypto` does with OpenSSL"))
				if prototypes[name] != sig do return aprintf("%s.abi: expected `%s` to have type `%s`, got `%s`", abi, name, sig, prototypes[name])
			}
		}
	}
	if p.gen.cut_used {
		if stamp, known := lab_kit_stamp(kit, "cut.id"); !known {
			expected := aprintf("%s:%s:%s", sha256_hex(transmute([]u8)RUNTIME_H), sha256_hex(transmute([]u8)CUT_C),
			                    sha256_hex(transmute([]u8)RUNTIME_PARTS[2]))
			if !lab_kit_stamp_right(kit, "cut.id", stamp, expected) do return "missing or stale cut runtime; run prepare29.py"
		}
	}
	if p.gen.uses_decimal {
		if stamp, known := lab_kit_stamp(kit, "decimal.id"); !known {
			expected := aprintf("%s:%s:%s", sha256_hex(transmute([]u8)RUNTIME_H), sha256_hex(transmute([]u8)RUNTIME_DECIMAL_H),
			                    sha256_hex(#load("../runtime/sl_decimal_ir.c")))
			if !lab_kit_stamp_right(kit, "decimal.id", stamp, expected) do return "missing or stale decimal runtime; run prepare29.py"
		}
	}
	return ""
}

// Whether the prepared runtime has what the program needs, and which of its
// objects it links, each checked on a thread of its own: both hash what they
// read, which for a program with gooey or pgparse is megabytes.
@(private = "file")
Lab_IR_Checks :: struct {
	p: ^Lab_IR_Program,
	runtime: string,
	kit: ^Lab_Kit,
	prepared: []Lab_IR_Prepared,
	sqlite_driver: string,
	release, evaluator: bool,
	stamps, linked: string, // what each found wrong
	objects: [dynamic]string,
	arenas: [2]Bump,
	workers: [2]^thread.Thread,
}

@(private = "file")
lab_ir_checks_start :: proc(k: ^Lab_IR_Checks) {
	k.workers[0] = start_thread(k, proc(k: ^Lab_IR_Checks) {
		context.allocator = bump_allocator(&k.arenas[0])
		context.temp_allocator = context.allocator
		k.stamps = lab_ir_stamps(k.p, k.kit, k.sqlite_driver)
	})
	k.workers[1] = start_thread(k, proc(k: ^Lab_IR_Checks) {
		context.allocator = bump_allocator(&k.arenas[1])
		context.temp_allocator = context.allocator
		k.linked = lab_ir_runtime_objects(k.p, k.runtime, k.kit, k.prepared, k.sqlite_driver, k.release, k.evaluator, &k.objects)
	})
}

// The stamps' mistake, if any. Otherwise, unless `later` has one already, the
// runtime's objects follow `objects`, or their mistake is `later`.
@(private = "file")
lab_ir_checks_end :: proc(k: ^Lab_IR_Checks, later: ^string, objects: ^[dynamic]string) -> string {
	for worker in k.workers {
		thread.join(worker)
		thread.destroy(worker)
	}
	if k.stamps != "" do return k.stamps
	if later^ == "" {
		if k.linked != "" do later^ = k.linked
		else do append(objects, ..k.objects[:])
	}
	return ""
}

// literals.o and globals.o, in the order they're linked.
@(private = "file")
lab_ir_data_objects :: proc(p: ^Lab_IR_Program, dir: string, objects: ^[dynamic]string) -> string {
	if len(p.module.data) != 0 || len(p.gen.lab_units) != 0 || len(p.shares) != 0 {
		data := aprintf("%s/literals.o", dir)
		if os.write_entire_file(data, lab_adapter_object(nil, p.module.data, nil, units = p.gen.lab_units[:], shares = p.shares[:])) != nil do return "can't write literal data"
		append(objects, data)
	}
	if len(p.starts) != 0 || len(p.traces) != 0 || len(p.const_data) != 0 {
		data := aprintf("%s/globals.o", dir)
		slots: [dynamic]Lab_Datum
		for binding in p.starts do append(&slots, Lab_Datum{name = p.gen.lets[binding], bytes = make([]u8, 8)})
		for item in p.const_data do append(&slots, item)
		lab_ir_trace_data(p.traces[:], &slots)
		if os.write_entire_file(data, lab_data_object(slots[:])) != nil do return "can't write global data"
		append(objects, data)
	}
	return ""
}

LAB_GDB_SCRIPT :: #load("../runtime/sloppy_gdb.py", string)

// For a `-g` build, the types of its names (`lab_debug_types`), and the gdb script that shows them as the language writes them, with what
// it needs to know of this program's: what kind of thing each type is and what the source calls it, and what each function is called.
@(private = "file")
lab_ir_debug_script :: proc(p: ^Lab_IR_Program, dir: string, objects: ^[dynamic]string) -> string {
	d := lab_debug_types(p.gen, p.module.functions)
	p.module.debug = d
	b := strings.builder_make()
	strings.write_string(&b, "sloppy-gdb.py\n")
	strings.write_string(&b, LAB_GDB_SCRIPT)
	strings.write_string(&b, "\nsloppy_load({\n")
	strings.write_string(&b, strings.to_string(d.script))
	strings.write_string(&b, "}, {\n")
	shown := make(map[string]string, context.temp_allocator)
	for f in p.module.functions do if f.display != "" {
		fmt.sbprintf(&b, "'%s':'%s',\n", f.name, f.display)
		shown[f.name] = f.display
	}
	// A closure's `fn` is the entry its maker gives it, which calls the function its code was lowered into.
	for e in lab_ir_names(p.gen.ir_only.lambdas) do if display, ok := shown[e.value.body]; ok do fmt.sbprintf(&b, "'%s':'%s',\n", e.key, display)
	// The frames that only pass a call on: an adapter from a closure's convention to its function's, and the call through a closure.
	strings.write_string(&b, "}, ('lambda_ir_', 'lab_call_fn_indirect_'))\n")
	path := aprintf("%s/gdb.o", dir)
	if os.write_entire_file(path, lab_gdb_script_object(strings.to_string(b))) != nil do return "can't write the gdb script"
	append(objects, path)
	return ""
}

// The prepared runtime's objects and libraries this program links, each checked against the manifest, then the program's own prepared C.
@(private = "file")
lab_ir_runtime_objects :: proc(p: ^Lab_IR_Program, runtime: string, kit: ^Lab_Kit, prepared: []Lab_IR_Prepared, sqlite_driver: string,
                               release, evaluator: bool, objects: ^[dynamic]string) -> string {
	artifacts := kit.manifest
	first_runtime := len(objects^)
	append(objects, aprintf("%s/%s", runtime, release ? "runtime-release.o" : "runtime.o"))
	// With `-g` or a sanitizer, a panic names the functions it went through, as in stock's release build, whose runtime has SL_TRACE then.
	if release && lab_line_tables {
		if "trace.o" not_in artifacts do return "missing trace.o; run prepare29.py"
		append(objects, aprintf("%s/trace.o", runtime))
	}
	if evaluator || program_limited do append(objects, aprintf("%s/rules.o", runtime))
	if p.unicode do append(objects, aprintf("%s/unicode.o", runtime))
	if p.gen.cut_used do append(objects, aprintf("%s/cut.o", runtime))
	if p.gen.uses_decimal do append(objects, aprintf("%s/decimal.o", runtime))
	if "sqlite" in p.bundles {
		append(objects, aprintf("%s/%s%s.o", runtime, sqlite_driver, c.sqlite_decimal ? "-decimal" : ""))
		if c.sqlite_decimal do append(objects, aprintf("%s/sqlite-extension.o", runtime))
	}
	for key in ([]string{"pg", "pg-sqlite"}) do if key in p.bundles do append(objects, ..lab_ir_sql_objects(key, runtime, p.gen.tasks))
	dyn_engine := lab_ir_dynamic_engine()
	if "dynamicsql" in p.bundles do append(objects, aprintf("%s/dynamicsql-%s.o", runtime, dyn_engine), dyn_engine == "postgres" ? "-lpq" : "-lsqlite3")
	if "sqlite" in p.bundles do append(objects, "-lsqlite3")
	// Only checked, reached bundles enter the link, in library order.
	// math is the system libm already in the link recipe, with no object of its own.
	for lib in LIBRARIES {
		// zstd's is an archive, so a program that only decodes links none of its encoder, as stock's compiles none of it.
		if lib.name in p.bundles && lib.name != "math" do append(objects, aprintf("%s/%s.%s", runtime, lib.name, lib.name == "zstd" ? "a" : "o"))
		// And its level-dependent parts, for every level or without the match finders above 4: see lab_ir_zstd_all_levels.
		if lib.name == "zstd" && lib.name in p.bundles do append(objects, aprintf("%s/zstd-%s.a", runtime, lab_ir_zstd_all_levels() ? "all" : "low"))
	}
	if "pgparse" in p.bundles do append(objects, aprintf("%s/libpg_query_runtime.a", runtime))
	if "gooey" in p.bundles {
		libs, why := lab_ir_gooey_libs(runtime, artifacts)
		if why != "" do return why
		append(objects, ..libs)
	}
	// TLS clients in fetch negotiate HTTP/2 even without an explicit
	// plain HTTP/2 request. Both endpoints share the frame codecs.
	server := p.bundles["http"]
	server_tls := TLS_ENTRY in server || "sl_http_tls_error" in server
	client_tls := FETCH_TLS_ENTRY in p.bundles["fetch"]
	net_tls := NET_TLS_ENTRY in p.bundles["net"]
	server_h2 := false
	for symbol in server {
		if strings.has_prefix(symbol, "sl_http_h2_") && symbol != "sl_http_h2_offer" do server_h2 = true
	}
	client_h2 := client_tls || FETCH_H2_ENTRY in p.bundles["fetch"]
	if server_h2 do append(objects, aprintf("%s/http_h2.o", runtime))
	if client_h2 do append(objects, aprintf("%s/fetch_h2.o", runtime))
	if server_h2 || client_h2 do append(objects, aprintf("%s/h2.o", runtime), aprintf("%s/hpack.o", runtime))
	if server_tls do append(objects, aprintf("%s/http_tls.o", runtime))
	if client_tls do append(objects, aprintf("%s/fetch_tls.o", runtime))
	if net_tls do append(objects, aprintf("%s/sl_net_tls.o", runtime))
	crypto := p.bundles["crypto"]
	openssl, argon2 := false, false
	for symbol in crypto {
		if strings.has_prefix(symbol, CRYPTO_ARGON2_PREFIX) do argon2 = true
		else if strings.has_prefix(symbol, CRYPTO_OPENSSL_PREFIX) do openssl = true
	}
	if openssl do append(objects, aprintf("%s/sl_crypto_openssl.o", runtime))
	// Only a kit made with OpenSSL 3.2 or later has it, as stock builds it only there.
	if argon2 {
		if "sl_crypto_argon2.o" not_in artifacts do return "a password hash takes Argon2id, which OpenSSL has from 3.2, and this kit was made with an older one"
		append(objects, aprintf("%s/sl_crypto_argon2.o", runtime))
	}
	openssl ||= argon2
	tls := server_tls || client_tls || net_tls
	// A target's kit has no OpenSSL, which is this machine's, as stock's `--target` can't link it either.
	if lab_target.triple != "" && (tls || openssl) do return aprintf("%s%s", LAB_IR_WRONG, lab_target_lacks(tls ? "TLS, with OpenSSL," : "What `import std/crypto` does with OpenSSL"))
	if tls do append(objects, "-lssl")
	if tls || openssl do append(objects, "-lcrypto")
	// C the program links that asks `sl_cancelled` is answered as stock's
	// is: by tasks.c built with SL_BLOCKING_C, or a false one without tasks.
	asks := lab_ir_prepared_asks_cancelled(prepared)
	if p.gen.tasks do append(objects, aprintf("%s/%s", runtime, asks ? "tasks-blocking.o" : "tasks.o"))
	else if asks do append(objects, aprintf("%s/cancelled.o", runtime))
	if p.gen.tasks || "log" in p.bundles do append(objects, "-lpthread")
	if why := lab_ir_test_objects(p, kit, objects); why != "" do return why
	for path in objects^[first_runtime:] {
		if strings.has_prefix(path, "-l") do continue
		name := path[len(runtime)+1:]
		if digest, ok := lab_kit_file_digest(kit, path); !ok || digest != artifacts[name] do return aprintf("missing or stale %s; run prepare29.py", name)
	}
	own, why := lab_ir_prepared_archives(prepared, p.gen.tasks)
	if why != "" do return aprintf("unsupported: %s", why)
	append(objects, ..own)
	return ""
}

// Whether the libc.so.6 the link finds first on its -L paths has the version that packed relative relocations need.
lab_libc_packs :: proc(lines: []string) -> bool {
	for line in lines {
		if !strings.has_prefix(line, "-L") do continue
		data, err := os.read_entire_file(aprintf("%s/libc.so.6", line[2:]), context.temp_allocator)
		if err == nil do return strings.contains(string(data), "GLIBC_ABI_DT_RELR\x00")
	}
	return false
}
