package sloppy

// What lowering asks of the program: layouts, keys, boxes and results, and the helpers it calls.

import "base:intrinsics"
import "core:strings"

lab_callers_name :: proc() -> string {return callers_name()}

lab_ordinary_body :: proc(f: ^Fn_Info, concrete := false) -> bool {
	if f.specialization != nil {
		// One made for its `comptime` arguments' values too has them unrolled already, and is lowered as written.
		if !concrete || len(f.specialization.said) != 0 do return false
	} else if f.decl.reads_types do return false
	if f.taken != nil || !concrete && (f.default_of != nil || f.default_self != nil) ||
	   f.state != .Done || !concrete && f.check_moves ||
	   f.decl.body == nil || f.decl.is_generated && (!concrete || !lab_generated_body(f)) || f.decl.written_at != nil ||
	   (f.decl.is_fixture || f.decl.fixture_host) && !lab_testing || f.decl.is_extern || builtin_panics(f) && !(concrete && (keeps_callers_place(f) || lab_scope_checked(f) || lab_shared_checked(f))) {
		return false
	}
	return true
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
	if !is_interned(t) do return nil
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
	       (lab_heap_wrapper(t) || lab_raw_pointer(t) || lab_decimal_type(t) || lab_wrapped_option(t) != nil || lab_held_wrapper(t))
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
	if lab_ir_alias(t) {
		if base := lab_wrapper_base(t); base != nil do return lab_record_key(base)
	}
	return lab_ir_layout_key(t)
}

// Reuse the borrowed comparator. Its identity can
// distinguish generic arguments that have the same heap layout.
lab_order_name :: proc(t: ^Type) -> string {
	t := canon(t)
	return lab_ir_order(&g, t)
}

// Small bridges for the lab lowering, which keeps its C helpers in other files.
lab_stable_id :: proc(identity: string) -> int {return stable_id(identity)}
lab_canon :: proc(t: ^Type) -> ^Type {return canon(t)}


lab_box_ctype :: proc(t: ^Type) -> ^C_Type {
	return lab_ir_layout(&g, t)
}

// Only reuse a conversion the walk made. A
// distinct type keeps its own identity and a generic table can distinguish
// variants or function signatures even when the layouts are identical.
lab_interface_conversion :: proc(from, to: ^Type) -> string {
	from, to := canon(from), canon(to)
	if from.kind == .Variant do from = parent_of(from)
	return lab_ir_conversion(&g, from, to)
}

lab_defer_key :: proc() -> string {return lab_layout_id(stable_id("lab:deferred bool"))}
lab_watch_key :: proc() -> string {return lab_layout_id(stable_id("lab:pool watch"))}
lab_assert_key :: proc() -> string {return lab_layout_id(stable_id("lab:assert builder"))}

lab_assert_formatter_id :: proc(t: ^Type) -> int {
	return stable_id(tprintf("lab:assert show %s%s", key_apart(t, nil, show_method(t, true)), held_part(t)))
}

// A comparison borrows a place, not a snapshot. A right operand
// that changes the place can affect both the comparison and its display.
lab_assert_late_read :: proc(l: ^Lab_Lowering, v: Binary) -> bool {
	if is_simple(v.right) || lab_changes_nothing(v.right, chains = true) do return false
	e := v.left
	for {
		field, ok := e.v.(Field_Expr)
		if !ok {
			local, bound := e.res.(Res_Local)
			if !bound || !local.binding.is_var do return false
			// Strictly, a var that nothing outside this function can reach is changed in the right only where the right names it, as a
			// block inside it can, so one the right doesn't name is read the same before it as after.
			if !local.binding.boxed do return lab_names_word(gf.file.text[v.right.pos.offset:v.right.end], local.binding.name)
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
	return lab_ir_conversion(&g, from, to)
}

// Whether working out `value` gives the variable `target` is another value, as `xs = xs.add({ xs = other; 1 })` does: only a block in it can,
// where no closure has the variable.
@(private = "file")
lab_sets_target :: proc(target, value: ^Expr) -> bool {
	local, named := target.res.(Res_Local)
	if !named || local.binding == nil || local.binding.boxed do return false
	w := Asks_Walk{of = {local.binding}}
	w.handed.allocator = context.temp_allocator
	asks_expr(&w, value, false)
	return w.sets != 0
}

// These built-ins are safe between take and put.
lab_update_receiver :: proc(v: Assign_Stmt) -> (call: ^Expr, field: string) {
	if v.op != .Set || lab_sets_target(v.target, v.value) do return
	if r, ok := v.value.res.(Res_Call); ok && makes_a_changed_copy(r) && same_place(v.target, r.receiver) {
		return v.value, ""
	}
	if w, ok := v.value.v.(With_Expr); ok && !w.asks && same_place(v.target, w.base) && changes_one_of_its_fields(w) {
		t := canon(mono(w.base.type))
		if t.kind == .Named && t.info.kind == .Record && !t.info.is_mutable && !t.info.is_opaque &&
		   t.info.type_decl != nil && t.info.type_decl.rule == nil {
			if !lab_heap_record(t) || !lab_ir_require(&g, t) do return
			if ct := lab_ir_layout(&g, t); !ct.clone {
				lab_door(.Layout_Memo, ct)
				defer lab_door_close()
				ct.clone = true
			}
			return w.fields[0].value, w.fields[0].name
		}
	}
	return
}

lab_equal_layout :: proc(a, b: ^Type) -> bool {
	if lab_ir_layout(&g, a) != lab_ir_layout(&g, b) do return false
	return (lab_result_inner(a) || lab_interface_option(a)) && types_equal(a, b) || lab_ref_option(a) && lab_ref_option(b) || lab_result_abi(a) && lab_result_abi(b) ||
	       lab_kind(a) == .Obj && lab_kind(b) == .Obj
}

lab_member :: proc(name: string) -> string {return c_field(name)}

lab_option_c_type :: proc(t: ^Type) -> string {return ctype(t).name}

// An inferred literal can survive inside a generic receiver, tuple result
// or callback signature. Use the same defaults as a call does.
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

// The concrete push signature must already have requested this layout.
lab_item_type :: proc(t: ^Type) -> ^C_Type {
	t := canon(t)
	if t.kind == .Variant do t = parent_of(t)
	if !lab_ir_require(&g, t) do return nil
	return lab_ir_layout(&g, t)
}

// Request the box and its ordinary drop/share/trace functions only after
// the complete IR body succeeds, before emitting the application's tail.
lab_result_box :: proc(t: ^Type) -> ^C_Type {
	return lab_ir_layout(&g, t)
}

lab_result_members :: proc(t: ^Type) -> []^Type {return type_members(canon(t))}

lab_decimal_checked :: proc(f: ^Fn_Info) -> bool {return lab_decimal_builtin(f) && builtin_panics(f)}

// Only after lowering succeeds: arithmetic can declare a source location
// in the current function. lab_invoke supplies the task unwind guard.
lab_math_bridge :: proc(gen: ^Gen, site: Lab_Math) {
	if site.operand != nil && site.operand.kind != .Prim do return
	p := site.operand == nil ? Prim.Int : site.operand.prim
	gen.lab_sums[site.name] = {op = site.op, from = p, to = p, at = lab_sum_at(site.pos), caller = site.caller}
	return
}

lab_conversion_bridge :: proc(gen: ^Gen, site: Lab_Conversion) {
	// Decode the source before casting. In particular, converting u64 to
	// f32 through a signed word or a double can lose the high bit or round twice.
	target := site.target.prim
	gen.lab_sums[site.name] = {convert = true, from = site.from, to = target, name = site.target.info != nil ? site.target.info.name : "", at = lab_sum_at(site.pos)}
	return
}

lab_described :: proc(t: ^Type) -> string {return described_name(t)}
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
lab_float_literal :: proc(text: string, negative := false) -> string {
	return negative ? aprintf("-%s", strip_underscores(text)) : strip_underscores(text)
}

lab_list_key :: proc(t: ^Type) -> (string, bool) {
	return lab_ir_list(&g, t)
}
