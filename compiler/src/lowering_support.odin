package sloppy

// What the strict lowering asks of the generator: layouts, keys, boxes and results, and the helpers it calls, with, for a build that mixes
// C and IR, the C of those helpers. Apart from codegen.odin so they outlive the C generator.

import "base:intrinsics"
import "core:strings"

lab_skipped :: proc() -> int {return g.lab_skipped}

lab_callers_name :: proc() -> string {return callers_name()}

lab_ordinary_body :: proc(f: ^Fn_Info, concrete := false) -> bool {
	if f.specialization != nil {
		// One made for its `comptime` arguments' values too has them unrolled already, which a strict build lowers as written.
		if !concrete || len(f.specialization.said) != 0 || f.specialization.values != nil && !ir_only_build do return false
	} else if f.decl.reads_types do return false
	if f.taken != nil || !concrete && (f.default_of != nil || f.default_self != nil) ||
	   f.state != .Done || !concrete && f.check_moves ||
	   f.decl.body == nil || f.decl.is_generated && (!concrete || !lab_generated_body(f)) || f.decl.written_at != nil ||
	   (f.decl.is_fixture || f.decl.fixture_host) && !lab_testing || f.decl.is_extern || builtin_panics(f) && !(concrete && (keeps_callers_place(f) || lab_scope_checked(f) || lab_shared_checked(f))) {
		return false
	}
	return true
}

// Commit only after the entire body fits. Keep finish_call's discovery
// order (receiver, instance, arguments), not the final IR's execution order:
// g.work is a stack, and the first request supplies the diagnostic location.
lab_discover :: proc(l: ^Lab_Lowering, leaf: ^Expr) {
	reach_type(gf.fc.ret)
	for t in gf.emitting.params do reach_type(t)
	if leaf != nil {
		gf.at = leaf // value_as leaves the return expression here
		// emit_match records a location even for an exhaustive tag test.
		if _, match := leaf.v.(Match_Expr); match do where_text(leaf.pos)
		return
	}
	for item in l.discovery {
		e := item.expr
		gf.at = e
		if lit, ok := e.v.(String_Lit); ok {
			string_literal(lit.segments[0])
			continue
		}
		res := e.res.(Res_Call)
		inst := instance_called(res.f, res.from, res.to)
		offset := res.f.has_self ? 1 : 0
		for slot, i in res.slots do note_given(inst, i, slot, inst.params[i + offset])
		if item.call < 0 do continue // prelude intrinsic
		site := &l.fn.calls[item.call]
		site.instance = inst.name
		site.symbol = inst.lent_name != "" ? inst.lent_name : inst.name
	}
}

// An enum and its individual variants share one immortal-object layout.
lab_enum :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && (t.kind == .Named || t.kind == .Variant) &&
	       (!t.info.is_prelude || t.info.name == "RoundingMode" || t.info.name == "program.StopSignal" || t.info.name == "fs.Kind" || t.info.name == "NormalForm") &&
	       (len(t.args) == 0 || t.kind == .Variant || len(t.args) == len(t.info.params) && lab_result_closed(t)) && is_enum(t.info)
}

lab_ir_type_id :: proc(t: ^Type) -> int {
	t := canon(t)
	known := lab_ir_known(&g, t)
	if known != nil && known.id != 0 do return known.id - 1
	// The second word of an interface selects a table of typed slots.
	// Maker<fn(int)> and Maker<fn(int): string> need different tables.
	id := lab_interface(t) && has_a_fn_type(t) ? lab_ir_helper_id(t) : stable_id(tprintf("type %s", type_key(t)))
	if known != nil && lab_ir_keeps() do known.id = id + 1
	return id
}

lab_ir_gen :: #force_inline proc() -> ^Gen {return &g}

lab_ir_known :: #force_inline proc(gen: ^Gen, t: ^Type) -> ^Lab_IR_Id {
	if gen.ir_only == nil || gen.lab_saving != nil || !is_interned(t) do return nil
	return &gen.lab_ir_ids[t.canon_id - 1]
}

// `lab_layout_id(lab_ir_type_id(t))`, spelled once for each type.
lab_ir_layout_key :: proc(t: ^Type) -> string {
	t := canon(t)
	known := lab_ir_known(&g, t)
	if known != nil && known.key != "" do return known.key
	key := lab_layout_id(lab_ir_type_id(t))
	if known != nil && lab_ir_keeps() do known.key = key
	return key
}

// A borrowed method can share the same representation for a union and
// a variant. Keep the variant in sort and display decisions, not the ABI.
lab_ir_helper_id :: proc(t: ^Type, iface: ^Type = nil) -> int {
	t := canon(t)
	if t.kind == .Variant do t = parent_of(t)
	return stable_id(tprintf("type %s%s", key_apart(t, iface), held_part(t)))
}

lab_ir_alias :: proc(t: ^Type) -> bool {
	return t != nil && t.kind == .Named && t.info.kind == .Distinct &&
	       (lab_heap_wrapper(t) || lab_decimal_type(t) || lab_wrapped_option(t) != nil ||
	        lab_held_wrapper(t) && (lab_interface(lab_wrapper_leaf(t)) || lab_ref_option(lab_wrapper_leaf(t))))
}

// The memory builders share these layout descriptors with the mixed
// backend. Populate them directly, without defining a C type or a helper.
lab_ir_layout :: proc(g: ^Gen, t: ^Type) -> ^C_Type {
	t := canon(t)
	// Only this proc writes `layouts`, and never over a key it has
	// written, so a type's layout is the same each time it's asked.
	asked := g == lab_ir_gen() ? lab_ir_known(g, t) : nil
	if asked != nil && asked.layout != nil do return asked.layout
	ct := lab_ir_layout_of(g, t)
	if asked != nil && lab_ir_keeps() do asked.layout = ct
	return ct
}

@(private = "file")
lab_ir_layout_of :: proc(g: ^Gen, t: ^Type) -> ^C_Type {
	t := t
	if t.kind == .Variant do t = parent_of(t)
	if lab_ir_alias(t) {
		if base := lab_wrapper_base(t); base != nil {
			ct := lab_ir_layout(g, base)
			if lab_ir_keeps() do g.ir_only.layouts[lab_ir_layout_key(t)] = ct
			return ct
		}
	}
	id := lab_ir_type_id(t)
	key := lab_ir_layout_key(t)
	if ct, known := g.ir_only.layouts[key]; known do return ct
	ct := new(C_Type)
	ct.type, ct.id, ct.lab_id = t, id, key
	if t.kind == .Prim {
		ct.name = PRIM_NAMES[t.prim]
		ct.heap, ct.rc = t.prim == .String, t.prim == .String
	} else if t.kind == .Void || t.kind == .Never do ct.name = "SlUnit"
	else if lab_float_word(t) do ct.name = PRIM_NAMES[.Float]
	else if lab_f32_type(t) do ct.name = PRIM_NAMES[.F32]
	else if lab_nominal_int(t) {
		base := lab_nominal_int_base(t)
		if base != nil do ct.name = PRIM_NAMES[base.prim]
		else if lab_duration(t) do ct.name = "int64_t"
	} else if t.kind == .Named && (t.info == error_info || t.info == bytes_info) do ct.heap, ct.rc = true, true
	// Off the main thread a layout is never made: the helper that asks is built again in order, and this one is only its own.
	if lab_ir_may_write() do g.ir_only.layouts[key] = ct
	return ct
}

lab_record_key :: proc(t: ^Type) -> string {
	if g.ir_only != nil {
		if lab_ir_alias(t) {
			if base := lab_wrapper_base(t); base != nil do return lab_record_key(base)
		}
		return lab_ir_layout_key(t)
	}
	return lab_layout_key(t, ctype(t))
}

// Reuse the borrowed comparator discovered by cmp_fn. Its identity can
// distinguish generic arguments that have the same heap layout.
lab_order_name :: proc(t: ^Type) -> string {
	t := canon(t)
	if g.ir_only != nil do return lab_ir_order(&g, t)
	if t.kind != .Named || !lab_heap_record(t) && !lab_union(t) do return ""
	return g.cmps[tprintf("%s%s", type_key(t), held_part(t))]
}

// Small bridges for the lab lowering, which keeps its C helpers in other files.
lab_stable_id :: proc(identity: string) -> int {return stable_id(identity)}
lab_type_name :: proc(info: ^Named_Info) -> string {return unique_type_name(info)}
lab_canon :: proc(t: ^Type) -> ^Type {return canon(t)}

// What a kept body's lowering asked for, asked again: see `backend_lab_saved.odin`.
lab_asked_box :: proc(t: ^Type) -> ^C_Type {
	ct := ctype(t)
	held_box(ct)
	return ct
}
lab_asked_where :: proc(text: string) -> string {return position_string(text)}
lab_asked_conversion :: proc(from, to: ^Type) -> string {return conversion(from, to)}
lab_asked_need :: proc(name: string) {needs(name)}

// How much has been written so far, by which a body that writes something nobody accounts for is told.
lab_sizes :: proc(g: ^Gen) -> [5]int {
	return {strings.builder_len(g.types), strings.builder_len(g.protos), strings.builder_len(g.funcs), len(g.reached), len(g.ids_taken)}
}
// For `sloppy loops`, once a strict build is written: `ctype` as the C path's, which `type_layout` reads, as a strict build lays out its values
// as C does, with the text it writes as it goes, as which objects are roots for the cycle collector is only worked out then. Nothing is
// built after it.
c_layouts_after_a_strict_build :: proc() {g.ir_only, g.no_text = nil, false}

lab_box_ctype :: proc(t: ^Type) -> ^C_Type {
	if g.ir_only != nil do return lab_ir_layout(&g, t)
	return ctype(t)
}
lab_find_instance :: proc(f: ^Fn_Info, from, to: []^Type) -> ^Instance {return find_instance(f, from, to)}
lab_box_retain :: proc(ct: ^C_Type, value: string) -> string {return retain_of(ct, value)}
lab_box_release :: proc(ct: ^C_Type, value: string) -> string {return release_of(ct, value)}
lab_box_details :: proc(t: ^Type) -> (name, drop: string, root: bool, ct: ^C_Type) {
	if g.ir_only != nil do return
	ct = ctype(t)
	name = box_type(ct)
	drop = g.box_drops[name]
	root = g.box_roots[name]
	return
}

// Only reuse a conversion the ordinary walk made. As in conversion, a
// distinct type keeps its own identity and a generic table can distinguish
// variants or function signatures even when the C layouts are identical.
lab_interface_conversion :: proc(from, to: ^Type) -> string {
	from, to := canon(from), canon(to)
	if from.kind == .Variant do from = parent_of(from)
	if g.ir_only != nil do return lab_ir_conversion(&g, from, to)
	return g.convs[tprintf("%s>%s", key_apart(from, to), type_key(to))]
}

lab_defer_key :: proc() -> string {return lab_layout_id(stable_id("lab:deferred bool"))}
lab_watch_key :: proc() -> string {return lab_layout_id(stable_id("lab:pool watch"))}
lab_assert_key :: proc() -> string {return lab_layout_id(stable_id("lab:assert builder"))}

lab_assert_formatter_id :: proc(t: ^Type) -> int {
	return stable_id(tprintf("lab:assert show %s%s", key_apart(t, nil, show_method(t, true)), held_part(t)))
}

// gen_comparison_sides borrows a place, not a snapshot. A right operand
// that changes the place can affect both the comparison and its display.
lab_assert_late_read :: proc(l: ^Lab_Lowering, v: Binary) -> bool {
	if is_simple(v.right) || l.gen.ir_only != nil && lab_changes_nothing(v.right, chains = true) do return false
	e := v.left
	for {
		field, ok := e.v.(Field_Expr)
		if !ok {
			local, bound := e.res.(Res_Local)
			if !bound || !local.binding.is_var do return false
			// Strictly, a var that nothing outside this function can reach is changed in the right only where the right names it, as a
			// block inside it can, so one the right doesn't name is read the same before it as after.
			if l.gen.ir_only != nil && !local.binding.boxed do return lab_names_word(gf.file.text[v.right.pos.offset:v.right.end], local.binding.name)
			return true
		}
		if field.base.type == nil do return false
		t := prune(lab_body_type(l, field.base))
		if t != nil && (t.kind == .Named || t.kind == .Variant) && (t.info.is_mutable || field_can_change(t, field.name)) do return true
		e = field.base
	}
}

// Whether working out `e` runs nothing that could change a place: literals, locals, fields, and variants made of those, as `Some("a")`.
lab_changes_nothing :: proc(e: ^Expr, depth := 0, chains := false) -> bool {
	#partial switch v in e.v {
	case Int_Lit, Char_Lit, Float_Lit, Bool_Lit, Dot_Name:
		return true
	case Ident:
		#partial switch res in e.res {
		case Res_Local, Res_Unit: return true
		case Res_Const: return lab_let_changes_nothing(res.binding, depth, chains)
		}
	case String_Lit:
		for part in v.parts {
			t := canon(mono(part.type))
			if t.kind != .Prim || !lab_changes_nothing(part, depth, chains) do return false
		}
		return true
	case List_Lit:
		for item in v.items do if !lab_changes_nothing(item, depth, chains) do return false
		return true
	case Field_Expr:
		// A field of what's held, as borrows_in_place has it, of anything else that changes nothing.
		// `a?.b` only reads as well, which is all the right of a comparison is asked (`lab_assert_late_read`). What an assertion shows still leaves it out.
		if !chains && (field_optional(v) || chain_is_optional(e)) do return false
		#partial switch res in e.res {
		case Res_Unit: return true // `Kind.Parted`
		case Res_Const: return lab_let_changes_nothing(res.binding, depth, chains) // `pkg.NAME`
		case Res_Fn: return false
		}
		return lab_changes_nothing(v.base, depth, chains)
	case Binary:
		// Not one a function of the program's works out.
		if _, called := e.res.(Res_Call); called do return false
		return lab_changes_nothing(v.left, depth, chains) && lab_changes_nothing(v.right, depth, chains)
	case Unary:
		if _, called := e.res.(Res_Call); called do return false
		return lab_changes_nothing(v.value, depth, chains)
	case Index_Expr:
		// Reading an item can panic, and then nothing after it is shown.
		return lab_changes_nothing(v.base, depth, chains) && lab_changes_nothing(v.index, depth, chains)
	case Record_Lit:
		// Not one with a rule, which is asked.
		t := canon(mono(e.type))
		if t.kind != .Named || (t.info.type_decl == nil ? !t.info.is_tuple : t.info.type_decl.rule != nil) do return false
		for f in v.fields do if f.value != nil && !lab_changes_nothing(f.value, depth, chains) do return false
		return true
	case With_Expr:
		// Not one that asks its rule.
		if v.asks || !lab_changes_nothing(v.base, depth, chains) do return false
		for f in v.fields do if f.value != nil && !lab_changes_nothing(f.value, depth, chains) do return false
		return true
	case Lambda:
		// Made, not called: what it does is asked where it's called. One written as an expression only, as `m => m[0] == "x"`.
		_, block := v.body.v.(Block_Expr)
		return v.body != nil && !block && lab_changes_nothing(v.body, depth, chains)
	case Call:
		#partial switch res in e.res {
		case Res_Variant_Call:
			for arg in v.args do if !lab_changes_nothing(arg.value, depth, chains) do return false
			return true
		case Res_Call:
			// A function that only works out its result from what it's given: as only_reads has it, or one that only returns such a value.
			if res.receiver != nil && !lab_changes_nothing(res.receiver, depth, chains) do return false
			for slot in res.slots do if slot == nil || !lab_changes_nothing(slot, depth, chains) do return false
			if changes_nothing(res.f) do return true
			f := res.f
			// A walk of a list that only asks what's given, as `got.headers.any(m => m[0] == "x-head")`, whose function changes nothing.
			if f.pkg == c.prelude && f.owner == list_info && f.has_self {
				switch f.name {
				case "any", "all", "find", "contains", "count", "indexOf": return true
				}
			}
			if depth >= 4 || f.decl == nil || f.decl.body == nil || f.decl.is_extern || len(f.decl.body.stmts) != 1 do return false
			ret, returns := f.decl.body.stmts[0].v.(Return_Stmt)
			return returns && !ret.is_skip && !ret.is_provide && ret.value != nil && lab_changes_nothing(ret.value, depth + 1, chains)
		}
	}
	return false
}

// A top-level `let`: one worked out at start is read, and any other is its value written out where it's used.
lab_let_changes_nothing :: proc(b: ^Binding, depth: int, chains: bool) -> bool {
	if b.at_start != nil do return true
	return b.const_value != nil && (is_literal_data(b.const_value) || depth < 4 && lab_changes_nothing(b.const_value, depth + 1, chains))
}

// Whether `word` is in `text` as a word of its own.
lab_names_word :: proc(text, word: string) -> bool {
	is_word :: proc(c: u8) -> bool {return c == '_' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9'}
	from := 0
	for {
		at := strings.index(text[from:], word)
		if at < 0 do return false
		at += from
		end := at + len(word)
		if (at == 0 || !is_word(text[at-1])) && (end == len(text) || !is_word(text[end])) do return true
		from = at + 1
	}
}

lab_set_conversion :: proc(from, to: ^Type) -> string {
	if g.ir_only != nil do return lab_ir_conversion(&g, from, to)
	if to.kind == .Set && from.kind == .Named && from.info.kind == .Distinct {
		return g.convs[tprintf("%s>%s", type_key(canon(from)), ctype(to).key)]
	}
	return g.convs[tprintf("%s>%s", ctype(from).key, ctype(to).key)]
}

// An unboxed var can't be redirected while the other arguments run.
// The same built-ins as gen_with_in_place are safe between take and put.
lab_update_receiver :: proc(v: Assign_Stmt) -> (call: ^Expr, field: string) {
	if v.op != .Set do return
	if r, ok := v.value.res.(Res_Call); ok && makes_a_changed_copy(r) && same_place(v.target, r.receiver) {
		return v.value, ""
	}
	if w, ok := v.value.v.(With_Expr); ok && !w.asks && same_place(v.target, w.base) && changes_one_of_its_fields(w) {
		t := canon(mono(w.base.type))
		if t.kind == .Named && t.info.kind == .Record && !t.info.is_mutable && !t.info.is_opaque &&
		   t.info.type_decl != nil && t.info.type_decl.rule == nil {
			if g.ir_only != nil {
				if !lab_heap_record(t) || !lab_ir_require(&g, t) do return
				if ct := lab_ir_layout(&g, t); !ct.clone {
					lab_door(.Layout_Memo, ct)
					defer lab_door_close()
					ct.clone = true
				}
			} else if !ctype(t).clone do return
			return w.fields[0].value, w.fields[0].name
		}
	}
	return
}

lab_equal_layout :: proc(a, b: ^Type) -> bool {
	if g.ir_only != nil {
		if lab_ir_layout(&g, a) != lab_ir_layout(&g, b) do return false
		return lab_interface(a) && types_equal(a, b) || lab_ref_option(a) && lab_ref_option(b) || lab_result_abi(a) && lab_result_abi(b) ||
		       lab_kind(a) == .Obj && lab_kind(b) == .Obj
	}
	ct := ctype(a)
	if !ct.eq || ctype(b) != ct do return false
	if lab_ref_option(a) do return lab_ref_option(b)
	if lab_result_abi(a) do return lab_result_abi(b)
	if lab_interface(a) do return types_equal(a, b)
	return ct.heap && ct.rc && lab_kind(b) == .Obj
}

lab_member :: proc(name: string) -> string {return c_field(name)}

lab_option_c_type :: proc(t: ^Type) -> string {return ctype(t).name}

// The IR returned the outer presence bit. Copy only the selected arm of
// the lent Result, including an inner None, and give the caller its owner.
lab_result_project :: proc(out: ^strings.Builder, inst: ^Instance) {
	ct := ctype(inst.ret)
	arm := inst.f.name == "ok" ? "Ok" : "Err"
	sbprintf(out, "  %s value = {{.tag = !r}}; if (r) value.as.v_f_Some.sl_p0 = sl_a0.as.v_f_%s.sl_p0; ", ct.name, arm)
	lab_retain_held(out, ct, "value")
	strings.write_string(out, "return value;\n")
}

// Borrow an already evaluated value in its real C layout, including the
// tag of an empty option. Both interpolation and assertions use it.
lab_format_input :: proc(t: ^Type) -> string {
	value := "sl_a0"
	if lab_float_word(t) {
		return "double v; memcpy(&v, &sl_a0, sizeof v);"
	} else if lab_f32_type(t) {
		return "uint32_t bits = (uint32_t)sl_a0; float v; memcpy(&v, &bits, sizeof v);"
	} else if lab_result_type(t) || lab_sql_errors(t) || lab_reply_set(t) || lab_boxed_number(t) || lab_interface(t) || lab_nested_option(t) || lab_held_wrapper(t) {
		value = tprintf("((%s *)sl_a0)->v", lab_result_box(t).held)
	} else if lab_ref_option(t) {
		value = tprintf("(%s){{.tag = sl_a0 == NULL, .as.v_f_Some.sl_p0 = sl_a0}}", ctype(t).name)
	} else if lab_kind(t) == .Optional {
		value = tprintf("(%s){{.tag = !sl_a0, .as.v_f_Some.sl_p0 = sl_a1}}", ctype(t).name)
	}
	return tprintf("%s v = %s;", ctype(t).name, value)
}

lab_format_bridge :: proc(t: ^Type) -> string {
	return aprintf("SlBuilder b; sl_b_init(&b); %s %s return sl_b_finish(&b); }}\n",
	               lab_format_input(t), interpolate_call(t, "&b", "v"))
}

// A debug method can itself panic. The ordinary assertion still prints the
// partial buffer, skipping later methods, before raising its own panic. Park
// that first unwind across the IR call guards and resume it before each show.
lab_assert_format_bridge :: proc(t: ^Type) -> string {
	at := lab_option_type(t) ? 2 : 1
	return aprintf("LabAssert *a = sl_a%d; %s sl_b_string(&a->text, sl_a%d); %s %s sl_b_text(&a->text, \"\\n\"); %s return 0; }}\n",
	               at, g.tasks ? "if (a->pending.unwinding) sl_defer_end(a->pending);" : "", at + 1,
	               lab_format_input(t), show_call(t, "&a->text", "v"),
	               g.tasks ? "if (sl_unwinding) a->pending = sl_defer_begin();" : "")
}

// An inferred literal can survive inside a generic receiver, tuple result
// or callback signature. Use the same defaults as finish_call.
lab_call_type :: proc(t: ^Type) -> ^Type {
	if t != nil && (t.kind == .Fn || t.kind == .Var || t.kind == .Named && len(t.args) != 0) && lab_result_closed(t) do return canon(t)
	return t
}

// A last release is observable even through a record or a Result. Cache
// whole walks only: a recursive field may lead back to its enclosing type.
lab_handle_owner :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || t.kind != .Named && t.kind != .Variant && t.kind != .Set do return false
	if t.kind == .Named && t.info.kind == .Foreign do return lab_extern_handle(t)
	t = canon(t)
	if held, ok := g.lab_handle_owners[t]; ok do return held
	seen := make(map[^Named_Info]bool, context.temp_allocator)
	held := holds_type(t, &seen, lab_extern_handle)
	g.lab_handle_owners[t] = held
	return held
}

// A closure consumes a fresh payload reference. Its caller keeps the
// box alive across the call, including for indirect Decimal parameters.
lab_callback_args :: proc(out: ^strings.Builder, t: ^Type) {
	lab_copy_result_args(out, t.params)
	lab_unpack_arguments(out, t.params, 1)
}

lab_callback_call :: proc(out: ^strings.Builder, t: ^Type, by_slot := false) {
	by_pointer := closure_takes_pointer(t.params)
	sbprintf(out, "((%s (*)(SlClosure *", ctype(t.ret).name)
	for p, i in t.params do sbprintf(out, by_pointer[i] ? ", const %s *" : ", %s", ctype(p).name)
	strings.write_string(out, "))f->fn)(f")
	if by_slot {
		strings.write_string(out, ", item)")
		return
	}
	lab_option_arguments(out, t.params, by_pointer = by_pointer)
	strings.write_string(out, ")")
}

// The concrete push signature must already have requested this layout.
lab_item_type :: proc(t: ^Type) -> ^C_Type {
	t := canon(t)
	if t.kind == .Variant do t = parent_of(t)
	if g.ir_only != nil {
		if !lab_ir_require(&g, t) do return nil
		return lab_ir_layout(&g, t)
	}
	return g.ctypes[type_key(t)]
}

lab_prepare_item :: proc(ct: ^C_Type) {
	assert(!ct.heap)
	held_box(ct)
}

lab_push_held :: proc(out: ^strings.Builder, name: string, item: ^Type) {
	ct := ctype(item)
	sbprintf(out, "%s v = ((%s *)sl_a1)->v; %s return %s(sl_a0, v); ", ct.name, ct.held, retain_of(ct, "v"), name)
}

lab_callback_bridge :: proc(out: ^strings.Builder, closure: Lab_Closure) {
	t, list, boxed := closure.signature, closure.list, closure.boxed
	strings.write_string(out, "SlClosure *f = sl_a0; ")
	if list != "" {
		// The IR loop owns the immutable holder and proved the index.
		// The entry consumes a separate copy, including on unwind.
		ct := ctype(t.params[0])
		sbprintf(out, "%s item = ((sl_%s *)sl_a1)->items[sl_a2]; %s ", ct.name, list, retain_of(ct, "item"))
	} else do lab_callback_args(out, t)
	pair, ref := lab_option_type(t.ret), lab_ref_option(t.ret)
	if prune(t.ret).kind == .Void {
		lab_callback_call(out, t, list != "")
		strings.write_string(out, "; return 0; }\n")
		return
	}
	if pair || ref || boxed != nil || lab_float_word(t.ret) || lab_f32_type(t.ret) {
		sbprintf(out, "%s r = ", ctype(t.ret).name)
	} else do strings.write_string(out, "return ")
	lab_callback_call(out, t, list != "")
	strings.write_string(out, "; ")
	if boxed != nil {
		sbprintf(out, "%s *b = sl_alloc(sizeof(*b), %s); b->v = r; return b; ", boxed.held, boxed.rc ? boxed.held_drop : "NULL")
	} else if lab_float_word(t.ret) do strings.write_string(out, "int64_t bits; memcpy(&bits, &r, sizeof bits); return bits; ")
	else if lab_f32_type(t.ret) do strings.write_string(out, "uint32_t bits; memcpy(&bits, &r, sizeof bits); return bits; ")
	else do lab_option_result(out, pair, ref)
	strings.write_string(out, "}\n")
}

// Request the box and its ordinary drop/share/trace functions only after
// the complete IR body succeeds, before emitting the application's tail.
lab_result_box :: proc(t: ^Type) -> ^C_Type {
	if g.ir_only != nil do return lab_ir_layout(&g, t)
	ct := ctype(t)
	assert((lab_held_union(t) || lab_reply_set(t) || lab_task_held(t) || lab_json_box(t) || lab_held_wrapper(t) || lab_decimal_type(t)) && !ct.heap)
	held_box(ct)
	return ct
}

lab_retain_held :: proc(out: ^strings.Builder, ct: ^C_Type, value: string) {
	if ct.rc do sbprintf(out, "%s ", retain_of(ct, value))
}

// The IR proved Some. Copy its payload independently of the borrowed box.
lab_copy_decoded :: proc(out: ^strings.Builder, t: ^Type, dst: string, arg: int) {
	box := lab_result_box(option_of(t))
	sbprintf(out, "%s = ((%s *)sl_a%d)->v.as.v_f_Some.sl_p0; ", dst, box.held, arg)
	lab_retain_held(out, ctype(t), dst)
}

lab_result_members :: proc(t: ^Type) -> []^Type {return type_members(canon(t))}

lab_prepare_result :: proc(part: ^Lab_Result) {
	lab_result_box(part.type)
	if part.op == .Ok || part.op == .Value || part.op == .Err || part.op == .Err_Unit || part.op == .Error {
		item := lab_result_item(part.type, part.op, part.member)
		if lab_result_inner(item) do lab_result_box(item)
	}
	if part.op == .Call {
		for t, i in part.instance.params do if lab_box_param(part.instance, i) do lab_result_box(t)
	}
	if part.from == nil || part.op == .Convert do return
	lab_result_box(part.from)
	if part.op == .Propagate {
		part.convert = conversion(part.from.args[1], part.type.args[1])
	} else {
		part.convert = conversion(part.from, part.type)
	}
}

lab_variant :: proc(name: string) -> string {return c_variant(name)}

lab_union_alloc :: proc(t: ^Type) -> string {
	ct := ctype(t)
	return object_alloc(ct, tprintf("sl_alloc(sizeof(%s), %s)", strings.trim_suffix(ct.name, " *"), drop_of(ct)))
}

lab_location :: proc(file: string, line: int) -> string {return c_string(tprintf("%s:%d", file, line))}

lab_decimal_checked :: proc(f: ^Fn_Info) -> bool {return lab_decimal_builtin(f) && builtin_panics(f)}

lab_decimal_bridge :: proc(gen: ^Gen, site: Lab_Decimal) {
	ct := lab_result_box(t_decimal)
	b := strings.builder_make()
	strings.write_string(&b, "({ ")
	for i in 0..<site.operands {
		local := tprintf("%s%d", "x", i)
		sbprintf(&b, "SlDecimal %s = ((%s *)sl_a%d)->v; ", local, ct.held, i)
	}
	expr := site.expr
	switch site.action {
	case .Int: expr = "sl_dec_from_int(sl_a0)"
	case .Uint: expr = "sl_dec_from_uint((uint64_t)sl_a0)"
	case .Neg: expr = "sl_dec_neg(x0)"
	case .Scale: expr = "sl_dec_scale_of(x0)"
	case .Sign: expr = "sl_dec_sign_of(x0)"
	case .Abs, .Normalized, .MovePoint, .Round: unreachable() // IR-only sites
	case .Binary:
		if site.kind == .Bool {
			#partial switch site.op {
			case .Eq: expr = "sl_dec_eq(x0, x1)"
			case .Ne: expr = "!sl_dec_eq(x0, x1)"
			case .Lt: expr = "sl_dec_cmp(x0, x1) < 0"
			case .Le: expr = "sl_dec_cmp(x0, x1) <= 0"
			case .Gt: expr = "sl_dec_cmp(x0, x1) > 0"
			case .Ge: expr = "sl_dec_cmp(x0, x1) >= 0"
			}
		}
	}
	if site.digits != "" do expr = decimal_literal_c(site.digits, site.negative)
	if site.divide {
		expr = aprintf("({{ SlDecimal r = {{0}}; const char *why = sl_dec_divide(&r, x0, x1, sl_a2, sl_a3); if (why) sl_panic(%s, why); r; }})", where_text(site.pos))
	}
	if expr == "" do expr = arithmetic(site.op, "x0", "x1", t_decimal, site.pos)
	if site.kind == .Obj {
		sbprintf(&b, "SlDecimal v = %s; %s *box = sl_alloc(sizeof(*box), %s); box->v = v; box; ", expr, ct.held, ct.held_drop)
	} else do sbprintf(&b, "%s; ", expr)
	strings.write_string(&b, "})")
	gen.lab_math[site.name] = strings.to_string(b)
}

// Only after lowering succeeds: arithmetic can declare a source location
// in the current function. lab_invoke supplies the task unwind guard.
lab_math_bridge :: proc(gen: ^Gen, site: Lab_Math) {
	if gen.ir_only != nil {
		if site.operand != nil && site.operand.kind != .Prim do return
		p := site.operand == nil ? Prim.Int : site.operand.prim
		gen.lab_sums[site.name] = {op = site.op, from = p, to = p, at = lab_sum_at(gen, site.pos), caller = site.caller}
		return
	}
	if site.update_defer {
		cell := "((LabDeferInt *)sl_a0)->value"
		gen.lab_math[site.name] = aprintf("%s = %s", cell, arithmetic(site.op, cell, "sl_a1", t_int, site.pos))
		gen.lab_sums[site.name] = {op = site.op, from = .Int, to = .Int, at = lab_sum_at(gen, site.pos)}
		return
	}
	if site.operand != nil {
		name := PRIM_NAMES[site.operand.prim]
		a, b := tprintf("(%s)sl_a0", name), tprintf("(%s)sl_a1", name)
		if site.op == .Shl || site.op == .Shr do b = "sl_a1"
		expr := arithmetic(site.op, a, b, site.operand, site.pos)
		if lab_u64_type(site.operand) do expr = aprintf("({{ uint64_t v = %s; int64_t bits; memcpy(&bits, &v, sizeof bits); bits; }})", expr)
		gen.lab_math[site.name] = expr
		if site.operand.kind == .Prim do gen.lab_sums[site.name] = {op = site.op, from = site.operand.prim, to = site.operand.prim, at = lab_sum_at(gen, site.pos)}
		return
	}
	if site.name in gen.lab_math do return
	gen.lab_math[site.name] = arithmetic(site.op, "sl_a0", "sl_a1", t_int, site.pos)
	gen.lab_sums[site.name] = {op = site.op, from = .Int, to = .Int, at = lab_sum_at(gen, site.pos)}
}

lab_conversion_bridge :: proc(gen: ^Gen, site: Lab_Conversion) {
	// Decode the source before casting. In particular, converting u64 to
	// f32 through a signed word or a double can lose the high bit or round twice.
	target := site.target.prim
	gen.lab_sums[site.name] = {convert = true, from = site.from, to = target, name = site.target.info != nil ? site.target.info.name : "", at = lab_sum_at(gen, site.pos)}
	if gen.ir_only != nil do return
	name, at := PRIM_NAMES[target], where_text(site.pos)
	b := strings.builder_make()
	strings.write_string(&b, "({ ")
	#partial switch site.from {
	case .Float: strings.write_string(&b, "double x; memcpy(&x, &sl_a0, sizeof x); ")
	case .F32: strings.write_string(&b, "uint32_t raw = (uint32_t)sl_a0; float x; memcpy(&x, &raw, sizeof x); ")
	case .Decimal:
		fn := is_float_prim(target) ? "sl_dec_to_double" : "SL_DEC_TO_INT"
		sbprintf(&b, "%s x = %s(((%s *)sl_a0)->v%s); ", is_float_prim(target) ? "double" : "int64_t", fn,
		         lab_result_box(t_decimal).held, is_float_prim(target) ? "" : tprintf(", %s", at))
	case: sbprintf(&b, "%s x = (%s)sl_a0; ", PRIM_NAMES[site.from], PRIM_NAMES[site.from])
	}
	if target == .F32 && site.from == .Float {
		sbprintf(&b, "float v; (void)SL_FLOAT_TO_F32_FAILS(x, &v, %s); ", at)
	} else if is_float_prim(target) {
		sbprintf(&b, "%s v = (%s)x; ", name, name)
	} else if is_float_prim(site.from) {
		lo, hi := float_to_int_range(target)
		sbprintf(&b, "%s v = SL_FLOAT_TO_INT(%s, x, %s, %s, %s, %s); ", name, name, lo, hi, c_string(site.target.info.name), at)
	} else {
		sbprintf(&b, "%s v = SL_CONVERT(%s, x, %s); ", name, name, at)
	}
	if target == .Float || target == .U64 || target == .F32 {
		sbprintf(&b, "%s bits; memcpy(&bits, &v, sizeof bits); (int64_t)bits; ", target == .F32 ? "uint32_t" : "int64_t")
	} else do strings.write_string(&b, "v; ")
	strings.write_string(&b, "})")
	gen.lab_math[site.name] = strings.to_string(b)
}

lab_string_literal :: proc(text: string) {string_literal(text)}
lab_literal_name :: proc(text: string) -> string {
	name := string_literal(text)
	return name[2:len(name)-1]
}
lab_described :: proc(t: ^Type) -> string {return described_name(t)}
lab_held_name :: proc(t: ^Type) -> string {return held_name_dispatch(t)}
lab_holds_any :: proc(t: ^Type) -> bool {return t.kind == .Named && t.info.kind == .Interface && !is_bound_only(t.info)}
lab_says_text :: proc(t: ^Type) -> bool {return says_failed_as_text(t)}

// Find the rule instance for a concrete value of a generic type. Default
// argument expressions are shared across instantiations, so their site
// map may name a different one than the call being lowered.
lab_rule_instance :: proc(rule: ^Fn_Info, made: ^Type) -> ^Instance {
	if rule == nil || made == nil || made.kind != .Named || len(rule.tparams) != len(made.args) do return nil
	return instance(rule, rule.tparams, made.args)
}

// Both Int_Lit in float context and Float_Lit use the target cast, with
// a leading sign inside that cast only for a negated whole number.
lab_float_literal :: proc(text: string, single: bool, negative := false) -> string {
	if g.ir_only != nil do return negative ? aprintf("-%s", strip_underscores(text)) : strip_underscores(text)
	return aprintf("((%s)%s%s)", single ? "float" : "double", negative ? "-" : "", strip_underscores(text))
}

// Do not define a list during speculative lowering. Its layout must have
// been requested by a prototype or by the ordinary body walk.
// The existing C adapter for one closure signature to another, if the
// ordinary walk generated one. Same-C-signature conversions are identities.
lab_fn_conversion :: proc(from, to: ^Type) -> string {
	if from == nil || to == nil do return ""
	from, to := canon(from), canon(to)
	if from.kind != .Fn || to.kind != .Fn do return ""
	from_ret, to_ret := ctype(from.ret), ctype(to.ret)
	same := from_ret.name == to_ret.name && len(from.params) == len(to.params)
	for p, i in from.params {
		if !same do break
		same = ctype(p).name == ctype(to.params[i]).name
	}
	if same do return ""
	key_b := strings.builder_make(context.temp_allocator)
	sbprintf(&key_b, "adapt %s(", type_key(from.ret))
	for p, i in from.params do sbprintf(&key_b, i > 0 ? ",%s" : "%s", type_key(p))
	sbprintf(&key_b, ") to %s", type_key(to.ret))
	return g.convs[strings.to_string(key_b)]
}

lab_list_key :: proc(t: ^Type) -> (string, bool) {
	if g.ir_only != nil do return lab_ir_list(&g, t)
	if type_key(canon(t)) not_in g.ctypes do return "", false
	return lab_record_key(t), true
}

// Restore the same by-value layout in the cell and in the closure that
// marks its replacement shared. A nullable pointer moves; a box is lent.
lab_inline_store :: proc(out: ^strings.Builder, t: ^Type, dst: string, arg, bit: int) {
	if lab_float_word(t) {
		sbprintf(out, "memcpy(&%s, &sl_a%d, sizeof(double)); ", dst, arg)
	} else if lab_f32_type(t) {
		bits := tprintf("%s%d", "b", arg)
		sbprintf(out, "uint32_t %s = (uint32_t)sl_a%d; memcpy(&%s, &%s, sizeof(float)); ", bits, arg, dst, bits)
	} else if lab_option_type(t) {
		sbprintf(out, "%s.tag = !sl_a%d; if (sl_a%d) %s.as.v_f_Some.sl_p0 = sl_a%d; ", dst, bit, bit, dst, arg)
	} else if lab_ref_option(t) {
		sbprintf(out, "%s.tag = sl_a%d == NULL; if (sl_a%d) %s.as.v_f_Some.sl_p0 = sl_a%d; ", dst, arg, arg, dst, arg)
	} else if w := lab_wrapped_option(t); w != nil {
		sbprintf(out, "%s = (%s){{.tag = sl_a%d == NULL, .as.v_f_Some.sl_p0 = sl_a%d}}; ", dst, ctype(w).name, arg, arg)
	} else {
		assert(lab_aggregate_arg(t))
		lab_result_embed(out, t, dst, arg)
	}
}

// Return a borrowed field or task answer as an independent IR value.
lab_projection :: proc(out: ^strings.Builder, t: ^Type, lift: bool) {
	if lab_interface_option(t) {
		lab_interface_field(out, t)
	} else if lab_result_abi(t) || lab_reply_set(t) || lab_task_held(t) || lab_json_box(t) || lab_held_wrapper(t) {
		lab_result_extract(out, t, "v")
	} else if lab_float_word(t) {
		strings.write_string(out, "int64_t bits; memcpy(&bits, &v, sizeof bits); return bits; ")
	} else if lab_f32_type(t) {
		strings.write_string(out, "uint32_t bits; memcpy(&bits, &v, sizeof bits); return bits; ")
	} else if lab_ref_option(t) {
		strings.write_string(out, "if (v.tag) return NULL; sl_retain(v.as.v_f_Some.sl_p0); return v.as.v_f_Some.sl_p0; ")
	} else if lab_option_type(t) {
		strings.write_string(out, "return (LabOptional){v.tag, v.tag == 0 ? (int64_t)v.as.v_f_Some.sl_p0 : 0}; ")
	} else if lift && !ctype(t).heap {
		strings.write_string(out, "return (LabOptional){0, (int64_t)v}; ")
	} else {
		lab_retain_held(out, ctype(t), "v")
		strings.write_string(out, "return v; ")
	}
}

// Only called for a type the ordinary generator has already reached. Keep
// the runtime's drop function and the canonical unit object out of the IR.
lab_shape_body :: proc(out: ^strings.Builder, shape: Lab_Shape, file: string, call: Lab_Call) {
	ct := ctype(shape.type)
	struct_name := strings.trim_suffix(ct.name, " *")
	switch shape.op {
	case .TaskResult:
		item := shape.type.args[0].args[0]
		zero := lab_option_type(item) ? "(LabOptional){1, 0}" : "0"
		sbprintf(out, "%s xs = sl_a0; if (!xs->f_length || xs->items[0].tag) {{ sl_retain(sl_a2); sl_panic_string((const char *)(uintptr_t)sl_a1, sl_a2); return %s; }} ", ct.name, zero)
		sbprintf(out, "%s v = xs->items[0].as.v_f_Some.sl_p0; ", ctype(item).name)
		lab_projection(out, item, false)
	case .Detach:
		member := c_field(shape.type.info.fields[shape.index].name)
		sbprintf(out, "%s r = sl_a0; void *v = r->%s; if (sl_is_unique(r)) r->%s = NULL; else sl_retain(v); return v; ", ct.name, member, member)
	case .LetGo:
		member := c_field(shape.type.info.fields[shape.index].name)
		sbprintf(out, "%s r = sl_a0; if ((void *)r->%s == (void *)sl_a1) {{ r->%s = NULL; sl_release(sl_a1); }} return 0; ", ct.name, member, member)
	case .Replace:
		member := c_field(shape.type.info.fields[shape.index].name)
		sbprintf(out, "%s r = sl_a0; if (!sl_is_unique(r)) {{ r = clone_%d(r); sl_release(sl_a0); }} ", ct.name, ct.id)
		sbprintf(out, "sl_release(r->%s); r->%s = sl_a1; return r; ", member, member)
	case .Compare:
		sbprintf(out, "return %s(sl_a0, sl_a1); ", lab_order_name(shape.type))
	case .Equal:
		if lab_ref_option(shape.type) {
			// A null payload is None; Some compares the actual contents.
			item := ctype(shape.type.args[0])
			sbprintf(out, "if (!sl_a0 || !sl_a1) return sl_a0 == sl_a1; return eq_%d(sl_a0, sl_a1); ", item.id)
		} else if lab_result_abi(shape.type) || lab_interface(shape.type) {
			sbprintf(out, "return eq_%d(((%s *)sl_a0)->v, ((%s *)sl_a1)->v); ", ct.id, ct.held, ct.held)
		} else {
			sbprintf(out, "return eq_%d(sl_a0, sl_a1); ", ct.id)
		}
	case .InterfaceStatic:
		name := g.lab_iface_globals[call.instance]
		sbprintf(out, "%s *b = sl_alloc(sizeof(*b), %s); b->v = %s; if (b->v.self) sl_retain(b->v.self); return b; ", ct.held, ct.rc ? ct.held_drop : "NULL", name)
	case .Path:
		// Located's only table entry consumes its receiver; lend the box.
		path := ctype(named_type(c.prelude.types["FieldPath"], shape.type.args))
		sbprintf(out, "%s v = ((%s *)sl_a0)->v; sl_retain(v.self); return ((%s (*)(SlObj *))v.vt[0])(v.self); ", ct.name, ct.held, path.name)
	case .JsonHeld:
		t: ^Type
		if shape.type.info == option_info {
			t = shape.type.args[0]
			sbprintf(out, "%s v = ((%s *)sl_a0)->v.as.v_f_Some.sl_p0; ", ctype(t).name, ct.held)
		} else {
			t = subst(shape.type.info.base, shape.type.info.params, shape.type.args)
			if ct.heap do sbprintf(out, "%s v = sl_a0; ", ct.name)
			else do sbprintf(out, "%s v = ((%s *)sl_a0)->v; ", ct.name, ct.held)
		}
		lab_projection(out, t, false)
	case .JsonWrap:
		base := prune(shape.type.info.base)
		bt := ctype(base)
		if shape.index == 1 {
			sbprintf(out, "double x; memcpy(&x, &sl_a0, sizeof x); %s *b = sl_alloc(sizeof(*b), %s); b->v = x; return b; ", ct.held, ct.rc ? ct.held_drop : "NULL")
		} else {
			if lab_ref_option(base) {
				sbprintf(out, "%s v = {{.tag = sl_a0 == NULL}}; if (sl_a0) {{ sl_retain(sl_a0); v.as.v_f_Some.sl_p0 = sl_a0; }} ", bt.name)
			} else {
				sbprintf(out, "%s v = {{.tag = !sl_a0, .as.v_f_Some.sl_p0 = sl_a1}}; ", bt.name)
			}
			sbprintf(out, "%s *b = sl_alloc(sizeof(*b), %s); b->v = v; return b; ", ct.held, ct.rc ? ct.held_drop : "NULL")
		}
	case .JsonNew:
		// As in extern_returned, hold the pointer before the task unwind check.
		name, args := "sl_json_new", ""
		if lab_json_in(shape.type) do name, args = "sl_json_in_new", "sl_a0, sl_a1"
		sbprintf(out, "void *p = %s(%s); ", name, args)
		sbprintf(out, "if (!p) sl_panic(%s, \"%s returned NULL, but its `extern` declaration doesn't say it can be empty\"); ", lab_location(file, shape.index), name)
		sbprintf(out, "SlHandle *h = sl_alloc(sizeof(SlHandle), %s); h->handle = p; return h; ", drop_of(ct))
	case .Channel:
		sbprintf(out, "return sl_chan_new(sl_a0, sizeof(%s), %s); ", ctype(shape.type.args[0]).name, drop_of(ct))
	case .Unit:
		sbprintf(out, "return %s; ", unit_object(ct, shape.index))
	case .Tag:
		sbprintf(out, "return ((%s)sl_a0)->tag; ", ct.name)
	case .FieldTag:
		sbprintf(out, "return ((%s)sl_a0)->%s.tag; ", ct.name, c_field(shape.type.info.fields[shape.index].name))
	case .FloatField:
		field := shape.type.info.fields[shape.index]
		bits := lab_f32_type(field.type) ? "uint32_t" : "int64_t"
		sbprintf(out, "%s bits; memcpy(&bits, &((%s)sl_a0)->%s, sizeof bits); return bits; ", bits, ct.name, c_field(field.name))
	case .RangeLength:
		sbprintf(out, "return SL_RANGE_LENGTH(((%s)sl_a0)->f_from, ((%s)sl_a0)->f_to, ((%s)sl_a0)->f_inclusive, %s); ", ct.name, ct.name, ct.name, lab_location(file, shape.index))
	case .WrappedOptionField:
		f := shape.type.info.fields[shape.index]
		t := subst(f.type, shape.type.info.params, shape.type.args)
		opt := lab_wrapped_option(t)
		item := prune(opt.args[0])
		place := field_place(tprintf("((%s)sl_a0)", ctype(shape.type).name), shape.type, f.name)
		sbprintf(out, "%s v = %s; if (v.tag) return NULL; ", ctype(opt).name, place)
		if lab_interface_option(opt) {
			lab_result_extract(out, item, "v.as.v_f_Some.sl_p0")
			strings.write_string(out, "return box; ")
		} else {
			if r := retain_of(ctype(item), "v.as.v_f_Some.sl_p0"); r != "" do sbprintf(out, "%s ", r)
			strings.write_string(out, "return v.as.v_f_Some.sl_p0; ")
		}
	case .LiftHeld:
		box := lab_result_box(shape.type)
		inner := prune(shape.type.args[0])
		sbprintf(out, "%s *b = (%s *)sl_a0; if (b->v.tag != 0) return (LabOptional){{1, 0}}; ", box.held, box.held)
		sbprintf(out, "%s v = (%s)b->v.as.v_f_Some.sl_p0; return (LabOptional){{0, (int64_t)v}}; ", ctype(inner).name, ctype(inner).name)
	case .UnionField:
		base, t := shape.type, shape.other
		place := field_place(tprintf("((%s)sl_a0)", ctype(base).name), base, shape.field)
		sbprintf(out, "return %s; ", place)
	case .ClosureConvert:
		adapter := lab_fn_conversion(shape.other, shape.type)
		if adapter == "" do strings.write_string(out, "return sl_a0; ")
		else do sbprintf(out, "return %s(sl_a0); ", adapter)
	case .OptionField, .LiftField, .VariantField:
		base := shape.op == .LiftField ? prune(shape.type.args[0]) : shape.type
		if shape.op == .LiftField && base.kind == .Set && lab_reply_set(base) {
			members := lab_result_members(base)
			sbprintf(out, "%s *b = (%s *)sl_a0; if (b->v.tag != 0) return NULL; ", ct.held, ct.held)
			sbprintf(out, "%s s = b->v.as.v_f_Some.sl_p0; switch (s.tag) {{ ", ctype(base).name)
			for m, i in members {
				// As for Set_Field, the dereference below doesn't spell the
				// member type. Its complete layout belongs in this cut.
				if m.canon_id != 0 do append(&g.reached, m.canon_id)
				m := prune(m)
				f := m.info.fields[shape.index]
				ft := subst(f.type, m.info.params, m.args)
				sbprintf(out, "case %d: {{ %s v = s.as.sl_m%d->%s; ", i, ctype(ft).name, i, c_field(f.name))
				if r := retain_of(ctype(ft), "v"); r != "" do sbprintf(out, "%s ", r)
				strings.write_string(out, "return v; } ")
			}
			strings.write_string(out, "} return NULL; ")
			return
		}
		f := shape.op == .VariantField || base.kind == .Variant ? lab_variant_part(base, shape.index) : base.info.fields[shape.index]
		t := subst(f.type, base.info.params, base.args)
		place := field_place(tprintf("((%s)sl_a0)", ctype(base).name), base, f.name)
		if shape.op == .LiftField && (lab_numeric_option(t) || lab_numeric_payload(t)) {
			opt := lab_numeric_option(t) ? t : option_of(t)
			sbprintf(out, "%s v = {{.tag = 1}}; if (sl_a0) {{ ", ctype(opt).name)
			if lab_numeric_option(t) do sbprintf(out, "v = %s; ", place)
			else do sbprintf(out, "v.tag = 0; v.as.v_f_Some.sl_p0 = %s; ", place)
			strings.write_string(out, "} ")
			lab_result_extract(out, opt, "v")
			return
		}
		if shape.op == .LiftField {
			empty := lab_reference(lab_kind(t)) || lab_ref_option(t) ? "NULL" : "(LabOptional){1, 0}"
			sbprintf(out, "if (!sl_a0) return %s; ", empty)
		}
		sbprintf(out, "%s v = %s; ", ctype(t).name, place)
		lab_projection(out, t, shape.op == .LiftField)
	case .Record, .Batch, .ReadRecord, .With, .Defaults:
		start, stop := 0, len(shape.type.info.fields)
		if shape.op == .Batch {
			start = shape.index
			stop, _ = lab_record_batch(shape.type, start)
		}
		if start == 0 {
			alloc := object_alloc(ct, tprintf("sl_alloc(sizeof(%s), %s)", struct_name, drop_of(ct)))
			sbprintf(out, "%s r = %s; ", ct.name, alloc)
			if shape.op == .With && c_struct_of(shape.type) != nil && c_struct_of(shape.type).rest &&
			   call.records[1] == call.records[0] {
				sbprintf(out, "memcpy(&r->%s, &((%s)sl_a0)->%s, sizeof r->%s); ", C_WHOLE, ct.name, C_WHOLE, C_WHOLE)
			}
		} else do sbprintf(out, "%s r = sl_a0; ", ct.name)
		from := ct.name
		if shape.op == .With && call.records[1] != call.records[0] do from = aprintf("sl_%s *", call.records[1])
		i, bit := 0, shape.index
		if shape.op == .Batch {
			if start != 0 do i = 1
			bit = i + stop - start
		} else if shape.op == .With || shape.op == .Defaults {
			if shape.op == .With do i = 1
			bit = i + int(intrinsics.count_ones(uint(shape.index)))
		} else if shape.op == .ReadRecord {
			bit = len(shape.type.info.fields)
		}
		for at := start; at < stop; at += 1 {
			field := shape.type.info.fields[at]
			if shape.op == .With && shape.index & (1 << uint(at)) == 0 {
				key := c_field(field.name)
				sbprintf(out, "r->%s = ((%s)sl_a0)->%s; ", key, from, key)
				strings.write_string(out, retain_of(field_ctype(shape.type, field.type), tprintf("r->%s", key)))
				continue
			}
			ft := subst(field.type, shape.type.info.params, shape.type.args)
			if shape.op == .Defaults && shape.index & (1 << uint(at)) == 0 {
				if types_equal(ft, t_string) {
					sbprintf(out, "r->%s = %s; ", c_field(field.name), g.literals[""])
				} else do sbprintf(out, "r->%s.tag = 1; ", c_field(field.name))
				continue
			}
			if shape.op == .ReadRecord && shape.index & (1 << uint(at)) != 0 ||
			   shape.op == .Batch && shape.held & (1 << uint(at)) != 0 {
				// The IR tested Some. Copy the exact C field, retaining any
				// references independently of the borrowed option's lifetime.
				lab_copy_decoded(out, ft, tprintf("r->%s", c_field(field.name)), i)
			} else if lab_float_word(ft) || lab_f32_type(ft) || lab_option_type(ft) || lab_ref_option(ft) || lab_wrapped_option(ft) != nil || lab_set_option(ft) ||
			          shape.type.info.is_prelude && shape.type.info.name == "$AtomCell" && lab_result_option(ft) {
				lab_inline_store(out, ft, tprintf("r->%s", c_field(field.name)), i, bit)
				if lab_option_type(ft) do bit += 1
			} else if lab_json_wrapper(ft) {
				lab_result_embed(out, ft, tprintf("r->%s", c_field(field.name)), i)
			} else if lab_result_inner(ft) {
				lab_result_embed(out, ft, tprintf("r->%s", c_field(field.name)), i)
			} else if lab_interface_option(ft) {
				lab_interface_unpack(out, ft, i)
				sbprintf(out, "r->%s = sl_t%d; ", c_field(field.name), i)
			} else if lab_field_option(ft) {
				sbprintf(out, "r->%s = (%s){{.tag = sl_a%d}}; ", c_field(field.name), ctype(ft).name, i)
			} else do sbprintf(out, "r->%s = sl_a%d; ", c_field(field.name), i)
			i += 1
		}
		strings.write_string(out, "return r; ")
	case .AtomStore, .PoolTokens:
		t := shape.op == .AtomStore ? shape.type.args[0] : shape.type.info.fields[shape.index].type
		item := ctype(t)
		dst := tprintf("r->%s", c_field(shape.type.info.fields[shape.index].name))
		sbprintf(out, "%s r = sl_a0; ", ct.name)
		if item.rc do sbprintf(out, "%s old = %s; ", item.name, dst)
		lab_inline_store(out, t, dst, 1, 2)
		strings.write_string(out, release_of(item, "old"))
		strings.write_string(out, " return 0; ")
	case .Exchange:
		f := shape.type.info.fields[shape.index]
		field := c_field(f.name)
		ft := subst(f.type, shape.type.info.params, shape.type.args)
		if lab_ref_option(ft) {
			inner := ctype(ft.args[0])
			sbprintf(out, "%s r = sl_a0; %s old = r->%s.tag ? NULL : r->%s.as.v_f_Some.sl_p0; r->%s = (%s){{.tag = sl_a1 == NULL}}; if (sl_a1) r->%s.as.v_f_Some.sl_p0 = (%s)sl_a1; return old; ",
			         ct.name, inner.name, field, field, field, ctype(ft).name, field, inner.name)
		} else if lab_float_word(ft) {
			sbprintf(out, "%s r = sl_a0; int64_t old; memcpy(&old, &r->%s, sizeof old); memcpy(&r->%s, &sl_a1, sizeof old); return old; ", ct.name, field, field)
		} else if w := lab_wrapped_option(ft); w != nil {
			sbprintf(out, "%s r = sl_a0; %s old = r->%s; r->%s = (%s){{.tag = sl_a1 == NULL, .as.v_f_Some.sl_p0 = sl_a1}}; return old.tag ? NULL : old.as.v_f_Some.sl_p0; ", ct.name, ctype(w).name, field, field, ctype(w).name)
		} else {
			sbprintf(out, "%s r = sl_a0; %s old = r->%s; r->%s = sl_a1; return old; ", ct.name, field_ctype(shape.type, f.type).name, field, field)
		}
	case .OptionStoreRef, .OptionStoreInterface:
		f := shape.type.info.fields[shape.index]
		t := subst(f.type, shape.type.info.params, shape.type.args)
		place := field_place(tprintf("((%s)sl_a0)", ctype(shape.type).name), shape.type, f.name)
		sbprintf(out, "%s old = %s; ", ctype(t).name, place)
		if shape.op == .OptionStoreInterface {
			item := t.args[0]
			bx := lab_result_box(item)
			sbprintf(out, "%s = (%s){{.tag = sl_a1 == NULL}}; if (sl_a1) {{ %s *b = (%s *)sl_a1; %s.as.v_f_Some.sl_p0 = b->v; ",
			         place, ctype(t).name, bx.held, bx.held, place)
			lab_retain_held(out, ctype(item), tprintf("%s.as.v_f_Some.sl_p0", place))
			strings.write_string(out, "sl_release(sl_a1); } ")
			strings.write_string(out, release_of(ctype(t), "old"))
			strings.write_string(out, "return 0; ")
		} else {
			sbprintf(out, "%s.tag = sl_a1 == NULL; if (sl_a1) %s.as.v_f_Some.sl_p0 = sl_a1; ", place, place)
			strings.write_string(out, "if (old.tag == 0) sl_release(old.as.v_f_Some.sl_p0); return 0; ")
		}
	case .OptionStoreHeld:
		f := shape.type.info.fields[shape.index]
		t := subst(f.type, shape.type.info.params, shape.type.args)
		place := field_place(tprintf("((%s)sl_a0)", ctype(shape.type).name), shape.type, f.name)
		box := lab_result_box(t)
		sbprintf(out, "%s old = %s; ", ctype(t).name, place)
		sbprintf(out, "%s *b = (%s *)sl_a1; ", box.held, box.held)
		sbprintf(out, "%s = b->v; ", place)
		strings.write_string(out, retain_of(ctype(t), place))
		strings.write_string(out, release_of(ctype(t), "old"))
		strings.write_string(out, "return 0; ")
	case .OptionStorePair:
		f := shape.type.info.fields[shape.index]
		place := field_place(tprintf("((%s)sl_a0)", ctype(shape.type).name), shape.type, f.name)
		sbprintf(out, "%s.tag = !sl_a2; if (sl_a2) %s.as.v_f_Some.sl_p0 = sl_a1; return 0; ", place, place)
	}
}

lab_defer_entry :: proc(inst: ^Instance) -> bool {
	// Don't leave holes in a single-file build. These sections alone must
	// already guarantee a split, even with an explicit partition size.
	if (strings.builder_len(g.protos) + strings.builder_len(g.funcs)) / g.lab_split_size < 2 do return false
	if inst.f.decl.is_fixture do return false
	scalar :: proc(t: ^Type) -> bool {return t.kind == .Prim && (t.prim == .Int || t.prim == .Bool || t.prim == .String)}
	if !scalar(inst.ret) do return false
	for t in inst.params do if !scalar(t) do return false
	return true
}

// The one immortal object of a heap union's variant that holds nothing. A union that's all such variants is never counted (see `is_enum`), so
// each of its values has to be one of these, however it's written: `.Red`, `Color.Red {}` or `color with {}`.
unit_object :: proc(ct: ^C_Type, index: int) -> string {
	key := tprintf("%s.%d", ct.key, index)
	if name, exists := g.units[key]; exists do return name
	name := aprintf("(&unit_%d_%d)", ct.id, index)
	struct_name := strings.trim_suffix(ct.name, " *")
	sbprintf(&g.protos, "static %s unit_%s = {{%s, .tag = %d}};\n", struct_name, name[7:len(name) - 1], IMMORTAL_HEADER, index)
	lab_const_note(&g, {name = name[2:len(name)-1], kind = .Variant, ct = ct, value = {index = index}})
	// Only an all-empty heap union is uncounted. A unit of a mixed union
	// still needs the full C object including space for its largest arm.
	if g.lab_split_size > 0 && ct.heap && !ct.rc && !ct.root {
		symbol := name[2:len(name)-1]
		g.lab_unit_ids[symbol] = len(g.lab_units)
		append(&g.lab_units, Lab_Unit{name = symbol, tag = index})
	}
	g.units[strings.clone(key)] = name
	return name
}

// Share the address between ordinary C and all backends. Neither the
// spelling of a call alone nor a zero-argument constructor proves layout.
lab_native_enum :: proc(call: ^Lab_Call) -> bool {
	if call.deferred || call.no_release || !strings.has_prefix(call.instance, "fn_unit_") do return false
	shape, ok := g.lab_shapes[call.instance]
	if !ok || shape.op != .Unit || !lab_enum(shape.type) do return false
	t := prune(shape.type)
	ct := ctype(t)
	if call.result != .Obj || len(call.params) != 0 || len(call.takes) != 0 || len(call.records) != 1 ||
	   call.records[0] != lab_layout_id(ct.id) || shape.index < 0 || shape.index >= len(t.info.variants) {
		return false
	}
	name := unit_object(ct, shape.index)
	index, found := g.lab_unit_ids[name[2:len(name)-1]]
	if !found || g.lab_units[index].entry != "" do return false
	g.lab_units[index].entry = call.symbol
	return true
}
