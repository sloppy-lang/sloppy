#+build !wasi
package sloppy

import "core:os"
import "core:strings"
import "core:sys/posix"

lab_runtime_id :: proc() -> string {
	// The optional debug cut library has its own stamp.
	return aprintf("linux-amd64-v4:%s:%s:%s:%s:%s", sha256_hex(transmute([]u8)RUNTIME_PARTS[0]),
	               sha256_hex(transmute([]u8)RUNTIME_H), sha256_hex(transmute([]u8)RUNTIME_VECTOR_H),
	               sha256_hex(transmute([]u8)UNICODE_LIB.c), sha256_hex(transmute([]u8)UNICODE_LIB.h))
}

// These are program code too. In particular the runtime supplies neither a
// main nor wrappers for print, reference operations or checked arithmetic.
lab_ir_main :: proc(p: ^Lab_IR_Program, bodies: map[string]^Lab_Function, entries: ^[dynamic]Lab_Function) -> bool {
	entry := bodies[p.entry]
	main := Lab_Con{b = lab_entry_begin("main", 2), into = -1}
	main.g = p.gen
	main.fn.params[1], main.fn.code[1].kind = "obj", "obj"
	if len(p.rule_entries) > 0 || program_limited {
		start := len(p.rule_entries) > 0 ? "sl_ir_rules_start" : "sl_ir_limited_start"
		ready := lab_con_words(&main, start, {}, "i64")
		limited := lab_mem_op(&main.b, "unless", "", lab_con_is(&main, ready, 0))
		lab_mem_op(&main.b, "return", a = lab_mem_const(&main.b, 1))
		lab_mem_land(&main.b, limited)
	}
	if len(p.traces) > 0 {
		lab_con_words(&main, "sl_cycles_use", {lab_entry_symbol(&main.b, "sl_cycle_types"), lab_mem_const(&main.b, len(p.traces))})
	}
	if len(p.shares) > 0 {
		lab_con_words(&main, "sl_shares_use", {lab_entry_symbol(&main.b, "sl_share_types"), lab_mem_const(&main.b, len(p.shares))})
	}
	// A worker can read a global independently of any capture. Mark its
	// full graph before the next initializer can start a worker.
	if len(p.starts) != 0 {
		starting := start_static(&main, "sl_starting")
		for binding in p.starts {
			name := p.gen.lets[binding]
			append(&main.texts, binding.name)
			label := lab_mem_op(&main.b, "text", "i64", len(main.texts)-1)
			lab_mem_op(&main.b, "write", "", starting, label, width = 8)
			value := lab_con_words(&main, aprintf("lab_fn_%s", name), {}, "i64")
			start_stop(&main)
			lab_mem_op(&main.b, "write", "", start_static(&main, name), value, width = 8)
			if p.gen.needs_shares && lab_ir_global_ref(binding.type) {
				lab_con_words(&main, "sl_immortal_begin", {})
				lab_con_words(&main, "sl_share_add", {value})
				lab_con_words(&main, "sl_immortal_end", {})
			}
		}
		lab_mem_op(&main.b, "write", "", starting, lab_mem_const(&main.b, 0), width = 8)
	}
	result := -1
	kind := p.main_result != nil ? "obj" : "i64"
	if len(p.rule_entries) > 0 {
		// Dispatch only to the checked roots in this build. The transport
		// lends the current row until we ask it for the next one.
		head := lab_mem_op(&main.b, "loop")
		which := lab_con_words(&main, "sl_ir_rules_next", {}, "i64")
		done := lab_mem_op(&main.b, "when", "", lab_con_is(&main, which, -1))
		argc := lab_con_words(&main, "sl_ir_rules_count", {}, "i64")
		argv := lab_con_words(&main, "sl_ir_rules_parts", {}, "obj")
		args := lab_con_arguments(&main, p.argv, lab_ir_layout(p.gen, t_string), argc, argv)
		if !main.ok do return false
		for name, i in p.rule_entries {
			fn := bodies[name]
			if fn == nil || len(fn.params) != 1 || fn.params[0] != "obj" || fn.result != "str" do return false
			next := lab_mem_op(&main.b, "unless", "", lab_con_is(&main, which, i))
			said := lab_con_words(&main, name, {args}, "obj")
			if !fn.takes[0] do lab_con_words(&main, "lab_release", {args})
			lab_con_words(&main, "sl_ir_rules_answer", {said})
			lab_con_words(&main, "lab_release", {said})
			back := lab_mem_op(&main.b, "jump")
			main.fn.code[back].target = head
			lab_mem_land(&main.b, next)
		}
		lab_mem_op(&main.b, "return", a = lab_mem_const(&main.b, 1))
		lab_mem_land(&main.b, done)
	} else if p.argv == nil {
		result = lab_con_words(&main, p.entry, {}, kind)
	} else {
		if len(entry.params) != 1 || entry.params[0] != "obj" do return false
		argc := lab_mem_op(&main.b, "extend", "i64", 0, value = 1, width = 4)
		args := lab_con_arguments(&main, p.argv, lab_ir_layout(p.gen, t_string), argc, 1)
		if !main.ok do return false
		result = lab_con_words(&main, p.entry, {args}, kind)
		if !entry.takes[0] do lab_con_words(&main, "lab_release", {args})
	}
	release_globals :: proc(main: ^Lab_Con, p: ^Lab_IR_Program) {
		for binding in p.starts {
			if !lab_ir_global_ref(binding.type) do continue
			addr := start_static(main, p.gen.lets[binding])
			lab_con_words(main, "lab_release", {lab_mem_op(&main.b, "read", "i64", addr, width = 8)})
		}
	}
	panicking := -1
	if p.gen.tasks do panicking = lab_mem_op(&main.b, "unless", "", lab_con_is(&main, lab_con_unwinding(&main), 0))
	if ct := p.main_result; ct != nil {
		layout, ok := lab_mem_layout(p.gen, ct)
		if !ok do return false
		tag := lab_mem_op(&main.b, "read", "i64", result, value = 16, width = 1)
		fine := lab_mem_op(&main.b, "when", "", lab_con_is(&main, tag, 0))
		err := ct.type.args[1]
		failed := lab_con_load(&main, result, 16 + layout.payload, lab_ir_layout(p.gen, err))
		message := lab_con_failed(&main, err, failed)
		start_stop(&main)
		if !main.ok do return false
		lab_con_words(&main, "lab_release", {result})
		release_globals(&main, p)
		lab_con_words(&main, "sl_out_failed", {message})
		lab_mem_op(&main.b, "return", a = lab_mem_const(&main.b, 1))
		lab_mem_land(&main.b, fine)
		lab_con_words(&main, "lab_release", {result})
	}
	if panicking >= 0 do lab_mem_land(&main.b, panicking)
	release_globals(&main, p)
	panicked := lab_mem_const(&main.b, 0)
	if p.gen.tasks do panicked = lab_mem_op(&main.b, "and", "i64", lab_con_words(&main, "sl_tasks_finish", {}, "i64"), lab_mem_const(&main.b, 0xff))
	if "log" in p.bundles do lab_con_words(&main, "sl_log_finish", {})
	if "pgparse" in p.bundles do lab_con_words(&main, "sl_pgparse_finish", {})
	status := lab_con_words(&main, "sl_out_end", {panicked}, "i64")
	append(entries, lab_entry_end(&main.b, status))
	return true
}

lab_ir_global_ref :: proc(t: ^Type) -> bool {
	return lab_reference(lab_kind(t)) || is_decimal(t) || lab_interface(t)
}

lab_ir_entries :: proc(p: ^Lab_IR_Program, entries: ^[dynamic]Lab_Function) -> string {
	if !lab_ir_tables(p.gen, entries) do return "unsupported table layout"
	if "sl_sqlite_clear" in p.bundles["sqlite"] {
		// The query adapter stores a successful cursor in a SlHandle.
		// Its last owner clears the rows with the checked driver call.
		drop := lab_con_close(p.gen, "sl_out_sl_sqlite_drop_rows", "sl_sqlite_clear")
		if drop == nil do return "unsupported SQLite row cleanup"
		append(entries, drop^)
	}
	for _, order in p.orders do append(entries, order^)
	for _, converter in p.converters do append(entries, converter^)
	// Generate captured-closure walks once task and cycle discovery is complete.
	for name, pair in p.method_adapters {
		call := Lab_Call{symbol = name, result = "obj", params = {"obj"}, takes = {true}}
		adapter := lab_ir_closure_convert(p.gen, &call, pair[0], pair[1], entries)
		if adapter == nil do return aprintf("unsupported callback result for `%s`", name)
		append(entries, adapter^)
	}
	for _, box in p.gen.lab_boxes {
		slot := lab_mem_slot_of(box.ct, box.type, "", "")
		shape := Lab_Mem_Shape{kind = .Fields, root = box.root, header = box.root ? 24 : 16, slots = {slot}}
		if !lab_ir_drop(p, entries, box.drop, "", shape, "`var`") do return aprintf("unsupported captured cell for `%s`", type_name(box.type))
	}
	for ct, ready in p.ready {
		if !ready do return aprintf("unsupported layout for `%s`", type_name(ct.type))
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
		if (lab_extern_handle(ct.type) || lab_json_in(ct.type) || lab_json_out(ct.type) || lab_db_handle(ct.type)) && lab_ir_bundled(ct.type.info.drops) {
			drop := lab_con_close(p.gen, ct.drop_fn, ct.type.info.drops.name)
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
	for ct in p.gen.lab_mem_unions {
		if ct.held_drop == "" do continue
		slot := lab_mem_slot_of(ct, ct.type, "", "")
		if !lab_ir_drop(p, entries, ct.held_drop, type_name(ct.type), {kind = .Fields, header = 16, slots = {slot}}) do return aprintf("unsupported union box for `%s`", type_name(ct.type))
	}
	for key, layout in p.gen.lab_list_layouts {
		slot := lab_mem_slot_of(layout.item, layout.item.type, "", "[]")
		at := layout.room ? 24 : 16
		shape := Lab_Mem_Shape{kind = .Items, root = layout.owner.root, header = at, slots = {slot}}
		if !lab_ir_drop(p, entries, layout.owner.drop_fn, type_name(layout.owner.type), shape) do return aprintf("unsupported list walk for `%s`", type_name(layout.owner.type))
		lab_direct[aprintf("lab_field_%s_f_length", key)] = {kind = .Read, width = 8, value = i64(at)}
	}
	for id, t in p.shows {
		show := lab_con_show_fn(p.gen, lab_ir_layout(p.gen, t), t, id, "")
		if show == nil do return aprintf("unsupported display for `%s`", type_name(t))
		append(entries, show^)
	}
	print := lab_entry_begin("lab_print", 1)
	lab_entry_call(&print, "sl_print", {0}, "")
	append(entries, lab_entry_end(&print, lab_mem_const(&print, 0)))
	length := lab_entry_begin("lab_length", 1)
	length.fn.params[0], length.fn.code[0].kind = "obj", "obj"
	append(entries, lab_entry_end(&length, lab_mem_op(&length, "read", "i64", 0, value = 16, width = 8)))
	for name in ([]string{"lab_div", "lab_rem", "lab_byte_at", "lab_panic"}) {
		append(entries, lab_con_helper(p.gen, name)^)
	}
	if p.gen.tasks do append(entries, lab_con_helper(p.gen, "lab_unwound")^)
	// The slow paths implement the same count change for ordinary objects,
	// but the runtime expects the caller to handle a null reference.
	for name in ([]string{"retain", "release"}) {
		b := lab_entry_begin(aprintf("lab_%s", name), 1, "")
		empty := lab_mem_op(&b, "when", "", lab_mem_op(&b, "eq", "bool", 0, lab_mem_const(&b, 0)))
		lab_entry_call(&b, aprintf("sl_%s_slow", name), {0}, "")
		lab_mem_land(&b, empty)
		append(entries, lab_entry_end(&b, 0))
	}
	return ""
}

lab_ir_ref :: proc(name: string) -> Lab_Function {
	b := lab_entry_begin(name, name == "lab_ref_none" ? 0 : 1)
	switch name {
	case "lab_ref_none": return lab_entry_end(&b, lab_mem_const(&b, 0))
	case "lab_ref_present":
		zero := lab_mem_const(&b, 0)
		some := lab_mem_op(&b, "unless", "", lab_mem_op(&b, "eq", "bool", 0, zero))
		lab_mem_op(&b, "return", a = zero)
		lab_mem_land(&b, some)
		return lab_entry_end(&b, lab_mem_const(&b, 1))
	case "lab_ref_get_obj", "lab_ref_get_str", "lab_ref_cast":
		lab_entry_call(&b, "lab_retain", {0}, "")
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
	     .LiftField, .LiftHeld, .VariantField, .FloatField, .UnionField, .Exchange, .JsonHeld, .JsonWrap, .ReadRecord, .Detach, .Replace,
	     .OptionStoreRef, .OptionStoreInterface, .OptionStoreHeld, .OptionStorePair, .AtomStore, .PoolTokens:
	case: return nil
	}
	return lab_con_shape(g, call, shape, "")
}

// Close every edge before handing anything to a writer. Use the same
// verified logical signatures as the split path; substitute link names
// only when packing the module.
lab_ir_resolve :: proc(p: ^Lab_IR_Program, entries: ^[dynamic]Lab_Function) -> string {
	bodies: map[string]^Lab_Function
	made: map[string]bool
	builtins: map[string]bool
	for &fn in p.module.functions do bodies[fn.name] = &fn
	if p.entry not_in bodies do return "missing main body"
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
	for _, inst in p.show_methods {
		if lab_ir_layout(p.gen, inst.params[0]).heap do continue
		name := aprintf("lab_show_entry_%s", inst.name)
		if made[name] do continue
		entry := lab_con_entry(p.gen, inst, name, bodies[aprintf("lab_%s", inst.name)])
		if entry == nil do return aprintf("unsupported display entry for `%s`", type_name(inst.params[0]))
		append(entries, entry^)
		made[name] = true
	}
	for _, iface in p.interfaces {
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
	for name, inst in p.methods {
		if !lab_ir_method_entry(p.gen, name, inst, bodies[aprintf("lab_%s", inst.name)], entries) {
			return aprintf("unsupported interface entry `%s`", inst.f.name)
		}
	}
	for &fn in p.module.functions {
		for &call, site in fn.calls {
			name := call.instance
			if call.deferred {
				if p.gen.tasks && (name == "fn_scope_cancel" || name == "fn_atom_unlock") {
					call.symbol = aprintf("lab_defer_%s", name)
					if !made[name] {
						helper := lab_con_little(p.gen, &call, fn, site, false)
						if helper == nil do return "unsupported runtime cleanup"
						append(entries, helper^)
						made[name] = true
					}
					continue
				}
				body := bodies[aprintf("lab_%s", name)]
				if !strings.has_prefix(name, "fn_cleanup_") || body == nil ||
				   !lab_verify_same_signature({body.result, body.params[:], body.takes[:], body.records},
				                              {"i64", call.params, call.takes, call.records}) {
					return "unsupported deferred call"
				}
				// A cleanup takes borrowed captures and returns a dummy
				// word. The defer site consumes no result.
				call.symbol = aprintf("lab_defer_%s", name)
				entry := lab_con_deferred(p.gen, &call, body.name)
				if entry == nil do return "unsupported cleanup signature"
				append(entries, entry^)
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
					lab_direct[call.symbol] = {kind = .Renamed, symbol = strings.clone_to_cstring(symbol)}
				} else if !made[name] {
					shape, known := p.shapes[name]
					helper: ^Lab_Function
					if global, ok := p.globals[name]; ok {
						c := Lab_Con{b = lab_entry_begin(call.symbol, 0)}
						value := -1
						if p.const_objects[global] {
							value = lab_entry_symbol(&c.b, global)
						} else {
							value = lab_mem_op(&c.b, "read", "i64", start_static(&c, global), width = 8)
							if lab_reference(call.result) do lab_entry_call(&c.b, "lab_retain", {value}, "")
						}
						helper = new(Lab_Function)
						helper^ = lab_entry_end(&c.b, value)
					} else if dec, ok := p.decimals[name]; ok {
						helper = lab_ir_decimal(p.gen, &call, dec, lab_ir_site(fn, site))
					} else if inst, ok := p.builtins[name]; ok {
						key := lab_ir_builtin_key(inst.f)
						placed := lab_bytes_checked(inst.f) || lab_mutlist_checked(inst.f) || lab_float_checked(inst.f) || lab_expect(inst.f)
						at := placed ? lab_ir_site(fn, site) : ""
						// A builtin operates on stored values. Adapt the body's
						// nullable, pair and box conventions at the call site.
						target := inst.lent_name != "" ? inst.lent_name : inst.name
						if !builtins[target] {
							if key == ".debug" {
								write := lab_con_cut_at(p.gen, inst.params[0], aprintf("%s_writes", inst.name), true)
								if write == nil do return "unsupported debug value"
								append(entries, write^)
							}
							body := lab_con_builtin(p.gen, inst, key, lab_ir_layout(p.gen, inst.ret), p.choices[inst])
							if body == nil do return aprintf("no IR builtin for `%s`", key)
							append(entries, body^)
							builtins[target] = true
						}
						helper = lab_con_callee(p.gen, &call, inst, at)
					} else if strings.has_prefix(name, "fn_weak_new_") || strings.has_prefix(name, "fn_weak_get_") {
						helper = lab_con_weak(p.gen, &call)
					} else if strings.has_prefix(name, "fn_assert_show_") {
						helper = lab_con_assert_show(p.gen, &call, p.gen.lab_shown[name])
					} else if strings.has_prefix(name, "fn_assert_") {
						helper = lab_con_assert(p.gen, &call, fn, site)
					} else if t, ok := p.gen.lab_shown[name]; ok {
						// Discovery can register the formatter of a wrapper's
						// underlying type. lab_con_show checks that exact target.
						helper = lab_con_format(p.gen, &call, t)
					} else if ext, ok := p.gen.lab_externs[name]; ok {
						if f := ext.f; f.decl.is_blocking && p.gen.tasks && f not_in p.gen.lab_blocking {
							if !lab_ir_bundled(f) do return "unsupported blocking import"
							thunk := lab_con_blocking(p.gen, aprintf("lab_blocking_%s", f.name), f, ext.name, false, f.pkg.lib.lends_strings)
							if thunk == nil do return aprintf("unsupported blocking import `%s`", f.name)
							append(entries, thunk^)
							p.gen.lab_blocking[f] = thunk.name
						}
						helper = lab_con_extern(p.gen, &call, ext)
					} else if method, ok := p.gen.lab_dispatches[name]; ok {
						helper = method.ask.target != nil ? lab_con_ask(p.gen, &call, method) : lab_con_method(p.gen, &call, method)
					} else if closure, ok := p.gen.lab_closures[name]; ok {
						if strings.has_prefix(name, "fn_cancel_run_") {
							entry := lab_ir_cancel_work(p.gen, closure)
							if entry == nil do return "unsupported cancellation callback"
							append(entries, entry^)
							helper = lab_con_little(p.gen, &call, fn, site, false)
						} else do helper = lab_ir_closure_entry(p, &call, closure, bodies, entries)
					} else if part, ok := p.gen.lab_results[name]; ok {
						if part.op == .Indirect {
							if !lab_ir_signature(p.gen, part.signature) do return "unsupported result callback"
							helper = lab_con_through(p.gen, &call, part.signature)
						} else do helper = lab_con_result_body(p.gen, &call, part)
					} else if part, ok := p.gen.lab_unions[name]; ok {
						helper = lab_con_union(p.gen, &call, part)
					} else if known && (shape.op == .Channel && p.gen.tasks || shape.op == .JsonNew || shape.op == .RangeLength) {
						helper = lab_con_shape(p.gen, &call, shape, lab_ir_site(fn, site))
					} else if known {
						helper = lab_ir_shape(p.gen, &call, shape, entries)
					} else if sum, ok := p.gen.lab_sums[name]; ok {
						helper = strings.has_prefix(name, "fn_defer_update_") ? lab_con_defer_update(p.gen, &call, sum) : lab_con_sum(p.gen, &call, sum)
					} else if list, ok := p.gen.lab_lists[name]; ok && (list.key in p.gen.lab_list_layouts || list.key in p.gen.lab_table_rooms) {
						helper = lab_con_list(p.gen, &call, list)
					} else if strings.has_prefix(name, "fn_store_add_") || strings.has_prefix(name, "fn_store_sub_") {
						// A task's checked compound assignment writes back even on overflow.
						field := fn.fields[fn.code[call.args[1]].b]
						at, ok := lab_known_field(p.gen, field.owner, field.member, "i64")
						if !ok || !field.mutable || field.result != "i64" do return "unsupported checked field store"
						sub := strings.has_prefix(name, "fn_store_sub_")
						target := sub ? "lab_store_sub" : "lab_store_add"
						if !made[target] do append(entries, lab_con_helper(p.gen, target)^)
						made[target], made[name] = true, true
						lab_entries(entries, nil, nil, nil, nil, {{call.symbol, lab_ir_site(fn, site), at, sub}}, nil)
						continue
					} else if strings.has_prefix(name, "fn_panic_string_") {
						helper = lab_con_panic_string(p.gen, &call, lab_ir_site(fn, site))
					} else if strings.has_prefix(name, "fn_char_at_") {
						c: Lab_Con
						if !lab_con_adapter(&c, p.gen, &call) do return "invalid charAt call"
						lab_con_set_where(&c, lab_ir_site(fn, site))
						ch := lab_con_words(&c, "sl_string_char_at", {0, 1}, "i64")
						lab_mem_op(&c.b, "return", a = lab_mem_op(&c.b, "extend", "i64", ch, width = 4))
						helper = lab_con_end(&c)
					} else if strings.has_prefix(name, "fn_bytes_at_") {
						helper = lab_con_byte_at(p.gen, &call, lab_ir_site(fn, site))
					} else if strings.has_prefix(name, "fn_bytes_set_") {
						helper = lab_con_byte_set(p.gen, &call, lab_ir_site(fn, site))
					} else if strings.has_prefix(name, "fn_bytes_length_") {
						lab_direct[call.symbol] = {kind = .Read, width = 8, value = 16}
						continue
					} else if name in p.gen.lab_same_panics || strings.has_prefix(name, "fn_text_") || strings.has_prefix(name, "fn_expect_") ||
					          strings.has_prefix(name, "fn_sl_json_") || strings.has_prefix(name, "fn_sl_bytes_") ||
					          strings.has_prefix(name, "fn_caller_") || name == "fn_str_none" ||
					          name == "fn_scope_new" || name == "fn_scope_wait" || name == "fn_atom_panic_held" ||
					          name == "fn_bytes_wrap" || name == "fn_bytes_equal" ||
					          name == "fn_bytes_raw" || name == "fn_option_recast" || name == "fn_duration_scale" ||
					          name == "fn_peek_char" || name == "fn_char_width" || strings.has_prefix(name, "fn_box_") ||
					          name == "fn_bool_equal" || name == "fn_option_equal" ||
					          name == "fn_defer_i64" || name == "fn_defer_i64_get" || name == "fn_defer_i64_set" ||
					          name == "fn_defer_ref" || name == "fn_defer_ref_get" || name == "fn_defer_ref_set" ||
					          name == "fn_sql_flag" || name == "fn_sql_flag_get" || name == "fn_sql_flag_set" ||
					          name == "fn_pool_watch" || name == "fn_pool_watch_get" || name == "fn_pool_watch_set" ||
					          strings.has_prefix(name, "fn_f64_") || strings.has_prefix(name, "fn_f32_") {
						helper = lab_con_little(p.gen, &call, fn, site, strings.has_prefix(name, "fn_text_slice_"))
					}
					if helper != nil {
						append(entries, helper^)
					} else {
						return aprintf("%s: no IR implementation for `%s`", lab_ir_site(fn, site), name)
					}
					made[name] = true
				}
			}
		}
	}
	if !lab_ir_main(p, bodies, entries) do return "unsupported main entry"
	for ct, it in p.interfaces {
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
	for &fn in p.module.functions {
		for field in fn.fields {
			name := aprintf("lab_field_%s_%s", field.owner, field.member)
			if name in lab_direct || made[name] do continue
			if at, ok := lab_known_field(p.gen, field.owner, field.member, field.result); ok {
				lab_direct[name] = {kind = .Read, width = field.result == "bool" ? 1 : 8, value = i64(at)}
			} else if getter := lab_con_getter(p.gen, name, field); getter != nil {
				append(entries, getter^)
				made[name] = true
			} else do return aprintf("%s:%d: unknown field layout `%s`", fn.file, fn.line, name)
		}
	}
	return ""
}

lab_ir_ask :: proc(file: ^Source_File, runtime, plugin: string, release: bool) -> string {
	base := os.get_env("TMPDIR", context.temp_allocator)
	if base == "" do base = "/tmp"
	template := strings.clone_to_cstring(aprintf("%s/sloppy-eval-XXXXXX", base))
	if posix.mkdtemp(([^]u8)(rawptr(template))) == nil do return "can't create evaluator directory"
	defer os.remove_all(string(template))
	direct, names := lab_direct, rule_root_names
	defer lab_direct, rule_root_names = direct, names
	lab_direct = nil
	runner := Lab_IR_Runner{runtime = runtime, plugin = plugin, release = release, binary = aprintf("%s/ask", string(template))}
	run_pending_rules(file, &runner)
	return runner.problem
}

lab_ir_build :: proc(file: ^Source_File, runtime, plugin, output: string, show_time, release: bool, roots: []Rule_Root = nil) -> string {
	if len(roots) == 0 && (len(pending_rules) > 0 || len(comptime_uses) > 0) {
		if why := lab_ir_ask(file, runtime, plugin, release); why != "" do return why
		stop_on_errors(file)
	}
	if len(pending_rules) != 0 do return aprintf("unsupported: compile-time evaluations need IR: rule of `%s`", pending_rules[0].info.name)
	if len(comptime_uses) != 0 do return aprintf("unsupported: compile-time evaluations need IR: inline for in `%s`", comptime_uses[0].f.name)
	if !strings.has_prefix(runtime, "/") do return "SLOPPY_LAB_IR_ONLY must name an absolute runtime directory"
	id, id_err := os.read_entire_file(aprintf("%s/runtime.id", runtime), context.temp_allocator)
	if id_err != nil || string(id) != lab_runtime_id() do return "missing or stale runtime; run prepare29.py for this compiler"
	// Source stamps identify the compiler's runtime. The manifest catches
	// a partial deployment or a recipe or object from another preparation.
	manifest, manifest_err := os.read_entire_file(aprintf("%s/artifacts.sha256", runtime), context.temp_allocator)
	if manifest_err != nil do return "missing artifacts.sha256; run prepare29.py"
	artifacts: map[string]string
	for line in strings.split_lines(string(manifest)) {
		if line == "" do continue
		name, _, digest := strings.partition(line, " ")
		if name == "" || name in artifacts || len(digest) != 64 do return "invalid artifacts.sha256; run prepare29.py"
		artifacts[name] = digest
	}
	text, read_err := os.read_entire_file(aprintf("%s/link.txt", runtime), context.temp_allocator)
	if read_err != nil do return "missing link.txt; run prepare29.py"
	if sha256_hex(text) != artifacts["link.txt"] do return "stale link.txt; run prepare29.py"
	lines := strings.split_lines(strings.trim_space(string(text)))
	if len(lines) == 0 || !strings.has_prefix(lines[0], "/") ||
	   !(strings.has_suffix(lines[0], "/ld.lld") || strings.has_suffix(lines[0], "/ld")) {return "expected an absolute linker in link.txt"}
	imports, archives, err := lab_ir_imports()
	if err != "" do return aprintf("unsupported: %s", err)
	p := Lab_IR_Program{imports = imports}
	if len(roots) > 0 || program_limited {
		stamp, err := os.read_entire_file(aprintf("%s/rules.id", runtime), context.temp_allocator)
		expected := aprintf("%s:%s:%s:%s", sha256_hex(transmute([]u8)RUNTIME_H), sha256_hex(transmute([]u8)RULES_LIMITS),
		                    sha256_hex(#load("../runtime/sl_rules_ir.c")), sha256_hex(transmute([]u8)LIMITED_READS))
		if err != nil || string(stamp) != expected do return "missing or stale rules runtime; run prepare29.py"
	}
	// Instantiating a template can make another, now concrete rule
	// question. Answer it and rediscover from the checked instances:
	// a proved construction no longer needs a runtime predicate. Do
	// not recursively evaluate an evaluator or repeat a question.
	asked: map[^Expr]bool
	for {
		why := lab_ir_program(file, &p, roots)
		if len(pending_rules) == 0 && len(comptime_uses) == 0 {
			if why != "" do return aprintf("unsupported: %s", why)
			break
		}
		if len(roots) != 0 do return "unsupported: nested build-time evaluator"
		site := len(pending_rules) > 0 ? pending_rules[0].expr : comptime_uses[0].e
		if site in asked do return "unsupported: repeated build-time evaluation"
		asked[site] = true
		if problem := lab_ir_ask(file, runtime, plugin, release); problem != "" do return problem
		stop_on_errors(file)
		p = {imports = imports}
	}
	stop_on_errors(file)
	entries: [dynamic]Lab_Function
	if why := lab_ir_resolve(&p, &entries); why != "" do return aprintf("unsupported: %s", why)
	sqlite_driver := aprintf("sqlite%s%s", p.gen.tasks ? "-tasks" : "", c.libraries_imported["notify"] ? "-notify" : "")
	// Entry construction can discover additional imports such as drops.
	// Validate the complete set before either object reaches the writer.
	if p.gen.tasks || len(p.bundles) != 0 {
		expected := aprintf("%s:%s:%s:%s:%s", sha256_hex(transmute([]u8)RUNTIME_PARTS[0]),
		                   sha256_hex(transmute([]u8)RUNTIME_H), sha256_hex(transmute([]u8)RUNTIME_VECTOR_H),
		                   sha256_hex(transmute([]u8)TASKS_LIB.c), sha256_hex(transmute([]u8)TASKS_LIB.h))
		if p.gen.tasks {
			stamp, err := os.read_entire_file(aprintf("%s/tasks.id", runtime), context.temp_allocator)
			if err != nil || string(stamp) != expected do return "missing or stale tasks runtime; run prepare29.py"
		}
		for key, signatures in p.bundles {
			abi := key
			if key == "sqlite" {
				wanted := aprintf("%s:%s:%s:%s:%s:%s:%s", expected, sha256_hex(transmute([]u8)RUNTIME_SQLITE_H),
				                  sha256_hex(transmute([]u8)RUNTIME_DB_H), sha256_hex(transmute([]u8)PRELUDE_SQL),
				                  sha256_hex(transmute([]u8)PRELUDE_ENGINE), sha256_hex(transmute([]u8)PRELUDE_SQLITE),
				                  sha256_hex(transmute([]u8)SQLITE_DECIMAL_C))
				stamp := key
				if c.libraries_imported["notify"] {
					lib := find_library("notify")
					stamp, abi = "sqlite-notify", sqlite_driver
					wanted = aprintf("%s:%s:%s:%s", wanted, sha256_hex(transmute([]u8)PRELUDE_SQLITE_NOTIFY),
					                 sha256_hex(transmute([]u8)lib.slop), sha256_hex(transmute([]u8)lib.sqlite))
				}
				found, problem := os.read_entire_file(aprintf("%s/%s.id", runtime, stamp), context.temp_allocator)
				if problem != nil || string(found) != wanted do return aprintf("missing or stale %s runtime; run prepare29.py", stamp)
			} else if key != "prelude" {
				lib := find_library(key)
				wanted := aprintf("%s:%s:%s:%s", expected, sha256_hex(transmute([]u8)lib.slop),
				                  sha256_hex(transmute([]u8)lib.c), sha256_hex(transmute([]u8)lib.h))
				if key == "crypto" || key == "http" || key == "fetch" do wanted = aprintf("%s:%s", wanted, sha256_hex(transmute([]u8)SHA1_H))
				if key == "crypto" do wanted = aprintf("%s:%s", wanted, sha256_hex(transmute([]u8)CRYPTO_OPENSSL_LIB.c))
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
				if key == "dynamicsql" {
					wanted = aprintf("%s:%s:%s:%s", wanted, sha256_hex(transmute([]u8)lib.sqlite),
					                 sha256_hex(transmute([]u8)lib.sqlite_c), sha256_hex(transmute([]u8)RUNTIME_SQLITE_H))
				}
				if key == "pgparse" {
					digest := sha256_hex(transmute([]u8)PG_QUERY_A)
					if artifacts["libpg_query_runtime.a"] != digest do return "missing or stale libpg_query_runtime.a; run prepare29.py"
					wanted = aprintf("%s:%s", wanted, digest)
				}
				found, problem := os.read_entire_file(aprintf("%s/%s.id", runtime, key), context.temp_allocator)
				if problem != nil || string(found) != wanted do return aprintf("missing or stale %s runtime; run prepare29.py", key)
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
				if prototypes[name] != sig do return aprintf("%s.abi: expected `%s` to have type `%s`, got `%s`", abi, name, sig, prototypes[name])
			}
		}
	}
	if p.gen.cut_used {
		expected := aprintf("%s:%s:%s", sha256_hex(transmute([]u8)RUNTIME_H), sha256_hex(transmute([]u8)CUT_C),
		                    sha256_hex(transmute([]u8)RUNTIME_PARTS[2]))
		stamp, err := os.read_entire_file(aprintf("%s/cut.id", runtime), context.temp_allocator)
		if err != nil || string(stamp) != expected do return "missing or stale cut runtime; run prepare29.py"
	}
	if p.gen.uses_decimal {
		expected := aprintf("%s:%s:%s", sha256_hex(transmute([]u8)RUNTIME_H), sha256_hex(transmute([]u8)RUNTIME_DECIMAL_H),
		                    sha256_hex(#load("../runtime/sl_decimal_ir.c")))
		stamp, err := os.read_entire_file(aprintf("%s/decimal.id", runtime), context.temp_allocator)
		if err != nil || string(stamp) != expected do return "missing or stale decimal runtime; run prepare29.py"
	}
	// The entry for main may have interned error type and variant names.
	p.module.data = p.gen.lab_data[:]

	base := os.get_env("TMPDIR", context.temp_allocator)
	if base == "" do base = "/tmp"
	template := strings.clone_to_cstring(aprintf("%s/sloppy-ir-XXXXXX", base))
	if posix.mkdtemp(([^]u8)(rawptr(template))) == nil do return "can't create a directory for IR objects"
	dir := string(template)
	defer os.remove_all(dir)
	objects: [dynamic]string
	append(&objects, aprintf("%s/program.o", dir), aprintf("%s/entries.o", dir))
	w := Lab_Writing{module = p.module, plugin = plugin, show_time = show_time, release = release}
	lab_write(&w, objects[0], true, false)
	if w.err != "" do return w.err
	if why := lab_emit_memory(entries[:], plugin, objects[1], release); why != "" do return why
	if len(p.module.data) != 0 || len(p.gen.lab_units) != 0 || len(p.shares) != 0 {
		data := aprintf("%s/literals.o", dir)
		if os.write_entire_file(data, lab_adapter_object(nil, p.module.data, nil, units = p.gen.lab_units[:], shares = p.shares[:])) != nil do return "can't write literal data"
		append(&objects, data)
	}
	if len(p.starts) != 0 || len(p.traces) != 0 || len(p.const_data) != 0 {
		data := aprintf("%s/globals.o", dir)
		slots: [dynamic]Lab_Datum
		for binding in p.starts do append(&slots, Lab_Datum{name = p.gen.lets[binding], bytes = make([]u8, 8)})
		for item in p.const_data do append(&slots, item)
		lab_ir_trace_data(p.traces[:], &slots)
		if os.write_entire_file(data, lab_data_object(slots[:])) != nil do return "can't write global data"
		append(&objects, data)
	}
	first_runtime := len(objects)
	append(&objects, aprintf("%s/%s", runtime, release ? "runtime-release.o" : "runtime.o"))
	if len(roots) > 0 || program_limited do append(&objects, aprintf("%s/rules.o", runtime))
	if p.unicode do append(&objects, aprintf("%s/unicode.o", runtime))
	if p.gen.cut_used do append(&objects, aprintf("%s/cut.o", runtime))
	if p.gen.uses_decimal do append(&objects, aprintf("%s/decimal.o", runtime))
	if "sqlite" in p.bundles {
		append(&objects, aprintf("%s/%s%s.o", runtime, sqlite_driver, c.sqlite_decimal ? "-decimal" : ""))
		if c.sqlite_decimal do append(&objects, aprintf("%s/sqlite-extension.o", runtime))
	}
	if "dynamicsql" in p.bundles do append(&objects, aprintf("%s/dynamicsql-sqlite.o", runtime))
	if "sqlite" in p.bundles || "dynamicsql" in p.bundles do append(&objects, "-lsqlite3")
	// Only checked, reached bundles enter the link, in library order.
	// math is the system libm already in the link recipe, with no object of its own.
	for lib in LIBRARIES {
		if lib.name in p.bundles && lib.name != "math" do append(&objects, aprintf("%s/%s.o", runtime, lib.name))
	}
	if "pgparse" in p.bundles do append(&objects, aprintf("%s/libpg_query_runtime.a", runtime))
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
	if server_h2 do append(&objects, aprintf("%s/http_h2.o", runtime))
	if client_h2 do append(&objects, aprintf("%s/fetch_h2.o", runtime))
	if server_h2 || client_h2 do append(&objects, aprintf("%s/h2.o", runtime), aprintf("%s/hpack.o", runtime))
	if server_tls do append(&objects, aprintf("%s/http_tls.o", runtime))
	if client_tls do append(&objects, aprintf("%s/fetch_tls.o", runtime))
	if net_tls do append(&objects, aprintf("%s/sl_net_tls.o", runtime))
	crypto := p.bundles["crypto"]
	openssl := false
	for symbol in crypto {
		if strings.has_prefix(symbol, CRYPTO_OPENSSL_PREFIX) do openssl = true
	}
	if openssl do append(&objects, aprintf("%s/sl_crypto_openssl.o", runtime))
	tls := server_tls || client_tls || net_tls
	if tls do append(&objects, "-lssl")
	if tls || openssl do append(&objects, "-lcrypto")
	if p.gen.tasks do append(&objects, aprintf("%s/tasks.o", runtime))
	if p.gen.tasks || "log" in p.bundles do append(&objects, "-lpthread")
	for path in objects[first_runtime:] {
		if strings.has_prefix(path, "-l") do continue
		name := path[len(runtime)+1:]
		data, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil || sha256_hex(data) != artifacts[name] do return aprintf("missing or stale %s; run prepare29.py", name)
	}
	append(&objects, ..archives)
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
			if line == "" || strings.has_prefix(line, "@") do return "invalid linker argument"
			append(&command, line)
		}
	}
	if !input || !out do return "missing @OBJECTS@ or @OUTPUT@ in link.txt"
	if !exec(command[:]) do return "link failed"
	// The watcher hands listening sockets to programs that reached HTTP,
	// even though no C walk ran to record their library dependencies.
	for key in p.bundles do p.gen.libraries_reached[key] = true
	return ""
}
