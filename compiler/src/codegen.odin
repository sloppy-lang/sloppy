package sloppy

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:hash/xxhash"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:thread"
import "core:time"

/*
Generates C, one function per set of concrete type arguments, from what the checker recorded.

Ownership: a parameter is owned by the callee, unless the function only reads it, and every expression produces an owned value. Reading a local
retains a copy, unless this is its last use: then it moves and the variable is zeroed. That lets `list.add(x)` find a list nothing else holds and
update it in place. Releasing zero is harmless, so scopes release all their variables at the end, moved or not.

Parameters that are only read are lent: see `Borrowing` below.
*/

// Whether closures whose C is the same are one function: in a build that keeps no names, where nothing could tell which one ran. See "Closures".
merge_closures: bool


lab_module :: proc() -> (Lab_Module, int, int) {
	// Generation may restart with task support. Publish only the final walk.
	for gap in g.lab_fallbacks do lab_report_gap(gap)
	// Count lambdas separately. Outlined defers belong to the enclosing body, and a top-level let has none of its own.
	return {version = 2, tasks = program_uses_tasks(), functions = g.lab[:], data = g.lab_data[:]}, len(g.lab) - g.lab_cleanups - g.lab_startups - g.lab_lambda_bodies, g.lab_total
}

lab_lambda_counts :: proc() -> (int, int, int) {
	return g.lab_lambda_bodies, g.lab_lambda_total, g.lab_lambda_direct
}

lab_body_bytes :: proc() -> (replaced, total, wrappers: int) {
	return g.lab_replaced, g.lab_bytes, g.lab_wrappers
}

lab_reused_bodies :: proc() -> int {return g.lab_saving == nil ? 0 : g.lab_saving.reused}
lab_makers :: proc() -> []Lab_Maker {return g.lab_makers[:]}
lab_updates :: proc() -> []Lab_Update {return g.lab_updates[:]}
lab_variant_refs :: proc() -> []Lab_Variant_Ref {return g.lab_variant_refs[:]}
lab_tags :: proc() -> []Lab_Tag_Load {return g.lab_tags[:]}
lab_floats :: proc() -> []Lab_Float_Const {return g.lab_floats[:]}
lab_stores :: proc() -> []Lab_Store_Entry {return g.lab_stores[:]}
lab_walks :: proc() -> []Lab_Walk {return g.lab_walks[:]}
lab_memory :: proc() -> []Lab_Function {return g.lab_memory[:]}
lab_layout_claims :: proc() -> string {return lab_mem_claims(&g)}
lab_indirects :: proc() -> []string {return g.lab_indirects[:]}
lab_indices :: proc() -> []string {return g.lab_indices[:]}
lab_callbacks :: proc() -> []Lab_Callback_Entry {return g.lab_callbacks[:]}

// Only a literal lent to a known, directly invoking parameter. A reference
// read by a nested lambda, passed on or used as a value disqualifies it.
// Uncounted C environments rely on this proof.
lab_call_only :: proc(f: ^Fn_Info, i: int, slot: ^Expr, t: ^Type) -> bool {
	if _, ok := slot.v.(Lambda); !ok do return false
	if f.owner != nil || f.taken != nil || f.default_of != nil || f.specialization != nil ||
	   f.decl.body == nil || f.decl.is_extern || f.decl.is_blocking || f.decl.is_fixture ||
	   f.decl.fixture_host || f.decl.fixture_run || i >= len(f.bindings) || f.has_self ||
	   t.kind != .Fn {
		return false
	}
	b := f.bindings[i]
	// A mutable fn can write through its captures. That doesn't change
	// the lifetime of the environment. The parameter itself must be fixed.
	return b != nil && b.fn_use == .Invoked && !b.is_var && !b.boxed && b.type.kind == .Fn && param_borrowed(f, i)
}
lab_propagations :: proc() -> []Lab_Callback_Entry {return g.lab_propagations[:]}
lab_renamed :: proc() -> map[string]string {return g.lab_renamed}
lab_forwards :: proc() -> []Lab_Forward {return g.lab_forwards.wrappers[:]}
lab_shared_refs :: proc() -> bool {return g.lab_ref_runtime == .Shared}

when ODIN_OS != .WASI {

// Has the bodies read and write memory themselves where there'd be a stub that
// does nothing else, and leaves those stubs out. Once everything is generated.
lab_use_direct :: proc() -> (direct: map[string]Lab_Direct) {
	direct = make(map[string]Lab_Direct, 2*(len(g.lab_loads) + len(g.lab_variant_refs)))
	for l in g.lab_loads do direct[l.symbol] = {kind = l.exchange ? .Exchange : .Read, width = l.boolean ? 1 : 8, value = i64(l.offset)}
	clear(&g.lab_loads)
	kept := 0
	for ref in g.lab_variant_refs {
		if ref.optional || ref.nullable_base {
			g.lab_variant_refs[kept] = ref
			kept += 1
		} else do direct[ref.symbol] = {kind = ref.raw ? .Read : .Read_Kept, width = 8, value = i64(ref.offset)}
	}
	resize(&g.lab_variant_refs, kept)
	for t in g.lab_tags do direct[t.symbol] = {kind = .Read, width = 4, value = i64(t.offset)} // never negative
	clear(&g.lab_tags)
	for f in g.lab_floats do direct[f.symbol] = {kind = .Const, value = transmute(i64)f.bits}
	clear(&g.lab_floats)
	for name in g.lab_indirects do direct[name] = {kind = .Indirect}
	clear(&g.lab_indirects)
	for symbol, name in g.lab_renamed do direct[symbol] = {kind = .Renamed, symbol = strings.clone_to_cstring(name)}
	for &u in g.lab_units do if u.entry != "" {
		direct[u.entry] = {kind = .Symbol, symbol = strings.clone_to_cstring(u.name)}
		u.entry = ""
	}
	return
}

} // the native plugin

lab_field_object :: proc() -> []u8 {
	when ODIN_OS == .Linux && ODIN_ARCH == .amd64 {
		if len(g.lab_loads) + len(g.lab_variant_refs) > 0 do return lab_fields_elf(g.lab_loads[:], g.lab_variant_refs[:])
	}
	return nil
}

// Try the small IR-only path first, then plan the discovery that the
// concrete lowering normally gets from generating C.
lab_try_direct :: proc(inst: ^Instance, ret_name: string) -> (strings.Builder, bool) {
	if wrapper, ok := lab_try_leaf(inst, ret_name); ok do return wrapper, true
	f := inst.f
	// A checked specialization can have an ordinary body too. Still keep
	// move diagnostics, default methods and caller locations on the C walk.
	if g.grew_said || !lab_ordinary_body(f, concrete = true) || f.check_moves || f.default_of != nil ||
	   f.default_self != nil || f in g.made_without || keeps_callers_place(f) || builtin_panics(f) ||
	   len(inst.params) != len(f.bindings) + (f.has_self ? 1 : 0) {return {}, false}
	for arg in f.decl.args do if arg.default != nil do return {}, false
	for b in f.bindings do if b == nil || b.boxed do return {}, false
	if f.has_self && (f.self_binding == nil || f.self_binding.boxed) do return {}, false

	// Only queue unconditional requests. A rejected prefix must not change
	// the work stack, the first caller's location, or the literal order.
	clear(&g.lab_plan)
	if !lab_plan_block(&g.lab_plan, f.decl.body) do return {}, false
	edges, reached, at := len(g.needs[gf.node]), len(g.reached), gf.at
	lowered := false
	defer if !lowered {
		// The requests so far are unconditional and interned. Rebuild
		// the per-body lists once in the ordinary walk.
		gf.at = at
		resize(&g.reached, reached)
		if len(g.needs[gf.node]) > edges do resize(&g.needs[gf.node], edges)
		clear(&gf.fc.lab_calls)
		clear(&gf.fc.lab_lent)
		clear(&gf.fc.lab_moves)
	}
	for step in g.lab_plan {
		e := step.expr
		switch step.op {
		case .Read:
			gf.at = e
			reach(e)
		case .Borrow: reach(e)
		case .At: gf.at = e
		case .Place: where_text(e.pos)
		case .Literal: string_literal(e.v.(String_Lit).segments[0])
		case .Layout: _ = ctype(mono(e.type))
		case .Clone:
			t := mono(e.type)
			ct := ctype(t)
			if !ct.clone do clone_fn(ct, t)
		case .Move:
			if ctype(mono(e.res.(Res_Local).binding.type)).rc do gf.fc.lab_moves[e] = true
		case .Lend: gf.fc.lab_lent[e] = true
		case .Equal: need_eq(ctype(mono(e.type)))
		case .Unit: _ = gen_unit(e)
		case .Constant: _ = constant_value(e.res.(Res_Const).binding)
		case .Call:
			res := e.res.(Res_Call)
			gf.at = e
			target := instance_called(res.f, res.from, concrete_all(res.to))
			offset := res.f.has_self ? 1 : 0
			// Check the actual interned instance, which can share a
			// variant layout. Bail out before arguments needing adapters.
			if g.grew_said || len(target.params) != offset + len(res.slots) do return {}, false
			if offset == 1 && !types_equal(mono(res.receiver.type), target.params[0]) do return {}, false
			for slot, i in res.slots {
				want := target.params[i + offset]
				if !lab_plan_same(mono(slot.type), want) do return {}, false
				note_given(target, i, slot, want)
			}
			if lab_call_target(res.f, target) do gf.fc.lab_calls[e] = target
		}
	}
	wrapper: strings.Builder
	wrapper, lowered = lab_lower(&g, inst, ret_name)
	return wrapper, lowered
}

@(private = "file")
lab_try_leaf :: proc(inst: ^Instance, ret_name: string) -> (strings.Builder, bool) {
	f := inst.f
	if len(inst.from) == 0 {
		// The map-free lowering cannot account for a last read through
		// a loop, or requests such as an index's panic site and a string
		// comparison's equality helper. Only use it for closed numeric
		// computations or atomic returns.
		if !lab_plain_fn(f) do return {}, false
		if lab_scalar_type(inst.ret) && lab_scalar_block(f.decl.body) {
			for t in inst.params do if !lab_scalar_type(t) do return {}, false
			return lab_lower(&g, inst, ret_name, early = true)
		}
		if len(f.decl.body.stmts) != 1 do return {}, false
		ret, ok := f.decl.body.stmts[0].v.(Return_Stmt)
		if !ok || ret.value == nil || !lab_simple_type(inst.ret) do return {}, false
		#partial switch v in ret.value.v {
		case Int_Lit, Bool_Lit:
		case String_Lit: if len(v.parts) != 0 do return {}, false
		case Ident: if ret.value.moves do return {}, false
		case: return {}, false
		}
		return lab_lower(&g, inst, ret_name, early = true)
	}
	if len(f.params) != 0 || len(f.decl.body.stmts) != 1 || f.check_moves || f.decl.is_generated ||
	   f.default_of != nil || f.default_self != nil || f in g.made_without || keeps_callers_place(f) {
		return {}, false
	}
	ret, ok := f.decl.body.stmts[0].v.(Return_Stmt)
	if !ok || ret.value == nil do return {}, false
	e := ret.value
	if !f.has_self {
		// `match type` can have specialized to just a boolean literal.
		_, literal := e.v.(Bool_Lit)
		unit, none := e.res.(Res_Unit)
		if !(literal && types_equal(inst.ret, t_bool)) &&
		   !(none && unit.info == option_info && unit.index == 1 && f.library == "prelude" && f.name == "$none") {
			return {}, false
		}
	} else {
		// These prelude predicates only borrow self and never bind a payload.
		if f.library != "prelude" || f.owner == nil || !types_equal(inst.ret, t_bool) || !param_borrowed(f, 0) do return {}, false
		if !(is_list(f.owner) && f.name == "isEmpty") &&
		   !(f.owner == option_info && (f.name == "isSome" || f.name == "isNone")) &&
		   !(f.owner == result_info && (f.name == "isOk" || f.name == "isErr")) {
			return {}, false
		}
	}
	return lab_lower(&g, inst, ret_name, leaf = e)
}


// Marshal one extern from already evaluated IR arguments. The adapter has
// its own cleanup frame: extern_call may create a handle, a copied string or
// a tuple, but never owns the lent arguments or the enclosing function's
// locals. A soft failure returns zero to lab_invoke's guard.
lab_extern_abi :: proc(f: ^Fn_Info, pos: Pos, nullable_handle := false, deferred := false) -> string {
	outer := gf.fc
	ctx := Fn_Ctx{name = outer.name, wheres = outer.wheres, ret = t_int, b = strings.builder_make()}
	gf.fc = &ctx
	defer gf.fc = outer
	push_frame()
	args := make([]string, len(f.params), context.temp_allocator)
	for p, i in f.params {
		t := prune(p.type)
		args[i] = tprintf("sl_a%d", i)
		switch {
		case lab_narrow_int(t), lab_u64_type(t):
			// A macro or variadic function sees the original C type.
			args[i] = tprintf("(%s)sl_a%d", ctype(t).name, i)
		case lab_float_word(t):
			args[i] = local_name("t")
			w("double %s; memcpy(&%s, &sl_a%d, sizeof(double));", args[i], args[i], i)
		case lab_f32_type(t):
			args[i] = local_name("t")
			bits := tprintf("%s%d", "b", i)
			w("uint32_t %s = (uint32_t)sl_a%d; float %s; memcpy(&%s, &%s, sizeof(float));", bits, i, args[i], args[i], bits)
		case lab_ref_option(t):
			args[i] = local_name("t")
			w("%s %s = {{.tag = sl_a%d == NULL, .as.v_f_Some.sl_p0 = sl_a%d}};", ctype(t).name, args[i], i, i)
		case lab_extern_handle(t), lab_extern_struct(t), lab_bytes(t), lab_mut_bytes(t), lab_db_handle(t):
			args[i] = local_name("h")
			w("%s %s = sl_a%d;", ctype(t).name, args[i], i)
		case lab_raw_pointer(t):
			args[i] = local_name("p")
			w("%s %s = (%s)(uintptr_t)sl_a%d;", ctype(t).name, args[i], ctype(t).name, i)
		}
	}
	value := ""
	if deferred && g.tasks do w("SlDefer saved = sl_defer_begin();")
	if closes_handle(f) {
		value = extern_close(f, args[0], pos)
	} else do value = take(extern_call(f, args, pos))
	if deferred && g.tasks do w("sl_defer_end(saved);")
	pop_frame()
	if deferred do return strings.to_string(ctx.b)
	if lab_float_word(f.ret) || lab_u64_type(f.ret) {
		w("int64_t sl_b0; memcpy(&sl_b0, &%s, sizeof sl_b0); return sl_b0;", value)
	} else if lab_f32_type(f.ret) {
		w("uint32_t sl_b0; memcpy(&sl_b0, &%s, sizeof sl_b0); return (int64_t)sl_b0;", value)
	} else if r := prune(f.ret); r.kind == .Named && r.info == option_info && len(r.args) == 1 && lab_option_word(r.args[0]) {
		if lab_raw_pointer(r.args[0]) {
			w("return (LabOptional){{ %s.tag, %s.tag == 0 ? (int64_t)(uintptr_t)%s.as.v_f_Some.sl_p0 : 0 }};", value, value, value)
		} else {
			w("return (LabOptional){{ %s.tag, %s.tag == 0 ? (int64_t)%s.as.v_f_Some.sl_p0 : 0 }};", value, value, value)
		}
	} else if nullable_handle || lab_ref_option(f.ret) {
		w("return %s.tag == 0 ? %s.as.v_f_Some.sl_p0 : NULL;", value, value)
	} else if lab_raw_pointer(f.ret) {
		w("return (int64_t)(uintptr_t)%s;", value)
	} else do w("return %s;", value)
	return strings.to_string(ctx.b)
}

// A local's name, such as `sl_t12`: `sl_`, the prefix and then `next_id`, in one allocation and without a format. The `sl_` is so no C library's
// name, as `u32` or `p256`, is ever one of them, where a local would hide it: see GENERATED_NUMBERED. dbui's `check` makes more than 80,000.
@(private = "file")
local_name :: proc(prefix: string) -> string {
	n := next_id()
	if prefix == "t" && n < len(g.temp_names) {
		if g.temp_names[n] == "" do g.temp_names[n] = numbered_local(prefix, n)
		return g.temp_names[n]
	}
	if prefix == "v" && n < len(g.local_names) {
		if g.local_names[n] == "" do g.local_names[n] = numbered_local(prefix, n)
		return g.local_names[n]
	}
	return numbered_local(prefix, n)
}

@(private = "file")
numbered_local :: proc(prefix: string, id: int) -> string {
	n := id
	digits: [20]u8
	i := len(digits)
	for {
		i -= 1
		digits[i] = u8('0' + n % 10)
		n /= 10
		if n == 0 do break
	}
	return strings.concatenate({"sl_", prefix, string(digits[i:])})
}

// A number for a local, counted per function, so a function's C doesn't depend on any other.
@(private = "file")
next_id :: proc() -> int {
	if gf.fc != nil {
		gf.fc.next_local += 1
		return gf.fc.next_local
	}
	g.next_id += 1
	return g.next_id
}

@(private = "file")
unsupported :: proc(pos: Pos, end: int, what: string) {
	report(gf.file, pos, end, tprintf("the code generator doesn't support %s yet", what))
}

@(private = "file")
w :: proc(format: string, args: ..any) {
	// `check` generates only for its messages, and nothing reads a function's body back.
	if g.no_text do return
	sbprintf(&gf.fc.b, format, ..args)
	strings.write_byte(&gf.fc.b, '\n')
}

@(private = "file")
LAB_TEXT_LIMIT :: 4096

@(private = "file")
write_init :: proc(type, name, value: string) {
	if text := gf.fc.lab_text; text != nil && len(text.lines) < LAB_TEXT_LIMIT {
		append(&text.lines, {strings.builder_len(gf.fc.b), .Init, 0, type, name, value})
		text.bytes += len(type) + len(name) + len(value) + len("  = ;\n")
		return
	}
	w("%s %s = %s;", type, name, value)
}

@(private = "file")
write_parts :: proc(prefix, operand, suffix: string) {
	if g.no_text do return
	if text := gf.fc.lab_text; text != nil && len(text.lines) < LAB_TEXT_LIMIT {
		append(&text.lines, {strings.builder_len(gf.fc.b), .Parts, 0, prefix, operand, suffix})
		text.bytes += len(prefix) + len(operand) + len(suffix)
		return
	}
	strings.write_string(&gf.fc.b, prefix)
	strings.write_string(&gf.fc.b, operand)
	strings.write_string(&gf.fc.b, suffix)
}

@(private = "file")
write_release :: proc(local: Local) {
	ct := local.ct
	if !ct.rc do return
	if ct.heap && ct.drop == "" {
		write_parts("sl_release(", local.name, ");\n")
		return
	}
	if rel := release_of(ct, local.name); rel != "" do w("%s", rel)
}

@(private = "file")
write_zero_return :: proc(ct: ^C_Type) {
	if ct.zero == "{0}" do write_parts("return (", ct.name, "){0};\n")
	else do write_parts("return ", ct.zero, ";\n")
}

// A direct call is often the entire initializer. Copy its operands out of
// finish_call's stack buffer, in order, without building the expression.
@(private = "file")
new_call_temp :: proc(ct: ^C_Type, callee: string, args: []string, discard := false) -> string {
	if discard_temps() do return "temp" // as in new_temp, before making the call text
	text := gf.fc.lab_text
	if text == nil || len(text.lines) >= LAB_TEXT_LIMIT || len(text.args) + len(args) > LAB_TEXT_LIMIT {
		if discard {
			next_id() // preserve the numbering of subsequent lambdas and panic sites
			w("%s;", call_text(callee, args))
			return "0"
		}
		return new_temp(ct, call_text(callee, args))
	}
	name := local_name("t")
	append(&text.lines, {strings.builder_len(gf.fc.b), .Call, i32(len(args)), ct.name, discard ? "" : name, callee})
	append(&text.args, ..args)
	text.bytes += len(callee) + len("();\n") + max(len(args) - 1, 0) * len(", ")
	for arg in args do text.bytes += len(arg)
	if discard do return "0"
	text.bytes += len(ct.name) + len(name) + len("  = ")
	pend(name, ct)
	return name
}

@(private = "file")
call_text :: proc(callee: string, args: []string) -> string {
	call := strings.builder_make(context.temp_allocator)
	sbprintf(&call, "%s(", callee)
	for a, i in args {
		if i > 0 do strings.write_string(&call, ", ")
		strings.write_string(&call, a)
	}
	strings.write_string(&call, ")")
	return strings.to_string(call)
}

@(private = "file")
lab_finish_text :: proc() {
	ctx := gf.fc
	text := ctx.lab_text
	if text == nil || len(text.lines) == 0 do return
	ctx.lab_text = nil
	body := strings.to_string(ctx.b)
	ctx.b = strings.builder_make(0, len(body) + text.bytes)
	start, arg := 0, 0
	for line in text.lines {
		strings.write_string(&ctx.b, body[start:line.at])
		switch line.kind {
		case .Parts:
			write_parts(line.type, line.name, line.value)
		case .Init:
			write_init(line.type, line.name, line.value)
		case .Call:
			end := arg + int(line.argc)
			call := call_text(line.value, text.args[arg:end])
			if line.name == "" do w("%s;", call)
			else do write_init(line.type, line.name, call)
			arg = end
		}
		start = line.at
	}
	strings.write_string(&ctx.b, body[start:])
	assert(arg == len(text.args) && strings.builder_len(ctx.b) == len(body) + text.bytes)
}

// A new handle around what C gave back, which this program now has to close.
@(private = "file")
new_handle :: proc(ct: ^C_Type, pointer: string) -> string {
	name := new_temp(ct, tprintf("sl_alloc(sizeof(SlHandle), %s)", ct.drop_fn))
	w("%s->handle = %s;", name, pointer)
	return name
}

// Which arms lead to a cycle is only asked once everything is defined.
@(private = "file")
lab_mem_settle :: proc(arms: [][]Lab_Mem_Slot) {
	for arm in arms do for &slot in arm {
		slot.visit = slot.ct != &builder_ct && on_cycle(slot.type) ? .Value : .None
	}
}

// Writes the traces as IR where every part of their layout is known, and
// the rest, with the helpers those need, as C.
@(private = "file")
lab_write_traces :: proc(out: ^strings.Builder) {
	text := strings.to_string(g.traces)
	for _, u in g.lab_mem_unions do lab_mem_settle(u.arms)
	gone := make([dynamic][2]int, context.temp_allocator)
	for &t in g.lab_mem_traces {
		if t.shape.kind == .Union do lab_mem_settle(t.shape.arms)
		fn := lab_mem_function(&g, t.name, .Trace, t.shape) or_continue
		append(&g.lab_memory, fn)
		append(&gone, t.span)
		sbprintf(out, "extern void %s(SlObj *, SlVisit);\n", t.name)
	}
	// A helper is only called by a trace, or by another helper.
	if len(gone) == len(g.traces_made) do append(&gone, ..g.lab_mem_helpers[:])
	slice.sort_by(gone[:], proc(a, b: [2]int) -> bool {return a[0] < b[0]})
	at := 0
	for span in gone {
		strings.write_string(out, text[at:span[0]])
		at = span[1]
	}
	strings.write_string(out, text[at:])
}

// held_box always puts the union immediately after the same SlObj header.
// Use one representative for offsets, not for aliasing another box's type.
// Keep the original drop and all cycle information, including visit labels.
@(private = "file")
lab_held_share :: proc(def: Share_Def, bodies: ^strings.Builder) -> string {
	if len(def.fields) != 1 || def.each || def.ring || def.table || def.forget do return ""
	f := def.fields[0]
	if f.value != "x->v" || f.when_ != "" || f.ct.held != def.struct_name do return ""
	tags := g.lab_share_tags[f.ct]
	if tags == 0 do return lab_nested_share(&g, f.ct, bodies)
	// Use the already reserved share_<number> family, not another
	// prefix that would also have to be forbidden to foreign functions.
	name := tprintf("share_%d_held", tags)
	if name not_in g.drops_made {
		g.drops_made[strings.clone(name)] = true
		if lab_held_walk(&g, f.ct, name, bodies) do return name
		skip := tags == 3 ? "tag > 1" : tags == 1 ? "tag != 0" : "tag != 1"
		sbprintf(bodies, `static void %s(SlObj *o) {{
  const unsigned char *p = (const unsigned char *)o;
  uint8_t tag = p[offsetof(%s, v.tag)];
  if (%s) return;
  SlObj *child;
  memcpy(&child, p + offsetof(%s, v.as), sizeof child);
  sl_share_add(child);
}}

`, name, def.struct_name, skip, def.struct_name)
	}
	return name
}

// Each kind's `share_` and the table the runtime looks them up in, by `drop`. A kind holding nothing counted needs no row: what isn't in the table holds nothing.
@(private = "file")
write_shares :: proc(out: ^strings.Builder, lab_split: bool, started: bool) {
	protos, bodies, table := strings.builder_make(), strings.builder_make(), strings.builder_make()
	native := lab_split && lab_forward_native_supported()
	rows: [dynamic]Lab_Share_Row
	for def in g.shares {
		if def.refuse != "" {
			if native do append(&rows, Lab_Share_Row{def.drop, "", def.refuse})
			else do sbprintf(&table, "  {{%s, NULL, %s}},\n", def.drop, c_string(def.refuse))
			continue
		}
		if lab_split {
			name := lab_held_share(def, &bodies)
			if name == "" && g.lab_ref_runtime == .Shared do name = lab_pointer_share(&g, def, &bodies)
			if name != "" {
				if native do append(&rows, Lab_Share_Row{def.drop, strings.clone(name), ""})
				else do sbprintf(&table, "  {{%s, %s, NULL}},\n", def.drop, name)
				continue
			}
		}
		body := share_text(def, nil, nil)
		if body == "" do continue
		name := strings.concatenate({"share_", def.drop[5:]})
		if !debug_lines do name = same_c_name("share", def.struct_name, def.names, def.layout, body)
		if name not_in g.drops_made {
			g.drops_made[name] = true
			if lab_split && !debug_lines && def.shape.kind != .Unknown {
				if fn, ok := lab_mem_function(&g, name, .Share, def.shape); ok {
					append(&g.lab_memory, fn)
					sbprintf(&bodies, "extern void %s(SlObj *);\n", name)
					if native do append(&rows, Lab_Share_Row{def.drop, name, ""})
					else do sbprintf(&table, "  {{%s, %s, NULL}},\n", def.drop, name)
					continue
				}
			}
			share_text(def, &protos, &bodies) // for what it calls
			sbprintf(&protos, "static void %s(SlObj *o);\n", name)
			sbprintf(&bodies, "static void %s(SlObj *o) {{%s}}\n\n", name, body)
		}
		if native do append(&rows, Lab_Share_Row{def.drop, name, ""})
		else do sbprintf(&table, "  {{%s, %s, NULL}},\n", def.drop, name)
	}
	count := native ? len(rows) : strings.count(strings.to_string(table), "\n")
	if started do sbprintf(out, "const int sl_share_count = %d;\n", count)
	if count == 0 {
		if started do strings.write_string(out, "const SlShareType sl_share_types[1];\n")
		return
	}
	// By-value helpers are acyclic and emitted children first. The callbacks
	// themselves are only referenced by the following table.
	if !lab_split do strings.write_string(out, strings.to_string(protos))
	strings.write_string(out, "\n")
	strings.write_string(out, strings.to_string(bodies))
	if native {
		c_layout.lab_shares = rows[:]
		strings.write_string(out, `_Static_assert(sizeof(SlShareType) == 24 && offsetof(SlShareType, drop) == 0 &&
  offsetof(SlShareType, trace) == 8 && offsetof(SlShareType, refuse) == 16, "share table layout");
`)
		sbprintf(out, "extern const SlShareType sl_share_types[%d];\n", len(rows))
	} else {
		sbprintf(out, "%sconst SlShareType sl_share_types[] = {{\n%s}};\n\n", started ? "" : "static ", strings.to_string(table))
	}
	if started do return
	strings.write_string(out, "__attribute__((constructor)) static void sl_shares_start(void) { sl_shares_use(sl_share_types, sizeof sl_share_types / sizeof *sl_share_types); }\n\n")
}

@(private = "file")
lab_prune_tables :: proc() {
	if len(g.lab_table_parts) == 0 || len(g.cuts) == 0 do return
	last := g.cuts[len(g.cuts)-1].end
	left := strings.builder_len(g.funcs)
	for span in g.lab_forwards.omit do left -= span[1] - span[0]
	before := len(g.lab_forwards.omit)
	for part in g.lab_table_parts {
		if part.span[1] > last || part.op in g.lab_table_uses[part.id] do continue
		left -= part.span[1] - part.span[0]
		append(&g.lab_forwards.omit, part.span)
	}
	// Preserve the split assumed by the native helpers and their runtime.
	if left / g.lab_split_size < 2 {
		resize(&g.lab_forwards.omit, before)
	} else if before > 0 && len(g.lab_forwards.omit) > before {
		slice.sort_by(g.lab_forwards.omit[:], proc(a, b: [2]int) -> bool {return a[0] < b[0]})
	}
}

// The function that shows a `t`, made the first time: one for each C type, or one of its own for a type holding a variant whose `toString`
// is made for that variant (see `held_part`), as a list of them shows each with it.
need_show :: proc(ct: ^C_Type, t: ^Type) -> string {
	t := canon(t)
	if t.kind == .Variant do t = parent_of(t) // shown as its union is
	id := ct.id
	if apart := held_part(t); apart != "" {
		key := tprintf("%s%s", type_key(t), apart)
		name, made := g.shows_apart[key]
		if !made {
			id = stable_id(tprintf("show %s", key))
			name = aprintf("show_%d", id)
			g.shows_apart[strings.clone(key)] = name
		}
		if c.started_lets > 0 do needs(name)
		if !made do emit_show(ct, t, id)
		return name
	}
	if c.started_lets > 0 do needs(tprintf("show_%d", id))
	if !ct.show {
		ct.show = true
		// Made from the first type that had this C type, as a new type is its base in memory, unless that held a variant that's made for itself.
		emit_show(ct, held_part(ct.type) == "" ? ct.type : t, id)
	}
	return tprintf("show_%d", id)
}

@(private = "file")
emit_show :: proc(ct: ^C_Type, t: ^Type, id: int) {
	saved_node := enter_node(aprintf("show_%d", id))
	defer gf.node = saved_node
	sbprintf(&g.protos, "static void show_%d(SlBuilder *b, %s a);\n", id, ct.name)
	b := strings.builder_make(context.temp_allocator)
	#partial switch t.kind {
	case .Void, .Never, .Poison, .Var:
		strings.write_string(&b, "  sl_b_text(b, \"()\");\n")
	case .Prim:
		sbprintf(&b, "  %s(b, a);\n", prim_shown(ct, t))
	case .Fn:
		strings.write_string(&b, "  sl_b_text(b, \"<fn>\");\n")
	case .Set:
		strings.write_string(&b, "  switch (a.tag) {\n")
		for m, i in type_members(t) {
			sbprintf(&b, "  case %d: %s break;\n", i, show_call(m, "b", tprintf("a.as.sl_m%d", i)))
		}
		strings.write_string(&b, "  default: break;\n  }\n")
	case .Named:
		switch {
		case is_by_value_union(t.info), t.info.kind == .Union:
			access := is_by_value_union(t.info) ? "a." : "a->"
			sbprintf(&b, "  switch (%stag) {{\n", access)
			for variant, i in t.info.variants {
				slots := make([dynamic]Slot, context.temp_allocator)
				for slot in variant_slots(t, i) {
					// `Ok()`, as it's written: a `void` has nothing to show.
					if prune(slot.type).kind != .Void do append(&slots, slot)
				}
				name := variant.name
				sbprintf(&b, "  case %d:\n    sl_b_text(b, \"%s\");\n", i, name)
				has_names := len(variant.fields) > 0
				if len(variant_slots(t, i)) > 0 && len(slots) == 0 do strings.write_string(&b, "    sl_b_text(b, \"()\");\n")
				if len(slots) > 0 do sbprintf(&b, "    sl_b_text(b, \"%s\");\n", has_names ? " { " : "(")
				for slot, j in slots {
					if j > 0 do strings.write_string(&b, "    sl_b_text(b, \", \");\n")
					if has_names do sbprintf(&b, "    sl_b_text(b, \"%s: \");\n", variant.fields[j].name)
					sbprintf(&b, "    %s\n", show_call(slot.type, "b", tprintf("%sas.%s.%s", access, c_variant(name), slot.name)))
				}
				if len(slots) > 0 do sbprintf(&b, "    sl_b_text(b, \"%s\");\n", has_names ? " }" : ")")
				strings.write_string(&b, "    break;\n")
			}
			strings.write_string(&b, "  default: break;\n  }\n")
		case is_list(t.info):
			sbprintf(&b, "  sl_b_text(b, \"[\");\n  for (int64_t i = 0; i < a->f_length; i++) {{\n    if (i > 0) sl_b_text(b, \", \");\n    %s\n  }}\n  sl_b_text(b, \"]\");\n", show_call(t.args[0], "b", "a->items[i]"))
		case is_table(t.info):
			strings.write_string(&b, "  sl_b_text(b, \"{\");\n  bool first = true;\n  for (int64_t i = 0; i < a->used; i++) {\n    if (a->entries[i].hash & SL_ENTRY_DEAD) continue;\n    if (!first) sl_b_text(b, \", \");\n    first = false;\n")
			sbprintf(&b, "    %s\n", show_call(t.args[0], "b", "a->entries[i].k"))
			if len(t.args) > 1 {
				sbprintf(&b, "    sl_b_text(b, \": \");\n    %s\n", show_call(t.args[1], "b", "a->entries[i].v"))
			}
			strings.write_string(&b, "  }\n  sl_b_text(b, \"}\");\n")
		case t.info.kind == .Interface:
			sbprintf(&b, "  sl_b_text(b, \"<%s>\");\n", t.info.name)
		case t.info.is_tuple:
			strings.write_string(&b, "  sl_b_text(b, \"(\");\n")
			for f, i in t.info.fields {
				if i > 0 do strings.write_string(&b, "  sl_b_text(b, \", \");\n")
				sbprintf(&b, "  %s\n", show_call(subst(f.type, t.info.params, t.args), "b", tprintf("a->%s", c_field(f.name))))
			}
			strings.write_string(&b, "  sl_b_text(b, \")\");\n")
		case:
			// A query's row has a name only the compiler knows, so it's its fields, as the checker shows its type.
			row := is_query_row(t.info)
			if !row do sbprintf(&b, "  sl_b_text(b, \"%s\");\n", t.info.name)
			// What a struct keeps of C's is shown as it's declared: `Status { .. }`.
			rest := is_c_whole(t)
			if len(t.info.fields) > 0 || rest do strings.write_string(&b, row ? "  sl_b_text(b, \"{ \");\n" : "  sl_b_text(b, \" { \");\n")
			for f, i in t.info.fields {
				if i > 0 do strings.write_string(&b, "  sl_b_text(b, \", \");\n")
				sbprintf(&b, "  sl_b_text(b, \"%s: \");\n  %s\n", f.name, show_call(subst(f.type, t.info.params, t.args), "b", tprintf("a->%s", c_field(f.name))))
			}
			if rest do strings.write_string(&b, len(t.info.fields) > 0 ? "  sl_b_text(b, \", ..\");\n" : "  sl_b_text(b, \"..\");\n")
			if len(t.info.fields) > 0 || rest do strings.write_string(&b, "  sl_b_text(b, \" }\");\n")
		}
	}
	body := strings.to_string(b)
	// Only something mutable can be on a cycle, as a child that points back at its parent, so that's where it stops: at one it's already inside.
	// A value of an interface is shown by its name alone, so it's on none.
	if t.kind == .Named && t.info.is_mutable && t.info.kind != .Interface && !is_by_value_union(t.info) {
		body = tprintf("  if (sl_b_showing(b, a)) {{\n    sl_b_text(b, \"<cycle>\");\n    return;\n  }}\n  SlShowing here = {{a, b->showing}};\n  b->showing = &here;\n%s  b->showing = here.outer;\n", body)
	}
	start := strings.builder_len(g.funcs)
	sbprintf(&g.funcs, "static void show_%d(SlBuilder *b, %s a) {{\n%s}}\n\n", id, ct.name, body)
	lab_con_cut_again(start, {what = .Show, ct = ct, type = t, id = id, prim = t.kind == .Prim ? prim_shown(ct, t) : ""})
}

// A built-in as it was before it took more parameters, of only those it had (`grew_params`): what a call that gives none of the new ones calls, so
// its C is what it was. One that gives any is another instance: `debug`'s is shown by `need_cut`'s functions, and `spawn`'s calls `sl_spawn_on`.
@(private = "file")
as_it_was :: proc(f: ^Fn_Info, had: int) -> ^Fn_Info {
	if kept, ok := g.as_it_was[f]; ok do return kept
	decl := new(Fn_Decl)
	decl^ = f.decl^
	decl.args = f.decl.args[:had]
	kept := new(Fn_Info)
	kept^ = f^
	kept.decl, kept.params = decl, f.params[:had]
	kept.borrow_state, kept.borrows = .Unchecked, nil
	g.as_it_was[f] = kept
	return kept
}

// Whether this pass found a function called both ways that the passes before didn't keep, and if so, keeps it for the next.
@(private = "file")
kept_grew :: proc() -> bool {
	grew := false
	for key, ways in g.called_ways {
		both := newly_mixed(key, ways)
		if both == 0 do continue
		kept_both_ways[strings.clone(key)] |= both
		grew = true
	}
	return grew
}

// Which of those a call with these slots leaves out: one it doesn't give, or gives `None`, or one of the function's own that's left out,
// which is `None` too, if it's of the parameter's type, so that it isn't made `Some`. Recursion passes on what it was given so.
@(private = "file")
left_out :: proc(f: ^Fn_Info, slots: []^Expr, from, to: []^Type, allowed: u64) -> u64 {
	if allowed == 0 do return 0
	mask := u64(0)
	for i in 0 ..< len(f.decl.args) {
		bit := u64(1) << uint(i)
		if i >= 64 || allowed & bit == 0 do continue
		slot := i < len(slots) ? slots[i] : nil
		if slot == nil {
			mask |= bit
			continue
		}
		name, is_name := slot.v.(Ident)
		if !is_name do continue
		is_none := false
		#partial switch res in slot.res {
		case Res_Unit: is_none = name.name == "None" && res.info == option_info
		case Res_Local: is_none = gf.fc != nil && res.binding in gf.fc.dropped
		}
		if is_none && types_equal(canon(mono(slot.type)), canon_in(f.params[i].type, from, to)) do mask |= bit
	}
	return mask
}

// `f` without the parameters `left`, made once.
@(private = "file")
without_params :: proc(f: ^Fn_Info, left: u64) -> ^Fn_Info {
	key := Without_Key{f, left}
	if made, ok := g.without[key]; ok do return made
	decl := new(Fn_Decl)
	decl^ = f.decl^
	args := make([dynamic]Param_Decl)
	params := make([dynamic]Param_Info)
	bindings := make([dynamic]^Binding)
	for a, i in f.decl.args {
		if i < 64 && left & (1 << uint(i)) != 0 do continue
		append(&args, a)
		append(&params, f.params[i])
		append(&bindings, f.bindings[i])
	}
	decl.args = args[:]
	made := new(Fn_Info)
	made^ = f^
	made.decl, made.params, made.bindings = decl, params[:], bindings[:]
	made.analyzed, made.borrow_state, made.borrows = false, .Unchecked, nil
	g.without[key] = made
	g.made_without[made] = key
	return made
}

// Where a local is in C: for a parameter the function was made without, `None`, written once it's read, so a type only it has isn't
// declared.
@(private = "file")
local_place :: proc(ctx: ^Fn_Ctx, b: ^Binding) -> string {
	if name, ok := ctx.names[b]; ok do return name
	t, dropped := ctx.dropped[b]
	if !dropped do return ""
	name := aprintf("((%s){{.tag = 1}})", ctype(t).name)
	ctx.names[b] = name
	return name
}

// Whether `e` reads a parameter the function was made without.
@(private = "file")
reads_dropped :: proc(e: ^Expr) -> bool {
	if e == nil || gf.fc == nil || len(gf.fc.dropped) == 0 do return false
	if _, is_name := e.v.(Ident); !is_name do return false
	local, is_local := e.res.(Res_Local)
	return is_local && local.binding in gf.fc.dropped
}

// The body of `debug` given limits: what it shows of the value, as `interpolate_call` with `inside`, cut short as it's written. A limit
// that isn't given is `None`, and none. The builder is runtime/cut.c's, which is given what writes this type, so it's once in a program.
@(private = "file")
debug_cut_body :: proc(inst: ^Instance) -> string {
	limit :: proc(i: int) -> string {
		return tprintf("sl_a%d.tag == 0 ? sl_a%d.as.v_f_Some.sl_p0 : INT64_MAX", i, i)
	}
	release := param_borrowed(inst.f, 0) ? "" : release_of(ctype(inst.to[0]), "sl_a0")
	return aprintf("  SlString *out = sl_cut_debug(%s, &sl_a0, %s, %s, %s, %s);\n%s  return out;\n", debug_writes(inst), limit(1), limit(2), limit(3), limit(4), release != "" ? tprintf("  %s\n", release) : "")
}

// The function that writes a value of what `debug`'s instance `inst` shows, cut short as `c` says, for runtime/cut.c's `sl_cut_debug`.
@(private = "file")
debug_writes :: proc(inst: ^Instance) -> string {
	shown := cut_top(inst.to[0], "a")
	g.cut_used = true
	ct := ctype(inst.to[0])
	write := tprintf("%s_writes", inst.name)
	sbprintf(&g.protos, "static void %s(SlBuilder *b, SlCut *c, const void *value);\n", write)
	start := strings.builder_len(g.funcs)
	sbprintf(&g.funcs, "static void %s(SlBuilder *b, SlCut *c, const void *value) {{\n  %s a = *(%s *)value;\n  %s\n}}\n\n", write, ct.name, ct.name, shown)
	lab_con_cut_again(start, {what = .Cut_At, type = inst.to[0], name = write, odd = true})
	return write
}

// `debug` without limits, which also writes the value as `debug` with no limit given does and says on standard error where that's different,
// for `debug_both`. A value held as an interface is compared too, as both show what it holds as that would be.
@(private = "file")
debug_checked_body :: proc(inst: ^Instance, plain: string) -> string {
	release := release_of(ctype(inst.to[0]), "sl_a0")
	// `short` cuts it at a byte, so a test can see that a difference is said.
	total := os.get_env("SLOPPY_TEST_DEBUG_BOTH", context.temp_allocator) == "short" ? "1" : "INT64_MAX"
	compared := tprintf("  SlString *cut = sl_cut_debug(%s, &sl_a0, INT64_MAX, INT64_MAX, INT64_MAX, %s);\n  if (out && cut && (out->len != cut->len || memcmp(out->bytes, cut->bytes, (size_t)out->len) != 0)) fprintf(stderr, \"debug with limits wrote %%.*s where debug wrote %%.*s\\n\", (int)cut->len, cut->bytes, (int)out->len, out->bytes);\n  sl_release(cut);\n", debug_writes(inst), total)
	return aprintf("  SlBuilder b;\n  sl_b_init(&b);\n  %s\n  SlString *out = sl_b_finish(&b);\n%s%s  return out;\n", plain, compared, release != "" ? tprintf("  %s\n", release) : "")
}

// C that writes `value`, the value `debug` with limits was given, into `b` as `c` says: a string or a `Char` as itself, as `${value}`
// writes it, and anything else as `cut_call` does.
@(private = "file")
cut_top :: proc(t: ^Type, value: string) -> string {
	t := shown_as(t, true)
	switch {
	case show_method(t, true) == nil && is_string_ct(ctype(t)): return tprintf("sl_cut_string(b, c, %s);", value)
	case show_method(t, true) == nil && t.kind == .Prim && t.prim == .Char: return tprintf("sl_b_char(b, %s);\n  sl_cut_over(b, c);", value)
	}
	return cut_call(t, value, top = true)
}

// C that writes a value inside another for `debug` with limits, into `b` as `c` says: as `show_call` does, through a function of
// `need_cut`'s, or by its own `debug` or `toString`, which only `total` cuts. A value held as an interface is what it holds, written as
// that would be, with the same limits (`held_show`): its interface's `toString` would be the held type's, which needn't hide what its
// `debug` does. `top` is for the value `debug` was given.
@(private = "file")
cut_call :: proc(t: ^Type, value: string, top := false) -> string {
	t := shown_as(t, true)
	if shows_what_it_holds(t) do return held_show_call(t, "b", value, top, with_limits = true)
	if show_method(t, true) != nil do return tprintf("if (!c->full) {{ %s sl_cut_over(b, c); }}", show_call(t, "b", value))
	if hides_its_insides(t) do return tprintf("sl_cut_text(b, c, %s);", c_string(t.info.name))
	return tprintf("%s(b, c, %s);", need_cut(t), value)
}

// The function that writes a `t` for `debug` with limits, made the first time it's asked for, as `need_show`'s are for `debug` without:
// one for each C type, from the first type that had it, so a type of one value is what it holds, or one for a type holding a variant.
need_cut :: proc(t: ^Type) -> string {
	t := canon(t)
	if t.kind == .Variant do t = parent_of(t) // shown as its union is
	ct := ctype(t)
	key: string
	if apart := held_part(t); apart != "" {
		key = tprintf("%s%s", type_key(t), apart)
	} else {
		key = ct.key
		if held_part(ct.type) == "" do t = ct.type
	}
	name, made := g.cut_shows[key]
	if !made {
		name = aprintf("cut_%d", stable_id(tprintf("cut %s", key)))
		g.cut_shows[strings.clone(key)] = name
	}
	if c.started_lets > 0 do needs(name)
	if !made do emit_cut(t, name)
	return name
}

// What `emit_show` writes, through `c`: a value inside others is `…` past `depth`, an item past `items` is `…` and so are the rest, and
// nothing more is written or walked once `total` is reached. A function is only called while there's room, so it doesn't ask: a map's
// value is after its key and `: `, so it asks there.
@(private = "file")
emit_cut :: proc(t: ^Type, name: string) {
	saved_node := enter_node(name)
	defer gf.node = saved_node
	ct := ctype(t)
	sbprintf(&g.protos, "static void %s(SlBuilder *b, SlCut *c, %s a);\n", name, ct.name)
	start := -1
	b := strings.builder_make(context.temp_allocator)
	Part :: struct {
		before, call: string,
	}
	// What's between `open` and `close`, each part after what's `before` it.
	parts :: proc(b: ^strings.Builder, open, close: string, parts: []Part, indent: string) {
		sbprintf(b, "%sif (sl_cut_open(b, c, \"%s\", \"%s\")) {{\n%s  do {{\n", indent, open, close, indent)
		for part, i in parts do sbprintf(b, "%s    if (!sl_cut_next(b, c, %d, \"%s\")) break;\n%s", indent, i, part.before, part.call != "" ? tprintf("%s    %s\n", indent, part.call) : "")
		sbprintf(b, "%s  }} while (0);\n%s  sl_cut_close(b, c, \"%s\");\n%s}}\n", indent, indent, close, indent)
	}
	#partial switch t.kind {
	case .Void, .Never, .Poison, .Var:
		strings.write_string(&b, "  sl_cut_text(b, c, \"()\");\n")
	case .Prim:
		if is_string_ct(ct) do strings.write_string(&b, "  sl_cut_quoted(b, c, a);\n")
		else do sbprintf(&b, "  %s(b, a);\n  sl_cut_over(b, c);\n", prim_shown(ct, t))
	case .Fn:
		strings.write_string(&b, "  sl_cut_text(b, c, \"<fn>\");\n")
	case .Set:
		strings.write_string(&b, "  switch (a.tag) {\n")
		for m, i in type_members(t) do sbprintf(&b, "  case %d: %s break;\n", i, cut_call(m, tprintf("a.as.sl_m%d", i)))
		strings.write_string(&b, "  default: break;\n  }\n")
	case .Named:
		switch {
		case is_by_value_union(t.info), t.info.kind == .Union:
			access := is_by_value_union(t.info) ? "a." : "a->"
			sbprintf(&b, "  switch (%stag) {{\n", access)
			for variant, i in t.info.variants {
				shown := make([dynamic]Part, context.temp_allocator)
				has_names := len(variant.fields) > 0
				for slot in variant_slots(t, i) {
					if prune(slot.type).kind == .Void do continue // `Ok()`, as it's written: a `void` has nothing to show
					before := tprintf("%s%s", len(shown) > 0 ? ", " : "", has_names ? tprintf("%s: ", variant.fields[len(shown)].name) : "")
					append(&shown, Part{before, cut_call(slot.type, tprintf("%sas.%s.%s", access, c_variant(variant.name), slot.name))})
				}
				sbprintf(&b, "  case %d:\n", i)
				switch {
				case len(shown) > 0: parts(&b, tprintf("%s%s", variant.name, has_names ? " { " : "("), has_names ? " }" : ")", shown[:], "    ")
				case len(variant_slots(t, i)) > 0: sbprintf(&b, "    sl_cut_text(b, c, \"%s()\");\n", variant.name)
				case: sbprintf(&b, "    sl_cut_text(b, c, \"%s\");\n", variant.name)
				}
				strings.write_string(&b, "    break;\n")
			}
			strings.write_string(&b, "  default: break;\n  }\n")
		case is_list(t.info):
			sbprintf(&b, "  if (sl_cut_open(b, c, \"[\", \"]\")) {{\n    for (int64_t i = 0; i < a->f_length; i++) {{\n      if (!sl_cut_next(b, c, i, i > 0 ? \", \" : \"\")) break;\n      %s\n    }}\n    sl_cut_close(b, c, \"]\");\n  }}\n", cut_call(t.args[0], "a->items[i]"))
		case is_table(t.info):
			strings.write_string(&b, "  if (sl_cut_open(b, c, \"{\", \"}\")) {\n    int64_t n = 0;\n    for (int64_t i = 0; i < a->used; i++) {\n      if (a->entries[i].hash & SL_ENTRY_DEAD) continue;\n      if (!sl_cut_next(b, c, n, n > 0 ? \", \" : \"\")) break;\n      n++;\n")
			sbprintf(&b, "      %s\n", cut_call(t.args[0], "a->entries[i].k"))
			if len(t.args) > 1 do sbprintf(&b, "      sl_cut_text(b, c, \": \");\n      if (!c->full) {{\n        %s\n      }}\n", cut_call(t.args[1], "a->entries[i].v"))
			strings.write_string(&b, "    }\n    sl_cut_close(b, c, \"}\");\n  }\n")
		case t.info.kind == .Interface:
			sbprintf(&b, "  sl_cut_text(b, c, \"<%s>\");\n", t.info.name)
		case t.info.is_tuple:
			shown := make([dynamic]Part, context.temp_allocator)
			for f, i in t.info.fields do append(&shown, Part{i > 0 ? ", " : "", cut_call(subst(f.type, t.info.params, t.args), tprintf("a->%s", c_field(f.name)))})
			parts(&b, "(", ")", shown[:], "  ")
		case:
			// A query's row has a name only the compiler knows, so it's its fields, as the checker shows its type.
			row := is_query_row(t.info)
			rest := is_c_whole(t)
			start = strings.builder_len(g.funcs)
			if len(t.info.fields) > 0 || rest do start = cut_record(&b, t, name, row ? "{ " : tprintf("%s {{ ", t.info.name), rest)
			else if !row do sbprintf(&b, "  sl_cut_text(b, c, \"%s\");\n", t.info.name)
		}
	}
	body := strings.to_string(b)
	if t.kind == .Named && t.info.is_mutable && t.info.kind != .Interface && !is_by_value_union(t.info) {
		body = tprintf("  if (sl_b_showing(b, a)) {{\n    sl_cut_text(b, c, \"<cycle>\");\n    return;\n  }}\n  SlShowing here = {{a, b->showing}};\n  b->showing = &here;\n%s  b->showing = here.outer;\n", body)
	}
	if start < 0 do start = strings.builder_len(g.funcs)
	sbprintf(&g.funcs, "static void %s(SlBuilder *b, SlCut *c, %s a) {{\n%s}}\n\n", name, ct.name, body)
	lab_con_cut_again(start, {what = .Cut, type = t, name = name, prim = t.kind == .Prim ? prim_shown(ct, t) : ""})
}

// A record's fields, written by runtime/cut.c's `sl_cut_record` from a table of where each is and how it's written, so a type of error
// a server logs is a table and a call, not a function's worth of calls. A string and an `int` are written there; anything else by a function
// of `cut_at`'s, which the record's table points to. Its names are one string, each after the one before's NUL.
@(private = "file")
cut_record :: proc(b: ^strings.Builder, t: ^Type, name, open: string, rest: bool) -> (start: int) {
	ct := ctype(t)
	names := strings.builder_make(context.temp_allocator)
	fields := strings.builder_make(context.temp_allocator)
	by := make([dynamic]string, context.temp_allocator)
	strings.write_string(&names, open)
	for f, i in t.info.fields {
		sbprintf(&names, "\x00%s%s: ", i > 0 ? ", " : "", f.name)
		ft := subst(f.type, t.info.params, t.args)
		how := cut_kind(ft)
		if how == "SL_CUT_BY" {
			how = tprintf("SL_CUT_BY + %d", len(by))
			append(&by, cut_at(ft))
		}
		sbprintf(&fields, "{{(uint32_t)offsetof(__typeof__(*(%s)0), %s), %s}}, ", ct.name, c_field(f.name), how)
	}
	if rest {
		sbprintf(&names, "\x00%s", len(t.info.fields) > 0 ? ", .." : "..")
		strings.write_string(&fields, "{0, SL_CUT_REST}, ")
	}
	start = strings.builder_len(g.funcs)
	// Each field's place and how it's written fit in the table's 32 bits only while the record does, so C says so rather than wrap one.
	sbprintf(&g.funcs, "static const SlCutField %s_fields[] = {{%s}};\n", name, strings.to_string(fields))
	sbprintf(&g.funcs, "_Static_assert(sizeof(*(%s)0) <= UINT32_MAX && SL_CUT_BY + %dull <= UINT32_MAX, \"a record too big for sl_cut_record\");\n", ct.name, len(by))
	table := "NULL"
	if len(by) > 0 {
		table = tprintf("%s_by", name)
		sbprintf(&g.funcs, "static void (*const %s[])(SlBuilder *, SlCut *, const void *) = {{%s}};\n", table, strings.join(by[:], ", ", context.temp_allocator))
	}
	count := len(t.info.fields) + (rest ? 1 : 0)
	sbprintf(b, "  sl_cut_record(b, c, (const char *)a, %s, %s_fields, %d, %s);\n", c_string(strings.to_string(names)), name, count, table)
	return start
}

// How `sl_cut_record` writes a field of type `t`, as `cut_call` would: a string or an `int` itself, and anything else by a function.
@(private = "file")
cut_kind :: proc(t: ^Type) -> string {
	t := shown_as(t, true)
	if t.kind == .Named && t.info.kind == .Interface || show_method(t, true) != nil || hides_its_insides(t) do return "SL_CUT_BY"
	held := canon(t)
	if held.kind == .Variant do held = parent_of(held)
	ct := ctype(held)
	if held_part(held) != "" || ct.type == nil || ct.type.kind != .Prim do return "SL_CUT_BY"
	if is_string_ct(ct) do return "SL_CUT_QUOTED"
	if ct.name == "int64_t" && prim_shown(ct, ct.type) == "sl_b_int" do return "SL_CUT_INT"
	return "SL_CUT_BY"
}

// A function that writes a `t` for `sl_cut_record`, given where it is, as `cut_call` does: one for each way of writing one.
@(private = "file")
cut_at :: proc(t: ^Type) -> string {
	ct := ctype(t)
	call := cut_call(t, "a")
	key := tprintf("%s|%s", ct.name, call)
	name, made := g.cut_shows[key]
	if !made {
		name = aprintf("cut_at_%d", stable_id(tprintf("cut at %s", key)))
		g.cut_shows[strings.clone(key)] = name
		sbprintf(&g.protos, "static void %s(SlBuilder *b, SlCut *c, const void *at);\n", name)
		start := strings.builder_len(g.funcs)
		sbprintf(&g.funcs, "static void %s(SlBuilder *b, SlCut *c, const void *at) {{\n  %s a = *(%s const *)at;\n  %s\n}}\n\n", name, ct.name, ct.name, call)
		lab_con_cut_again(start, {what = .Cut_At, type = t, name = name})
	}
	if c.started_lets > 0 do needs(name)
	return name
}

@(private = "file")
push_frame :: proc() {
	f: Frame
	if len(g.free_locals) > 0 do f.locals = pop(&g.free_locals)
	if len(g.free_locals) > 0 do f.temps = pop(&g.free_locals)
	append(&gf.fc.frames, f)
}

@(private = "file")
top_frame :: proc() -> ^Frame {
	return &gf.fc.frames[len(gf.fc.frames) - 1]
}

@(private = "file")
lab_declare_releases :: proc() {
	if g.lab_ref_releases do return
	g.lab_ref_releases = true
	g.lab_ref_runtime = .Shared
	strings.write_string(&g.protos, `extern void fn_0_rel2(void *, void *);
extern void fn_0_rel3(void *, void *, void *);
extern void fn_0_rel4(void *, void *, void *, void *);
`)
}

// A callback can have many exits with the same live owners. Pass runs of
// plain local pointers to one optimized release routine. Reading ahead is
// safe only for the local itself, never a field that a prior drop can change.
@(private = "file")
write_releases :: proc(locals: []Local) {
	if len(locals) == 0 do return
	start := strings.builder_len(gf.fc.b)
	if len(locals) < 2 || g.lab_split_size == 0 || g.no_text || g.lab_in_bridges ||
	   g.lab_ref_runtime == .Inline || (strings.builder_len(g.protos) + strings.builder_len(g.funcs)) / g.lab_split_size < 2 {
		for i := len(locals)-1; i >= 0; i -= 1 do write_release(locals[i])
		return
	}
	batch: [4]string
	n := 0
	flush :: proc(batch: [4]string, n: int) {
		if n >= 2 && !g.lab_ref_releases {
			// A discarded C body must not select the shared runtime.
			if gf.fc.fn_info != nil && gf.fc.parent == nil do gf.fc.lab_releases = true
			else do lab_declare_releases()
		}
		switch n {
		case 1: write_parts("sl_release(", batch[0], ");\n")
		case 2: w("fn_0_rel2(%s, %s);", batch[0], batch[1])
		case 3: w("fn_0_rel3(%s, %s, %s);", batch[0], batch[1], batch[2])
		case 4: w("fn_0_rel4(%s, %s, %s, %s);", batch[0], batch[1], batch[2], batch[3])
		}
	}
	for i := len(locals)-1; i >= 0; i -= 1 {
		l := locals[i]
		if !l.ct.rc do continue
		if l.ct.heap && l.ct.drop == "" && (strings.has_prefix(l.name, "sl_v") || strings.has_prefix(l.name, "sl_t")) &&
		   len(strings.trim_right(l.name, "0123456789")) == 4 {
			batch[n] = l.name
			n += 1
			if n < len(batch) do continue
			flush(batch, n)
		} else {
			flush(batch, n)
			write_release(l)
		}
		n = 0
	}
	flush(batch, n)
}

@(private = "file")
emit_release_frame :: proc(f: ^Frame, index: int, early: bool = true) {
	// Only defers and falling out of a scope can discover anything here.
	if g.no_text && len(f.defers) == 0 && f.scope == "" do return
	if f.on_exit != "" do w("%s", f.on_exit)
	write_releases(f.temps[:])
	for i := len(f.defers) - 1; i >= 0; i -= 1 {
		// A deferred expression can make temporaries of its own, and mustn't see itself as still pending. If it fails partway,
		// what's left is the defers before it and the locals: this frame's temporaries are already gone.
		saved_frames := gf.fc.frames
		gf.fc.frames = make([dynamic]Frame)
		for k in 0 ..= index do append(&gf.fc.frames, saved_frames[k])
		gf.fc.frames[index].temps = nil
		gf.fc.frames[index].on_exit = ""
		gf.fc.frames[index].defers = nil
		if g.tasks {
			for d in f.defers[:i] do append(&gf.fc.frames[index].defers, d)
		}
		push_frame()
		saved_unwind := ""
		if g.tasks {
			// Cleanup runs even while unwinding, and isn't itself cut short by a cancel.
			saved_unwind = local_name("u")
			w("SlDefer %s = sl_defer_begin();", saved_unwind)
			top_frame().on_exit = aprintf("sl_defer_end(%s);", saved_unwind)
		}
		mark_line(f.defers[i].pos)
		emit_discarded(f.defers[i])
		flush_temps()
		if g.tasks do w("sl_defer_end(%s);", saved_unwind)
		gf.fc.frames = saved_frames
	}
	if f.scope != "" {
		// Falling off the end waits for the tasks, and any other way out cancels them first. Whatever a task's panic does comes out here.
		if f.late != "" {
			w("switch (sl_scope_end_within(%s, %s, %dLL, %s)) {{ case SL_SCOPE_LATE: %s break; case SL_SCOPE_TASK_PANICKED: %s break; default: break; }}", f.scope, early ? "true" : "false", FIXTURE_SCOPE_END_NS, c_string(gf.emitting.f.name), f.late, f.panicked)
		} else {
			w("sl_scope_end(%s, %s);", f.scope, early ? "true" : "false")
		}
		if !early do emit_unwind_check()
	}
	write_releases(f.locals[:])
}

@(private = "file")
pop_frame :: proc() {
	index := len(gf.fc.frames) - 1
	emit_release_frame(&gf.fc.frames[index], index, false)
	discard_frame()
}

@(private = "file")
discard_frame :: proc() {
	// Early exits and deferred expressions can still see the live frame.
	// Only after the ordinary exit is its storage free to use again.
	f := pop(&gf.fc.frames)
	if cap(f.temps) != 0 {
		clear(&f.temps)
		append(&g.free_locals, f.temps)
	}
	if cap(f.locals) != 0 {
		clear(&f.locals)
		append(&g.free_locals, f.locals)
	}
}

// Before leaving early: releases everything in scope, or for a `break` or `continue` only as far as the loop. Unlike `pop_frame`, it keeps the
// frames, since code after the exit still needs them.
@(private = "file")
emit_unwind_all :: proc(down_to := 0) {
	for i := len(gf.fc.frames) - 1; i >= down_to; i -= 1 {
		if g.no_text && len(gf.fc.frames[i].defers) == 0 do continue
		emit_release_frame(&gf.fc.frames[i], i)
	}
}

// Tasks unwind by returning: a panic or a cancel sets a flag, and everything that can fail is followed by this. It's the same way
// out as `try`, so it releases what `try` would. Programs that don't reach tasks don't get these.
@(private = "file")
emit_unwind_check :: proc() {
	if !g.tasks do return
	// A debug build's check calls a function: see `sl_unwound` in tasks.h. An optimised build reads the flag in the branch, which gets the hint.
	if !g.no_text do strings.write_string(&gf.fc.b, positions_apart ? "if (sl_unwound()) {\n" : "if (SL_UNLIKELY(sl_unwinding)) {\n")
	emit_unwind_out()
	if !g.no_text do strings.write_string(&gf.fc.b, "}\n")
}

@(private = "file")
emit_unwind_out :: proc() {
	emit_unwind_all()
	if gf.fc.returning != "" do w("%s", gf.fc.returning)
	if gf.fc.in_test {
		w("return false;")
	} else {
		write_zero_return(ctype(gf.fc.ret))
	}
}

// A check of the generator's own, such as `xs[i]`'s, or one of sloppy.h's `_FAILS` macros, with what comes after a panic in the branch that failed.
// Arithmetic and indexing never wait, so a task can only have started to stop there, and a check that passes is followed by nothing: not a read of
// `sl_unwinding`, nor in a program without tasks a call that clang has to take as returning, which made it read the length of a list again each time
// round and kept a loop from being worked out. There a failed check ends the program, as only tasks.c sets `sl_panic_soft_hook`, and `catchPanic`
// brings that in, as every test program does. With tasks the panic returns, and the task's way out is here.
@(private = "file")
emit_failed_check :: proc(failed, call: string) {
	if !g.tasks {
		w(positions_apart ? "if (%s) {{ %s%s__builtin_unreachable(); }}" : "if (SL_UNLIKELY(%s)) {{ %s%s__builtin_unreachable(); }}", failed, call, call != "" ? " " : "")
		return
	}
	w(positions_apart ? "if (%s) {{" : "if (SL_UNLIKELY(%s)) {{", failed)
	if call != "" do w("%s", call)
	emit_unwind_out()
	w("}}")
}

// What follows a failed check's call in a built-in's C, for the same reason: without tasks it never returns.
@(private = "file")
never_back :: proc() -> string {
	return g.tasks ? "" : " __builtin_unreachable();"
}

@(private = "file")
flush_temps :: proc() {
	f := top_frame()
	write_releases(f.temps[:])
	clear(&f.temps)
}

// Registers a value that has to be released unless something takes it.
@(private = "file")
pend :: proc(name: string, ct: ^C_Type) {
	if discard_temps() do return
	if ct.rc do append(&top_frame().temps, Local{name, ct})
}

@(private = "file")
write_call_release :: proc(local: Local) {
	write_release(local)
}

// Releases a value now if it's pending. One that isn't is a place that's only being read, or something immortal.
@(private = "file")
release_pending :: proc(name: string, batch: ^Lab_Call_Releases = nil) {
	if discard_temps() do return
	// What a failed assert would show is kept to the end of the statement, rather than released when the call it was lent to returns.
	if gf.fc.parts != nil {
		for part in gf.fc.parts do if part.value == name do return
	}
	for fi := len(gf.fc.frames) - 1; fi >= 0; fi -= 1 {
		temps := &gf.fc.frames[fi].temps
		for i := len(temps) - 1; i >= 0; i -= 1 {
			if temps[i].name == name {
				local := temps[i]
				// Only read ahead across drops for plain temporary pointers,
				// never a field or boxed place a previous drop could change.
				if batch != nil && local.ct.heap && local.ct.rc && local.ct.drop == "" &&
				   strings.has_prefix(name, "sl_t") && len(strings.trim_right(name, "0123456789")) == 4 {
					if len(batch) == cap(batch) do write_call_release(pop_front(batch))
					append(batch, local)
				} else {
					if batch != nil {
						for item in batch^ do write_call_release(item)
						clear(batch)
					}
					write_call_release(local)
				}
				ordered_remove(temps, i)
				return
			}
		}
	}
}

// Takes a temporary of this statement's for an operation that lets go of it itself, and says if it did. Not in an assert, which keeps what it
// would show, and not from an outer frame, as the operation may not run.
@(private = "file")
take_operand :: proc(name: string) -> bool {
	if gf.fc.parts != nil || len(gf.fc.frames) == 0 do return false
	temps := &gf.fc.frames[len(gf.fc.frames) - 1].temps
	for i := len(temps) - 1; i >= 0; i -= 1 {
		if temps[i].name == name {
			ordered_remove(temps, i)
			return true
		}
	}
	return false
}

// Takes over a pending value: whoever calls this now owns it.
@(private = "file")
take :: proc(name: string) -> string {
	if discard_temps() do return name
	for fi := len(gf.fc.frames) - 1; fi >= 0; fi -= 1 {
		temps := &gf.fc.frames[fi].temps
		for i := len(temps) - 1; i >= 0; i -= 1 {
			if temps[i].name == name {
				ordered_remove(temps, i)
				return name
			}
		}
	}
	return name
}

@(private = "file")
new_temp :: proc(ct: ^C_Type, init: string) -> string {
	if discard_temps() do return "temp"
	name := local_name("t")
	write_init(ct.name, name, init)
	pend(name, ct)
	return name
}

// Whether a function is one someone wrote, in a build for a debugger, so its C says where it's from. Generated code around it has no
// debugging information (see `mark_helpers`), so a debugger steps over it and stops only on lines someone can read.
@(private = "file")
is_user_fn :: proc(f: ^Fn_Info) -> bool {
	return debug_lines && f.decl.body != nil && !f.decl.is_generated && f.decl.written_at == nil && (lines_in_libraries || f.library == "" && (f.pkg == nil || f.pkg.lib == nil))
}

// The file a position is in, as C, by its whole path, since an object is kept by its text and can be linked from another directory.
@(private = "file")
debug_path :: proc(pos: Pos) -> string {
	@(static) paths: map[string]string
	path := path_at(gf.file, pos.offset)
	if whole, ok := paths[path]; ok do return whole
	whole := path
	if !filepath.is_abs(whole) {
		cwd, _ := os.get_working_directory(context.allocator)
		whole, _ = filepath.clean(tprintf("%s/%s", cwd, whole), context.allocator)
	}
	paths[strings.clone(path)] = strings.clone(c_string(whole))
	return paths[path]
}

@(private = "file")
line_directive :: proc(pos: Pos) -> string {
	return tprintf("#line %d %s\n", pos.line, debug_path(pos))
}

// Written after a function someone wrote, so nothing after it is taken for one of its lines.
@(private = "file")
LINE_RESET :: "#line 1 \"sloppy-generated\"\n"

// Says that the C from here on is from this line, which is where a debugger stops and what it steps by.
@(private = "file")
mark_line :: proc(pos: Pos) {
	fc := gf.fc
	if fc == nil || !fc.debug || g.no_text || pos.line <= 0 do return
	path := debug_path(pos)
	if int(pos.line) == fc.line && path == fc.line_file do return
	if path == fc.line_file do sbprintf(&fc.b, "#line %d\n", pos.line)
	else do sbprintf(&fc.b, "#line %d %s\n", pos.line, path)
	fc.line, fc.line_file = int(pos.line), path
}

// A function's definition, from its body. In a build for a debugger, one someone wrote starts by saying where it is, and all the C
// between two `#line`s goes on one line, since each line of C after a `#line` would count as the next line of the source.
@(private = "file")
write_function :: proc(signature: string, ctx: ^Fn_Ctx, pos: Pos) {
	if g.no_text do return
	body := strings.to_string(ctx.b)
	if test_cover {
		// Its own coverage byte, by its name, so it's the same whatever else there is, and an edit elsewhere leaves its C unchanged.
		name := signature[:strings.index_byte(signature, '(')]
		name = name[strings.last_index_any(name, " *") + 1:]
		slot := cover_slot(name)
		if test_since {
			// Its report says which functions ran, so each has a byte to itself, the next free one after its own. Which one may then change with
			// an edit elsewhere, and a test's record still holds, as each byte's hash says which function has it.
			for tries := 0; tries < COVER_SLOTS; tries += 1 {
				owner, taken := g.cover_taken[slot]
				if !taken || owner == name do break
				slot = slot % (COVER_SLOTS - 1) + 1
			}
			g.cover_taken[slot] = strings.clone(name)
			if ctx.shown != "" do cover_places[strings.clone(name)] = {path_at(gf.file, pos.offset), int(pos.line), ctx.shown}
			if ctx.since_part do since_parts[strings.clone(name)] = true
		}
		cover_functions[strings.clone(name)] = slot
		body = tprintf("sl_cover[%d] = 1;\n%s", slot, body)
	}
	if !ctx.debug {
		sbprintf(&g.funcs, "%s {{\n%s}}\n\n", signature, body)
		return
	}
	signature := signature
	signature, body = name_locals(ctx, signature, body)
	sbprintf(&g.funcs, "%s%s {{ ", line_directive(pos), signature)
	for line in strings.split_lines_iterator(&body) {
		directive := strings.has_prefix(line, "#line ")
		if directive do strings.write_byte(&g.funcs, '\n')
		strings.write_string(&g.funcs, line)
		strings.write_byte(&g.funcs, directive ? '\n' : ' ')
	}
	sbprintf(&g.funcs, "}}\n%s\n", LINE_RESET)
}

@(private = "file")
note_local :: proc(c_name: string, b: ^Binding, value: string) {
	if !gf.fc.debug || g.no_text do return
	param := len(value) >= 5 && strings.has_prefix(value, "sl_a") ? value : ""
	for ch in param[min(4, len(param)):] do if ch < '0' || ch > '9' do param = ""
	append(&gf.fc.named, Named_Local{c_name, b.name, param})
}

// The number of a local the generator named, as `7` of `sl_v7`.
@(private = "file")
local_number :: proc(c_name: string) -> string {
	digits := len(c_name)
	for digits > 0 && c_name[digits - 1] >= '0' && c_name[digits - 1] <= '9' do digits -= 1
	return c_name[digits:]
}

// Source names a local can't keep in C, whatever else is in the function: C's keywords, and what a system header defines as something else.
@(private = "file")
C_TAKEN :: []string{
	"auto", "break", "case", "char", "const", "continue", "default", "do", "double", "else", "enum", "extern", "float", "for", "goto", "if", "inline", "int", "long",
	"register", "restrict", "return", "short", "signed", "sizeof", "static", "struct", "switch", "typedef", "union", "unsigned", "void", "volatile", "while", "asm",
	"typeof", "bool", "true", "false", "unix", "linux", "errno", "stdin", "stdout", "stderr", "environ", "complex", "imaginary", "noreturn", "alignas", "alignof",
	"i386", "main", "env", "self",
}

// For a debugger: a function's locals under their source names, where C and the rest of the function allow it, with its temporaries hidden.
// A local keeps its name if nothing else in the function's C has it and no other local in scope does; otherwise it's `name_7`. A parameter's
// copy becomes the parameter. Names the generator made up (`sl_t12`, `sl_i5`) are marked as nothing a debugger should show.
@(private = "file")
name_locals :: proc(ctx: ^Fn_Ctx, signature, body: string) -> (string, string) {
	body := body
	is_start :: #force_inline proc(ch: u8) -> bool {return ch == '_' || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')}
	is_part :: #force_inline proc(ch: u8) -> bool {return ch == '_' || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9')}
	// Where what's at `i` ends, if it's a string, a character, a comment or a `#line`, which hold no names.
	skipped :: proc(text: string, i: int) -> int {
		ch := text[i]
		switch {
		case ch == '"' || ch == '\'':
			j := i + 1
			for j < len(text) && text[j] != ch {
				if text[j] == '\\' do j += 1
				j += 1
			}
			return min(j + 1, len(text))
		case ch == '/' && i + 1 < len(text) && text[i + 1] == '*':
			end := strings.index(text[i + 2:], "*/")
			return end < 0 ? len(text) : i + 2 + end + 2
		case ch == '#' && (i == 0 || text[i - 1] == '\n'):
			end := strings.index_byte(text[i:], '\n')
			return end < 0 ? len(text) : i + end
		}
		return i
	}
	Names :: struct {

		used:    map[string]int, // how often each candidate name occurs in the function's C as generated
		final:   map[string]string, // what each C name is written as
		sources: map[string]Named_Local,
		visible: map[string]bool, // the names given that are still in scope
		scopes:  [dynamic][dynamic]string,
		hidden:  map[string]bool,
	}
	names := Names {

		used    = make(map[string]int, allocator = context.temp_allocator),
		final   = make(map[string]string, allocator = context.temp_allocator),
		sources = make(map[string]Named_Local, allocator = context.temp_allocator),
		visible = make(map[string]bool, allocator = context.temp_allocator),
		hidden  = make(map[string]bool, allocator = context.temp_allocator),
	}
	// The candidate names, counted in one pass over the function's C. Most words are ruled out by their first letter and length, which is cheaper
	// than a lookup.
	might: [128]u32
	for local in ctx.named {
		names.sources[local.c] = local
		for name in ([]string{local.source, local.param, local.source == "" ? "" : aprintf("%s_%s", local.source, local_number(local.c))}) {
			if name == "" do continue
			names.used[name] = 0
			might[name[0] & 127] |= 1 << uint(min(len(name), 31))
		}
	}
	for i := 0; i < len(body); {
		ch := body[i]
		if ch == '"' || ch == '\'' || ch == '/' || ch == '#' {
			if end := skipped(body, i); end > i {
				i = end
				continue
			}
		}
		if !is_start(ch) {
			i += 1
			for i < len(body) && is_part(body[i]) && !is_start(body[i]) do i += 1
			continue
		}
		from := i
		for i < len(body) && is_part(body[i]) do i += 1
		if might[ch & 127] & (1 << uint(min(i - from, 31))) == 0 do continue
		if count, ok := &names.used[body[from:i]]; ok do count^ += 1
	}
	uses :: proc(names: ^Names, name: string) -> int {return names.used[name]}

	name_for :: proc(names: ^Names, local: Named_Local) -> string {
		source := local.source
		if source == "" || !((source[0] >= 'a' && source[0] <= 'z') || (source[0] >= 'A' && source[0] <= 'Z')) do return ""
		plain := source[0] >= 'a' && source[0] <= 'z' && !slice.contains(C_TAKEN, source)
		for ch in transmute([]u8)source {
			if !((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_') do return ""
			if ch == '_' do plain = false
		}
		if plain && !(source in names.visible) && uses(names, source) == 0 do return source
		suffixed := aprintf("%s_%s", source, local_number(local.c))
		if suffixed in names.visible || uses(names, suffixed) != 0 do return ""
		return suffixed
	}

	// A parameter that's only copied into its local is that local.
	for local in ctx.named {
		if local.param == "" || uses(&names, local.param) != 1 do continue
		copy := tprintf(" %s = %s;\n", local.c, local.param)
		at := strings.index(body, copy)
		if at < 0 do continue
		name := name_for(&names, local)
		if name == "" do continue
		start := strings.last_index_byte(body[:at], '\n') + 1
		body = strings.concatenate({body[:start], body[at + len(copy):]}, context.temp_allocator)
		names.final[local.c], names.final[local.param] = name, name
		names.visible[name] = true
	}

	// Copies the text in runs, except for the names that change and what's added after a temporary's.
	rewrite :: proc(names: ^Names, text: string) -> string {
		b := strings.builder_make()
		written := 0 // how much of `text` has been written
		last_word := ""
		last: u8 = ';' // the last thing that isn't a space, and the one before it
		before: u8 = ';'
		append(&names.scopes, make([dynamic]string, context.temp_allocator))
		for i := 0; i < len(text); {
			ch := text[i]
			if ch == '"' || ch == '\'' || ch == '/' || ch == '#' {
				if end := skipped(text, i); end > i {
					before, last, last_word = last, '"', ""
					i = end
					continue
				}
			}
			if !is_start(ch) {
				i += 1
				if ch == ' ' || ch == '\n' || ch == '\t' do continue
				if ch == '{' do append(&names.scopes, make([dynamic]string, context.temp_allocator))
				if ch == '}' && len(names.scopes) > 1 do for name in pop(&names.scopes) do delete_key(&names.visible, name)
				before, last = last, ch
				if !is_part(ch) do last_word = ""
				for i < len(text) && is_part(text[i]) && !is_start(text[i]) do i += 1 // a number, so what's after it isn't taken for a name
				continue
			}
			from := i
			for i < len(text) && is_part(text[i]) do i += 1
			word := text[from:i]
			member := last == '.' || (last == '>' && before == '-')
			// `T *t12` or `T * *t12`, a pointer declared, as against `= *p12`, one read through: the `*` comes after a name or another `*`.
			pointer_declared := last == '*' && (before == 'a' || before == '*')
			previous := last_word
			before, last, last_word = last, 'a', word
			// Every name the generator gives a local ends in a number, so nothing else is looked up.
			if member || word[len(word) - 1] < '0' || word[len(word) - 1] > '9' do continue
			if final, ok := names.final[word]; ok {
				strings.write_string(&b, text[written:from])
				strings.write_string(&b, final)
				written = i
				continue
			}
			if local, ok := names.sources[word]; ok {
				name := name_for(names, local)
				if name == "" do name = word
				names.final[word] = name
				names.visible[name] = true
				append(&names.scopes[len(names.scopes) - 1], name)
				strings.write_string(&b, text[written:from])
				strings.write_string(&b, name)
				written = i
				continue
			}
			// A temporary, where it's declared: `T t12 = ...;` or `T t12;`.
			digits := 0
			for digits < len(word) && word[len(word) - 1 - digits] >= '0' && word[len(word) - 1 - digits] <= '9' do digits += 1
			prefix := strings.trim_prefix(word[:len(word) - digits], "sl_")
			if word in names.hidden || digits == 0 || !strings.has_prefix(word, "sl_") || !slice.contains([]string{"t", "it", "i", "r", "b", "u", "n", "m", "p", "h", "e"}, prefix) do continue
			names.hidden[word] = true // only where first seen, which is where it's declared
			declares := (previous != "" && previous != "return" && previous != "goto" && previous != "else" && previous != "case" && previous != "sizeof") || pointer_declared
			next := i
			for next < len(text) && text[next] == ' ' do next += 1
			if declares && next < len(text) && (text[next] == ';' || (text[next] == '=' && (next + 1 >= len(text) || text[next + 1] != '='))) {
				strings.write_string(&b, text[written:i])
				strings.write_string(&b, " __attribute__((nodebug))")
				written = i
			}
		}
		strings.write_string(&b, text[written:])
		pop(&names.scopes)
		return strings.to_string(b)
	}
	new_body := rewrite(&names, body)
	return rewrite(&names, signature), new_body
}

@(private = "file")
GDB_SCRIPT :: #load("../runtime/sloppy_gdb.py", string)

// What gdb runs when it loads the program, so it shows values as the language writes them with nothing installed. gdb looks in a section
// called `.debug_gdb_scripts`, where a 4 is followed by a name on a line and then Python: the script every program gets, then this program's
// types and functions. It's inside the program, not a file beside it, so it's still there when the program is copied to another machine.
@(private = "file")
write_debug_script :: proc(out: ^strings.Builder) {
	script := strings.concatenate({"\x04sloppy-gdb.py\n", GDB_SCRIPT, "\nsloppy_load({\n", strings.to_string(g.debug_types), "}, {\n", strings.to_string(g.debug_functions), "})\n"}, context.temp_allocator)
	sbprintf(out, "__attribute__((section(\".debug_gdb_scripts\"), used, nodebug)) const char sl_gdb_script[] = %s;\n\n", c_string(script))
}

// Marks the functions nobody wrote as having nothing for a debugger: every definition that doesn't come right after a `#line`. `cuts`
// are offsets in the text, which shift by what's added before them.
@(private = "file")
mark_helpers :: proc(text: string, cuts: []Cut) -> string {
	ATTRIBUTE :: "__attribute__((nodebug)) "
	b := strings.builder_make()
	cut, added := 0, 0
	after_line := false
	for at := 0; at < len(text); {
		end := strings.index_byte(text[at:], '\n')
		end = end < 0 ? len(text) : at + end + 1
		line := text[at:end]
		for cut < len(cuts) && cuts[cut].end <= at {
			cuts[cut].end += added
			cut += 1
		}
		// After `static`, which is what split_c looks for at the start of a line.
		if !after_line && is_definition_start(line) {
			static := strings.has_prefix(line, "static ") ? len("static ") : 0
			strings.write_string(&b, line[:static])
			strings.write_string(&b, ATTRIBUTE)
			added += len(ATTRIBUTE)
			line = line[static:]
		}
		strings.write_string(&b, line)
		after_line = strings.has_prefix(line, "#line ")
		at = end
	}
	for ; cut < len(cuts); cut += 1 do cuts[cut].end += added
	return strings.to_string(b)
}

// Whether a line of generated C starts a function: `static T name(...) {`, or `main`. Data has an `=` before any parenthesis.
@(private = "file")
is_definition_start :: proc(line: string) -> bool {
	if !strings.has_prefix(line, "static ") && !strings.has_prefix(line, "int main(") do return false
	if !strings.has_suffix(line, "{\n") do return false
	paren := strings.index_byte(line, '(')
	return paren >= 0 && !strings.contains(line[:paren], "=")
}

@(private = "file")
zero_literal :: proc(ct: ^C_Type) -> string {
	if ct.zero == "{0}" do return tprintf("(%s){{0}}", ct.name)
	return ct.zero
}

// A `match` of a local whose arms before a `_` no value can take (`asks_for_no_type`) is that arm, so `match found { known: http.HttpError => ...,
// _ => ... }` is the C of what's after the `_`, as it was before there was anything to ask.
@(private = "file")
settled_arm :: proc(v: Match_Expr) -> ^Expr {
	// A local only: reading a top-level `let` is what makes it, so it's read as it would be.
	if _, named := v.subject.v.(Ident); !named do return nil
	if _, is_local := v.subject.res.(Res_Local); !is_local do return nil
	t := canon(mono(v.subject.type))
	skipped := false
	for arm in v.arms {
		if arm.guard == nil && asks_for_no_type(arm.pattern, t) {
			if lab_enabled && !g.no_text do gf.fc.lab_misses[arm.pattern] = true
			skipped = true
			continue
		}
		if _, wild := arm.pattern.v.(Pat_Wild); wild && arm.guard == nil && skipped do return arm.body
		return nil
	}
	return nil
}

// Applies a conversion, if one's needed, to a pending value.
@(private = "file")
convert :: proc(value: string, from, to: ^Type) -> string {
	f := conversion(from, to)
	if f == "" do return value
	take(value)
	return new_temp(ctype(to), tprintf("%s(%s)", f, value))
}

// The function that calls `f` with `given` on a value of `iface`, as C, first asked for by the call `e`: `params` and `ret` are what the call
// passes and gets.
@(private = "file")
dispatch :: proc(e: ^Expr, iface: ^Type, f: ^Fn_Info, given, params: []^Type, ret: ^Type) -> string {
	b := strings.builder_make(context.temp_allocator)
	sbprintf(&b, "%s.%s", type_key(iface), f.name)
	// A variant isn't its union here, as the method a value turns out to have may tell them apart: `both<Shape.Circle>` is another call.
	for t in given do sbprintf(&b, ",%s", key_telling_variants(t))
	key := strings.to_string(b)
	d, made := g.dispatch_of[key]
	if !made {
		d = new(Dispatch)
		d.name = aprintf("dyn_%d", stable_id(tprintf("dyn %s", key)))
		d.iface, d.method, d.given, d.params, d.ret = iface, f.name, slice.clone(given), slice.clone(params), ret
		d.at, d.file, d.by = e, gf.file, gf.emitting
		g.dispatch_of[strings.clone(key)] = d
		append(&g.dispatches, d)
		sbprintf(&g.protos, "static void %s_made(void);\n%s;\n", d.name, dispatch_signature(d))
	}
	if c.started_lets > 0 do needs(d.name)
	return d.name
}

// The function that gives, for a table of `held`, the table for `iface` of the same type, or 0 if that type doesn't say `iface`: how a `match` asks
// a value held as one interface whether it's another, as `found: format.SaysWhere` is asked `both: http.HttpError`. Only the program's tables know
// which types a value of `held` can be, so it's a `dispatch` with a case for each that says both, as `held_name_dispatch` is. A program with no such type
// has none, so it's a macro that's 0, and a build has nothing of the arm.
@(private = "file")
held_as :: proc(held, iface: ^Type) -> string {
	key := tprintf("as %s %s", type_key(held), type_key(iface))
	d, made := g.dispatch_of[key]
	if !made {
		d = new(Dispatch)
		d.name = aprintf("dyn_%d", stable_id(tprintf("dyn %s", key)))
		d.iface, d.method, d.asks = held, "as", iface
		d.at, d.file, d.by = gf.at, gf.file, gf.emitting
		g.dispatch_of[strings.clone(key)] = d
		append(&g.dispatches, d) // declared once it's known whether it has cases: see `write_dispatches`
	}
	if c.started_lets > 0 do needs(d.name)
	return d.name
}

// `held_name_dispatch`'s case for one table: what's in the box is read, not taken, and named as `nameOfValue` names a value of its type.
@(private = "file")
name_case :: proc(table: Table_Made) -> string {
	t := canon(table.concrete)
	ct := ctype(t)
	b := strings.builder_make(context.temp_allocator)
	sbprintf(&b, "  if (vt == %s) {{\n    SlString *out = NULL;\n", table.name)
	value := ct.heap ? tprintf("((%s)self)", ct.name) : tprintf("((%s *)self)->v", held_box(ct))
	value_named(&b, t, value, "    ")
	strings.write_string(&b, "    return out;\n  }\n")
	return strings.clone(strings.to_string(b))
}

// `held_show`'s case for one table: what's in the box is read, not taken, and shown as `debug` shows a value of its type.
@(private = "file")
show_case :: proc(table: Table_Made, with_limits: bool) -> string {
	t := canon(table.concrete)
	ct := ctype(t)
	value := ct.heap ? tprintf("(%s)self", ct.name) : tprintf("((%s *)self)->v", held_box(ct))
	top, inside: string
	if with_limits {
		top, inside = cut_top(t, "a"), cut_call(t, "a")
	} else {
		top, inside = interpolate_call(t, "b", "a", inside = true), show_call(t, "b", "a")
	}
	if top == inside do return aprintf("  if (vt == %s) {{\n    %s a = %s;\n    %s\n    return;\n  }}\n", table.name, ct.name, value, inside)
	return aprintf("  if (vt == %s) {{\n    %s a = %s;\n    if (top) {{\n      %s\n    }} else {{\n      %s\n    }}\n    return;\n  }}\n", table.name, ct.name, value, top, inside)
}

// C that sets `out` to the name of the type `value` is, as `nameOf` writes it: what a value of an interface holds, a declared union's value's
// variant after its union, as `Told.Missing`, and a union of types' member, as that's named. An optional is its type, as it's written `int?`.
@(private = "file")
value_named :: proc(b: ^strings.Builder, t: ^Type, value, indent: string) {
	t := canon(t)
	if t.kind == .Set {
		sbprintf(b, "%sswitch (%s.tag) {{\n", indent, value)
		for m, i in type_members(t) {
			sbprintf(b, "%scase %d:\n", indent, i)
			value_named(b, m, tprintf("%s.as.sl_m%d", value, i), tprintf("%s  ", indent))
			sbprintf(b, "%s  break;\n", indent)
		}
		sbprintf(b, "%s}}\n", indent)
		return
	}
	if (t.kind == .Named || t.kind == .Variant) && t.info != option_info && (is_by_value_union(t.info) || t.info.kind == .Union) {
		// A set member's type is absent from the builtin's C body.
		// Following its pointer to the tag needs more than a forward.
		if !is_by_value_union(t.info) do reach_type(t)
		whole := named_type(t.info, t.args)
		access := is_by_value_union(t.info) ? "." : "->"
		sbprintf(b, "%sswitch (%s%stag) {{\n", indent, value, access)
		for variant, i in t.info.variants do sbprintf(b, "%scase %d: out = %s; break;\n", indent, i, string_literal(tprintf("%s.%s", described_name(whole), variant.name)))
		sbprintf(b, "%s}}\n", indent)
		return
	}
	if t.kind == .Named && t.info.kind == .Interface && !is_bound_only(t.info) {
		named := held_name_dispatch(t)
		sbprintf(b, "%s%s_made();\n%sout = %s(%s.self, %s.vt);\n", indent, named, indent, named, value, value)
		return
	}
	sbprintf(b, "%sout = %s;\n", indent, string_literal(described_name(t)))
}

// Gives each `dispatch` a case for each table of its interface made since it last looked. Whether there were any, as their thunks can ask for
// more to be generated.
@(private = "file")
cover_dispatches :: proc() -> bool {
	added := false
	saved_at, saved_file, saved_emitting := gf.at, gf.file, gf.emitting
	defer gf.at, gf.file, gf.emitting = saved_at, saved_file, saved_emitting
	gf.emitting = nil
	for i := 0; i < len(g.dispatches); i += 1 {
		d := g.dispatches[i]
		saved_node := enter_node(d.name)
		// A thunk can convert what it returns, which can make another table.
		for d.covered < len(g.tables_of[type_key(d.iface)]) {
			table := g.tables_of[type_key(d.iface)][d.covered]
			d.covered += 1
			// What's made for a table is asked for where the type became a value of the interface, as its table's own thunks are, unless it's
			// the call's types that grew, as `h.next((b, b))` makes them do.
			gf.at, gf.file, gf.emitting = table.at, table.file, table.by
			if d.asks != nil {
				if !implements_here(table.concrete, d.asks) do continue
				if c.started_lets > 0 do needs(table.name)
				other := vtable(table.concrete, d.asks)
				append(&d.cases, aprintf("  if (vt == %s) return %s;\n", table.name, other))
				append(&d.asked, [2]string{table.name, strings.clone(other)})
				added = true
				continue
			}
			if d.names {
				if c.started_lets > 0 do needs(table.name)
				append(&d.cases, name_case(table))
				append(&d.held, Lab_Con_Held{table.name, table.concrete})
				added = true
				continue
			}
			if d.shows != .None {
				if c.started_lets > 0 do needs(table.name)
				append(&d.cases, show_case(table, d.shows == .Cut))
				append(&d.held, Lab_Con_Held{table.name, table.concrete})
				added = true
				continue
			}
			for t in d.given do if type_size(t) > MAX_TYPE_SIZE / 2 || type_nesting(t, 0) > MAX_TYPE_NESTING / 2 do gf.at, gf.file, gf.emitting = d.at, d.file, d.by
			thunk := method_thunk(table.concrete, table.iface, d.method, d.given)
			if c.started_lets > 0 do needs(table.name)
			args := strings.builder_make(context.temp_allocator)
			for _, j in d.params do sbprintf(&args, ", sl_a%d", j)
			append(&d.cases, aprintf("  if (vt == %s) return %s(self%s);\n", table.name, thunk, strings.to_string(args)))
			append(&d.calls, Lab_Con_Case{table.name, thunk})
			added = true
		}
		gf.node = saved_node
	}
	return added
}

// Each `dispatch`, once it has all its cases. A table that isn't one of them can't be there, as a value's table is made with the value.
//
// Each call asks `_made` first, before it works out what it passes. That's nothing when the interface has tables. With none, nothing was made a
// value of it, so no value of it exists and the call can't be reached. An optimised build is told so, with `__builtin_unreachable()`, so the
// branch the call is in goes, with what it would work out for it: the `Some` of an optional that's always `None`, as a collector a program
// never has. A debug build says so and stops, should that be wrong. Neither is `inline`, as a file of its own leaves out `static`, and C's
// `inline` alone makes no function to link to.
@(private = "file")
write_dispatches :: proc() {
	for d in g.dispatches {
		if d.written do continue
		d.written = true
		g.reached_from = len(g.reached)
		for t in d.params do reach_type(t)
		if d.asks != nil {
			// With no type that says both, it's 0 where it's asked, and there's no function: a program that never has such a type has nothing of
			// the arm in a build, and its functions are the ones it had before anything asked.
			if len(d.cases) == 0 {
				sbprintf(&g.protos, "#define %s(vt) 0\n", d.name)
				continue
			}
			// A value that's none of these types isn't the other interface: no case is no type, and not a call that can't happen.
			sbprintf(&g.protos, "%s;\n", dispatch_signature(d))
			start := strings.builder_len(g.funcs)
			sbprintf(&g.funcs, "%s {{\n", dispatch_signature(d))
			for line in d.cases do strings.write_string(&g.funcs, line)
			strings.write_string(&g.funcs, "  (void)vt;\n  return 0;\n}\n\n")
			if made := lab_con_held_as(&g, d.name, d.asked[:]); made != nil {
				lab_con_cut(start, d.name, made)
				continue
			}
			append(&g.cuts, Cut{reached = {g.reached_from, len(g.reached)}, end = strings.builder_len(g.funcs), name = d.name})
			continue
		}
		reach_type(d.ret)
		// What `show_case` reads out of each box.
		if d.shows != .None do for table in g.tables_of[type_key(d.iface)][:d.covered] do reach_type(table.concrete)
		if len(d.cases) == 0 {
			start := strings.builder_len(g.funcs)
			why := tprintf("nothing is a `%s` value, so `%s` can't be called on one", type_name(d.iface), d.method)
			sbprintf(&g.funcs, "static void %s_made(void) {{\n#ifdef __OPTIMIZE__\n  __builtin_unreachable();\n#else\n  sl_panic(\"\", %s);\n#endif\n}}\n\n", d.name, c_string(why))
			made := aprintf("%s_made", d.name)
			if memory := lab_con_unmade(&g, made, why); memory != nil do lab_con_cut(start, made, memory)
		} else {
			start := strings.builder_len(g.funcs)
			sbprintf(&g.funcs, "static void %s_made(void) {{}}\n\n", d.name)
			made := aprintf("%s_made", d.name)
			lab_con_cut(start, made, lab_con_nothing(&g, made))
		}
		start := strings.builder_len(g.funcs)
		sbprintf(&g.funcs, "%s {{\n", dispatch_signature(d))
		for line in d.cases do strings.write_string(&g.funcs, line)
		strings.write_string(&g.funcs, d.shows != .None ? "  (void)self; (void)vt; (void)top;\n  abort();\n}\n\n" : "  (void)self; (void)vt;\n  abort();\n}\n\n")
		if d.names {
			if made := lab_con_held_name(&g, d.name, d.held[:]); made != nil {
				lab_con_cut(start, d.name, made)
				continue
			}
		} else if d.shows == .None && len(d.calls) == len(d.cases) && lab_con_wanted(&g) {
			lab_con_cut(start, d.name, lab_con_dispatch(&g, d.name, d.calls[:], ctypes_of(d.params), ctype(d.ret)))
			if n := len(g.cuts); n > 0 && g.cuts[n-1].end == strings.builder_len(g.funcs) do continue
		}
		if d.shows != .None && len(d.held) == len(d.cases) {
			if made := lab_con_held_show(&g, d.name, d.held[:], d.shows == .Cut); made != nil {
				lab_con_cut(start, d.name, made)
				if n := len(g.cuts); n > 0 && g.cuts[n-1].end == strings.builder_len(g.funcs) do continue
			}
		}
		append(&g.cuts, Cut{reached = {g.reached_from, len(g.reached)}, end = strings.builder_len(g.funcs), name = d.name})
	}
}

// A parameter whose default is a constant, as `format: Format? = None` or `checks: List<Check> = []`, is that constant to the C compiler too
// when no call in the program gives it anything else, so what the function does with another value isn't in the program: `json.Value.of(order)`
// has no writer for a format's spelling, and a health route with no checks has nothing that runs them. A call passes the default itself, so
// this is the same value, said where the C compiler can see that it never varies, without having to inline the function into each call: a
// constant, `NAME_givenN`, that's only known once every call has been generated, which is why it's declared after them and before any function.
// A call that passes on a parameter of its own that's folded, as it is, gives this one only if that one is given (`passed_on`), so it holds
// through a function that hands its parameter to another, and a closure that captures one sees the constant too (`unasked_captures`).
// What's folded is what `unasked_default` says is a constant the C compiler can read through.
@(private = "file")
emit_unasked :: proc(inst: ^Instance) {
	// These constants only tell the C compiler what to fold. `left_out` and `note_called_ways` still decide which bodies are reached.
	if g.no_text do return
	f := inst.f
	offset := f.has_self ? 1 : 0
	asked := asked_params(f)
	for arg, i in f.decl.args {
		if i >= 64 || i + offset >= len(inst.params) do continue
		t := inst.params[i + offset]
		value, is_constant := Unasked{}, false
		if arg.default != nil {
			value, is_constant = unasked_default(arg.default, t)
		} else {
			// With no default, every call gives it, and it's folded if the first to be generated passes one on. Any other call is
			// checked against that at the end (`settle_unasked`).
			for p in inst.passed do if p.index == i {
				value, is_constant = p.value, true
				break
			}
		}
		if !is_constant do continue
		// A generic function's `None` is set whatever it does with it, as it always was: what it passes on reaches code that's made for its
		// types, and is only reached from here. The rest is set only where the function asks something of it, as only there can anything
		// go: elsewhere, knowing the value only lets the C compiler make more of what uses it, which moved its inlining both ways, and one
		// that passes it on whole has the function it's passed to set it (`passed_on`).
		generic_none := value.kind == .None && len(inst.from) > 0 && arg.default != nil
		// One a call has already given something isn't, which is most of them, so their C has nothing for it.
		if !generic_none && inst.given & (1 << uint(i)) != 0 do continue
		value.index = i
		if inst.folds == 0 do append(&g.folded, inst)
		inst.folds |= 1 << uint(i)
		append(&inst.is, value)
		if !generic_none && (value.kind == .None || asked & (1 << uint(i)) == 0) do continue
		inst.sets |= 1 << uint(i)
		inst.says |= 1 << uint(i)
		release := value.kind == .Empty && !param_borrowed(f, i + offset) ? release_of(ctype(t), tprintf("sl_a%d", i + offset)) : ""
		if release != "" {
			w("if (!%s_given%d) {{ %s sl_a%d = %s; }}", inst.name, i, release, i + offset, unasked_c(value))
		} else {
			w("if (!%s_given%d) sl_a%d = %s;", inst.name, i, i + offset, unasked_c(value))
		}
	}
}

// The parameters of `f`, by their place among those written, that its body asks something of: see `Asks_Walk`.
@(private = "file")
asked_params :: proc(f: ^Fn_Info) -> u64 {
	if asked, ok := g.asked_of[f]; ok do return asked
	walk := Asks_Walk{of = f.bindings[:]}
	if f.decl.body != nil do asks_block(&walk, f.decl.body)
	g.asked_of[f] = walk.asked
	return walk.asked
}

// A default that's a constant the C compiler can read through, for a parameter of type `t`: `None`, and the two that are objects, whose
// contents a call that leaves them out can't show it, as a `static const` immortal object: `""`, and `[]` for a `List`, with nothing in it and
// nowhere to put anything, so `isEmpty()`, `.length` and a `for` over it are constants too. Nothing writes to an immortal object, or counts
// it: the runtime's slow path for a retain or release, a share and the cycle collector each leave one as it is, and `add` copies what isn't
// unique. `false` and a number are C constants at the call already, which the C compiler carries into a function it inlines, or that's in the
// same file; saying them again inside moved clang's inlining both ways, as `None` did in a function of no type parameters. Text that isn't
// empty is compared with `==`, which a constant doesn't fold. A variant of an enum isn't here, as its object (`unit_object`) isn't `const`;
// nor is a call, as `Map.empty()`, nor a `MutList`, which can be pushed to.
@(private = "file")
unasked_default :: proc(e: ^Expr, t: ^Type) -> (Unasked, bool) {
	held := canon(t)
	#partial switch v in e.v {
	case Ident:
		if v.name == "None" && held.kind == .Named && held.info == option_info do return {kind = .None, text = value_as(e, t), ct = ctype(t)}, true
	case String_Lit:
		if len(v.parts) == 0 && v.segments[0] == "" && held.kind == .Prim && held.prim == .String do return {kind = .Text, ct = ctype(t)}, true
	case List_Lit:
		if len(v.items) == 0 && held.kind == .Named && held.info == list_info do return {kind = .Empty, ct = ctype(t)}, true
	}
	return {}, false
}

// What a parameter is set to, as C.
@(private = "file")
unasked_c :: proc(value: Unasked) -> string {
	#partial switch value.kind {
	case .Text:
		return unasked_object(value.ct, true)
	case .Empty:
		return unasked_object(value.ct, false)
	}
	return value.text
}

// The `static const` object `unasked_default` gives: text, or an empty list of `ct`, once for each.
@(private = "file")
unasked_object :: proc(ct: ^C_Type, is_text: bool) -> string {
	key := is_text ? "text" : tprintf("list %s", ct.name)
	if name, ok := g.unasked_objects[key]; ok do return name
	id := content_id("unasked", key)
	struct_name := strings.trim_suffix(ct.name, " *")
	if is_text {
		sbprintf(&g.protos, "static const SlString unasked_%d = SL_LITERAL(\"\");\n", id)
		lab_const_note(&g, {name = aprintf("unasked_%d", id), kind = .No_Text})
	} else {
		// Its items are itself, as an address no list's items are at, and there's none to read.
		sbprintf(&g.protos, "static const %s unasked_%d = {{%s, .items = (void *)&unasked_%d}};\n", struct_name, id, IMMORTAL_HEADER, id)
		lab_const_note(&g, {name = aprintf("unasked_%d", id), kind = .No_Items, ct = ct})
	}
	name := aprintf("((%s)&unasked_%d)", ct.name, id)
	g.unasked_objects[strings.clone(key)] = name
	return name
}

// What's given, once every call is generated: a parameter passed on from one that's given is given too, as is one passed a constant other than
// its own, or passed one after its first lines were written without folding it.
@(private = "file")
settle_unasked :: proc() {
	for changed := true; changed; {
		changed = false
		for inst in g.folded {
			for p in inst.passed {
				bit := u64(1) << uint(p.index)
				if inst.given & bit != 0 do continue
				same := false
				if inst.folds & bit != 0 do for known in inst.is do if known.index == p.index do same = known.kind == p.value.kind && known.text == p.value.text && known.ct == p.value.ct
				if !same || p.from.given & (1 << uint(p.from_index)) != 0 {
					inst.given |= bit
					changed = true
				}
			}
		}
	}
}

// A closure's captures that are parameters of the function it's in that are folded, each as a local of its own that's the constant when the
// parameter isn't given, so what the closure does with another value is gone too when it's made, as `emit_unasked` does for the function.
@(private = "file")
unasked_captures :: proc(ctx: ^Fn_Ctx, captures: []^Binding, body: ^Expr) {
	if gf.emitting == nil || gf.emitting.folds == 0 do return
	walk := Asks_Walk{of = captures}
	asks_expr(&walk, body, false)
	for b, i in captures {
		if b.boxed || i >= 64 || walk.asked & (1 << uint(i)) == 0 do continue
		index, value, ok := folded_binding(b)
		if !ok || value.kind == .None do continue
		gf.emitting.says |= 1 << uint(index)
		local := local_name("v")
		sbprintf(&ctx.b, "%s %s = env->sl_c%d;\nif (!%s_given%d) %s = %s;\n", ctype(mono(b.type)).name, local, i, gf.emitting.name, index, local, unasked_c(value))
		ctx.names[b] = local
	}
}

// `let f = format else { ... }` on a parameter `emit_unasked` folds says so in its test, as `!NAME_givenN || `: when no call gives it, the
// test is a constant the C compiler sees through even at `-O0`, which then leaves out the rest of the function and what only it calls.
// Without this a debug build had `json.Value.of`'s writer for a format's spelling, and its reading back, for each type, in a program that
// never gives a format.
@(private = "file")
unasked_guard :: proc(value: ^Expr) -> string {
	inst := gf.emitting
	if inst == nil || inst.folds == 0 || gf.fc == nil || gf.fc.fn_info != inst.f do return ""
	if _, is_name := value.v.(Ident); !is_name do return ""
	local, is_local := value.res.(Res_Local)
	if !is_local do return ""
	for b, i in inst.f.bindings {
		if b == local.binding && i < 64 && inst.sets & (1 << uint(i)) != 0 {
			inst.says |= 1 << uint(i)
			return tprintf("!%s_given%d || ", inst.name, i)
		}
	}
	return ""
}

@(private = "file")
fixture_signature :: proc(inst: ^Instance) -> string {
	sig := instance_prototype(inst, owned = true)
	at := strings.index_byte(sig, '(')
	return tprintf("%s_setup%s", sig[:at], sig[at:])
}

@(private = "file")
ensure_fixture_runtime :: proc() {
	if g.fixture_runtime do return
	g.fixture_runtime = true
	strings.write_string(&g.types, FIXTURE_TYPE)
	strings.write_string(&g.protos, FIXTURE_DECLARATIONS)
	strings.write_string(&g.funcs, FIXTURE_RUNTIME)
	append(&g.cuts, Cut{reached = {g.reached_from, len(g.reached)}, end = strings.builder_len(g.funcs), name = "sl_fixture_runtime"})
}

@(private = "file")
emit_fixture_entry :: proc(inst: ^Instance) {
	ensure_fixture_runtime()
	name := inst.name
	ct := ctype(inst.ret)
	zero := ct.zero == "{0}" ? zero_literal(ct) : ct.zero
	sbprintf(&g.protos, "%s;\nstatic %s %s_value;\nstatic SlFixture %s_state;\n", fixture_signature(inst), ct.name, name, name)
	sbprintf(&g.funcs, "static void %s_drop(void) {{ %s }}\n\n", name, release_of(ct, aprintf("%s_value", name)))
	sbprintf(&g.funcs, "static SlUnit %s_task(SlClosure *self) {{\n  %s result = %s_setup();\n  if (sl_fixture_returned(&%s_state)) {{ %s_value = result; sl_fixture_ready(&%s_state, true); }}\n  return 0;\n}}\n\n", name, ct.name, name, name, name, name)
	sbprintf(&g.funcs, "static SlClosure %s_closure = {{{{{{1, SL_IMMORTAL}}, NULL}, (void *)%s_task}};\n\n", name, name)
	sbprintf(&g.funcs, "%s {{\n  SlFixture *f = &%s_state;\n  if (!f->started) sl_fixture_start(f, %s, &%s_closure, %s_drop);\n  sl_fixture_wait(f);\n  %s value = %s;\n  if (!f->has_value) return value;\n  value = %s_value;\n  %s\n  return value;\n}}\n\n", instance_prototype(inst, owned = true), name, c_string(inst.f.name), name, name, ct.name, zero, name, retain_of(ct, "value"))
}

@(private = "file")
lab_owned_memory :: proc(inst: ^Instance) -> ^Lab_Function {
	if !lab_con_wanted(&g) || about_caller(inst.f) do return nil
	cts := make([]^C_Type, len(inst.params), context.temp_allocator)
	for t, i in inst.params do cts[i] = ctype(t)
	return lab_con_owned(&g, inst, ctype(inst.ret), cts)
}

// What calls through a pointer or a table expects: everything owned. It releases what the function it calls only borrowed.
emit_owned_entry :: proc(inst: ^Instance) {
	if inst.lab_entry != nil && !g.no_text && len(g.lab) != 0 && !about_caller(inst.f) &&
	   len(inst.params) <= LAB_MAX_PARAMS {
		// The prototype already requested every layout. For plain borrowed
		// strings only, split_c can recreate the C entry from that prototype
		// if a surviving caller takes its address. Keep its exact byte count.
		ret := ctype(inst.ret).name
		e := new(Lab_Entry)
		e.adapt, e.result, e.symbol, e.argc = .Owned, ret, inst.lent_name, u8(len(inst.params))
		bytes := len(instance_prototype(inst, owned = true)) + len(" {\n   out = ();\n  return out;\n}\n\n") + len(ret) + len(e.symbol)
		for t, i in inst.params {
			if i > 0 do bytes += len(", ")
			width := len("sl_a") + (i < 10 ? 1 : 2)
			bytes += width
			if param_borrowed(inst.f, i) && t.prim == .String {
				e.releases |= 1 << uint(i)
				bytes += len("  sl_release();\n") + width
			}
		}
		end := strings.builder_len(g.funcs)
		if end > 0 && (len(g.cuts) == 0 || g.cuts[len(g.cuts)-1].end < end) {
			append(&g.cuts, Cut{end = end, name = tprintf("before_%s", inst.name)})
		}
		append(&g.cuts, Cut{end = end, name = tprintf("owned_%s", inst.name), only_function = inst.name, lab_entry = e, memory = lab_owned_memory(inst)})
		g.lab_deferred += bytes
		return
	}
	args := strings.builder_make(context.temp_allocator)
	releases := strings.builder_make(context.temp_allocator)
	for t, i in inst.params {
		if i > 0 do strings.write_string(&args, ", ")
		sbprintf(&args, "sl_a%d", i)
		if param_borrowed(inst.f, i) {
			if rel := release_of(ctype(t), tprintf("sl_a%d", i)); rel != "" do sbprintf(&releases, "  %s\n", rel)
		}
	}
	// Asking for a type can write its helpers, which have to stay, so what's written first isn't part of what's cut out here.
	ret := ctype(inst.ret).name
	signature := instance_prototype(inst, owned = true)
	append(&g.cuts, Cut{reached = {g.reached_from, len(g.reached)}, end = strings.builder_len(g.funcs), name = tprintf("before_%s", inst.name)})
	// In a build for a debugger this is at the function's first line too, so stepping into a call through a pointer passes through here into it.
	body := tprintf("  %s out = %s(%s);\n%s  return out;\n", ret, inst.lent_name, strings.to_string(args), strings.to_string(releases))
	// A function about its caller, reached where no call says where it is, names its own declaration.
	if about_caller(inst.f) do body = tprintf("  sl_where = %s;\n%s", c_string(tprintf("%s:%d", path_at(inst.f.pkg.file, inst.f.decl.pos.offset), inst.f.decl.pos.line)), body)
	if is_user_fn(inst.f) {
		body, _ = strings.replace_all(body, "\n", " ", context.temp_allocator)
		sbprintf(&g.funcs, "%s%s {{%s}}\n%s\n", line_directive(inst.f.decl.pos), signature, body, LINE_RESET)
	} else {
		sbprintf(&g.funcs, "%s {{\n%s}}\n\n", signature, body)
	}
	memory := lab_owned_memory(inst)
	append(&g.cuts, Cut{reached = {g.reached_from, len(g.reached)}, end = strings.builder_len(g.funcs), name = tprintf("owned_%s", inst.name), only_function = inst.name, memory = memory})
}

// Count even an unused entry for file and closure placement, as if the
// splitter had discarded its text. LAB_MAX_PARAMS keeps indices under 100.
lab_entry_size :: proc(e: ^Lab_Entry) -> (body, total: int) {
	body = len("  extern  ();\n  return ();\n") + len(e.result) + 2 * len(e.symbol)
	if len(e.params) == 0 do body += len("void")
	for kind, i in e.params {
		if i > 0 do body += 2 * len(", ")
		body += len(lab_c_type(kind)) + len("sl_a") + (i < 10 ? 1 : 2)
	}
	return body, e.signature_bytes + len(" {\n}\n\n") + body
}

// Calls between lowered functions go directly to lab_<name>. Only the C
// callers need this wrapper. Anything emitted during discovery (including
// helpers for parameter types) must remain independent of that decision.
@(private = "file")
write_lab_entry :: proc(inst: ^Instance, ctx: ^Fn_Ctx) {
	start := strings.builder_len(g.funcs)
	reached := [2]int{g.reached_from, len(g.reached)}
	if start > 0 && (len(g.cuts) == 0 || g.cuts[len(g.cuts)-1].end < start) {
		append(&g.cuts, Cut{reached = reached, end = start, name = aprintf("helpers_%s", inst.name)})
	}
	name := inst.lent_name != "" ? inst.lent_name : inst.name
	cut := Cut{reached = reached, name = inst.name, only_function = name, lab_entry = inst.lab_entry}
	if inst.lab_entry == nil {
		body: ^Lab_Function
		#reverse for &fn in g.lab do if strings.has_prefix(fn.name, "lab_") && fn.name[4:] == inst.name {
			body = &fn
			break
		}
		cut.memory = lab_con_entry(&g, inst, name, body)
	}
	if e := inst.lab_entry; e != nil && e.signature_bytes != 0 {
		body, total := lab_entry_size(e)
		g.lab_wrappers += body
		g.lab_deferred += total
	} else {
		sig := instance_prototype(inst)
		write_function(sig, ctx, inst.f.decl.pos)
		if e != nil do e.signature_bytes = len(sig)
	}
	cut.end = strings.builder_len(g.funcs)
	append(&g.cuts, cut)
}

@(private = "file")
borrow_walk :: proc(ctx, scratch: ^Fn_Ctx) {
	ctx.frames, ctx.names = scratch.frames, scratch.names
	ctx.lab_calls, ctx.lab_lent, ctx.lab_moves = scratch.lab_calls, scratch.lab_lent, scratch.lab_moves
	ctx.lab_lambdas, ctx.lab_lambdas_by_type = scratch.lab_lambdas, scratch.lab_lambdas_by_type
	ctx.lab_kept, ctx.lab_taken = scratch.lab_kept, scratch.lab_taken
}

// These tables are local to the ordinary walk and its lowering attempt.
// Only the values, never the map storage, go into the published code.
@(private = "file")
recycle_walk :: proc(ctx, scratch: ^Fn_Ctx) {
	reuse :: proc(m: $M) -> M {
		// Don't clear a large table for every small body that follows.
		if cap(m) > 128 do return nil
		out := m
		if len(out) != 0 do clear(&out)
		return out
	}
	scratch.frames = ctx.frames
	scratch.names = reuse(ctx.names)
	scratch.lab_calls = reuse(ctx.lab_calls)
	scratch.lab_lent = reuse(ctx.lab_lent)
	scratch.lab_moves = reuse(ctx.lab_moves)
	scratch.lab_lambdas = reuse(ctx.lab_lambdas)
	scratch.lab_lambdas_by_type = reuse(ctx.lab_lambdas_by_type)
	scratch.lab_kept = reuse(ctx.lab_kept)
	scratch.lab_taken = reuse(ctx.lab_taken)
}

@(private = "file")
emit_instance :: proc(inst: ^Instance, scratch: ^Fn_Ctx) {
	f := inst.f
	saved_node, saved_emitting := enter_node(inst.name), gf.emitting
	defer gf.node, gf.emitting = saved_node, saved_emitting
	gf.emitting = inst
	g.reached_from = len(g.reached)
	gf.file = f.pkg.file // for what it says about where it is
	gf.written_at = f.decl.written_at
	// And a change's `applyTo`, which builds the changed value and then asks its rule, to say what's wrong where a `with` would panic.
	gf.in_decoder = f.decl.is_generated && asks_rules_itself(f.name)
	ret_ct := ctype(inst.ret)
	parked := f.decl.is_fixture && !f.decl.fixture_run // one for each test; one for the whole run is a function that asks
	if f.decl.is_fixture || f.decl.fixture_host do g.needs_tasks = true
	if !g.no_text && is_user_fn(f) do sbprintf(&g.debug_functions, "'%s':'%s%s%s',\n", inst.name, f.owner != nil ? f.owner.name : "", f.owner != nil ? "." : "", f.name)
	if !g.no_text && g.lab_split_size > 0 do g.lab_written[inst.name] = inst
	if inst.lent_name != "" do emit_owned_entry(inst)
	if parked && g.tasks && !g.no_text do emit_fixture_entry(inst)

	if f.decl.body == nil {
		choice: Builtin_Choice
		body, ok := builtin_body(inst, &choice)
		if !ok {
			file, pos, end := nearest_users_place()
			report(file, pos, end, tprintf("the code generator doesn't support `%s` yet", f.name))
			return
		}
		if !g.no_text {
			start := strings.builder_len(g.funcs)
			sbprintf(&g.funcs, "%s {{\n%s}}\n\n", instance_prototype(inst), body)
			if g.lab_split_size > 0 {
				made := len(g.lab_builtins)
				if choice.forward != nil do lab_wire_forward(&g, inst, choice.forward, start)
				else if f.owner == nil do lab_static_builtin(&g, inst, ret_ct, start, body, choice.truth)
				else do lab_list_builtin(&g, inst, ret_ct, start)
				if made == len(g.lab_builtins) && choice.forward == nil {
					if made := lab_con_builtin(&g, inst, tprintf("%s.%s", f.owner != nil ? f.owner.name : "", f.name), ret_ct, choice); made != nil {
						lab_con_cut(start, made.name, made)
						g.lab_forwards.targets[inst.name] = {inst, len(g.cuts)-1}
					}
				}
			}
		}
		return
	}

	if !g.no_text || f.check_moves do analyze_fn(f)
	ctx := Fn_Ctx {
		from = inst.from,
		to   = inst.to,
		ret  = inst.ret,
		name = inst.name,
		in_fixture = f.decl.is_fixture || f.decl.fixture_host,
		run_host = f.decl.fixture_host,
		debug = is_user_fn(f),
		fn_info = f,
	}
	borrow_walk(&ctx, scratch)
	defer recycle_walk(&ctx, scratch)
	if test_since {
		ctx.shown = since_shown(f)
		ctx.since_part = since_made_for_users(f)
		if ctx.shown != "" do since_headers[inst.name] = since_header_hash(f)
	}
	saved := gf.fc
	gf.fc = &ctx
	defer gf.fc = saved
	lab_fast := lab_enabled && lab_early && !g.no_text && !g.testing && !g.asked_in_a_build && !debug_lines
	if lab_fast && len(inst.passed) == 0 {
		if wrapper, ok := lab_try_direct(inst, ret_ct.name); ok {
			g.lab_total += 1
			g.lab_skipped += 1
			g.lab_wrappers += strings.builder_len(wrapper)
			ctx.b = wrapper
			write_lab_entry(inst, &ctx)
			return
		}
	}
	// write_function copies the body into g.funcs, so the next instance can reuse its space.
	ctx.b = scratch.b
	strings.builder_reset(&ctx.b)
	if lab_fast {
		if scratch.lab_text == nil do scratch.lab_text = new(Lab_C_Text)
		ctx.lab_text = scratch.lab_text
		clear(&ctx.lab_text.lines)
		clear(&ctx.lab_text.args)
		ctx.lab_text.bytes = 0
	}
	push_frame()
	if keeps_callers_place(f) {
		// Kept before anything here can change it, as what it calls sets it and its task can park.
		w("const char *sl_at = sl_where;")
		ctx.callers_place = true
	}
	emit_unasked(inst)
	if key, made := g.made_without[f]; made {
		for b, i in key.f.bindings do if i < 64 && key.left & (1 << uint(i)) != 0 do ctx.dropped[b] = canon_in(key.f.params[i].type, inst.from, inst.to)
	}
	index := 0
	declare_param :: proc(f: ^Fn_Info, b: ^Binding, index: int) {
		value := g.no_text ? "" : tprintf("sl_a%d", index)
		if param_borrowed(f, index) {
			declare_lent(b, value)
		} else {
			declare_owned(b, value)
		}
	}
	if f.has_self {
		declare_param(f, f.self_binding, index)
		index += 1
	}
	for b in f.bindings {
		declare_param(f, b, index)
		index += 1
	}
	emit_block_stmts(f.decl.body)
	pop_frame()
	if !block_diverges_quiet(f.decl.body) do write_zero_return(ret_ct)
	scratch.b = ctx.b
	// Default lab path and fallback for early discovery.
	wrapped := false
	if lab_enabled && !g.no_text {
		g.lab_total += 1
		// Measure the original bodies, before replacing any text. Counts
		// alone overstate coverage when most eligible functions are small.
		size := len(strings.to_string(ctx.b))
		if ctx.lab_text != nil do size += ctx.lab_text.bytes
		g.lab_bytes += size
		gap: Lab_Gap
		kept_key := g.lab_keeping != nil ? lab_body_key(&ctx, lab_kept_source(g.lab_keeping, gf.file, f.decl.pos, f.decl.end), inst.params, inst.ret, g.reached_from) : 0
		if g.lab_keeping != nil {
			if at := f.decl.written_at; at != nil do kept_key = lab_kept_word(lab_kept_text(kept_key, path_at(gf.file, at.offset)), u64(at.line))
			kept_key = lab_kept_word(kept_key, inst.lab_entry != nil ? 1 : 0)
		}
		wrapper, lowered, reused := lab_reuse_instance(inst, kept_key)
		if !reused {
			if g.lab_saving != nil do lab_save_begin(&g)
			wrapper, lowered = lab_lower(&g, inst, ret_ct.name, gap = lab_gaps ? &gap : nil)
			if g.lab_saving != nil do lab_save_end(&g, kept_key, lowered, strings.to_string(wrapper), "", false, {}, 0)
		}
		if g.lab_keeping != nil do lab_keep_body(g.lab_keeping, inst.name, kept_key, lowered ? "lowered" : "refused", strings.to_string(wrapper), lab_entry_text(inst.lab_entry))
		if lowered {
			g.lab_replaced += size
			g.lab_wrappers += len(strings.to_string(wrapper))
			ctx.b = wrapper
			wrapped = true
		} else {
			if ctx.lab_releases do lab_declare_releases()
			if ctx.lab_end_check do lab_declare_end_checks()
			lab_finish_text()
			if lab_gaps do append(&g.lab_fallbacks, lab_fallback(gf.file, inst, size, gap))
		}
	}
	if wrapped do write_lab_entry(inst, &ctx)
	else if !g.no_text do write_function(parked ? fixture_signature(inst) : instance_prototype(inst), &ctx, f.decl.pos)
}

// What another build can change that a key doesn't have, as it's the same for every body.
@(private = "file")
lab_saving_settings :: proc() -> u64 {
	return lab_kept_word(u64(g.lab_split_size), (positions_apart ? 1 : 0) | (debug_lines ? 2 : 0) | (lab_early ? 4 : 0) | (merge_closures ? 8 : 0) | (ir_only_symbols ? 16 : 0))
}

@(private = "file")
lab_reuse_instance :: proc(inst: ^Instance, key: u64) -> (wrapper: strings.Builder, lowered, ok: bool) {
	if g.lab_saving == nil do return
	it := lab_reuse(&g, key) or_return
	if !it.lowered do return {}, false, true
	fn := &g.lab[it.function]
	at := 0
	if inst.lab_entry != nil {
		// Its callers already go to an entry, which it has to be good enough for, as it was.
		if lab_forward_entry(&g, inst, fn) do return {}, true, true
		inst.lab_entry = nil
		at = 1
	}
	for ref_option in it.forward[at:max(at, it.forwards)] do lab_forward_entry(&g, inst, fn, ref_option)
	wrapper = strings.builder_make(0, len(it.text) + 1)
	strings.write_string(&wrapper, it.text)
	return wrapper, true, true
}

@(private = "file")
lab_reuse_lambda :: proc(ctx: ^Fn_Ctx, key: u64, prologue: int, pending: ^Lab_Callback_Entry) -> (entry: string, direct, ok: bool) {
	if g.lab_saving == nil do return
	it := lab_reuse(&g, key) or_return
	if !it.lowered do return "", false, true
	if it.entered == 1 do pending^ = it.callback
	if it.entered == 2 do append(&g.lab_callbacks, it.callback)
	if !it.direct {
		resize(&ctx.b.buf, prologue)
		strings.write_string(&ctx.b, it.text)
	}
	return it.symbol, it.direct, true
}

// Everything the walk wrote for a body, its own panic positions included, with what it takes and gives.
@(private = "file")
lab_body_key :: proc(ctx: ^Fn_Ctx, source: u64, params: []^Type, ret: ^Type, reached_from: int) -> u64 {
	k := g.lab_keeping
	strings.builder_reset(&k.notes) // of a body that was lowered without this walk
	clear(&k.boxes)
	h := lab_kept_text(lab_kept_text(source, ctx.name), strings.to_string(ctx.b))
	h = lab_kept_word(h, u64(g.tasks ? 1 : 0) | (ctx.callers_place ? 2 : 0) | (ctx.lab_releases ? 4 : 0) | (ctx.lab_end_check ? 8 : 0))
	for p in params do h = lab_kept_word(h, lab_kept_deep(k, p))
	h = lab_kept_word(h, lab_kept_deep(k, ret))
	h = lab_kept_word(h, lab_kept_calls(k, ctx.lab_calls))
	h = lab_kept_word(h, lab_kept_reached(k, g.interned[:], g.reached[reached_from:]))
	if text := ctx.lab_text; text != nil {
		for line in text.lines {
			h = lab_kept_word(h, u64(line.at) << 24 | u64(line.kind) << 16 | u64(line.argc))
			h = lab_kept_text(lab_kept_text(lab_kept_text(h, line.type), line.name), line.value)
		}
		for arg in text.args do h = lab_kept_text(h, arg)
	}
	wheres: u64
	for text, name in ctx.wheres do wheres += lab_kept_text(lab_kept_text(1, text), name)
	return lab_kept_word(h, wheres)
}

@(private = "file")
lab_entry_text :: proc(e: ^Lab_Entry) -> string {return e == nil ? "" : tprintf("%v", e^)}

@(private = "file")
block_diverges_quiet :: proc(b: ^Block) -> bool {
	for s in b.stmts {
		if _, is_return := s.v.(Return_Stmt); is_return do return true
	}
	return false
}

// A binding that takes over a value already owned, as a parameter or a pattern's copy.
@(private = "file")
declare_owned :: proc(b: ^Binding, value: string) {
	ct := ctype(mono(b.type))
	name := local_name("v")
	if b.boxed {
		box := box_type(ct)
		alloc := tprintf("sl_alloc(sizeof(%s), %s)", box, g.box_drops[box])
		w("%s *%s = %s;", box, name, g.box_roots[box] ? tprintf("sl_cycle_root(%s)", alloc) : alloc)
		w("%s->v = %s;", name, value)
		gf.fc.names[b] = strings.concatenate({name, "->v"})
		note_local(name, b, "")
		boxed := box_ct(ct)
		if !g.no_text do append(&top_frame().locals, Local{name, boxed})
		return
	}
	write_init(debug_lines ? declared_ctype(mono(b.type)) : ct.name, name, value)
	gf.fc.names[b] = name
	note_local(name, b, value)
	if !g.no_text do append(&top_frame().locals, Local{name, ct})
}

// A binding that only reads a value something else goes on holding, so there's nothing to release here.
@(private = "file")
declare_lent :: proc(b: ^Binding, value: string) {
	name := local_name("v")
	write_init(declared_ctype(mono(b.type)), name, value)
	gf.fc.names[b] = name
	note_local(name, b, value)
}

@(private = "file")
box_ct :: proc(ct: ^C_Type) -> ^C_Type {
	out := new(C_Type)
	out.name = strings.concatenate({box_type(ct), " *"})
	out.rc, out.heap = true, true
	out.zero = "NULL"
	return out
}

@(private = "file")
emit_block_stmts :: proc(b: ^Block) {
	for s in b.stmts {
		emit_stmt(s)
		if gf.fc.cut {
			gf.fc.cut = false
			break
		}
	}
}

// Only lexical block boundaries and the implicit unit return are free
// in a callback. Never advance past an unaccounted effect.
@(private = "file")
write_boundary :: proc(line: string) {
	if g.no_text do return
	strings.write_string(&gf.fc.b, line)
}

@(private = "file")
emit_block :: proc(b: ^Block) {
	write_boundary("{\n")
	push_frame()
	emit_block_stmts(b)
	pop_frame()
	write_boundary("}\n")
}

// A block whose last expression is its value, which goes into `result`.
@(private = "file")
emit_block_value :: proc(b: ^Block, result: string, type: ^Type) {
	write_boundary("{\n")
	push_frame()
	for s, i in b.stmts {
		if e, is_expr := s.v.(Expr_Stmt); is_expr && i == len(b.stmts) - 1 {
			mark_line(s.pos)
			emit_into(e.expr, result, type)
			flush_temps()
			continue
		}
		emit_stmt(s)
		if gf.fc.cut {
			gf.fc.cut = false
			break
		}
	}
	pop_frame()
	write_boundary("}\n")
}

// Evaluates an expression and stores it as `type`, unless it never finishes.
@(private = "file")
emit_into :: proc(e: ^Expr, result: string, type: ^Type) {
	value := value_as(e, type)
	if canon(mono(e.type)).kind == .Never do return
	take(value)
	w("%s = %s;", result, value)
}

@(private = "file")
emit_discarded :: proc(e: ^Expr) {
	#partial switch v in e.v {
	case If_Expr:
		emit_if(e, v, "", nil)
		return
	case Match_Expr:
		if arm := settled_arm(v); arm != nil {
			emit_branch(arm, "", nil)
			return
		}
		emit_match(e, v, "", nil)
		return
	case Block_Expr:
		emit_block(v.block)
		return
	}
	before := gf.fc.lab_discard
	gf.fc.lab_discard = e
	gen_expr(e)
	gf.fc.lab_discard = before
}

@(private = "file")
emit_stmt :: proc(s: ^Stmt) {
	if _, deferred := s.v.(Defer_Stmt); !deferred do mark_line(s.pos)
	switch v in s.v {
	case Let_Stmt:
		emit_let(s, v)
	case Assign_Stmt:
		emit_assign(v)
		flush_temps()
	case Expr_Stmt:
		emit_discarded(v.expr)
		flush_temps()
	case Return_Stmt:
		emit_return(s, v)
	case Jump_Stmt:
		emit_jump(v.is_continue)
	case While_Stmt:
		emit_while(s, v)
	case For_Stmt:
		emit_for(s, v)
	case Defer_Stmt:
		append(&top_frame().defers, v.expr)
	case Assert_Stmt:
		emit_assert(s, v)
		flush_temps()
	case Scope_Stmt:
		w("{{")
		push_frame()
		declare_owned(c.bindings[s], "sl_scope_new()")
		top_frame().scope = gf.fc.names[c.bindings[s]]
		// The one a fixture provides from, which `parse_fixture` allows only as its last statement: its tasks have a while to end in once the test is over.
		body := gf.fc.in_fixture && gf.emitting != nil ? gf.emitting.f.decl.body : nil
		at_top := body != nil && len(body.stmts) > 0 && body.stmts[len(body.stmts) - 1] == s
		if at_top && v.body != nil && len(v.body.stmts) > 0 {
			if ret, is_return := v.body.stmts[len(v.body.stmts) - 1].v.(Return_Stmt); is_return && ret.is_provide {
				top_frame().late = gf.fc.run_host ? "sl_host_failed = true;" : aprintf("%s_state.failed = true;", gf.fc.name)
				top_frame().panicked = gf.fc.run_host ? "sl_host_tasks_panicked = true;" : aprintf("%s_state.tasks_panicked = true;", gf.fc.name)
			}
		}
		emit_block(v.body)
		pop_frame()
		w("}}")
	}
}

// The value is only held long enough to copy out what's wanted. After that, whoever got the pieces can be the only one holding them.
@(private = "file")
emit_let_pattern :: proc(s: ^Stmt, v: Let_Stmt) {
	type := canon(mono(c.pattern_types[s]))
	ct := ctype(type)
	value := value_as(v.value, type)
	take(value)
	flush_temps()
	name := local_name("t")
	w("%s %s = %s;", ct.name, name, value)
	if v.otherwise != nil {
		w("if (!(%s)) {{", pattern_test(let_pattern(v), name, type))
		if rel := release_of(ct, name); rel != "" do w("%s", rel)
		emit_block(v.otherwise)
		w("}}")
	}
	emit_pattern_bindings(let_pattern(v), name, type)
	if rel := release_of(ct, name); rel != "" do w("%s", rel)
}

@(private = "file")
emit_let :: proc(s: ^Stmt, v: Let_Stmt) {
	if let_pattern(v) != nil {
		emit_let_pattern(s, v)
		return
	}
	saved_named := g.let_named
	g.let_named = {v.value, v.name}
	defer g.let_named = saved_named
	// `let _ = item`, where `item` stays where it is: keeping it only to let it go at once does nothing. It's what a closure that's only there to
	// capture something is, as `Channel.send` makes to mark an item as shared.
	if _, is_name := v.value.v.(Ident); is_name && v.name == "_" && v.otherwise == nil && !v.value.moves {
		if _, is_local := v.value.res.(Res_Local); is_local {
			_ = borrow(v.value)
			return
		}
	}
	b := c.bindings[s]
	// On a parameter the function was made without, which is `None`: only the `else`, as if it were written here, and as it leaves, nothing
	// after it in this block is written.
	if v.otherwise != nil && let_err_name(v) == "" && reads_dropped(v.value) {
		emit_block_stmts(v.otherwise)
		gf.fc.cut = true
		return
	}
	if v.otherwise != nil {
		value_type := canon(mono(v.value.type))
		value := gen_expr(v.value)
		ct := ctype(value_type)
		take(value)
		name := local_name("t")
		w("%s %s = %s;", ct.name, name, value)
		is_option := value_type.info == option_info
		w("if (%s%s.tag != 0) {{", unasked_guard(v.value), name)
		push_frame()
		if let_err_name(v) != "" {
			declare_owned(c.bindings[rawptr(uintptr(s) + 1)], tprintf("%s.as.v_f_Err.sl_p0", name))
		} else if !is_option {
			if rel := release_of(ctype(value_type.args[1]), tprintf("%s.as.v_f_Err.sl_p0", name)); rel != "" do w("%s", rel)
		}
		emit_block(v.otherwise)
		pop_frame()
		w("}}")
		variant := is_option ? "v_f_Some" : "v_f_Ok"
		flush_temps()
		declare_owned(b, tprintf("%s.as.%s.sl_p0", name, variant))
		return
	}
	value := value_as(v.value, mono(b.type))
	take(value)
	flush_temps()
	declare_owned(b, value)
}

@(private = "file")
emit_assign :: proc(v: Assign_Stmt) {
	place: string
	type: ^Type
	index_length, index := "", ""
	#partial switch target in v.target.v {
	case Ident:
		res := v.target.res.(Res_Local)
		place = gf.fc.names[res.binding]
		type = mono(res.binding.type)
	case Field_Expr:
		base := borrow(target.base)
		place = field_place(base, canon(mono(target.base.type)), target.name)
		field, _ := find_field(canon(mono(target.base.type)), target.name)
		type = mono(field.type)
	case Index_Expr:
		items: string
		index_length, items = list_parts(target.base, borrow(target.base))
		index = local_name("i")
		w("int64_t %s = %s;", index, gen_expr(target.index))
		place = tprintf("%s[%s]", items, index)
		type = mono(v.target.type)
		if loop_in_range(target.base, target.index) do index = "" // a `MutList` the loop can't change, whose length it goes by
	}
	ct := ctype(type)
	if v.op == .Set && replaces_receiver(v) do g.reuse_field = place
	if with, is_with := v.value.v.(With_Expr); is_with && v.op == .Set && same_place(v.target, with.base) do g.with_into = place
	g.reuse_text = v.op == .Set && appends_to_itself(v)
	value: string
	held := held_number(canon(type))
	reciprocal, negative, exact := exact_divisor(v.value)
	if (v.op == .Mul || v.op == .Add || v.op == .Sub) && held.kind == .Prim && held.prim == .Decimal {
		value = decimal_of(gen_expr(v.value), mono(v.value.type))
	} else if v.op == .Div && exact && held.kind == .Prim && held.prim == .Decimal {
		// `total /= 2` in a `T: Arithmetic` made for a `Decimal`, as `total / 2` is.
		value = decimal_literal_c(reciprocal, negative)
	} else {
		value = value_as(v.value, type)
	}
	// After the value, which could have changed the list's length.
	if index != "" do emit_index_check(index_length, index, v.target.pos)
	// `total += x` only reads `x`, so a `Decimal` there is let go with the statement's other temporaries.
	if v.op == .Set || !is_decimal_ct(ct) do take(value)
	if v.op == .Set {
		start := strings.builder_len(gf.fc.b)
		if ct.rc {
			old := local_name("t")
			w("%s %s = %s;", ct.name, old, place)
			w("%s = %s;", place, value)
			w("%s", release_of(ct, old))
		} else {
			w("%s = %s;", place, value)
		}
		return
	}
	op: Binary_Op
	switch v.op {
	case .Add: op = .Add
	case .Sub: op = .Sub
	case .Mul: op = .Mul
	case .Div: op = .Div
	case .Rem: op = .Rem
	case .Bit_And: op = .Bit_And
	case .Bit_Or: op = .Bit_Or
	case .Bit_Xor: op = .Bit_Xor
	case .Shl: op = .Shl
	case .Shr: op = .Shr
	case .Set:
	}
	if is_decimal_ct(ct) {
		// The old value is let go once the new one is made from it.
		result := local_name("t")
		w("%s %s = %s;", ct.name, result, arithmetic(op, place, value, canon(type), v.target.pos, take_operand(value) ? 2 : 0))
		w("%s %s = %s;", release_of(ct, place), place, result)
		emit_unwind_check()
	} else if checked := checked_arithmetic(op, canon(type)); checked != "" && g.tasks {
		// Into a temporary, which clang can follow as a loop's counter, where an answer also written when it panicked can't be. It's still written
		// then, as it was, wherever anything could see it on the way out: a `defer`, or what holds the object or `var` it's in.
		result := local_name("t")
		w("%s %s;", ct.name, result)
		res, is_local := v.target.res.(Res_Local)
		seen := !is_local || res.binding.boxed
		for f in gf.fc.frames do seen = seen || len(f.defers) > 0
		emit_failed_check(tprintf("%s_FAILS(%s, %s, %s, &%s, %s)", checked, ct.name, place, value, result, where_text(v.target.pos)), seen ? tprintf("%s = %s;", place, result) : "")
		w("%s = %s;", place, result)
	} else {
		// Without tasks a panic in it never returns, and `^=`, `&=`, `|=` and a float's can't panic.
		w("%s = %s;", place, arithmetic(op, place, value, canon(type), v.target.pos))
	}
	if t := canon(type); t.kind == .Named do gen_rule_check(v.target, t.info, place, ct)
}

// `out = "${out}${c}"`, which would copy all of `out` every time. Its last use can hand over its bytes instead.
@(private = "file")
appends_to_itself :: proc(v: Assign_Stmt) -> bool {
	text, is_text := v.value.v.(String_Lit)
	if !is_text || len(text.parts) == 0 || len(text.segments[0]) > 0 || !same_place(v.target, text.parts[0]) do return false
	first := canon(mono(text.parts[0].type))
	return text.parts[0].moves && first.kind == .Prim && first.prim == .String
}

@(private = "file")
emit_return :: proc(s: ^Stmt, v: Return_Stmt) {
	if v.is_skip && gf.fc.in_fixture {
		value := value_as(v.value, t_string)
		take(value)
		why := local_name("t")
		w("SlString *%s = %s;", why, value)
		w("free(%s_state.skip); %s_state.skip = strndup(%s->bytes, (size_t)%s->len);", gf.fc.name, gf.fc.name, why, why)
		out := local_name("t")
		w("%s %s = {{.tag = 1}};", ctype(gf.fc.ret).name, out)
		w("%s.as.v_f_Err.sl_p0 = %s;", out, why)
		emit_unwind_all()
		w("return %s;", out)
		return
	}
	// The last of a `scope` that ends the fixture: once the test is over, the scope's body goes on past here, as if it had come to its end, so its tasks are waited
	// for and not cancelled. See `parse_fixture`.
	in_scope := false
	if v.is_provide do for f in gf.fc.frames do in_scope ||= f.scope != ""
	if in_scope && gf.fc.run_host {
		emit_discarded(v.value)
		flush_temps()
		emit_unwind_check()
		return
	}
	if v.is_provide && !gf.fc.run_host {
		value := value_as(v.value, gf.fc.ret)
		take(value)
		w("%s_value = %s;", gf.fc.name, value)
		w(in_scope ? "sl_fixture_hold(&%s_state);" : "sl_fixture_provide(&%s_state);", gf.fc.name)
		if in_scope {
			emit_unwind_check()
			return
		}
		emit_unwind_all()
		write_zero_return(ctype(gf.fc.ret))
		return
	}
	if v.is_skip {
		g.test_skips = true
		w("{{ SlString *why = %s; free(sl_skip_reason); sl_skip_reason = strndup(why->bytes, (size_t)why->len); }}", value_as(v.value, t_string))
		emit_unwind_all()
		w("return true;")
		return
	}
	ret_ct := ctype(gf.fc.ret)
	if v.value == nil {
		emit_unwind_all()
		if gf.fc.in_test {
			w("return %s;", gf.fc.failed != "" ? tprintf("!%s", gf.fc.failed) : "true")
		} else {
			write_zero_return(ret_ct)
		}
		return
	}
	value := value_as(v.value, gf.fc.ret)
	take(value)
	// The value is worked out before the `defer`s run. One that panics, or calls what fails an `assert`, unwinds from there instead of returning, and the value
	// is released on the way, as nothing else will. Only with tasks, where a panic unwinds at all, and only where there's a `defer` to run.
	if g.tasks && ret_ct.rc && !g.no_text {
		for f in gf.fc.frames {
			if len(f.defers) == 0 do continue
			kept := local_name("r")
			write_init(ret_ct.name, kept, value)
			value = kept
			gf.fc.returning = release_of(ret_ct, kept)
			break
		}
	}
	emit_unwind_all()
	gf.fc.returning = ""
	write_parts("return ", value, ";\n")
}

// A `break` or a `continue`.
@(private = "file")
emit_jump :: proc(is_continue: bool) {
	// No C `switch` or loop is ever between a statement and its loop.
	left_scope := false
	for f in gf.fc.frames[gf.fc.loop_frame:] do left_scope ||= f.scope != ""
	emit_unwind_all(gf.fc.loop_frame)
	// Leaving a `scope` is where a task's panic comes out, and that leaves more than the loop. The frames just released aren't part of it.
	if left_scope && g.tasks {
		saved_frames := gf.fc.frames
		gf.fc.frames = make([dynamic]Frame)
		append(&gf.fc.frames, ..saved_frames[:gf.fc.loop_frame])
		emit_unwind_check()
		gf.fc.frames = saved_frames
	}
	w(is_continue ? "continue;" : "break;")
}

// Shows what it says, what each side of a comparison turned out to be, and the values of its pieces, which is nearly always the next question.
// A `&&` checks its operands one after the other, and a `||` checks its right only when its left is false, as they would anyway, so each
// one's pieces are still there to show when it fails. None of that is written unless it fails.
@(private = "file")
emit_assert :: proc(s: ^Stmt, v: Assert_Stmt) {
	parts := make([dynamic]Assert_Part)
	saved_parts, saved_depth := gf.fc.parts, gf.fc.parts_depth
	gf.fc.parts, gf.fc.parts_depth = &parts, len(gf.fc.frames)
	clear(&gf.fc.moved)
	clear(&gf.fc.written)
	gf.fc.written_from, gf.fc.written_to = v.from, s.end
	note_written(v.cond)
	emit_assert_check(s, v, v.cond)
	gf.fc.parts, gf.fc.parts_depth = saved_parts, saved_depth
}

@(private = "file")
emit_assert_check :: proc(s: ^Stmt, v: Assert_Stmt, e: ^Expr) {
	binary, is_binary := e.v.(Binary)
	if is_binary && binary.op == .And {
		// Once the left is true, what it was made of is no longer the question.
		noted := len(gf.fc.parts)
		emit_assert_check(s, v, binary.left)
		resize(gf.fc.parts, noted)
		emit_assert_check(s, v, binary.right)
		return
	}
	if is_binary && binary.op == .Or {
		left := gen_expr(binary.left)
		noted := len(gf.fc.parts)
		w("if (!%s) {{", left)
		push_frame()
		gf.fc.parts_depth += 1
		emit_assert_check(s, v, binary.right)
		gf.fc.parts_depth -= 1
		pop_frame()
		w("}}")
		resize(gf.fc.parts, noted)
		return
	}
	cond, left, right: string
	left_type, right_type: ^Type
	is_comparison := false
	if is_binary {
		#partial switch binary.op {
		case .Eq, .Ne, .Lt, .Gt, .Le, .Ge:
			is_comparison = true
		}
	}
	if is_comparison {
		cond, left, right, left_type, right_type = gen_comparison_sides(e, binary)
	} else {
		cond = gen_expr(e)
	}
	w("if (!%s) {{", cond)
	w("fprintf(stderr, \"%%s: assertion failed: %%s\\n\", %s, %s);", where_text(s.pos), c_string(gf.file.text[v.from:s.end]))
	b := local_name("b")
	w("SlBuilder %s;", b)
	w("sl_b_init(&%s);", b)
	sides_shown := make([dynamic]string, context.temp_allocator)
	lines: [dynamic]Lab_Assert_Line
	if is_comparison && e == v.cond {
		if lab_enabled {
			append(&lines, Lab_Assert_Line{binary.left, left_type, "  left:  "}, Lab_Assert_Line{binary.right, right_type, "  right: "})
		}
		w("sl_b_text(&%s, \"  left:  \");", b)
		w("%s", show_call(left_type, tprintf("&%s", b), left))
		w("sl_b_text(&%s, \"\\n  right: \");", b)
		w("%s", show_call(right_type, tprintf("&%s", b), right))
		w("sl_b_text(&%s, \"\\n\");", b)
	} else if is_comparison {
		// One comparison of several, as `y == 2` in `x == 1 || y == 2`: "left" and "right" would read as the whole assert's, so each side is
		// shown by what it's written as. A literal says what it is already.
		sides := [2]^Expr{binary.left, binary.right}
		side_types := [2]^Type{left_type, right_type}
		side_values := [2]string{left, right}
		for side, i in sides {
			#partial switch _ in side.v {
			case Int_Lit, Float_Lit, Bool_Lit, Char_Lit, Dot_Name:
				continue
			}
			if lit, is_text := side.v.(String_Lit); is_text && len(lit.parts) == 0 do continue
			text := strings.join(strings.fields(gf.file.text[side.pos.offset:side.end], context.temp_allocator), " ", context.temp_allocator)
			append(&sides_shown, text)
			if lab_enabled do append(&lines, Lab_Assert_Line{side, side_types[i], aprintf("  %s = ", text)})
			w("sl_b_text(&%s, %s);", b, c_string(tprintf("  %s = ", text)))
			w("%s", show_call(side_types[i], tprintf("&%s", b), side_values[i]))
			w("sl_b_text(&%s, \"\\n\");", b)
		}
	}
	// Directly inside a `for` in a test's own body, it says which item each enclosing loop was on, and goes on to the next item, so a table of
	// cases shows every failing row. The test fails at its end.
	in_loop := gf.fc.in_test && gf.fc.failed != "" && len(gf.fc.loops) > 0 && gf.fc.loops[len(gf.fc.loops) - 1].frame == gf.fc.loop_frame
	names := make([dynamic]^Binding, context.temp_allocator)
	if in_loop {
		for l in gf.fc.loops do loop_bindings(l.s, &names)
	}
	emit_assert_parts(tprintf("&%s", b), v.cond, is_comparison ? binary.left : nil, is_comparison ? binary.right : nil, names[:], sides_shown[:], &lines)
	if lab_enabled do gf.fc.lab_asserts[e] = lines[:]
	for name, i in names {
		w("sl_b_text(&%s, %s);", b, c_string(tprintf("%s%s = ", i == 0 ? "  case:  " : ", ", name.name)))
		w("%s", show_call(canon(mono(name.type)), tprintf("&%s", b), gf.fc.names[name]))
	}
	if len(names) > 0 do w("sl_b_text(&%s, \"\\n\");", b)
	w("fprintf(stderr, \"%%.*s\", (int)%s.len, %s.bytes);", b, b)
	w("sl_b_free(&%s);", b)
	if in_loop {
		w("%s = true;", gf.fc.failed)
		emit_jump(true)
	} else if gf.fc.in_test {
		emit_unwind_all()
		w("return false;")
	} else if g.tasks {
		// It unwinds like a panic, so one in a closure or a function a test calls fails that test, and the next one runs. In a test program
		// that's all it does, as what failed has been said.
		w(g.testing ? "sl_panic_quiet(%s, \"an assertion failed\");" : "sl_panic(%s, \"an assertion failed\");", where_text(s.pos))
		emit_unwind_check()
	} else {
		emit_unwind_all()
		w("exit(101);")
	}
	w("}}")
}

// A line for each piece noted so far that's still there, once each, in the order written. Left out: the whole condition (it's false), the
// sides of a comparison (they have lines of their own), and the loop variables a `case:` line shows.
@(private = "file")
emit_assert_parts :: proc(b: string, whole, left, right: ^Expr, loop_names: []^Binding, shown_already: []string, lines: ^[dynamic]Lab_Assert_Line) {
	parts := slice.clone(gf.fc.parts[:], context.temp_allocator)
	slice.stable_sort_by(parts, proc(a, b: Assert_Part) -> bool {
		if a.e.pos.offset != b.e.pos.offset do return a.e.pos.offset < b.e.pos.offset
		return a.e.end > b.e.end
	})
	shown := make(map[string]bool, context.temp_allocator)
	for text in shown_already do shown[text] = true
	for part in parts {
		if part.e == whole || part.e == left || part.e == right do continue
		if res, is_local := part.e.res.(Res_Local); is_local && slice.contains(loop_names, res.binding) do continue
		if !part_still_there(part) do continue
		text := strings.join(strings.fields(gf.file.text[part.e.pos.offset:part.e.end], context.temp_allocator), " ", context.temp_allocator)
		if text in shown do continue
		shown[text] = true
		if lab_enabled do append(lines, Lab_Assert_Line{part.e, part.type, aprintf("  %s = ", text)})
		w("sl_b_text(%s, %s);", b, c_string(tprintf("  %s = ", text)))
		w("%s", show_call(part.type, b, part.value))
		w("sl_b_text(%s, \"\\n\");", b)
	}
}

// A piece that counts its references isn't copied when it's noted, so a passing assert costs nothing more. It can be shown if it's a
// temporary that nothing's taken, or read from a temporary like that or a local that's still there.
@(private = "file")
part_still_there :: proc(part: Assert_Part) -> bool {
	if !ctype(part.type).rc do return true
	root := part.value
	for c, i in part.value {
		if !(c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')) {
			root = part.value[:i]
			break
		}
	}
	if !part.place && root != part.value do return false
	for f in gf.fc.frames {
		for t in f.temps do if t.name == root do return true
	}
	if !part.place do return false
	for name in gf.fc.moved do if name == root || strings.has_prefix(name, root) && strings.has_prefix(name[len(root):], "->") do return false
	for _, name in gf.fc.names {
		if name == root || strings.has_prefix(name, root) && strings.has_prefix(name[len(root):], "->") do return true
	}
	return false
}

// While an assert's condition is written, each piece worth showing is noted with where its value can be read if it fails. Only what's in
// the assert's own frame is: anything in a deeper one, like the right of a `&&` inside a call, is gone by then. A plain value is copied, as
// what it was read from can change. One that's counted isn't, and `part_still_there` says whether it can be shown.
@(private = "file")
note_part :: proc(e: ^Expr, value: string, place: bool) {
	if len(gf.fc.frames) != gf.fc.parts_depth || !worth_showing(e) do return
	if e not_in gf.fc.written || e.pos.offset < gf.fc.written_from || e.end > gf.fc.written_to do return
	for part in gf.fc.parts do if part.e == e do return
	t := canon(mono(e.type))
	#partial switch t.kind {
	case .Void, .Never, .Fn, .Poison, .Param, .Var:
		return
	}
	ct := ctype(t)
	if ct.rc {
		if place || is_temp_name(value) do append(gf.fc.parts, Assert_Part{e, value, t, place})
		return
	}
	held := value
	if !is_temp_name(value) && !(place && steady_place(e)) {
		// Only what's read without running anything is read again.
		if strings.contains(value, "(") do return
		held = local_name("p")
		w("%s %s = %s;", ct.name, held, value)
	}
	append(gf.fc.parts, Assert_Part{e, held, t, false})
}

// A place that nothing can change, so reading it again later gives what was read: a `let`, and fields of one that aren't `var`.
@(private = "file")
steady_place :: proc(e: ^Expr) -> bool {
	if !stays_put(e) do return false
	root := e
	for {
		#partial switch v in root.v {
		case Field_Expr:
			root = v.base
			continue
		case Index_Expr:
			root = v.base
			continue
		case Ident:
			res, is_local := root.res.(Res_Local)
			return is_local && !res.binding.is_var
		}
		return false
	}
}

@(private = "file")
is_temp_name :: proc(value: string) -> bool {
	if len(value) < 5 || !strings.has_prefix(value, "sl_t") do return false
	for c in value[4:] do if c < '0' || c > '9' do return false
	return true
}

@(private = "file")
emit_while :: proc(s: ^Stmt, v: While_Stmt) {
	saved_loop := gf.fc.loop_frame
	defer gf.fc.loop_frame = saved_loop
	gf.fc.loop_frame = len(gf.fc.frames)
	w("while (1) {{")
	push_frame()
	if v.pattern != nil {
		type := canon(mono(v.cond.type))
		value := gen_expr(v.cond)
		w("if (!(%s)) {{", pattern_test(v.pattern, value, type))
		emit_release_frame(top_frame(), len(gf.fc.frames) - 1)
		w("break;")
		w("}}")
		emit_pattern_bindings(v.pattern, value, type)
	} else if v.let_name != "" {
		value := gen_expr(v.cond)
		w("if (%s.tag != 0) {{", value)
		emit_release_frame(top_frame(), len(gf.fc.frames) - 1)
		w("break;")
		w("}}")
		take(value)
		flush_temps()
		declare_owned(c.bindings[s], tprintf("%s.as.v_f_Some.sl_p0", value))
	} else {
		cond := gen_expr(v.cond)
		name := local_name("t")
		w("bool %s = %s;", name, cond)
		flush_temps()
		w("if (!%s) break;", name)
	}
	emit_block(v.body)
	pop_frame()
	w("}}")
}

@(private = "file")
emit_for :: proc(s: ^Stmt, v: For_Stmt) {
	t := canon(mono(v.iterable.type))
	b := c.bindings[s]
	saved_loop := gf.fc.loop_frame
	if gf.fc.in_test {
		// Every branch below has its loop's frame next.
		append(&gf.fc.loops, Test_Loop{s = s, frame = len(gf.fc.frames)})
	}
	if t.kind == .Named && t.info == range_info {
		// A range written here is never made. One that was kept is read once, before the first iteration, and only then is it known whether it
		// includes its end.
		from, to, inclusive: string // `inclusive` is "" for `..`, "1" for `..=`, and otherwise C that says whether
		if r, is_range := v.iterable.v.(Range_Expr); is_range {
			from = gen_expr(r.from)
			to = gen_expr(r.to)
			inclusive = r.inclusive ? "1" : ""
		} else {
			kept := borrow(v.iterable)
			from, to, inclusive = tprintf("%s->%s", kept, c_field("from")), tprintf("%s->%s", kept, c_field("to")), local_name("c")
			w("bool %s = %s->%s;", inclusive, kept, c_field("inclusive"))
		}
		i := local_name("i")
		end := local_name("n")
		w("int64_t %s = %s;", end, to)
		read_once := read_lists_once(v.body)
		// Steps only while there's further to go, so `0..=n` reaches the largest `int` without overflowing.
		more := local_name("m")
		first: ^Expr
		source: ^Binding
		stop := ""
		switch inclusive {
		case "":
			first, source = first_byte_read(v.body, b)
			if first == nil {
				w("for (int64_t %s = %s; %s < %s; %s++) {{", i, from, i, end, i)
			} else {
				// Only run the valid prefix. A break leaves i below stop; a
				// continue still advances. Report the first bad read below.
				stop = local_name("n")
				w("int64_t %s = %s, %s = %s;", i, from, stop, end)
				w("if (%s < 0) %s = %s; else if (%s > %s->len) %s = %s->len;", i, stop, i, stop, gf.fc.names[source], stop, gf.fc.names[source])
				w("SL_BYTE_LOOP for (; %s < %s; %s++) {{", i, stop, i)
			}
		case "1":
			w("for (int64_t %s = %s, %s = %s <= %s; %s; %s = %s < %s, %s += %s) {{", i, from, more, i, end, more, more, i, end, i, more)
		case:
			w("for (int64_t %s = %s, %s = %s ? %s <= %s : %s < %s; %s; %s = %s ? %s < %s : %s + 1 < %s, %s += %s) {{", i, from, more, inclusive, i, end, i, end, more, more, inclusive, i, end, i, end, i, more)
		}
		gf.fc.loop_frame = len(gf.fc.frames)
		push_frame()
		declare_owned(b, i)
		// `for i in 0..xs.length` only goes through positions of `xs`: its end is read once, before the first time round.
		in_range := 0
		if r, is_range := v.iterable.v.(Range_Expr); is_range && !r.inclusive && !b.is_var {
			from, from_literal := r.from.v.(Int_Lit)
			from_literal = from_literal && !strings.has_prefix(from.text, "-")
			if source != nil {
				append(&gf.fc.in_range, In_Range{source, b})
				in_range = 1
			} else if f, is_field := r.to.v.(Field_Expr); from_literal && is_field && !field_optional(f) && f.name == "length" {
				// A `MutList` too, where the body can't change it.
				list := fixed_list(f.base)
				if list == nil do list = read_once_list(f.base)
				// A literal zero is nonnegative even for a whole number whose
				// other literal spellings might stand for a signed bit pattern.
				if list == nil && from.text == "0" && !b.boxed do list = byte_source(f.base)
				if list != nil {
					append(&gf.fc.in_range, In_Range{list, b})
					in_range = 1
				}
			}
		}
		emit_block(v.body)
		resize(&gf.fc.in_range, len(gf.fc.in_range) - in_range)
		resize(&gf.fc.read_once, len(gf.fc.read_once) - read_once)
		pop_frame()
		w("}}")
		// The failing read below unwinds the enclosing block. Its deferred
		// assertions can no longer name this loop's counter or continue it.
		gf.fc.loop_frame = saved_loop
		if gf.fc.in_test do pop(&gf.fc.loops)
		if first != nil {
			failed := tprintf("%s < %s && %s >= %s", i, end, i, stop)
			place, location := gf.fc.names[source], where_text(first.pos)
			if first.res.(Res_Call).f.owner == bytes_info {
				emit_failed_check(failed, tprintf("sl_bytes_index_unfit(%s, %s, %s->len);", location, i, place))
			} else {
				emit_failed_check(failed, tprintf("sl_where = %s; sl_string_byte_at(%s, %s);", location, place, i))
			}
		}
		flush_temps()
		return
	}
	defer gf.fc.loop_frame = saved_loop
	defer if gf.fc.in_test do pop(&gf.fc.loops)

	// The loop holds the collection, so it stays alive, and its last use can still move into the loop.
	ct := ctype(t)
	value := gen_expr(v.iterable)
	take(value)
	flush_temps()
	holder := local_name("it")
	w("%s %s = %s;", ct.name, holder, value)
	append(&top_frame().locals, Local{holder, ct})
	i := local_name("i")
	// One character at a time from the text itself, so nothing's allocated per character. `i` is a byte offset, as `slice` and `indexOf` take.
	// And a grapheme cluster at a time, each its own string, from sl_unicode.c.
	if t.kind == .Named && (t.info == chars_info || t.info == graphemes_info) {
		after := local_name("n")
		w("for (int64_t %s = %s->f_from, %s = 0; %s < %s->f_text->len; %s = %s) {{", i, holder, after, i, holder, i, after)
		gf.fc.loop_frame = len(gf.fc.frames)
		push_frame()
		if for_index_name(v) != "" do declare_owned(c.bindings[rawptr(uintptr(s) + 2)], i)
		if t.info == graphemes_info do g.needs_unicode = true
		declare_owned(b, tprintf("%s(%s->f_text, %s, &%s)", t.info == chars_info ? "sl_char_at" : "sl_grapheme_at", holder, i, after))
		emit_block(v.body)
		pop_frame()
		w("}}")
		return
	}
	// A byte at a time, as an `int`. A `MutBytes` that changes in the loop is read again each time, as where its bytes are can move. `Bytes` never
	// change, so their length and where they are are read once, which a call in the loop would otherwise stop clang from doing.
	if t.kind == .Named && t.info.is_prelude && (t.info == bytes_info || t.info.name == "MutBytes") {
		length, at := tprintf("%s->len", holder), tprintf("%s->bytes", holder)
		if t.info == bytes_info {
			length, at = local_name("n"), local_name("b")
			w("int64_t %s = %s->len; const char *%s = %s->bytes;", length, holder, at, holder)
		}
		w("for (int64_t %s = 0; %s < %s; %s++) {{", i, i, length, i)
		gf.fc.loop_frame = len(gf.fc.frames)
		push_frame()
		if for_index_name(v) != "" do declare_owned(c.bindings[rawptr(uintptr(s) + 2)], i)
		declare_owned(b, tprintf("(int64_t)(unsigned char)%s[%s]", at, i))
		emit_block(v.body)
		pop_frame()
		w("}}")
		return
	}
	item_ct := ctype(t.args[0])
	item: string
	// A `List`, `Map` or `Set` never changes, and the loop holds it, so how many it has and where they are are read once. Clang can't tell that
	// for itself when the loop calls something, which could change anything it can't see. A `MutList` that changes in the loop is read again each time.
	fixed := t.info.is_prelude && (t.info.name == "List" || t.info.name == "Map" || t.info.name == "Set")
	if is_table(t.info) {
		// Its position among the live entries: holes don't count.
		slot := local_name("p")
		used, entries := tprintf("%s->used", holder), tprintf("%s->entries", holder)
		if fixed {
			used, entries = local_name("n"), local_name("e")
			// Its type written out, not `__typeof__`: a debugger is only kept from showing a temporary that follows the name of a type (see `name_locals`).
			w("int64_t %s = %s->used; sl_E%d *%s = %s->entries;", used, holder, ct.id, entries, holder)
		}
		if t.info.name == "MutSet" {
			// What a loop over a set that changes would visit depends on the table's layout, so a change is a panic at the next step. It's looked for before
			// the end is, so a change on the last time round is found too, and only a `break` gets out without it.
			changes := local_name("c")
			w("int64_t %s = %s->changes;", changes, holder)
			w("for (int64_t %s = 0, %s = -1;; %s++) {{", slot, i, slot)
			emit_failed_check(tprintf("%s->changes != %s", holder, changes), tprintf("sl_panic(%s, %s);", where_text(s.pos), mutset_changed()))
			w("if (%s >= %s) break;", slot, used)
		} else {
			w("for (int64_t %s = 0, %s = -1; %s < %s; %s++) {{", slot, i, slot, used, slot)
		}
		w("if (%s[%s].hash & SL_ENTRY_DEAD) continue;", entries, slot)
		w("%s++;", i)
		item = tprintf("%s[%s].k", entries, slot)
	} else {
		length, items := tprintf("%s->f_length", holder), tprintf("%s->items", holder)
		if fixed {
			length, items = local_name("n"), local_name("e")
			w("int64_t %s = %s->f_length; %s *%s = %s->items;", length, holder, debug_lines ? declared_ctype(t.args[0]) : item_ct.name, items, holder)
		}
		w("for (int64_t %s = 0; %s < %s; %s++) {{", i, i, length, i)
		item = tprintf("%s[%s]", items, i)
	}
	gf.fc.loop_frame = len(gf.fc.frames)
	push_frame()
	// `i` in `for i, x in xs` is a position of `xs`.
	in_range := 0
	if for_index_name(v) != "" {
		index := c.bindings[rawptr(uintptr(s) + 2)]
		declare_owned(index, i)
		if list := fixed_list(v.iterable); list != nil && fixed && !is_table(t.info) && !index.is_var {
			append(&gf.fc.in_range, In_Range{list, index})
			in_range = 1
		}
	}
	if b.lent_item {
		declare_lent(b, item)
	} else {
		if r := retain_of(item_ct, item); r != "" do w("%s", r)
		declare_owned(b, item)
	}
	emit_block(v.body)
	resize(&gf.fc.in_range, len(gf.fc.in_range) - in_range)
	pop_frame()
	w("}}")
}

// Evaluates an expression as an owned value of this type, still pending until someone takes it.
@(private = "file")
value_as :: proc(e: ^Expr, want: ^Type) -> string {
	value := gen_expr(e)
	gf.at = e // what's converted, for an error about it
	return convert(value, mono(e.type), mono(want))
}

// Somewhere to read a value from without owning it, valid for the rest of this statement.
@(private = "file")
borrow :: proc(e: ^Expr) -> string {
	// The fallback through gen_expr records its own dependency.
	#partial switch v in e.v {
	case Ident:
		if res, is_local := e.res.(Res_Local); is_local {
			reach(e)
			place := local_place(gf.fc, res.binding)
			if gf.fc.parts != nil do note_part(e, place, true)
			return place
		}
	case Field_Expr:
		if !field_optional(v) && !chain_is_optional(e) {
			if _, is_static := e.res.(Res_Unit); !is_static {
				_, is_fn := e.res.(Res_Fn)
				_, is_const := e.res.(Res_Const)
				if !is_fn && !is_const {
					reach(e)
					place := field_place(borrow(v.base), canon(mono(v.base.type)), v.name, e.pos)
					if gf.fc.parts != nil do note_part(e, place, true)
					return place
				}
			}
		}
	}
	return gen_expr(e)
}

// Notes that its work item's C can reach into the expression's type: see `needs_of`. Every way to an expression's C goes through
// `gen_expr_value` or `borrow`.
@(private = "file")
reach :: #force_inline proc(e: ^Expr) {
	if g.no_text || e.type == nil || e.type.kind == .Prim do return
	t := mono(e.type)
	if t.canon_id == 0 || t.kind == .Prim do return
	if n := len(g.reached); n > g.reached_from && g.reached[n - 1] == t.canon_id do return
	append(&g.reached, t.canon_id)
}

@(private = "file")
new_owned_copy :: proc(ct: ^C_Type, place: string) -> string {
	start := strings.builder_len(gf.fc.b)
	name := new_temp(ct, place)
	if ct.rc && ct.heap do write_parts("sl_retain(", name, ");\n")
	else if r := retain_of(ct, name); r != "" do w("%s", r)
	return name
}

gen_expr :: proc(e: ^Expr) -> string {
	value := gen_expr_value(e)
	if gf.fc.parts != nil do note_part(e, value, false)
	return value
}

@(private = "file")
gen_expr_value :: proc(e: ^Expr) -> string {
	gf.at = e
	reach(e)
	switch v in e.v {
	case Path_Expr:
		// Checking made it a `FieldPath` literal, and code is only generated for what checked.
		return "0"
	case Into_Expr:
		// Checking made it a literal, as for a path.
		return "0"
	case Int_Lit:
		t := canon(mono(e.type))
		return checked_literal(e, int_literal(v.text, t, false), t)
	case Float_Lit:
		if n := held_number(canon(mono(e.type))); n.kind == .Prim && n.prim == .Decimal do return checked_literal(e, decimal_literal_c(v.text, false), canon(mono(e.type)))
		return tprintf("((%s)%s)", ctype(mono(e.type)).name, strip_underscores(v.text))
	case Char_Lit:
		return tprintf("((uint32_t)%d)", i64(v.value))
	case Bool_Lit:
		return v.value ? "true" : "false"
	case String_Lit:
		return gen_string(e, v)
	case List_Lit:
		return gen_list(e, v)
	case Ident:
		return gen_ident(e, v)
	case Field_Expr:
		return gen_field(e, v)
	case Dot_Name:
		return gen_unit(e)
	case Call:
		return gen_call(e, v)
	case Record_Lit:
		return gen_record(e, v)
	case With_Expr:
		return gen_with(e, v)
	case Lambda:
		return gen_lambda(e, v)
	case Binary:
		return gen_binary(e, v)
	case Unary:
		return gen_unary(e, v)
	case Try_Expr:
		return gen_try(e, v)
	case If_Expr:
		ct := ctype(mono(e.type))
		result := local_name("t")
		start := strings.builder_len(gf.fc.b)
		w("%s %s = %s;", ct.name, result, ct.zero)
		emit_if(e, v, result, mono(e.type))
		pend(result, ct)
		return result
	case Match_Expr:
		arm := settled_arm(v)
		if arm != nil {
			if _, is_block := arm.v.(Block_Expr); !is_block do return value_as(arm, mono(e.type))
		}
		ct := ctype(mono(e.type))
		result := local_name("t")
		w("%s %s = %s;", ct.name, result, ct.zero)
		if arm != nil {
			emit_branch(arm, result, mono(e.type))
		} else {
			emit_match(e, v, result, mono(e.type))
		}
		pend(result, ct)
		return result
	case Match_Type:
		// In an instance it's been replaced by its arm by now, and a template is only generated as its instances. See comptime.odin.
		unsupported(e.pos, e.end, "a `match type` outside an instance")
		return "0"
	case Is_Expr:
		// Worked out here, for the same reason as in gen_comparison: the subject can be a temporary that the end of a statement releases.
		subject := borrow(v.value)
		return new_temp(ctype(t_bool), pattern_test(v.pattern, subject, canon(mono(v.value.type))))
	case Index_Expr:
		length, items := list_parts(v.base, borrow(v.base))
		index := local_name("i")
		w("int64_t %s = %s;", index, gen_expr(v.index))
		if !loop_in_range(v.base, v.index) do emit_index_check(length, index, e.pos)
		return new_owned_copy(ctype(mono(e.type)), tprintf("%s[%s]", items, index))
	case Block_Expr:
		ct := ctype(mono(e.type))
		result := local_name("t")
		w("%s %s = %s;", ct.name, result, ct.zero)
		emit_block_value(v.block, result, mono(e.type))
		pend(result, ct)
		return result
	case Range_Expr:
		// An ordinary `Range`, as `gen_record` would make it. A `for` over one written there doesn't come here.
		from := gen_expr(v.from)
		to := gen_expr(v.to)
		ct := ctype(canon(mono(e.type)))
		name := new_temp(ct, object_alloc(ct, tprintf("sl_alloc(sizeof(%s), %s)", strings.trim_suffix(ct.name, " *"), drop_of(ct))))
		w("%s->%s = %s; %s->%s = %s; %s->%s = %s;", name, c_field("from"), from, name, c_field("to"), to, name, c_field("inclusive"), v.inclusive ? "true" : "false")
		return name
	}
	return "0"
}

@(private = "file")
run_local :: proc(e: ^Expr) -> ^Binding {
	if e == nil do return nil
	if _, name := e.v.(Ident); !name do return nil
	r, local := e.res.(Res_Local)
	if !local || r.binding.is_var || r.binding.boxed do return nil
	return r.binding
}

@(private = "file")
byte_source :: proc(e: ^Expr) -> ^Binding {
	data := run_local(e)
	if data == nil do return nil
	t := canon(mono(data.type))
	if t.kind == .Prim && t.prim == .String || t.kind == .Named && t.info == bytes_info do return data
	return nil
}

// In `for i in lo..hi { let b = data.at(i); ... }` the first thing that
// would happen at a bad position is always this panic. Don't look past any
// statement or into a larger expression, even one that seems harmless.
@(private = "file")
first_byte_read :: proc(body: ^Block, index: ^Binding) -> (^Expr, ^Binding) {
	// When stepping through the source, stop at the failing read with
	// its index still in scope, not after the loop.
	if gf.fc.debug && positions_apart do return nil, nil
	if index == nil || index.is_var || index.boxed || len(body.stmts) == 0 do return nil, nil
	let, bound := body.stmts[0].v.(Let_Stmt)
	if !bound || let.value == nil || let.otherwise != nil || let_pattern(let) != nil do return nil, nil
	if _, call := let.value.v.(Call); !call do return nil, nil
	res, ok := let.value.res.(Res_Call)
	if !ok || !immutable_byte_read(res.f) || len(res.slots) != 1 || run_local(res.slots[0]) != index do return nil, nil
	data := byte_source(res.receiver)
	if data == nil || gf.fc.names[data] == "" do return nil, nil
	return let.value, data
}

@(private = "file")
immutable_byte_read :: proc(f: ^Fn_Info) -> bool {
	return f != nil && f.library == "prelude" && f.owner != nil && f.decl.body == nil &&
	       (f.owner == bytes_info && f.name == "at" || f.owner.name == "string" && f.name == "byteAt") &&
	       f.has_self && param_borrowed(f, 0)
}

@(private = "file")
byte_in_range :: proc(base, index: ^Expr) -> bool {
	data, i := run_local(base), run_local(index)
	for r in gf.fc.in_range do if r.list == data && r.index == i do return true
	return false
}

// A local `List` that can't be given another, which a loop's counter can be known to stay inside: `xs` in `for i in 0..xs.length`.
@(private = "file")
fixed_list :: proc(e: ^Expr) -> ^Binding {
	if _, is_name := e.v.(Ident); !is_name do return nil
	res, is_local := e.res.(Res_Local)
	if !is_local || res.binding.is_var || res.binding.boxed do return nil
	t := canon(mono(res.binding.type))
	if t.kind != .Named || !t.info.is_prelude || t.info.name != "List" do return nil
	return res.binding
}

// Whether `xs[i]` is a position of `xs` that a loop around it goes through, so it can't be out of range. A `List` never changes, and neither
// can `xs` or `i`, nor a `MutList` that `read_lists_once` found the loop can't change.
@(private = "file")
loop_in_range :: proc(base, index: ^Expr) -> bool {
	list := fixed_list(base)
	if list == nil do list = read_once_list(base)
	if list == nil do return false
	if _, is_name := index.v.(Ident); !is_name do return false
	res, is_local := index.res.(Res_Local)
	if !is_local do return false
	for r in gf.fc.in_range do if r.list == list && r.index == res.binding {
		if loop_remarks != "" do index_check_left_out[base] = true
		return true
	}
	return false
}

@(private = "file")
emit_index_check :: proc(length, index: string, pos: Pos) {
	emit_failed_check(tprintf("(uint64_t)%s >= (uint64_t)%s", index, length), tprintf("sl_index_unfit(%s, %s, %s);", where_text(pos), index, length))
}

// A list's length and where its items are, as C: read through the list each time, or the locals a loop around it read them into once.
@(private = "file")
list_parts :: proc(e: ^Expr, base: string) -> (length, items: string) {
	if list := read_once_list(e); list != nil {
		for r in gf.fc.read_once do if r.list == list do return r.length, r.items
	}
	return tprintf("%s->f_length", base), tprintf("%s->items", base)
}

@(private = "file")
read_once_list :: proc(e: ^Expr) -> ^Binding {
	if _, is_name := e.v.(Ident); !is_name do return nil
	res, is_local := e.res.(Res_Local)
	return is_local && read_once_list_of(res.binding) ? res.binding : nil
}

@(private = "file")
read_once_list_of :: proc(list: ^Binding) -> bool {
	for r in gf.fc.read_once do if r.list == list do return true
	return false
}

// Before a `for i in` a range: the length of each list its body indexes, and where its items are, read into locals once, when nothing in the body
// can change them. Read through the list each time, clang has to take a store to an item as perhaps a change to where the items are, and can't
// tell how far the loop reaches into them. A `List` never changes, and a `MutList` doesn't in a body that calls nothing (see `leaves_lists_alone`),
// as only a call can make it grow or shrink, and a task can't give way without one. Returns how many it read, for the loop to take back after.
@(private = "file")
read_lists_once :: proc(body: ^Block) -> int {
	lists := make([dynamic]^Binding, context.temp_allocator)
	if !leaves_lists_alone(body, &lists) do return 0
	start := len(gf.fc.read_once)
	for list in lists {
		if read_once_list_of(list) do continue // an outer loop read it
		name := gf.fc.names[list]
		item := canon(mono(list.type)).args[0]
		length, items := local_name("n"), local_name("e")
		w("int64_t %s = %s->f_length; %s *%s = %s->items;", length, name, debug_lines ? declared_ctype(item) : ctype(item).name, items, name)
		append(&gf.fc.read_once, Read_Once{list, length, items})
	}
	return len(gf.fc.read_once) - start
}

// Whether a loop's body can't change a list's length or where its items are: it calls no function, and its only operators, conversions and
// comparisons are on numbers, strings and the like, which the generator writes out or the runtime does. Notes in `lists` each local list it indexes
// that was there before the loop and can't be given another.
@(private = "file")
leaves_lists_alone :: proc(b: ^Block, lists: ^[dynamic]^Binding) -> bool {
	if b == nil do return true
	for s in b.stmts {
		#partial switch v in s.v {
		case Let_Stmt:
			if v.otherwise != nil || let_pattern(v) != nil || !leaves_lists_alone_expr(v.value, lists) do return false
		case Assign_Stmt:
			if !leaves_lists_alone_expr(v.target, lists) || !leaves_lists_alone_expr(v.value, lists) do return false
		case Expr_Stmt:
			if !leaves_lists_alone_expr(v.expr, lists) do return false
		case Jump_Stmt:
		case:
			return false
		}
	}
	return true
}

@(private = "file")
leaves_lists_alone_expr :: proc(e: ^Expr, lists: ^[dynamic]^Binding) -> bool {
	if e == nil do return true
	// What a user's own method could be behind: an `Ord`, a rule, an operator on a type of its own.
	plain :: proc(t: ^Type) -> bool {return canon(mono(t)).kind == .Prim}
	#partial switch v in e.v {
	case Int_Lit, Float_Lit, Bool_Lit, Char_Lit:
		return true
	case Ident:
		_, is_local := e.res.(Res_Local)
		return is_local
	case Field_Expr:
		return !field_optional(v) && leaves_lists_alone_expr(v.base, lists)
	case Binary:
		return plain(e.type) && plain(v.left.type) && plain(v.right.type) && leaves_lists_alone_expr(v.left, lists) && leaves_lists_alone_expr(v.right, lists)
	case Unary:
		return plain(e.type) && leaves_lists_alone_expr(v.value, lists)
	case If_Expr:
		return v.let_name == "" && len(if_clauses(v)) == 0 && leaves_lists_alone_expr(v.cond, lists) && leaves_lists_alone(v.then, lists) && leaves_lists_alone_expr(v.otherwise, lists)
	case Block_Expr:
		return leaves_lists_alone(v.block, lists)
	case Call:
		res, is_conversion := e.res.(Res_Conversion)
		return is_conversion && res.info.kind == .Prim && !v.asks && len(v.args) == 1 && plain(v.args[0].value.type) && leaves_lists_alone_expr(v.args[0].value, lists)
	case Index_Expr:
		t := canon(mono(v.base.type))
		if v.optional || t.kind != .Named || !t.info.is_prelude || t.info.name != "List" && t.info.name != "MutList" do return false
		if !leaves_lists_alone_expr(v.base, lists) || !leaves_lists_alone_expr(v.index, lists) do return false
		if _, is_name := v.base.v.(Ident); is_name {
			res := v.base.res.(Res_Local)
			if !res.binding.is_var && !res.binding.boxed && res.binding in gf.fc.names && !slice.contains(lists[:], res.binding) do append(lists, res.binding)
		}
		return true
	}
	return false
}

// `T name = MACRO(T, args, where)`, for one of sloppy.h's checks that panic. With tasks it's the macro's `_FAILS` form, so that what comes after a
// panic goes in its branch. Without, a panic in these never returns already, and the C is as it was.
@(private = "file")
checked_temp :: proc(ct: ^C_Type, macro, args, where_at: string) -> string {
	if !g.tasks do return new_temp(ct, tprintf("%s(%s, %s, %s)", macro, ct.name, args, where_at))
	name := local_name("t")
	w("%s %s;", ct.name, name)
	emit_failed_check(tprintf("%s_FAILS(%s, %s, &%s, %s)", macro, ct.name, args, name, where_at), "")
	pend(name, ct)
	return name
}

// An integer where a `Decimal` goes, as in `price * qty`, made one first, which is exact.
@(private = "file")
decimal_of :: proc(value: string, from: ^Type) -> string {
	f := canon(from)
	if f.kind != .Prim || f.prim == .Decimal do return value
	if f.prim == .U8 || f.prim == .U16 || f.prim == .U32 || f.prim == .U64 do return aprintf("sl_dec_from_uint((uint64_t)%s)", value)
	return aprintf("sl_dec_from_int((int64_t)%s)", value)
}

// A number literal in a `T: Arithmetic` that turned out to be a type of one value becomes one, made as `Quantity(0)` would be, rule and all.
@(private = "file")
checked_literal :: proc(e: ^Expr, value: string, t: ^Type) -> string {
	if t.kind != .Named || rule_of(t.info) == nil do return value
	name := new_temp(ctype(t), value)
	gen_rule_check(e, t.info, name, ctype(t), t)
	return name
}

@(private = "file")
gen_ident :: proc(e: ^Expr, v: Ident) -> string {
	switch res in e.res {
	case Res_Local:
		if res.binding in gf.fc.dropped do return local_place(gf.fc, res.binding) // `None`, which has nothing to count
		t := mono(res.binding.type)
		ct := ctype(t)
		if discard_temps() do return "local"
		place := gf.fc.names[res.binding]
		if !ct.rc {
			// A `var` can change before this value is used, so it's copied. Other locals never change.
			if res.binding.is_var do return new_temp(ct, place)
			return place
		}
		if e.moves {
			if lab_enabled && !g.no_text {
				gf.fc.lab_moves[e] = true
				if lab_movable_owner(t) do gf.fc.lab_db_moves[e] = true
			}
			start := strings.builder_len(gf.fc.b)
			name := new_temp(ct, place)
			w("%s = %s;", place, zero_literal(ct))
			if gf.fc.parts != nil do append(&gf.fc.moved, place)
			return name
		}
		return new_owned_copy(ct, place)
	case Res_Const:
		// A C constant is C's name where it's used, so a variable is read each time.
		if res.binding.at_start != nil && res.binding.at_start.extern_const != nil do return gen_expr(res.binding.at_start.value)
		if res.binding.at_start != nil do return started_let(res.binding)
		return constant_value(res.binding)
	case Res_Fn:
		return fn_value_closure(e, res)
	case Res_Unit:
		return gen_unit(e)
	case Res_Call, Res_Variant_Call, Res_Conversion, Res_Value_Call, Res_Record, Res_Lambda:
	}
	unsupported(e.pos, e.end, tprintf("the value `%s`", v.name))
	return "0"
}

// A number or string is written out where it's used. Anything bigger is laid out once in the C as immortal objects, like string literals, so
// using it never allocates or counts, and it needs no setup before `main`.
@(private = "file")
constant_value :: proc(b: ^Binding) -> string {
	if !is_literal_data(b.const_value) do return gen_expr(b.const_value)
	if name, ok := g.constants[b]; ok do return name
	t := canon(b.type)
	ct := ctype(t)
	data, made := constant_made(b.const_value, t)
	name := data
	if !ct.heap {
		name = aprintf("const_%d", content_id("const", tprintf("%s = %s", ct.name, data)))
		sbprintf(&g.protos, "static %s %s = %s;\n", ct.name, name, data)
		lab_const_note(&g, {name = name, kind = .Value, ct = ct, value = made})
	}
	g.constants[b] = name
	return name
}

// The function that fills a let's static, and then makes what it holds immortal. A panic in it ends the program, saying which let it was.
@(private = "file")
emit_let_start :: proc(b: ^Binding) {
	d := b.at_start
	name := g.lets[b]
	saved_node := enter_node(name)
	defer gf.node = saved_node
	gf.file = b.pkg.file
	gf.written_at = nil
	gf.in_decoder = false
	gf.current_depth = 0
	live_start()
	live := make(Live)
	analyze_expr(d.value, &live)
	ctx := Fn_Ctx {
		ret   = t_void,
		name  = tprintf("start_%s", name),
		debug = debug_lines,
	}
	if test_since && b.pkg != nil && b.pkg.lib == nil && !strings.has_prefix(path_at(b.pkg.file, d.pos.offset), "<") do ctx.shown = tprintf("let %s", b.name)
	ctx.b = strings.builder_make()
	saved := gf.fc
	gf.fc = &ctx
	defer gf.fc = saved
	push_frame()
	t := canon(b.type)
	value := value_as(d.value, t)
	take(value)
	flush_temps()
	w("%s = %s;", name, value)
	pop_frame()
	if lab_enabled && lab_con_wanted(&g) && !debug_lines && !test_since && emit_let_lowered(b, name, ctx.name, t) do return
	if forever := share_of(ctype(t), name, &g.protos, &g.funcs); forever != "" {
		g.needs_shares = true
		w("sl_immortal_begin();")
		w("%s", forever)
		w("sl_immortal_end();")
	}
	w("return 0;")
	// Leaving early, on a panic in a program with tasks, returns what a `void` function does.
	signature := tprintf("static %s %s(void)", ctype(t_void).name, ctx.name)
	sbprintf(&g.protos, "%s;\n", signature)
	write_function(signature, &ctx, d.pos)
	append(&g.cuts, Cut{reached = {g.reached_from, len(g.reached)}, end = strings.builder_len(g.funcs), name = ctx.name})
}

@(private = "file")
emit_let_lowered :: proc(b: ^Binding, let, name: string, t: ^Type) -> bool {
	inst := let_instance(b, let, t)
	saved := gf.emitting
	gf.emitting = inst
	defer gf.emitting = saved
	ct := ctype(t)
	gf.fc.ret = t
	wrapper, lowered := lab_lower(&g, inst, ct.name)
	gf.fc.ret = t_void
	if !lowered do return false
	g.lab_startups += 1
	inst.prototype[0] = strings.builder_len(g.protos)
	sbprintf(&g.protos, "static %s %s(void);\n", ct.name, inst.name)
	inst.prototype[1] = strings.builder_len(g.protos) - len(";\n")
	g.lab_written[inst.name] = inst
	made := Fn_Ctx{name = inst.name, ret = t, b = wrapper}
	write_lab_entry(inst, &made)

	forever := share_of(ct, let, &g.protos, &g.funcs)
	if forever != "" do g.needs_shares = true
	start := strings.builder_len(g.funcs)
	sbprintf(&g.protos, "static %s %s(void);\n", ctype(t_void).name, name)
	sbprintf(&g.funcs, "static %s %s(void) {{\n  %s value = %s();\n", ctype(t_void).name, name, ct.name, inst.name)
	if g.tasks do strings.write_string(&g.funcs, "  if (sl_unwound()) return 0;\n")
	sbprintf(&g.funcs, "  %s = value;\n", let)
	if forever != "" do sbprintf(&g.funcs, "  sl_immortal_begin();\n  %s\n  sl_immortal_end();\n", forever)
	strings.write_string(&g.funcs, "  return 0;\n}\n\n")
	lab_con_cut(start, strings.clone(name), lab_con_let(&g, strings.clone(name), let, inst.name, ct, forever != ""))
	return true
}

@(private = "file")
start_lets :: proc() -> string {
	order := ordered_lets()
	if len(order) == 0 do return ""
	b := strings.builder_make()
	strings.write_string(&b, "static void sl_start_lets(void) {\n")
	for let in order {
		sbprintf(&b, "  sl_starting = %s;\n  start_%s();\n", c_string(let.name), g.lets[let])
		if g.tasks do strings.write_string(&b, "  if (sl_unwinding) exit(101);\n")
	}
	strings.write_string(&b, "  sl_starting = NULL;\n}\n\n")
	sbprintf(&g.protos, "static void sl_start_lets(void);\n")
	start := strings.builder_len(g.funcs)
	strings.write_string(&g.funcs, strings.to_string(b))
	if lab_con_wanted(&g) {
		lets := make([][2]string, len(order), context.temp_allocator)
		for let, i in order do lets[i] = {let.name, g.lets[let]}
		lab_con_cut(start, "sl_start_lets", lab_con_start_lets(&g, lets))
	} else do append(&g.cuts, Cut{reached = {g.reached_from, len(g.reached)}, end = strings.builder_len(g.funcs), name = "sl_start_lets"})
	return "  sl_start_lets();\n"
}

// C for a constant's value, valid in a static initializer. Objects get a static of their own, ahead of whatever points at them. What would need
// a conversion to be laid out is worked out at start instead, as the checker decides: see `laid_out_as`.
@(private = "file")
constant_data :: proc(e: ^Expr, want: ^Type) -> string {
	text, _ := constant_made(e, want)
	return text
}

// The same, and what it is for writing it without C: see backend_lab_constants.odin.
@(private = "file")
constant_made :: proc(e: ^Expr, want: ^Type) -> (string, Lab_Const) {
	t := canon(want)
	if t.kind == .Variant do t = parent_of(t)
	ct := ctype(t)
	object :: proc(ct: ^C_Type, body: string, def: Lab_Const_Def) -> (string, Lab_Const) {
		identity := tprintf("%s {%s", ct.name, body)
		if g.sharing_data {
			if name, ok := g.data_shared[identity]; ok do return name, lab_const_leaf(name)
		}
		id := content_id("const", identity)
		sbprintf(&g.protos, "static %s const_%d = {{%s%s}};\n", strings.trim_suffix(ct.name, " *"), id, IMMORTAL_HEADER, body)
		name := aprintf("(&const_%d)", id)
		if g.sharing_data do g.data_shared[strings.clone(identity)] = name
		def := def
		def.name, def.ct = name[2:len(name)-1], ct
		lab_const_note(&g, def)
		return name, lab_const_leaf(name)
	}
	variant_of :: proc(t: ^Type, ct: ^C_Type, index: int, inside: string, parts: []Lab_Const_Part) -> (string, Lab_Const) {
		name := t.info.variants[index].name
		body := inside == "" ? tprintf(".tag = %d", index) : tprintf(".tag = %d, .as.%s = {{%s}}", index, c_variant(name), inside)
		made := Lab_Const{kind = .Union, index = index, parts = parts}
		if is_by_value_union(t.info) do return aprintf("{{%s}}", body), made
		return object(ct, tprintf(", %s", body), {kind = .Variant, value = made})
	}
	#partial switch v in e.v {
	case List_Lit:
		item := canon(t.args[0])
		b := strings.builder_make(context.temp_allocator)
		items := make([]Lab_Const, len(v.items))
		for value, i in v.items {
			text: string
			text, items[i] = constant_made(value, item)
			sbprintf(&b, "%s, ", text)
		}
		// Never a null pointer, even when empty, because copying it passes this to `memcpy`.
		identity := tprintf("%s[%d]%s", ctype(item).name, len(v.items), strings.to_string(b))
		if g.sharing_data {
			if name, ok := g.data_shared[identity]; ok do return object(ct, tprintf(", .f_length = %d, .cap = %d, .items = %s", len(v.items), len(v.items), name), {kind = .List, count = len(v.items), value = {name = name}})
		}
		id := content_id("items", identity)
		if g.sharing_data do g.data_shared[strings.clone(identity)] = aprintf("items_%d", id)
		initial := len(v.items) > 0 ? tprintf(" = {{%s}}", strings.to_string(b)) : ""
		sbprintf(&g.protos, "static %s items_%d[%d]%s;\n", ctype(item).name, id, max(len(v.items), 1), initial)
		name := aprintf("items_%d", id)
		lab_const_note(&g, {name = name, kind = .Items, ct = ctype(item), items = items})
		return object(ct, tprintf(", .f_length = %d, .cap = %d, .items = items_%d", len(v.items), len(v.items), id), {kind = .List, count = len(v.items), value = {name = name}})
	case Record_Lit:
		res := e.res.(Res_Record)
		// One the checker made as a constant, as an `@` path, is one object wherever it's written, and what's in it is shared with any the same,
		// since none of it can change: see `gen_record`.
		key := ""
		saved_sharing := g.sharing_data
		if v.constant && resolved_data(e) {
			key = constant_record_key(t, e)
			if name, ok := g.constants_laid_out[key]; ok do return name, lab_const_leaf(name)
			g.sharing_data = true
		}
		declared := res.variant >= 0 ? res.info.variants[res.variant].fields : res.info.fields
		b := strings.builder_make(context.temp_allocator)
		parts := make([dynamic]Lab_Const_Part, 0, len(v.fields))
		for field in v.fields {
			for f, i in declared {
				if f.name != field.name do continue
				text, part := constant_made(field.value, subst(f.type, t.info.params, t.args))
				append(&parts, Lab_Const_Part{i, part})
				sbprintf(&b, ".%s = %s, ", c_field(f.name), text)
			}
		}
		name: string
		made: Lab_Const
		if res.variant >= 0 do name, made = variant_of(t, ct, res.variant, strings.to_string(b), parts[:])
		else do name, made = object(ct, tprintf(", %s", strings.to_string(b)), {kind = .Record, value = {parts = parts[:]}})
		g.sharing_data = saved_sharing
		if key != "" do g.constants_laid_out[strings.clone(key)] = name
		return name, made
	case Call:
		#partial switch res in e.res {
		case Res_Variant_Call:
			b := strings.builder_make(context.temp_allocator)
			parts := make([]Lab_Const_Part, len(res.slots))
			for slot, i in res.slots {
				text, part := constant_made(slot, subst(res.info.variants[res.index].payload[i], t.info.params, t.args))
				parts[i] = {i, part}
				sbprintf(&b, ".sl_p%d = %s, ", i, text)
			}
			return variant_of(t, ct, res.index, strings.to_string(b), parts)
		case Res_Conversion:
			return constant_made(v.args[0].value, canon(v.args[0].value.type))
		}
	case Ident, Field_Expr, Dot_Name:
		if held, is_field := e.v.(Field_Expr); is_field && is_held_read(e) do return constant_made(held.base, canon(held.base.type))
		#partial switch res in e.res {
		case Res_Const:
			if !ct.heap do return constant_made(res.binding.const_value, t)
			name := constant_value(res.binding)
			return name, lab_const_leaf(name)
		case Res_Unit:
			if is_by_value_union(res.info) do return aprintf("{{.tag = %d}}", res.index), {kind = .Union, index = res.index}
			name := gen_unit(e)
			return name, lab_const_leaf(name)
		}
	}
	text := gen_expr(e)
	return text, lab_const_leaf(text)
}

// A top-level function used as a value: a closure with nothing captured, shared by everyone who uses it.
@(private = "file")
fn_value_closure :: proc(e: ^Expr, res: Res_Fn) -> (value: string) {
	defer if lab_enabled && !g.no_text && gf.fc != nil && lab_closure_type(mono(e.type)) do gf.fc.lab_thunks[e] = value
	if res.f.decl.is_extern do return extern_value_closure(res.f)
	note_zstd_level_value(res.f)
	to := make([]^Type, len(res.to))
	for t, i in res.to do to[i] = mono(t)
	widen_handed(to, res.asks)
	inst := instance(res.f, res.from, to)
	if name, ok := g.thunks[inst.name]; ok do return name
	id := stable_id(tprintf("closure %s", inst.name))
	b := strings.builder_make(context.temp_allocator)
	sbprintf(&b, "static %s closure_%d(SlClosure *self", ctype(inst.ret).name, id)
	args := strings.builder_make(context.temp_allocator)
	by_pointer := closure_takes_pointer(inst.params)
	for t, i in inst.params {
		sbprintf(&b, by_pointer[i] ? ", const %s *sl_a%d" : ", %s sl_a%d", ctype(t).name, i)
		if i > 0 do strings.write_string(&args, ", ")
		sbprintf(&args, by_pointer[i] ? "*sl_a%d" : "sl_a%d", i)
	}
	strings.write_string(&b, ")")
	// Declared with its parameters, as `()` would conflict with a `bool` one, which C promotes in a call through an unprototyped name.
	signature := strings.clone(strings.to_string(b), context.temp_allocator)
	sbprintf(&b, " {{ return %s(%s); }}\n", inst.name, strings.to_string(args))
	start := strings.builder_len(g.funcs)
	strings.write_string(&g.funcs, strings.to_string(b))
	if made := lab_con_value_thunk(&g, inst, id, by_pointer); made != nil do lab_con_cut(start, made.name, made)
	sbprintf(&g.protos, "%s;\nstatic SlClosure closure_obj_%d = {{%s, (void *)closure_%d}};\n", signature, id, IMMORTAL_HEADER, id)
	lab_const_note(&g, {name = aprintf("closure_obj_%d", id), kind = .Function, value = {name = aprintf("closure_%d", id)}})
	name := aprintf("(&closure_obj_%d)", id)
	g.thunks[inst.name] = name
	return name
}

// A C function used as a value: a closure whose body is the call, with what `gen_extern_call` does to get there and back, so a `blocking`
// one still goes to the pool. A closure owns what it's given, so it releases that after the call.
@(private = "file")
extern_value_closure :: proc(f: ^Fn_Info) -> string {
	key := tprintf("extern %s", c_fn_name(f))
	if name, ok := g.thunks[key]; ok do return name
	id := stable_id(key)
	ret := canon(f.ret)
	ret_ct := ctype(ret)
	ctx := Fn_Ctx {
		ret  = ret,
		name = aprintf("closure_%d", id),
	}
	ctx.b = strings.builder_make()
	saved := gf.fc
	gf.fc = &ctx
	push_frame()
	signature := strings.builder_make(context.temp_allocator)
	sbprintf(&signature, "static %s closure_%d(SlClosure *self", ret_ct.name, id)
	values := make([]string, len(f.params), context.temp_allocator)
	param_types := make([]^Type, len(f.params), context.temp_allocator)
	for p, i in f.params do param_types[i] = canon(p.type)
	by_pointer := closure_takes_pointer(param_types)
	for p, i in f.params {
		ct := ctype(param_types[i])
		values[i] = aprintf("sl_a%d", i)
		if by_pointer[i] {
			sbprintf(&signature, ", const %s *sl_p%d", ct.name, i)
			w("%s sl_a%d = *sl_p%d;", ct.name, i, i)
		} else {
			sbprintf(&signature, ", %s sl_a%d", ct.name, i)
		}
		append(&top_frame().locals, Local{values[i], ct})
	}
	strings.write_string(&signature, ")")
	result := extern_call(f, values, gf.at != nil ? gf.at.pos : f.decl.pos)
	if ret.kind != .Void do take(result)
	pop_frame()
	if ret.kind != .Void do w("return %s;", result)
	gf.fc = saved
	write_function(strings.to_string(signature), &ctx, {})
	sbprintf(&g.protos, "%s;\nstatic SlClosure closure_obj_%d = {{%s, (void *)closure_%d}};\n", strings.to_string(signature), id, IMMORTAL_HEADER, id)
	lab_const_note(&g, {name = aprintf("closure_obj_%d", id), kind = .Function, value = {name = aprintf("closure_%d", id)}})
	name := aprintf("(&closure_obj_%d)", id)
	g.thunks[key] = name
	return name
}

// A variant with nothing in it. Heap unions share one immortal object per variant.
@(private = "file")
gen_unit :: proc(e: ^Expr) -> string {
	res, ok := e.res.(Res_Unit)
	if !ok {
		unsupported(e.pos, e.end, "this value")
		return "0"
	}
	// ctype interns (or copies) the shape. None is a common default,
	// repeated at each call in every pass.
	buf: [4]^Type
	args := len(res.args) <= len(buf) ? buf[:len(res.args)] : make([]^Type, len(res.args), context.temp_allocator)
	for a, i in res.args do args[i] = mono(a)
	t := Type{kind = .Named, info = res.info, args = args}
	ct := ctype(&t)
	if discard_temps() do return "unit"
	if is_by_value_union(res.info) {
		value := aprintf("((%s){{.tag = %d}})", ct.name, res.index)
		return value
	}
	return unit_object(ct, res.index)
}

@(private = "file")
gen_string :: proc(e: ^Expr, v: String_Lit) -> string {
	reuse := g.reuse_text
	g.reuse_text = false
	if len(v.parts) == 0 do return string_literal(v.segments[0])
	if known, is_known := names_only(v); is_known {
		if lab_enabled && !g.no_text do gf.fc.lab_names[e] = strings.clone(known)
		return string_literal(known)
	}
	if !reuse {
		if call, shown := shown_by_call(e, v); shown {
			if lab_enabled && !g.no_text do gf.fc.lab_shown[e] = call
			return gen_expr(call)
		}
	}
	b := local_name("b")
	start := strings.builder_len(gf.fc.b)
	w("SlBuilder %s;", b)
	if reuse {
		place := gf.fc.names[v.parts[0].res.(Res_Local).binding]
		w("sl_b_adopt(&%s, %s);", b, place)
		w("%s = NULL;", place)
	} else {
		w("sl_b_init(&%s);", b)
	}
	pend(b, &builder_ct)
	for segment, i in v.segments {
		if len(segment) > 0 {
			start = strings.builder_len(gf.fc.b)
			w("sl_b_bytes(&%s, %s, %d);", b, c_string(segment), len(segment))
		}
		if i >= len(v.parts) || (reuse && i == 0) do continue
		part := v.parts[i]
		value := borrow(part)
		start = strings.builder_len(gf.fc.b)
		w("%s", interpolate_call(mono(part.type), tprintf("&%s", b), value))
		if lab_enabled && !g.no_text && (canon(mono(part.type)).kind != .Prim || is_decimal(mono(part.type)) ||
		   gf.emitting != nil && gf.emitting.f.name == "$number" && lab_number_prim(mono(part.type))) {
			gf.fc.lab_parts[part] = true
		}
		if canon(mono(part.type)).kind != .Prim do emit_unwind_check() // a `toString` may be in there, at any depth
	}
	take(b)
	start = strings.builder_len(gf.fc.b)
	name := new_temp(ctype(t_string), tprintf("sl_b_finish(&%s)", b))
	return name
}

// Text made of nothing but names, as `"${nameOf<http.Request>()}Problem"`, which is known when the program is compiled, so it's a literal.
@(private = "file")
names_only :: proc(v: String_Lit) -> (string, bool) {
	b := strings.builder_make(context.temp_allocator)
	for segment, i in v.segments {
		strings.write_string(&b, segment)
		if i >= len(v.parts) do continue
		res, is_call := v.parts[i].res.(Res_Call)
		if !is_call || !is_name_of(res.f) do return "", false
		strings.write_string(&b, described_name(canon(mono(res.to[0]))))
	}
	return strings.to_string(b), true
}

@(private = "file")
gen_list :: proc(e: ^Expr, v: List_Lit) -> string {
	t := canon(mono(e.type))
	ct := ctype(t)
	item := t.args[0]
	values := make([dynamic]string, context.temp_allocator)
	for value in v.items do append(&values, value_as(value, item))
	name := new_temp(ct, tprintf("list_new_%d(%d)", ct.id, len(v.items)))
	for value in values {
		take(value)
		w("list_push_%d(%s, %s);", ct.id, name, value)
	}
	return name
}

@(private = "file")
gen_field :: proc(e: ^Expr, v: Field_Expr) -> string {
	switch res in e.res {
	case Res_Unit:
		return gen_unit(e)
	case Res_Fn:
		return fn_value_closure(e, res)
	case Res_Const:
		// A C constant is C's name where it's used, so a variable is read each time.
		if res.binding.at_start != nil && res.binding.at_start.extern_const != nil do return gen_expr(res.binding.at_start.value)
		if res.binding.at_start != nil do return started_let(res.binding)
		return constant_value(res.binding)
	case Res_Local, Res_Call, Res_Variant_Call, Res_Conversion, Res_Value_Call, Res_Record, Res_Lambda:
	}
	base_type := canon(mono(v.base.type))
	// A type of one value is what it holds in memory, so `id.value` is `id`, as `int(id)` was.
	if reads_held(base_type, v.name) do return gen_expr(v.base)
	if base_type.kind == .Named && base_type.info == option_info && (field_optional(v) || chain_is_optional(v.base)) {
		// `a?.b`: empty stays empty, and otherwise it's the field, wrapped unless it's already optional.
		base := borrow(v.base)
		ct := ctype(mono(e.type))
		result := local_name("t")
		w("%s %s = {{.tag = 1}};", ct.name, result)
		inner_type := canon(base_type.args[0])
		field, _ := find_field(inner_type, v.name)
		place := field_place(tprintf("%s.as.v_f_Some.sl_p0", base), inner_type, v.name, e.pos)
		field_ct := ctype(field.type)
		w("if (%s.tag == 0) {{", base)
		if field_ct == ct {
			w("%s = %s;", result, place)
		} else {
			w("%s.tag = 0;", result)
			w("%s.as.v_f_Some.sl_p0 = %s;", result, place)
		}
		if r := retain_of(ct, result); r != "" do w("%s", r)
		w("}}")
		pend(result, ct)
		return result
	}
	ct := ctype(mono(e.type))
	base := borrow(v.base)
	place := field_place(base, base_type, v.name, e.pos)
	return new_owned_copy(ct, place)
}

@(private = "file")
gen_args :: proc(slots: []^Expr, params: []^Type, defaults: ^Fn_Decl) -> []string {
	values := make([]string, len(slots))
	for slot, i in slots {
		switch {
		case slot != nil:
			values[i] = value_as(slot, params[i])
		case defaults != nil && defaults.args[i].default != nil:
			values[i] = value_as(defaults.args[i].default, params[i])
		case:
			values[i] = "0"
		}
	}
	return values
}

@(private = "file")
gen_call :: proc(e: ^Expr, v: Call) -> string {
	switch res in e.res {
	case Res_Call:
		if made, ok := gen_expected(res); ok do return made
		if res.f.pkg == c.prelude && res.f.owner == nil && res.f.name == "callerName" && res.f.decl.body == nil do return string_literal(callers_name())
		return gen_fn_call(e, v, res)
	case Res_Variant_Call:
		return gen_variant_call(e, res)
	case Res_Conversion:
		return gen_conversion(e, v, res)
	case Res_Value_Call:
		return gen_value_call(e, v, res)
	case Res_Local, Res_Const, Res_Fn, Res_Unit, Res_Record, Res_Lambda:
	}
	unsupported(e.pos, e.end, "this call")
	return "0"
}

// `Age(n).expect("why")` and `Span { from: a, to: b }.expect("why")`: the value made with its rule asked and a panic if it breaks it, as
// making one did before a rule gave a `Result`, so a program sure of its values is as small and as fast as it was. The panic says what
// `expect` would.
@(private = "file")
gen_expected :: proc(res: Res_Call) -> (string, bool) {
	if res.f.owner != result_info || res.f.name != "expect" || res.receiver == nil do return "", false
	why, found := "", false
	for slot in res.slots {
		if slot == nil || slot == res.receiver do continue
		if lit, is_lit := slot.v.(String_Lit); is_lit && len(lit.parts) == 0 && len(lit.segments) == 1 do why, found = lit.segments[0], true
	}
	result := mono(res.receiver.type)
	if !found || result.kind != .Named || result.info != result_info do return "", false
	made := new_clone(res.receiver^)
	#partial switch &v in made.v {
	case Call:
		if !v.asks do return "", false
		v.asks = false
	case Record_Lit:
		if !v.asks do return "", false
		v.asks = false
	case With_Expr:
		if !v.asks do return "", false
		v.asks = false
	case:
		return "", false
	}
	made.type = result.args[0]
	saved, saved_why := g.expected, g.expected_why
	g.expected, g.expected_why = made, why
	defer g.expected, g.expected_why = saved, saved_why
	value := gen_expr(made)
	// Lowering sees the original Result receiver, not the unwrapped copy.
	if lab_enabled && !g.no_text && gf.fc != nil {
		if site, ok := gf.fc.lab_rules[made]; ok do gf.fc.lab_rules[res.receiver] = site
	}
	return value, true
}

// The place `panic(why, at:)` names: C text, which `at`'s bytes are copied into, up to a length a place has, or where the panic is written
// when `at` is `None`.
@(private = "file")
place_given :: proc(at: ^Expr, t: ^Type, here: string) -> string {
	ct := ctype(t)
	value := value_as(at, t)
	take(value)
	given, text := local_name("p"), local_name("p")
	w("%s %s = %s;", ct.name, given, value)
	w("char %s[1024] = \"\";", text)
	w("if (%s.tag == 0) {{ size_t n = (size_t)%s.as.v_f_Some.sl_p0->len; if (n >= sizeof %s) n = sizeof %s - 1; memcpy(%s, %s.as.v_f_Some.sl_p0->bytes, n); %s[n] = 0; }}", given, given, text, text, text, given, text)
	at := local_name("p")
	w("const char *%s = %s.tag == 0 ? %s : %s;", at, given, text, here)
	if r := release_of(ct, given); r != "" do w("%s", r)
	return at
}

@(private = "file")
gen_fn_call :: proc(e: ^Expr, v: Call, res: Res_Call) -> string {
	res := res
	f := res.f
	reuse, reuse_when := g.reuse_field, g.reuse_when
	g.reuse_field, g.reuse_when = "", ""
	note_zstd_level(res)
	// A `snapshot` that differs has said so by the time it's back, and what's left is what a failed `assert` does there.
	if f.owner == nil && f.name == "snapshot" && f.pkg == c.prelude && !g.in_snapshot {
		g.in_snapshot = true
		call := gen_fn_call(e, v, res)
		g.in_snapshot = false
		w("%s;", call)
		w("if (sl_snapshot_differs) {{")
		w("sl_snapshot_differs = false;")
		if gf.fc.in_test {
			emit_unwind_all()
			w("return false;")
		} else if g.tasks {
			w(g.testing ? "sl_panic_quiet(%s, \"a snapshot differs\");" : "sl_panic(%s, \"a snapshot differs\");", where_text(e.pos))
			emit_unwind_check()
		} else {
			emit_unwind_all()
			w("exit(101);")
		}
		w("}}")
		return "0"
	}
	// What `any` makes is said, when a test fails, by the name it's bound to, or as the call is written.
	if f.owner == nil && f.name == "any" && f.pkg == c.prelude {
		label := g.let_named.value == e && g.let_named.name != "_" ? g.let_named.name : ""
		if label == "" && e.pos.offset < e.end && e.end <= len(gf.file.text) do label = gf.file.text[e.pos.offset:e.end]
		w("sl_any_called_as = %s;", c_string(label))
	}
	if f.owner == nil && f.decl.body == nil {
		switch f.name {
		case "bench":
			if f.pkg == c.prelude do g.benched = true
		case "panic":
			value := value_as(res.slots[0], t_string)
			take(value)
			at := where_text(e.pos)
			if len(res.slots) > 1 && res.slots[1] != nil do at = place_given(res.slots[1], canon(f.params[1].type), at)
			w("sl_panic_string(%s, %s);", at, value)
			emit_unwind_check()
			return "0"
		case "panicAtCaller":
			if f.pkg != c.prelude do break
			value := value_as(res.slots[0], t_string)
			take(value)
			// The checker let it be called only where the function is marked, which keeps its caller's place from the start.
			w("sl_panic_string(%s, %s);", gf.fc.callers_place ? "sl_at" : where_text(e.pos), value)
			emit_unwind_check()
			return "0"
		case "callerPlace":
			if f.pkg != c.prelude do break
			at := gf.fc.callers_place ? "sl_at" : where_text(e.pos)
			return new_temp(ctype(t_string), tprintf("sl_string_copy(%s, (int64_t)strlen(%s))", at, at))
		case "$embed":
			// Only ever written by the compiler, with both written out: see embedded.odin.
			path, _ := res.slots[0].v.(String_Lit)
			hash, _ := res.slots[1].v.(String_Lit)
			if hash.segments[0] == EMPTY_FILE_HASH do return string_literal("")
			name := aprintf("sl_embed_%s", hash.segments[0])
			if name not_in g.embeds {
				g.embeds[name] = strings.clone(path.segments[0])
				sbprintf(&g.protos, "extern SlString %s;\n", name)
			}
			return tprintf("(&%s)", name)
		}
	}

	if f.decl.is_extern do return gen_extern_call(e, res)
	// `build.files`, as the files it was given: see embedded.odin.
	if call_made(v) != nil do return gen_expr(call_made(v))

	to := concrete_all(res.to)
	widen_handed(to, res.asks)
	// A template's call is to what it's made into for these types, before anything asks what that lends.
	if f.decl.reads_types && f.specialization == nil {
		f = specialized(f, to, e)
		res = res_call_clone(res)
		res.f = f
		res_call_generics(res, made_from(f), res.to)
	}
	callee, _ := v.callee.v.(Field_Expr)
	// What it's given that can't be what it is here was said when this instance was come to: see `check_instance`.
	// `a?.method()`: the call only happens if there's a value.
	if res.receiver != nil {
		base_type := canon(mono(res.receiver.type))
		// A method of the optional itself takes all of it: that's how `a?.toString()` works.
		if base_type.kind == .Named && base_type.info == option_info && f.owner != option_info && (field_optional(callee) || chain_is_optional(res.receiver)) {
			base := borrow(res.receiver)
			ct := ctype(mono(e.type))
			result := local_name("t")
			// `a?.doIt()` with nothing to return is `void` either way, not an optional to start empty.
			if canon(mono(e.type)).kind == .Void do w("%s %s = 0;", ct.name, result)
			else do w("%s %s = {{.tag = 1}};", ct.name, result)
			w("if (%s.tag == 0) {{", base)
			push_frame()
			inner := canon(base_type.args[0])
			inner_ct := ctype(inner)
			receiver := new_owned_copy(inner_ct, tprintf("%s.as.v_f_Some.sl_p0", base))
			value := finish_call(e, res, f, to, receiver, "")
			ret_type := canon_in(f.ret, res.from, to)
			if canon(mono(e.type)).kind == .Void {
				// `a?.doIt()` with nothing to return.
			} else if ctype(ret_type) == ct {
				take(value)
				w("%s = %s;", result, value)
			} else {
				take(value)
				w("%s.tag = 0;", result)
				w("%s.as.v_f_Some.sl_p0 = %s;", result, value)
			}
			pop_frame()
			w("}}")
			pend(result, ct)
			return result
		}
	}

	receiver := ""
	if res.receiver != nil && !lends_in_place(v, res, 0) do receiver = gen_expr(res.receiver)
	return finish_call(e, res, f, to, receiver, reuse, reuse_when)
}

// Calling C: strings are lent for the call and copied on the way back, and NULL becomes `None`. `Bytes` are lent as an `SlBytes`, and come
// back in room C got from `sl_bytes_alloc`, which becomes the `Bytes` without a copy. C never holds anything Sloppy owns, so a value's reference
// is released at the end of the statement as usual, which for a `blocking` call is after the pool is done with it.
//
// A library written against the scheduler is different: its strings are `SlString *`, lent going in and owned coming out, so text
// with NUL bytes survives and nothing has to be measured or copied. A program's own C sees a C string, so one with a NUL in it panics
// rather than letting C act on part of it. The libraries here decide that for themselves.
@(private = "file")
gen_extern_call :: proc(e: ^Expr, res: Res_Call) -> string {
	f := res.f
	if closes_handle(f) {
		if lab_enabled && !g.no_text && gf.fc != nil do gf.fc.lab_extern_names[e] = c_fn_name(f)
		note_extern(f)
		return extern_close(f, borrow(res.slots[0]), e.pos)
	}
	values := make([]string, len(res.slots), context.temp_allocator)
	for slot, i in res.slots {
		type := canon(f.params[i].type)
		// A handle is only lent to C, so it's only read here, without a reference of its own.
		values[i] = is_handle(type) && is_handle(slot.type) ? borrow(slot) : value_as(slot, type)
	}
	value := extern_call(f, values, e.pos)
	if lab_enabled && !g.no_text && gf.fc != nil do gf.fc.lab_extern_names[e] = c_fn_name(f)
	return value
}

// A handle's drop, called by hand: close once, leaving nothing for the last release to do.
@(private = "file")
extern_close :: proc(f: ^Fn_Info, value: string, pos: Pos) -> string {
	ret := canon(f.ret)
	if ret.kind == .Void {
		w("if (%s->handle) {{ %s(%s->handle); %s->handle = NULL; }}", value, c_fn_name(f), value, value)
		return "0"
	}
	// A numeric close returns zero if the handle was already closed.
	c_type := f.decl.c_sig != nil && f.decl.c_sig.ret_c_type != "" ? f.decl.c_sig.ret_c_type : ctype(ret).name
	r := local_name("r")
	w("%s %s = 0;", c_type, r)
	w("if (%s->handle) {{ %s = %s(%s->handle); %s->handle = NULL; }}", value, r, c_fn_name(f), value, value)
	if f.decl.c_sig == nil || f.decl.c_sig.ret_c_type == "" do return r
	return c_number_back(r, c_type, tprintf("`%s` returned it as a C `%s`", f.name, c_type), pos)
}

// The call itself, from values already worked out in Sloppy's form, which this converts for C and back. `pos` is where a panic says it was.
@(private = "file")
extern_call :: proc(f: ^Fn_Info, values: []string, pos: Pos) -> string {
	lib := note_extern(f)
	runtime := (lib != nil && (lib.on_tasks || lib.lends_strings)) || f.library == "prelude" // the prelude's C is the runtime's own
	nul_panic := tprintf("sl_panic(%s, \"a string with a NUL byte in it was lent to `%s`, and C would only see the part before it\");", where_text(pos), f.name)
	args := make([dynamic]string, context.temp_allocator)
	arg_types := make([dynamic]string, context.temp_allocator) // what each is in C, for a call on the pool
	sig := f.decl.c_sig
	if sig == nil {
		for value, i in values do extern_lend(f, canon(f.params[i].type), value, runtime, nul_panic, pos, &args, &arg_types)
		return extern_returned(f, canon(f.ret), args[:], arg_types[:], runtime, pos)
	}
	// Each parameter C takes, where `values` has only what the caller passed: see `Extern_Sig`.
	slots := make([dynamic]string, context.temp_allocator) // each `out` and `inout`, where C leaves it
	slot_of := make([dynamic]int, context.temp_allocator)
	held := make([dynamic]string, context.temp_allocator) // for each slot, the handle made of it as soon as C returns, or nothing
	after := strings.builder_make(context.temp_allocator)
	for x, i in sig.params {
		type := canon(x.resolved)
		value := x.arg >= 0 ? values[x.arg] : ""
		c_type := x.c_type != "" ? x.c_type : ctype(type).name
		what := tprintf("`%s` of `%s`, which is a C `%s`", x.name, f.name, c_type)
		is_length := x.length_of.text != ""
		if is_length do value = x.source >= 0 ? tprintf("%s->len", values[sig.params[x.source].arg]) : "0"
		switch {
		case x.pointer && c_struct_of(type) != nil:
			// A copy's address, for C to read. What C writes there is lost: an `inout` is what comes back.
			in_c := c_struct_of(type)
			made := local_name("s")
			w("%s %s = {{0}};", in_c.c_name, made)
			struct_into(type, value, made, f.name, pos)
			append(&args, tprintf("&%s", made))
			append(&arg_types, tprintf("%s *", in_c.c_name))
		case (x.kind == .Out || x.kind == .Inout) && c_struct_of(type) != nil:
			in_c := c_struct_of(type)
			slot := local_name("o")
			w("%s %s = {{0}};", in_c.c_name, slot)
			if x.kind == .Inout do struct_into(type, value, slot, f.name, pos)
			append(&slots, slot)
			append(&slot_of, i)
			append(&held, "")
			append(&args, tprintf("&%s", slot))
			append(&arg_types, tprintf("%s *", in_c.c_name))
		case x.pointer:
			// The bytes alone, as C's own functions take them. A `MutBytes` has room for as many as it holds, and C is trusted to write no more.
			// On the pool, C writes there while other tasks run. None of them can have it, as what can change never goes from one task to another.
			append(&args, tprintf("(void *)%s->bytes", value))
			append(&arg_types, "void *")
		case x.kind == .Out || x.kind == .Inout:
			// Room on this function's stack, which is the task's own, so the pool can write there while the task is parked.
			if type.kind == .Named && type.info == option_info do type = canon(type.args[0])
			if type.kind == .Named do c_type = opaque_spelling(type.info)
			start := "0"
			if x.kind == .Inout do start = x.c_type != "" || is_length ? c_number_into(value, c_type, what, pos) : value
			slot := local_name("o")
			append(&slots, slot)
			append(&slot_of, i)
			if type.kind == .Prim && type.prim == .String {
				// C leaves a pointer to a string, which is copied once it returns: one of its own, through a `const char **`, or one it
				// made for the caller, through a `char **`, which `frees` says. The slot is of that type, so C can't be writing anything else there.
				pointee := x.frees.text != "" ? "char *" : "const char *"
				w("%s%s = NULL;", pointee, slot)
				if x.frees_fn != nil && f.decl.is_blocking && g.tasks {
					note_extern(x.frees_fn)
					sbprintf(&after, "if (sl_unwinding && %s) %s((void *)%s);\n", slot, c_fn_name(x.frees_fn), slot)
				}
				append(&held, "")
				append(&args, tprintf("&%s", slot))
				append(&arg_types, tprintf("%s*", pointee))
				continue
			}
			w("%s %s = %s;", c_type, slot, start)
			if is_handle(type) {
				// Held as soon as C returns, before anything can unwind the task, so what C made is dropped even then.
				// Its place in what comes back, which is where its type is a `T?`.
				came := sig.ret != nil ? 1 : 0
				for other in sig.params do came += other.kind == .Out || other.kind == .Inout ? 1 : 0
				ct := ctype(came == 1 ? canon(f.ret) : canon(canon(f.ret).args[len(slots) - 1 + (sig.ret != nil ? 1 : 0)]))
				some := local_name("t")
				w("%s %s = {{.tag = 1}};", ct.name, some)
				pend(some, ct)
				sbprintf(&after, "if (%s) {{ %s.tag = 0; %s.as.v_f_Some.sl_p0 = sl_alloc(sizeof(SlHandle), %s); %s.as.v_f_Some.sl_p0->handle = (void *)%s; }}\n", slot, some, some, drop_of(ctype(type)), some, slot)
				append(&held, some)
			} else {
				append(&held, "")
			}
			append(&args, tprintf("&%s", slot))
			append(&arg_types, tprintf("%s *", c_type))
		case x.c_type != "" || x.kind == .Length:
			append(&args, c_number_into(value, c_type, what, pos))
			append(&arg_types, c_type)
		case:
			extern_lend(f, type, value, runtime, nul_panic, pos, &args, &arg_types)
		}
	}
	// C would write a `long` through a pointer to an `int`, past the end of it, and clang only warns of that, which the build doesn't show. So a
	// slot of the wrong type is an error here, as it is to gcc, and so is one of the other sign. A string that's lent is held to neither, as
	// it's lent to an `unsigned char *` in any other call.
	if len(slots) > 0 {
		for &type, i in arg_types {
			if type != "const char *" do continue
			type = "const void *"
			args[i] = tprintf("(const void *)%s", args[i])
		}
		w("%s", STRICT_POINTERS)
	}
	returned := extern_returned(f, sig.ret_resolved != nil ? canon(sig.ret_resolved) : canon(t_void), args[:], arg_types[:], runtime, pos, strings.trim_suffix(strings.to_string(after), "\n"), len(slots) > 0)
	if len(slots) == 0 do return returned
	w("_Pragma(\"GCC diagnostic pop\")")
	// What C returned and what it left in each slot, in order, as one value or a tuple.
	whole := canon(f.ret)
	parts := make([dynamic]string, context.temp_allocator)
	if sig.ret != nil do append(&parts, returned)
	count := len(slots) + len(parts)
	for slot, i in slots {
		x := sig.params[slot_of[i]]
		part := count == 1 ? whole : canon(whole.args[len(parts)])
		switch {
		case held[i] != "":
			append(&parts, held[i])
		case c_struct_of(part) != nil:
			// An `inout` that lends a buffer gets the same buffer back, from the record that was passed.
			append(&parts, struct_back(part, slot, f.name, pos, x.kind == .Inout && x.arg >= 0 && lends_a_buffer(part) ? values[x.arg] : ""))
		case part.kind == .Named && part.info == option_info:
			inner := canon(part.args[0])
			ct := ctype(part)
			some := local_name("t")
			w("%s %s = {{.tag = %s ? 0 : 1}};", ct.name, some, slot)
			if inner.kind == .Prim {
				w("if (%s) %s.as.v_f_Some.sl_p0 = sl_string_copy_valid(%s, (int64_t)strlen(%s));", slot, some, slot, slot)
				if x.frees_fn != nil {
					note_extern(x.frees_fn)
					w("if (%s) %s((void *)%s);", slot, c_fn_name(x.frees_fn), slot)
				}
			} else {
				w("%s.as.v_f_Some.sl_p0 = (void *)%s;", some, slot)
			}
			pend(some, ct)
			append(&parts, some)
		case x.c_type != "":
			append(&parts, c_number_back(slot, x.c_type, tprintf("`%s` left it in `%s` as a C `%s`", f.name, x.name, x.c_type), pos))
		case:
			append(&parts, slot)
		}
	}
	if count == 1 do return parts[0]
	ct := ctype(whole)
	tuple := new_temp(ct, object_alloc(ct, tprintf("sl_alloc(sizeof(%s), %s)", strings.trim_suffix(ct.name, " *"), drop_of(ct))))
	for part, i in parts {
		take(part)
		w("%s->%s = %s;", tuple, c_field(tprintf("%d", i)), part)
	}
	return tuple
}

// What an `extern` block asks of the C compiler, written before `main` with a `#line` for each declaration, so that what's wrong is reported
// at the declaration's own line. Nothing here is in the program that's built.
//
// A struct is always held to what its copying relies on: that an array has as many as it says, and that a number is of the size and kind
// it says. A `checked` block's are compared exactly too, and so is each of its constants, with a `_Generic`, which is how C compares two types.
// A `_Static_assert` says the declaration is wrong, and a second `_Generic` with nothing for any other type makes the C compiler say what
// type the header gave.
//
// A `checked` function is compared through a call of it, as C has no way to ask for one parameter's type, and comparing a function's whole
// type would need every way of writing every parameter at once. A call is also all that a macro or a function with `...` can be asked. See
// `extern_check`.
//
// A call is held to more than the C compiler holds the rest of the program to, by `#pragma GCC diagnostic`, and what's asked of what it
// gives is asked with less. So each check's call is in one function and the rest in others, and each kind of part is written with every
// check's of its kind, under one setting for them all: see `Extern_Part`. Each part has its declaration's `#line`, so an error is where it
// was, but the errors of declarations that are wrong come in that order: what each drop is, each drop's call, each function's call, and so on.
// Each `error` or `ignored` has clang copy all it knows of every warning, about 56 KB, and a setting for each check was 19 of them:
// `examples/chat`'s C had 1,368, and clang took 179 MB for it, where it took 112 MB without them.
@(private = "file")
extern_checks :: proc(apart: bool) -> string {
	checks: [dynamic]Outside_Check
	add :: proc(checks: ^[dynamic]Outside_Check, pkg: ^Package, d: ^Fn_Decl, apart: bool) {
		if d.c_sig == nil || !d.c_sig.checked || !d.is_extern do return
		append(checks, Outside_Check{pkg = pkg, decl = d, ask = apart ? outside_ask(d) : ""})
	}
	// A user's declaration is checked even when no call reaches it. Keep types
	// and constants in the same list so fallback diagnostics stay in order.
	for pkg in c.packages {
		if pkg.ast == nil || is_compilers_own(pkg) do continue
		for d in pkg.ast.types {
			if d.c_number != "" || d.c_struct != nil || d.kind == .Foreign && d.c_checked && d.drops.text != "" {
				append(&checks, Outside_Check{pkg = pkg, type_decl = d})
			}
		}
		for d in pkg.ast.fns do add(&checks, pkg, d, apart)
	}
	// A library's, the prelude's and SQL's are checked where a program calls them. Its header is there then, and a program doesn't
	// pay for a comparison of what it doesn't use. The compiler's tests call them all between them.
	// A native build asks about most of them without writing them: see `outside_ask`.
	for f in g.checks_reached do add(&checks, f.pkg, f.decl, apart)
	if apart {
		c_layout.outside = checks
		return ""
	}
	return outside_text(checks[:])
}

@(private = "file")
outside_ask :: proc(d: ^Fn_Decl) -> string {
	sig := d.c_sig
	if sig.is_const do return ""
	// A user can supply C spellings. Keep the query to names, tags and
	// our C number types, with optional const and trailing stars. Besides
	// making a valid parameter, none can contain the query's separators.
	plain :: proc(s: string) -> bool {
		base := strings.trim_prefix(strings.trim_right(s, " *"), "const ")
		if is_c_name(base) || is_c_number_name(base) do return true
		for tag in ([]string{"struct ", "union ", "enum "}) do if strings.has_prefix(base, tag) do return is_c_name(base[len(tag):])
		return false
	}
	name := d.c_name != "" ? d.c_name : d.name
	if !is_c_name(name) do return ""
	frees := make([dynamic]string, context.temp_allocator)
	if sig.frees_fn != nil do append(&frees, c_fn_name(sig.frees_fn))
	for x in sig.params do if x.frees_fn != nil do append(&frees, c_fn_name(x.frees_fn))
	b := strings.builder_make()
	for free in frees do if !is_c_name(free) do return ""
	returns := c_spellings(sig.ret_resolved, sig.ret_c_type, sig.runtime)
	for type in returns do if !plain(type) do return ""
	sbprintf(&b, "?%s\t%s\t%s", name, strings.join(returns, "|", context.temp_allocator), strings.join(frees[:], "|", context.temp_allocator))
	for x in sig.params {
		type, probe := probe_type(sig, x)
		if !plain(type) do return ""
		how: rune
		switch probe {
		case .Typed: how = 'T'
		case .Slot:  how = 'S'
		case .Bytes: how = 'B'
		case .Whole: how = 'W'
		}
		sbprintf(&b, "\t%c%s", how, type)
	}
	return strings.to_string(b)
}

// Those checks as C.
outside_text :: proc(checks: []Outside_Check) -> string {
	if len(checks) == 0 do return ""
	parts: Extern_Parts
	for &part in parts do part = strings.builder_make(context.temp_allocator)
	count := 0
	for it in checks {
		if d := it.type_decl; d != nil {
			extern_number_check(&parts[.Plain], it.pkg, d, &count)
			extern_struct_check(&parts[.Plain], it.pkg, d, &count)
			extern_drop_check(&parts, it.pkg, d, &count)
		} else do extern_check(&parts, it.pkg, it.decl, &count)
	}
	return written_checks(&parts, count)
}

@(private = "file")
written_checks :: proc(written: ^Extern_Parts, count: int) -> string {
	parts := written^
	out := strings.builder_make(context.temp_allocator)
	strings.write_string(&out, strings.to_string(parts[.Plain]))
	has :: proc(parts: ^Extern_Parts, part: Extern_Part) -> bool { return strings.builder_len(parts[part]) > 0 }
	if has(&parts, .Drop_Types) || has(&parts, .Calls) {
		sbprintf(&out, "#pragma GCC diagnostic push\n%s", STRICT_CALL)
		// What a drop is: asked of a call with nothing said of what it's passed, but for a name C doesn't have, which is said here first.
		if has(&parts, .Drop_Types) do sbprintf(&out, "#pragma GCC diagnostic push\n%s#pragma GCC diagnostic error \"-Wimplicit-function-declaration\"\n%s#pragma GCC diagnostic pop\n", QUIET_CALL, strings.to_string(parts[.Drop_Types]))
		// A drop's call, where a name C doesn't have was said already, by what's above. clang says it again in each function, gcc once.
		if has(&parts, .Drop_Calls) do sbprintf(&out, "#pragma GCC diagnostic push\n#pragma GCC diagnostic ignored \"-Wimplicit-function-declaration\"\n%s#pragma GCC diagnostic pop\n", strings.to_string(parts[.Drop_Calls]))
		if has(&parts, .Calls) {
			// A function's call, where a string lent to an `unsigned char *` isn't an error.
			sbprintf(&out, "#pragma GCC diagnostic ignored \"-Wpointer-sign\"\n%s", strings.to_string(parts[.Calls]))
			// And again, with a number's `out` as itself and the rest as `0`, where a pointer to the other sign is an error. A name C doesn't
			// have was said at the first call.
			if has(&parts, .Signs) do sbprintf(&out, "#pragma GCC diagnostic ignored \"-Wimplicit-function-declaration\"\n#pragma GCC diagnostic error \"-Wpointer-sign\"\n%s", strings.to_string(parts[.Signs]))
			sbprintf(&out, "%s%s", QUIET_CALL, strings.to_string(parts[.Returns]))
		}
		strings.write_string(&out, "#pragma GCC diagnostic pop\n")
	}
	if count > 0 do strings.write_string(&out, LINE_RESET)
	return strings.clone(strings.to_string(out))
}

// The parts of the checks, each kind written together, in this order, under one setting of the C compiler's warnings for all of its kind:
// see `extern_checks`, which writes the settings.
@(private = "file")
Extern_Part :: enum {
	Plain, // what needs no setting of its own: numbers, structs and constants
	Drop_Types, // what a drop is, under `QUIET_CALL`, but for a name C doesn't have
	Drop_Calls, // a drop's call, under `STRICT_CALL`, but for a name C doesn't have, which `Drop_Types` said
	Calls, // a function's call, under `STRICT_CALL`
	Signs, // a function's call again, where `-Wpointer-sign` is an error too, and a name C doesn't have isn't, as `Calls` said it
	Returns, // what a function's call gives, under `QUIET_CALL`
}

@(private = "file")
Extern_Parts :: [Extern_Part]strings.Builder

// `type Off = int "off_t"`: that C's type is a whole number, as what's passed and what comes back are converted as one. A name the header
// doesn't have is the C compiler's own error, at the type's line.
@(private = "file")
extern_number_check :: proc(out: ^strings.Builder, pkg: ^Package, d: ^Type_Decl, count: ^int) {
	if d.c_number == "" do return
	strings.write_string(out, check_line(pkg, d.pos))
	why := tprintf("`%s` isn't a whole number in %s, and `%s` is declared as one. A number type here is for a C type that's an integer or an `enum`.", d.c_number, d.c_header, d.name)
	sbprintf(out, "_Static_assert((%s)1.5 == 1, %s);\n", d.c_number, c_string(why))
	count^ += 1
}

// `type Png = "wuffs_png__decoder *" drops free` in a `checked` block that doesn't declare `free`: that C has a function of that name which takes
// one. Nothing else is known of it, so it's asked two ways. Its own type is compared with a function's that takes the type, a pointer to
// `const` of it, or a pointer to `void`, whatever it returns, which is what says so in this compiler's words. Then a call of it with one,
// under `STRICT_CALL`, has the C compiler say what it takes instead. That's in a function of its own, which `extern_checks` writes after
// every drop's first, so this compiler's words come before the C compiler's. A name C doesn't have is the C compiler's error at the first.
// A macro has no type to compare, so one that drops is declared in the block, where a call is all that's asked of it.
@(private = "file")
extern_drop_check :: proc(parts: ^Extern_Parts, pkg: ^Package, d: ^Type_Decl, count: ^int) {
	if d.kind != .Foreign || !d.c_checked || d.drops.text == "" do return
	info := pkg.types[d.name]
	if info == nil || info.type_decl != d || info.drops == nil || !info.drops.decl.drops_only do return
	name := d.drops.text
	spelling := opaque_spelling(info)
	line := check_line(pkg, d.drops.pos)
	id := count^
	count^ += 1
	takes := make([dynamic]string, context.temp_allocator)
	append(&takes, spelling)
	if strings.has_suffix(spelling, "*") && !strings.has_prefix(spelling, "const ") do append(&takes, tprintf("const %s", spelling))
	append(&takes, "void *", "const void *")
	compatible := strings.builder_make(context.temp_allocator)
	for type, i in takes do sbprintf(&compatible, "%s__builtin_types_compatible_p(__typeof__(&%s), sl_extern_returned (*)(%s))", i > 0 ? " || " : "", name, type)
	why := tprintf("`%s` can't drop a `%s`: in %s it isn't a function that takes one `%s` and nothing else. The next error says what it takes.", name, d.name, d.c_header, spelling)
	out := &parts[.Drop_Types]
	sbprintf(out, "%sstatic inline void sl_extern_check_%d(%s sl_a0) {{\n", line, id, spelling)
	sbprintf(out, "%stypedef __typeof__(%s(sl_a0)) sl_extern_returned;\n", line, name)
	sbprintf(out, "%s_Static_assert(%s, %s);\n", line, strings.to_string(compatible), c_string(why))
	// And it returns nothing or a number, as a declared one has to: what it returns is thrown away, so a pointer would be lost.
	why = tprintf("`%s` can't drop a `%s`: in %s it returns something that isn't a number, and what a drop returns is thrown away, so a pointer it returned would never be freed. Write a small C helper that calls it and returns nothing, and name that.", name, d.name, d.c_header)
	sbprintf(out, "%s_Static_assert(_Generic((sl_extern_returned *)0, void *: 1, _Bool *: 1, char *: 1, signed char *: 1, unsigned char *: 1, short *: 1, unsigned short *: 1, int *: 1, unsigned *: 1, long *: 1, unsigned long *: 1, long long *: 1, unsigned long long *: 1, float *: 1, double *: 1, long double *: 1, default: 0), %s);\n", line, c_string(why))
	sbprintf(out, "%s}}\n", line)
	out = &parts[.Drop_Calls]
	sbprintf(out, "%sstatic inline void sl_extern_call_%d(%s sl_a0) {{\n", line, id, spelling)
	sbprintf(out, "%s(void)%s(sl_a0);\n", line, name)
	sbprintf(out, "%s}}\n", line)
}

// A struct's checks. Whatever its block, what copying it a field at a time relies on: that an array has as many as the declaration says, that a
// number is as big as the declaration says and of the same kind, and that C lets the field be assigned. In a `checked` block, also that each
// field is exactly the type it says. A field that isn't there is the C compiler's own error, at the field's line.
@(private = "file")
extern_struct_check :: proc(out: ^strings.Builder, pkg: ^Package, d: ^Type_Decl, count: ^int) {
	in_c := d.c_struct
	if in_c == nil do return
	info := pkg.types[d.name]
	if info == nil || info.type_decl != d do return
	// With `..`, a record holds C's struct whole, so C has to say how big it is. One it only names, as a library's decoder often is, can't be
	// held: `explain_c_errors` says so before the C compiler's "incomplete type", which this asks for at the declaration's line.
	if in_c.rest {
		sbprintf(out, "%senum {{ sl_extern_whole_%d = sizeof(%s) }};\n", check_line(pkg, d.pos), count^, in_c.c_name)
		count^ += 1
		// What's kept whole is copied in and out by value, which is right for a struct, and for a union, whose bytes are all there is to it.
		// `__builtin_classify_type` is gcc's and clang's: 12 for a struct, 13 for a union, and 5 for a pointer, which is what an array is
		// by the time it's a value. A type that's an array of one struct, as GMP's `mpz_t` is, is passed to C as a pointer to it, so a
		// copy of it would be the wrong thing to pass, and C's own "incompatible pointer types" doesn't say why. A number or a pointer
		// kept "whole" is a declaration that names the wrong type. A union can't have fields named, as they'd be written over each other.
		kind := tprintf("__builtin_classify_type(*(%s *)0)", in_c.c_name)
		// A value of an array type is a pointer, so its type isn't the type it was declared with. `explain_c_errors` says what to write
		// before the C compiler's lines, as the calls fail first, with C's own words: see `array_structs` there, which looks for these.
		is_array := tprintf("!__builtin_types_compatible_p(%s, __typeof__(((void)0, *(%s *)0)))", in_c.c_name, in_c.c_name)
		line := check_line(pkg, d.pos)
		why_array := tprintf("%s makes `%s` an array, so `%s` can't keep it whole with `..`.", in_c.header, in_c.c_name, d.name)
		sbprintf(out, "%s_Static_assert(!(%s), %s);\n", line, is_array, c_string(why_array))
		why_kind := tprintf("`%s` isn't a struct in %s, so `%s` can't be one that keeps it whole with `..`. A number has a type of its own here, as `type %s = int \"%s\"`, and a pointer is an opaque type, as `type %s = \"%s\"`.", in_c.c_name, in_c.header, d.name, d.name, in_c.c_name, d.name, in_c.c_name)
		sbprintf(out, "%s_Static_assert(%s || %s == 12 || %s == 13, %s);\n", line, is_array, kind, kind, c_string(why_kind))
		if len(d.fields) > 0 || len(in_c.lengths) > 0 {
			why_union := tprintf("`%s` is a union in %s, whose members share their bytes, so the fields `%s` names would be written over each other. Name none and keep it whole, `struct \"%s\" {{ .. }}`, and read and set it through C's own functions.", in_c.c_name, in_c.header, d.name, in_c.c_name)
			sbprintf(out, "%s_Static_assert(%s != 13, %s);\n", line, kind, c_string(why_union))
		}
		// And it's a member of the record, so it's only aligned as well as a record is. `sl_new_block` in sloppy.c hands out memory in steps
		// of 16 bytes from what `malloc` returned, so a record is aligned to 16, or to what `malloc` aligns to where that's less, which is
		// `max_align_t`'s. A struct C aligns to more, as one with an AVX vector or an `alignas(64)` in it, would be handed to C misaligned.
		why := tprintf("%s aligns `%s`, which `%s` keeps whole with `..`, to more bytes than a record here is aligned to, so C would get one at an address it can't be at. Make it an opaque type, `type %s = \"%s *\"`, which C allocates where it has to be, with `drops` naming what frees one.", in_c.header, in_c.c_name, d.name, d.name, in_c.c_name)
		sbprintf(out, "%s_Static_assert(_Alignof(%s) <= (_Alignof(max_align_t) < 16 ? _Alignof(max_align_t) : 16), %s);\n", check_line(pkg, d.pos), in_c.c_name, c_string(why))
	}
	for field, i in info.fields {
		c_field_type := in_c.fields[i]
		ft := canon(field.type)
		if c_field_type.pointer {
			extern_lent_check(out, pkg, d, in_c, field.name, d.fields[i].pos, ft.kind == .Named && ft.info == bytes_info, count)
			continue
		}
		item := c_field_type.count > 0 ? canon(ft.args[0]) : ft
		type := c_field_type.c_type != "" ? c_field_type.c_type : c_struct_of(item) != nil ? c_struct_of(item).c_name : ctype(item).name
		// The field's type is asked for once, so one the header doesn't have is one error.
		id := count^
		count^ += 1
		line := check_line(pkg, d.fields[i].pos)
		sbprintf(out, "%stypedef __typeof__(((%s *)0)->%s) sl_extern_field_%d;\n", line, in_c.c_name, field.name, id)
		place := tprintf("(*(sl_extern_field_%d *)0)", id)
		one := c_field_type.count > 0 ? tprintf("%s[0]", place) : place
		shown := c_field_type.count > 0 ? tprintf("%s[%d]", type, c_field_type.count) : type
		whose := tprintf("`%s` of `%s`", field.name, in_c.c_name)
		if c_field_type.count > 0 {
			strings.write_string(out, line)
			why := tprintf("%s isn't an array of %d in %s. A list of that many would be copied into it, past its end if it's shorter.", whose, c_field_type.count, in_c.header)
			sbprintf(out, "_Static_assert(__builtin_types_compatible_p(sl_extern_field_%d, __typeof__(%s)[%d]), %s);\n", id, one, c_field_type.count, c_string(why))
		}
		strings.write_string(out, line)
		if c_struct_of(item) != nil {
			why := tprintf("%s isn't a `%s` in %s.", whose, type, in_c.header)
			sbprintf(out, "_Static_assert(__builtin_types_compatible_p(__typeof__(%s), %s), %s);\n", one, type, c_string(why))
		} else {
			why := tprintf("%s isn't the size or the kind of number in %s that `%s` is, so it would be copied wrong. Write C's own type for it, as `cint` for an `int`.", whose, in_c.header, type)
			sbprintf(out, "_Static_assert(sizeof(%s) == sizeof(%s) && ((__typeof__(%s))-1 < 0) == ((%s)-1 < 0) && ((__typeof__(%s))1.5 == 1) == ((%s)1.5 == 1), %s);\n", one, type, one, type, one, type, c_string(why))
		}
		// `1 ? p : (void *)1` is a pointer to `void` that's `const` if what `p` points at is.
		strings.write_string(out, line)
		why := tprintf("%s is `const` in %s, so nothing can be copied into it. Leave it out of the declaration, and C has it as zero.", whose, in_c.header)
		sbprintf(out, "_Static_assert(_Generic(1 ? &%s : (void *)1, const void *: 0, default: 1), %s);\n", one, c_string(why))
		if !in_c.checked do continue
		generic := tprintf("_Generic(%s, %s: 1", place, type)
		if c_field_type.count > 0 do generic = tprintf("_Generic(&%s, %s (*)[%d]: 1", place, type, c_field_type.count)
		strings.write_string(out, line)
		why = tprintf("%s isn't declared as %s has it. This `extern` makes it `%s`, and the next error says what the header has.", whose, in_c.header, shown)
		sbprintf(out, "_Static_assert(%s, default: 0), %s); enum {{ sl_extern_check_%d = %s) }};\n", generic, c_string(why), id, generic)
	}
	// `len: csize = lengthOf ptr`: a number field of C's, held to its size and kind as any number field is, and compared exactly where the block is `checked`.
	for length in in_c.lengths {
		if length.resolved == nil do continue
		type := length.c_type != "" ? length.c_type : ctype(canon(length.resolved)).name
		id := count^
		count^ += 1
		line := check_line(pkg, length.pos)
		sbprintf(out, "%stypedef __typeof__(((%s *)0)->%s) sl_extern_field_%d;\n", line, in_c.c_name, length.name, id)
		place := tprintf("(*(sl_extern_field_%d *)0)", id)
		whose := tprintf("`%s` of `%s`", length.name, in_c.c_name)
		why := tprintf("%s isn't the size or the kind of number in %s that `%s` is, so it would be copied wrong. Write C's own type for it, as `csize` for a `size_t`.", whose, in_c.header, type)
		sbprintf(out, "%s_Static_assert(sizeof(%s) == sizeof(%s) && ((__typeof__(%s))-1 < 0) == ((%s)-1 < 0) && ((__typeof__(%s))1.5 == 1) == ((%s)1.5 == 1), %s);\n", line, place, type, place, type, place, type, c_string(why))
		why = tprintf("%s is `const` in %s, so nothing can be copied into it.", whose, in_c.header)
		sbprintf(out, "%s_Static_assert(_Generic(1 ? &%s : (void *)1, const void *: 0, default: 1), %s);\n", line, place, c_string(why))
		if !in_c.checked do continue
		generic := tprintf("_Generic(%s, %s: 1", place, type)
		why = tprintf("%s isn't declared as %s has it. This `extern` makes it `%s`, and the next error says what the header has.", whose, in_c.header, type)
		sbprintf(out, "%s_Static_assert(%s, default: 0), %s); enum {{ sl_extern_check_%d = %s) }};\n", line, generic, c_string(why), id, generic)
	}
}

// A field that lends a buffer, as `ptr: pointer MutBytes`. Whatever its block, C's field has to be a pointer to bytes, or to `void`, that
// can be assigned, as the address of the buffer's bytes is copied into it. In a `checked` block a `pointer Bytes` has to be a pointer to
// `const` too, as a parameter has: C that may write through it is lent a `MutBytes`.
@(private = "file")
extern_lent_check :: proc(out: ^strings.Builder, pkg: ^Package, d: ^Type_Decl, in_c: ^Extern_Struct, name: string, pos: Pos, reads: bool, count: ^int) {
	id := count^
	count^ += 1
	line := check_line(pkg, pos)
	sbprintf(out, "%stypedef __typeof__(((%s *)0)->%s) sl_extern_field_%d;\n", line, in_c.c_name, name, id)
	place := tprintf("(*(sl_extern_field_%d *)0)", id)
	whose := tprintf("`%s` of `%s`", name, in_c.c_name)
	READS :: "const char *: 1, const signed char *: 1, const unsigned char *: 1, const void *: 1"
	WRITES :: "char *: 1, signed char *: 1, unsigned char *: 1, void *: 1"
	why := tprintf("%s isn't a pointer to bytes in %s, so a buffer can't be lent in it. A `pointer` field is C's `uint8_t *`, `char *` or `void *`, `const` or not.", whose, in_c.header)
	sbprintf(out, "%s_Static_assert(_Generic(%s, %s, %s, default: 0), %s);\n", line, place, READS, WRITES, c_string(why))
	why = tprintf("%s is `const` in %s, so nothing can be copied into it.", whose, in_c.header)
	sbprintf(out, "%s_Static_assert(_Generic(1 ? &%s : (void *)1, const void *: 0, default: 1), %s);\n", line, place, c_string(why))
	if !in_c.checked || !reads do return
	why = tprintf("%s isn't a pointer to `const` in %s, so C may write through it, and a `Bytes` can't change. Write `pointer MutBytes` for it, and lend a `MutBytes`: `data.toMut()` copies a `Bytes` into one.", whose, in_c.header)
	sbprintf(out, "%s_Static_assert(_Generic(%s, %s, default: 0), %s);\n", line, place, READS, c_string(why))
}

// How a parameter is asked about in a check.
@(private = "file")
Probe :: enum {
	Typed, // passed as its own type, where C's `char` and `unsigned char` are one
	Slot, // a number C writes through a pointer, which has to be of the same sign too
	Bytes, // what C only reads, which the header has to say
	Whole, // a struct by value, which nothing else stands in for
}

// A parameter's type as a call passes it: see `extern_call` and `extern_lend`, which this follows.
@(private = "file")
probe_type :: proc(sig: ^Extern_Sig, x: Extern_Param) -> (string, Probe) {
	t := canon(x.resolved)
	inner := t.kind == .Named && t.info == option_info ? canon(t.args[0]) : t
	is_string := inner.kind == .Prim && inner.prim == .String
	number :: proc(x: Extern_Param, t: ^Type) -> string {
		return x.c_type != "" ? x.c_type : ctype(t).name
	}
	switch {
	case c_struct_of(t) != nil:
		if x.pointer || x.kind == .Out || x.kind == .Inout do return tprintf("%s *", c_struct_of(t).c_name), .Typed
		return c_struct_of(t).c_name, .Whole
	case x.pointer:
		return "unsigned char *", t.kind == .Named && t.info == bytes_info ? .Bytes : .Typed
	case x.kind == .Out || x.kind == .Inout:
		if is_string do return x.frees.text != "" ? "char **" : "const char **", .Typed
		if inner.kind == .Named do return tprintf("%s *", opaque_spelling(inner.info)), .Typed
		return tprintf("%s *", number(x, t)), .Slot
	case x.c_type != "" || x.kind == .Length:
		return number(x, t), .Typed
	case !sig.runtime && is_c_bytes(t):
		return "SlBytes", .Whole
	case is_string && (!sig.runtime || inner != t):
		return "char *", .Typed
	case inner.kind == .Named && inner.info.kind == .Foreign:
		return opaque_spelling(inner.info), .Typed
	}
	return ctype(inner).name, .Typed
}

// A `checked` function's check: a function nothing calls, with a parameter for each one C takes, of the type a call here passes. In it,
// a call of the C function with those, under `STRICT_CALL`. In another with the same parameters, a comparison of what the call gives with
// what the declaration says it returns. So each parameter is held to taking what it's passed with nothing lost, and the result to being
// exactly the type declared. A constant's is its value's type, compared exactly.
@(private = "file")
extern_check :: proc(parts: ^Extern_Parts, pkg: ^Package, d: ^Fn_Decl, count: ^int) {
	sig := d.c_sig
	name := d.c_name != "" ? d.c_name : d.name
	returns := c_spellings(sig.ret_resolved, sig.ret_c_type, sig.runtime)
	line := check_line(pkg, d.pos)
	id := count^
	count^ += 1
	if sig.is_const {
		extern_const_check(&parts[.Plain], line, id, name, sig.header, returns)
		return
	}
	params := make([dynamic]string, context.temp_allocator)
	passed := make([dynamic]string, context.temp_allocator) // what the first call passes: everything, but a number's slot as a pointer to anything
	signed := make([dynamic]string, context.temp_allocator) // and the second, where a pointer to a number of the other sign is an error
	second := false
	frees := make([dynamic]string, context.temp_allocator)
	if sig.frees_fn != nil do append(&frees, c_fn_name(sig.frees_fn))
	for x, i in sig.params {
		type, probe := probe_type(sig, x)
		append(&params, tprintf("%s sl_a%d", type, i))
		append(&passed, probe == .Slot ? tprintf("(void *)sl_a%d", i) : tprintf("sl_a%d", i))
		switch probe {
		case .Typed: append(&signed, "0")
		case .Slot, .Whole: append(&signed, tprintf("sl_a%d", i))
		case .Bytes: append(&signed, tprintf("(const void *)sl_a%d", i))
		}
		second = second || probe == .Slot || probe == .Bytes
		if x.frees_fn != nil do append(&frees, c_fn_name(x.frees_fn))
	}
	append(&params, "void *sl_freed")
	call := tprintf("%s(%s)", name, strings.join(passed[:], ", ", context.temp_allocator))
	takes := strings.join(params[:], ", ", context.temp_allocator)
	// Each part is a function of its own, as `extern_checks` writes each kind together: see `Extern_Part`.
	extern_call_check(&parts[.Calls], line, id, takes, call, frees[:])
	if second {
		out := &parts[.Signs]
		sbprintf(out, "%sstatic inline void sl_extern_signs_%d(%s) {{\n", line, id, takes)
		sbprintf(out, "%s(void)%s(%s);\n", line, name, strings.join(signed[:], ", ", context.temp_allocator))
		sbprintf(out, "%s}}\n", line)
	}
	// The call again, for its type alone: gcc says nothing of a conversion in a `__typeof__`, so the one above is what's held to them.
	extern_returns_check(&parts[.Returns], line, id, takes, call, name, sig.header, returns)
}

// How what an `extern` declaration returns, or a constant is, can be written in C. More than one where the header may say either, as it
// may say `char *` for a string that's copied as a `const char *`.
@(private = "file")
c_spellings :: proc(type: ^Type, c_type: string, runtime: bool) -> []string {
	if c_type != "" do return slice.clone([]string{c_type}, context.temp_allocator)
	if type == nil do return slice.clone([]string{"void"}, context.temp_allocator)
	t := canon(type)
	if t.kind == .Named && t.info == option_info do t = canon(t.args[0])
	switch {
	case t.kind == .Void:
		return slice.clone([]string{"void"}, context.temp_allocator)
	case c_struct_of(t) != nil:
		return slice.clone([]string{c_struct_of(t).c_name}, context.temp_allocator)
	case t.kind == .Prim && t.prim == .String || t.kind == .Named && t.info == bytes_info:
		if runtime do return slice.clone([]string{"SlString *", "const SlString *"}, context.temp_allocator)
		if t.kind == .Named do return slice.clone([]string{"SlBytes"}, context.temp_allocator)
		return slice.clone([]string{"const char *", "char *"}, context.temp_allocator)
	case t.kind == .Named && t.info.kind == .Foreign:
		if t.info.type_decl != nil && t.info.type_decl.c_spelling != "" {
			spelling := t.info.type_decl.c_spelling
			// What's written as a pointer can be one to `const`, as `T *` can. A `typedef`'s name is all there is of it.
			if strings.has_suffix(spelling, "*") && !strings.has_prefix(spelling, "const ") do return slice.clone([]string{spelling, tprintf("const %s", spelling)}, context.temp_allocator)
			return slice.clone([]string{spelling}, context.temp_allocator)
		}
		return slice.clone([]string{tprintf("%s *", t.info.name), tprintf("const %s *", t.info.name)}, context.temp_allocator)
	}
	return slice.clone([]string{ctype(t).name}, context.temp_allocator)
}

// A record that's a C struct, copied into one of C's, a field at a time. A field C has and the declaration doesn't is left as zero.
// `what` says whose it is, for a number that doesn't fit.
@(private = "file")
struct_into :: proc(type: ^Type, value, target, whose: string, pos: Pos) {
	t := canon(type)
	in_c := c_struct_of(t)
	// With `..`, C's own struct first, as the record kept it, and then the fields the declaration names over it. By `memcpy`, as C won't assign
	// a struct that has a `const` member.
	if in_c.rest do w("memcpy(&%s, &%s->%s, sizeof(%s));", target, value, C_WHOLE, target)
	for field, i in t.info.fields {
		c_field_type := in_c.fields[i]
		ft := canon(field.type)
		from := tprintf("%s->%s", value, c_field(field.name))
		to := tprintf("%s.%s", target, field.name)
		what := tprintf("`%s` of the `%s` given to `%s`", field.name, t.info.name, whose)
		switch {
		case c_field_type.count > 0:
			emit_failed_check(tprintf("%s->f_length != %d", from, c_field_type.count), tprintf("sl_panic(%s, \"`%s` of a `%s` is an array of %d in C, and the list given to `%s` isn't that long\");", where_text(pos), field.name, t.info.name, c_field_type.count, whose))
			i_name := local_name("i")
			w("for (int64_t %s = 0; %s < %d; %s++) {{", i_name, i_name, c_field_type.count, i_name)
			item := tprintf("%s->items[%s]", from, i_name)
			if c_field_type.c_type != "" do item = c_number_into(item, c_field_type.c_type, what, pos)
			w("%s[%s] = %s;", to, i_name, item)
			w("}}")
		case c_field_type.pointer:
			// A buffer lent for the call: the address of its bytes, as a `pointer` parameter passes. See `extern_call`.
			w("%s = (void *)%s->bytes;", to, from)
		case c_struct_of(ft) != nil:
			struct_into(ft, from, to, whose, pos)
		case c_field_type.c_type != "":
			w("%s = %s;", to, c_number_into(from, c_field_type.c_type, tprintf("%s, which is a C `%s`", what, c_field_type.c_type), pos))
		case:
			w("%s = %s;", to, from)
		}
	}
	// And how long each lent buffer is, in the field of C's that says so, which the record doesn't have.
	for length in in_c.lengths {
		if length.source < 0 do continue
		bytes := tprintf("%s->%s->len", value, c_field(t.info.fields[length.source].name))
		c_type := length.c_type != "" ? length.c_type : ctype(canon(length.resolved)).name
		w("%s.%s = %s;", target, length.name, c_number_into(bytes, c_type, tprintf("the length of `%s` of the `%s` given to `%s`, which is a C `%s`", t.info.fields[length.source].name, t.info.name, whose, c_type), pos))
	}
}

// And back: a new record with what C's struct has in the fields the declaration names.
//
// A buffer that was lent in a field isn't C's to give back, so the new record holds the one the record passed held, which is `lent`: only
// an `inout` brings back a struct that lends, as the checker refuses one as an `out` or returned. C is held to having left the pointer and
// its length as they were. One it moved would be memory nothing here knows of, so that's a panic where the call is.
@(private = "file")
struct_back :: proc(type: ^Type, source, whose: string, pos: Pos, lent := "") -> string {
	t := canon(type)
	in_c := c_struct_of(t)
	ct := ctype(t)
	values := make([dynamic]string, context.temp_allocator)
	kept := make([dynamic]bool, context.temp_allocator) // a lent buffer, which is the passed record's, and so needs a reference of this one's own
	for field, i in t.info.fields {
		c_field_type := in_c.fields[i]
		ft := canon(field.type)
		from := tprintf("%s.%s", source, field.name)
		what := tprintf("`%s` left it in `%s` of a `%s` as a C `%s`", whose, field.name, t.info.name, c_field_type.c_type)
		append(&kept, c_field_type.pointer)
		switch {
		case c_field_type.pointer:
			was := tprintf("%s->%s", lent, c_field(field.name))
			emit_failed_check(tprintf("(const void *)%s != (const void *)%s->bytes", from, was), tprintf("sl_panic(%s, \"`%s` moved `%s` of the `%s` it was lent, and a buffer that's lent stays the program's: C can't swap it for memory of its own\");", where_text(pos), whose, field.name, t.info.name))
			for length in in_c.lengths {
				if length.source != i do continue
				emit_failed_check(tprintf("(int64_t)%s.%s != %s->len", source, length.name, was), tprintf("sl_panic(%s, \"`%s` changed `%s` of the `%s` it was lent, which is how long the buffer in `%s` is, and that's the program's to say\");", where_text(pos), whose, length.name, t.info.name, field.name))
			}
			append(&values, was)
		case c_field_type.count > 0:
			list_ct := ctype(ft)
			list := new_temp(list_ct, tprintf("list_new_%d(%d)", list_ct.id, c_field_type.count))
			i_name := local_name("i")
			w("for (int64_t %s = 0; %s < %d; %s++) {{", i_name, i_name, c_field_type.count, i_name)
			item := tprintf("%s[%s]", from, i_name)
			if c_field_type.c_type != "" do item = c_number_back(item, c_field_type.c_type, what, pos)
			w("list_push_%d(%s, %s);", list_ct.id, list, item)
			w("}}")
			append(&values, list)
		case c_struct_of(ft) != nil:
			append(&values, struct_back(ft, from, whose, pos, lent != "" ? tprintf("%s->%s", lent, c_field(field.name)) : ""))
		case c_field_type.c_type != "":
			append(&values, c_number_back(from, c_field_type.c_type, what, pos))
		case:
			append(&values, from)
		}
	}
	name := new_temp(ct, object_alloc(ct, tprintf("sl_alloc(sizeof(%s), %s)", strings.trim_suffix(ct.name, " *"), drop_of(ct))))
	for field, i in t.info.fields {
		if kept[i] {
			w("%s->%s = %s;", name, c_field(field.name), values[i])
			if r := retain_of(ctype(canon(field.type)), values[i]); r != "" do w("%s", r)
			continue
		}
		take(values[i])
		w("%s->%s = %s;", name, c_field(field.name), values[i])
	}
	// And with `..`, all of C's struct as it came back, which is where what the declaration doesn't name is kept.
	if in_c.rest do w("memcpy(&%s->%s, &%s, sizeof(%s));", name, C_WHOLE, source, source)
	return name
}

@(private = "file")
STRICT_POINTERS :: "_Pragma(\"GCC diagnostic push\") _Pragma(\"GCC diagnostic error \\\"-Wincompatible-pointer-types\\\"\") _Pragma(\"GCC diagnostic error \\\"-Wpointer-sign\\\"\")"

// What C calls an opaque type: what its declaration says, or a pointer to a type of its own name.
@(private = "file")
opaque_spelling :: proc(info: ^Named_Info) -> string {
	if info.type_decl != nil && info.type_decl.c_spelling != "" do return info.type_decl.c_spelling
	return tprintf("%s *", info.name)
}

// An `int` as one of C's own number types, or a panic if it doesn't fit, where C would have taken part of it without a word.
@(private = "file")
c_number_into :: proc(value, c_type, what: string, pos: Pos) -> string {
	if c_type == "int64_t" || c_type == "long long" do return tprintf("(%s)%s", c_type, value)
	n := local_name("n")
	w("int64_t %s = %s;", n, value)
	emit_failed_check(tprintf("(int64_t)(%s)%s != %s || ((%s)%s < 0) != (%s < 0)", c_type, n, n, c_type, n, n), tprintf("sl_c_unfit(%s, %s, %s);", where_text(pos), n, c_string(what)))
	return tprintf("(%s)%s", c_type, n)
}

// One of C's own number types as an `int`. Only an unsigned one of 64 bits can hold what an `int` can't.
@(private = "file")
c_number_back :: proc(value, c_type, what: string, pos: Pos) -> string {
	n := local_name("n")
	w("int64_t %s = (int64_t)%s;", n, value)
	switch c_type {
	case "unsigned long", "unsigned long long", "size_t":
		emit_failed_check(tprintf("%s < 0", n), tprintf("sl_c_unfit_back(%s, (uint64_t)%s, %s);", where_text(pos), n, c_string(what)))
	case:
		// A type the header names, as `ino_t`: whether it's one of those is the C compiler's to say.
		if !is_c_number_name(c_type) do emit_failed_check(tprintf("(%s)-1 > 0 && sizeof(%s) >= 8 && %s < 0", c_type, c_type, n), tprintf("sl_c_unfit_back(%s, (uint64_t)%s, %s);", where_text(pos), n, c_string(what)))
	}
	return n
}

// One of C's number types that has a name here, as `long` has `clong`, and not one a declaration names itself.
@(private = "file")
is_c_number_name :: proc(c_type: string) -> bool {
	for pair in C_NUMBER_TYPES do if pair[1] == c_type do return true
	return false
}

// One value as C takes it, added to the call's arguments.
@(private = "file")
extern_lend :: proc(f: ^Fn_Info, type: ^Type, value: string, runtime: bool, nul_panic: string, pos: Pos, args, arg_types: ^[dynamic]string) {
	switch {
	case c_struct_of(type) != nil:
		// A struct goes by value, as a copy made here.
		in_c := c_struct_of(type)
		made := local_name("s")
		w("%s %s = {{0}};", in_c.c_name, made)
		struct_into(type, value, made, f.name, pos)
		append(args, made)
		append(arg_types, in_c.c_name)
	case !runtime && is_c_bytes(type):
		// The bytes and how many, lent for the call: see `SlBytes` in sloppy.h. A `Bytes?` that's `None` has no bytes.
		lent := local_name("t") // not `y`, as C has `y0` and `y1`: see GENERATED_NUMBERED
		if type.info == option_info {
			w("SlBytes %s = {{NULL, 0}};", lent)
			w("if (%s.tag == 0) %s = (SlBytes){{(const uint8_t *)%s.as.v_f_Some.sl_p0->bytes, %s.as.v_f_Some.sl_p0->len}};", value, lent, value, value)
		} else {
			w("SlBytes %s = {{(const uint8_t *)%s->bytes, %s->len}};", lent, value, value)
		}
		append(args, lent)
		append(arg_types, "SlBytes")
	case type.kind == .Named && type.info == option_info:
		inner := canon(type.args[0])
		some := tprintf("%s.as.v_f_Some.sl_p0", value)
		some_type := ctype(inner).name
		if inner.kind == .Prim {
			if f.library == "" {
				w("if (%s.tag == 0 && sl_has_nul(%s)) %s", value, some, nul_panic)
				emit_unwind_check()
			}
			some, some_type = tprintf("%s->bytes", some), "const char *"
		}
		if is_handle(inner) do some, some_type = tprintf("%s->handle", some), "void *"
		append(args, tprintf("(%s.tag == 0 ? %s : NULL)", value, some))
		append(arg_types, some_type)
	case is_handle(type) && f.library != "":
		// A library's own handles are its own, and it's trusted not to use one it's closed, as it is with NUL bytes.
		append(args, tprintf("%s->handle", value))
		append(arg_types, "void *")
	case is_handle(type):
		h := local_name("h")
		w("void *%s = %s->handle;", h, value)
		// A connection's C names are the engine's, and a stream's the pool's, but the program wrote `Db` and `close`.
		sql := is_sql_pkg(type.info.pkg)
		w("if (!%s) sl_panic(%s, \"this `%s` was used after `%s` closed it\");", h, where_text(pos), sql ? "Db" : type_name(type), sql ? "close" : type.info.drops.name)
		emit_unwind_check()
		append(args, h)
		append(arg_types, "void *")
	case type.kind == .Prim && type.prim == .String && !runtime:
		if f.library == "" {
			w("if (sl_has_nul(%s)) %s", value, nul_panic)
			emit_unwind_check()
		}
		append(args, tprintf("%s->bytes", value))
		append(arg_types, "const char *")
	case:
		append(args, value)
		append(arg_types, ctype(type).name)
	}
}

// The call, from arguments in C's form, and what it returns in Sloppy's.
@(private = "file")
extern_returned :: proc(f: ^Fn_Info, ret: ^Type, args: []string, arg_types: []string, runtime: bool, pos: Pos, after := "", strict := false) -> string {
	sig := f.decl.c_sig
	frees := ""
	if sig != nil && sig.frees_fn != nil {
		note_extern(sig.frees_fn)
		frees = c_fn_name(sig.frees_fn)
	}
	ct := ctype(ret)
	copied_string := ret.kind == .Prim && ret.prim == .String && !runtime || ret.kind == .Named && ret.info == option_info && canon(ret.args[0]).kind == .Prim && !runtime
	made_bytes := !runtime && is_c_bytes(ret)
	ret_type := copied_string ? "const char *" : made_bytes ? "SlBytes" : ret.kind == .Named && (ret.info == option_info || ret.info.kind == .Foreign) ? "void *" : ct.name
	c_number := sig != nil && sig.ret_c_type != "" && ret.kind == .Prim
	if c_number do ret_type = sig.ret_c_type
	returned_struct := c_struct_of(ret)
	if returned_struct != nil do ret_type = returned_struct.c_name
	call: string
	if sig != nil && sig.is_const {
		call = tprintf("(%s)", c_fn_name(f))
	} else if f.decl.is_blocking && g.tasks {
		call = blocking_extern_call(f, args[:], arg_types[:], ret.kind == .Void ? "" : ret_type, copied_string, frees, strict, returned_struct != nil && returned_struct.rest, runtime)
	} else {
		call = tprintf("%s(%s)", c_fn_name(f), strings.join(args[:], ", ", context.temp_allocator))
	}
	// A string the pool copied has been freed there too.
	if f.decl.is_blocking && g.tasks do frees = ""
	null_panic := tprintf("sl_panic(%s, \"%s returned NULL, but its `extern` declaration doesn't say it can be empty\");", where_text(pos), f.name)
	if sig != nil && sig.is_const do null_panic = tprintf("sl_panic(%s, \"%s is NULL, but its `extern` declaration says it's a `string`\");", where_text(pos), f.decl.shown_as)
	// C that was told its task is cancelled can return anything, NULL too: the task stops as soon as it's back, and an empty result is nothing to release.
	null_unless_told := f.decl.is_blocking && g.tasks ? " && !sl_unwinding" : ""
	switch {
	case ret.kind == .Void:
		w("%s;", call)
		if after != "" do w("%s", after)
		emit_unwind_check()
		return "0"
	case returned_struct != nil:
		r := local_name("r")
		w("%s %s = %s;", ret_type, r, call)
		if after != "" do w("%s", after)
		emit_unwind_check()
		return struct_back(ret, r, f.name, pos)
	case c_number:
		r := local_name("r")
		w("%s %s = %s;", ret_type, r, call)
		if after != "" do w("%s", after)
		emit_unwind_check()
		return c_number_back(r, ret_type, tprintf("`%s` %s it as a C `%s`", f.decl.shown_as != "" ? f.decl.shown_as : f.name, sig.is_const ? "has" : "returned", ret_type), pos)
	case made_bytes:
		// Room from `sl_bytes_alloc` that becomes the `Bytes` itself. It's adopted here, on the task's own thread, even after a call on the pool.
		p := local_name("p")
		fn_name := c_string(f.name)
		w("SlBytes %s = %s;", p, call)
		if after != "" do w("%s", after)
		if ret.info == option_info {
			result := local_name("t")
			w("%s %s = {{.tag = %s.data ? 0 : 1}};", ct.name, result, p)
			w("if (%s.data) %s.as.v_f_Some.sl_p0 = sl_bytes_adopt(%s, %s, %s);", p, result, p, where_text(pos), fn_name)
			pend(result, ct)
			emit_unwind_check()
			return result
		}
		w("if (!%s.data%s) %s", p, null_unless_told, null_panic)
		// A task that stops as soon as C is back, as one that C was told is cancelled does, has the room go back.
		if f.decl.is_blocking && g.tasks do w("if (sl_unwinding && %s.data) sl_bytes_free((uint8_t *)%s.data);", p, p)
		emit_unwind_check()
		made := new_temp(ct, tprintf("sl_bytes_adopt(%s, %s, %s)", p, where_text(pos), fn_name))
		emit_unwind_check()
		return made
	case ret.kind == .Prim && ret.prim == .String && !runtime:
		p := local_name("p")
		w("const char *%s = %s;", p, call)
		if after != "" do w("%s", after)
		w("if (!%s%s) %s", p, null_unless_told, null_panic)
		// The pool's copy, or what `frees` names, goes back if the task stops here, as one that C was told is cancelled does.
		if f.decl.is_blocking && g.tasks do w("if (sl_unwinding) free((void *)%s);", p)
		else if frees != "" do w("if (sl_unwinding && %s) %s((void *)%s);", p, frees, p)
		emit_unwind_check()
		copy := new_temp(ct, tprintf("sl_string_copy_valid(%s, (int64_t)strlen(%s))", p, p))
		if f.decl.is_blocking && g.tasks do w("free((void *)%s);", p)
		if frees != "" do w("%s((void *)%s);", frees, p)
		return copy
	case ret.kind == .Named && ret.info == option_info:
		inner := canon(ret.args[0])
		p := local_name("p")
		result := local_name("t")
		copied := inner.kind == .Prim && !runtime
		w("%s %s = %s;", copied ? "const char *" : "void *", p, call)
		if after != "" do w("%s", after)
		w("%s %s = {{.tag = %s ? 0 : 1}};", ct.name, result, p)
		if copied {
			w("if (%s) %s.as.v_f_Some.sl_p0 = sl_string_copy_valid(%s, (int64_t)strlen(%s));", p, result, p, p)
			if f.decl.is_blocking && g.tasks do w("free((void *)%s);", p)
			if frees != "" do w("if (%s) %s((void *)%s);", p, frees, p)
		} else if is_handle(inner) {
			inner_ct := ctype(inner)
			w("if (%s) {{ %s.as.v_f_Some.sl_p0 = sl_alloc(sizeof(SlHandle), %s); %s.as.v_f_Some.sl_p0->handle = %s; }}", p, result, drop_of(inner_ct), result, p)
		} else {
			w("%s.as.v_f_Some.sl_p0 = %s;", result, p)
		}
		pend(result, ct)
		emit_unwind_check()
		return result
	case ret.kind == .Named && ret.info.kind == .Foreign:
		p := local_name("p")
		w("void *%s = %s;", p, call)
		if after != "" do w("%s", after)
		w("if (!%s%s) %s", p, null_unless_told, null_panic)
		if !is_handle(ret) {
			emit_unwind_check()
			return p
		}
		// Held before the check, so a call that returns as its task is cancelled, such as an `accept` that was waiting, has what it made dropped.
		handle := new_handle(ct, p)
		emit_unwind_check()
		return handle
	}
	name := new_temp(ct, call)
	if after != "" do w("%s", after)
	emit_unwind_check()
	return name
}

// A `blocking` C function, in a program with tasks: what it's given and what it gives back go in a struct on this task's stack, and a function of
// its own makes the call from there, on the pool or right here if nothing else is waiting for the thread. A C string that comes back is copied
// on the pool, as it could be one of that thread's own. Returns the call's result, or nothing for a `void` one.
@(private = "file")
blocking_extern_call :: proc(f: ^Fn_Info, args: []string, arg_types: []string, ret_type: string, copied_string: bool, frees: string, strict: bool, whole := false, runtime := false) -> string {
	name := c_fn_name(f)
	// By what it's given and gives back too, as two packages can each declare the same C function, and not the same way.
	key := tprintf("blocking %s(%s)%s%s%s%s", name, strings.join(arg_types, ",", context.temp_allocator), ret_type, copied_string ? " copied" : "", frees, whole ? " whole" : "")
	if _, ok := g.thunks[key]; !ok {
		id := stable_id(key)
		fields := strings.builder_make(context.temp_allocator)
		call := strings.builder_make(context.temp_allocator)
		sbprintf(&call, "%s(", name)
		for t, i in arg_types {
			sbprintf(&fields, " %s sl_a%d;", t, i)
			sbprintf(&call, "%sb->sl_a%d", i > 0 ? ", " : "", i)
		}
		strings.write_string(&call, ")")
		if ret_type != "" do sbprintf(&fields, " %s r;", ret_type)
		if len(fields.buf) == 0 do strings.write_string(&fields, " char none;")
		sbprintf(&g.types, "typedef struct {{%s }} SlBlockingCall%d;\n", strings.to_string(fields), id)
		sbprintf(&g.protos, "static void blocking_%d(void *arg);\n", id)
		body: string
		switch {
		case ret_type == "": body = tprintf("%s;", strings.to_string(call))
		case copied_string && frees != "": body = tprintf("const char *r = %s;\n  b->r = r ? strdup(r) : NULL;\n  if (r && !b->r) abort();\n  if (r) %s((void *)r);", strings.to_string(call), frees)
		case copied_string: body = tprintf("const char *r = %s;\n  b->r = r ? strdup(r) : NULL;\n  if (r && !b->r) abort();", strings.to_string(call))
		// A struct kept whole may have a `const` member, which C won't assign a struct with.
		case whole: body = tprintf("%s r = %s;\n  memcpy(&b->r, &r, sizeof r);", ret_type, strings.to_string(call))
		case: body = tprintf("b->r = %s;", strings.to_string(call))
		}
		start := strings.builder_len(g.funcs)
		// One that fills an `out` is held to the pointer's type, as a call made here is: see `STRICT_POINTERS`.
		if strict do sbprintf(&g.funcs, "%s\n", STRICT_POINTERS)
		sbprintf(&g.funcs, "static void blocking_%d(void *arg) {{\n  SlBlockingCall%d *b = arg;\n  (void)b;\n  %s\n}}\n", id, id, body)
		sbprintf(&g.funcs, strict ? "_Pragma(\"GCC diagnostic pop\")\n\n" : "\n")
		g.thunks[strings.clone(key)] = aprintf("%d", id)
		if !strict && !whole && frees == "" {
			made := aprintf("blocking_%d", id)
			memory := lab_con_blocking(&g, made, f, name, copied_string, runtime)
			lab_con_cut(start, made, memory)
			if memory != nil do g.lab_blocking[f] = made
		}
	}
	id := g.thunks[key]
	b := local_name("b")
	init := strings.builder_make(context.temp_allocator)
	for a, i in args do sbprintf(&init, "%s.sl_a%d = %s", i > 0 ? ", " : "", i, a)
	w("SlBlockingCall%s %s = {{%s}};", id, b, strings.to_string(init))
	w("sl_blocking_extern(blocking_%s, &%s);", id, b)
	return ret_type == "" ? "(void)0" : tprintf("%s.r", b)
}

@(private = "file")
lab_default_arg :: proc(e: ^Expr, t: ^Type, value: string) -> string {
	// The prototype already converts a zero literal to the parameter type.
	if value == "((int64_t)0LL)" || value == "((double)0.0)" do return "0"
	// Pass a copy of the same empty variant rather than constructing a
	// fresh compound literal at every call. Never take its address.
	if unit, ok := e.res.(Res_Unit); ok && is_by_value_union(unit.info) {
		ct := ctype(t)
		if value != tprintf("((%s){{.tag = %d}})", ct.name, unit.index) do return value
		name := aprintf("unit_%d_%d", ct.id, unit.index)
		if name not_in g.units {
			sbprintf(&g.protos, "static const %s %s = {{.tag = %d}};\n", ct.name, name, unit.index)
			lab_const_note(&g, {name = name, kind = .Value, ct = ct, value = {kind = .Union, index = unit.index}})
			g.units[name] = name
		}
		return name
	}
	return value
}

// Only the final ordinary call of a void callback can fall through on
// unwind. Both paths release the same temporaries and locals in order.
// A scope would cancel on early exit; defers can generate more callbacks.
@(private = "file")
lab_terminal_call :: proc(e: ^Expr) -> bool {
	if gf.fc.lab_tail != e || gf.fc.returning != "" do return false
	for frame in gf.fc.frames {
		if frame.scope != "" || frame.on_exit != "" || len(frame.defers) != 0 do return false
	}
	return true
}

// Borrowed operands are released in call order, unlike write_releases.
// Keep only the final run adjacent to the task check.
@(private = "file")
Lab_Call_Releases :: [dynamic; 3]Local

@(private = "file")
lab_declare_end_checks :: proc() {
	if !g.lab_ref_unwind {
		g.lab_ref_unwind = true
		g.lab_ref_runtime = .Shared
		strings.write_string(&g.protos, `extern bool fn_0_end1(void *);
extern bool fn_0_end2(void *, void *);
extern bool fn_0_end3(void *, void *, void *);
`)
	}
}

@(private = "file")
lab_release_unwind :: proc(batch: []Local) {
	start := strings.builder_len(gf.fc.b)
	// Early discovery can bypass this entire walk. Don't let a discarded
	// ordinary body request declarations or change split thresholds.
	if gf.fc.parent != nil do lab_declare_end_checks()
	else do gf.fc.lab_end_check = true
	switch len(batch) {
	case 1: w("if (fn_0_end1(%s)) {{", batch[0].name)
	case 2: w("if (fn_0_end2(%s, %s)) {{", batch[0].name, batch[1].name)
	case 3: w("if (fn_0_end3(%s, %s, %s)) {{", batch[0].name, batch[1].name, batch[2].name)
	}
	emit_unwind_out()
	w("}}")
}

@(private = "file")
finish_call :: proc(e: ^Expr, res: Res_Call, f: ^Fn_Info, to: []^Type, receiver, reuse: string, reuse_when := "") -> string {
	f, res, to := f, res, to
	// What's lent in place was decided by the callee as it was checked, and the walk before this one went by that too.
	lending := res
	// What the call gives, where a type's own method may give less: `fn Point.size(self): int` for a `fn size(self): int | string`.
	said: ^Type
	// A method of a `T`'s bound, in an instance where `T` is a type of its own: that type's method, called directly. Or another interface's,
	// through its own table.
	if f.owner != nil && f.owner.kind == .Interface && res.receiver != nil {
		if own, own_from, own_to := bound_method(f, res.receiver, res.from, to); own != nil {
			said = canon_in(f.ret, res.from, to)
			res = res_call_clone(res)
			res.f = own
			res_call_generics(res, own_from, own_to)
			f, to = own, own_to
			// One that takes more than the interface says gets the rest from their defaults, below.
			if len(own.params) > len(res.slots) {
				slots := make([]^Expr, len(own.params), context.temp_allocator)
				copy(slots, res.slots)
				res.slots = slots
			}
		}
	}
	if f.owner != nil && f.owner.kind == .Interface {
		// Through the vtable, after evaluating the arguments.
		index := 0
		for name, i in sorted_methods(f.owner) {
			if name == f.name do index = i
		}
		params := make([]^Type, len(f.params))
		for p, i in f.params do params[i] = canon_in(p.type, res.from, to)
		ret := canon_in(f.ret, res.from, to)
		receiver := receiver
		// One with type parameters of its own has no place in the table, as each type it's called with is another function. A function
		// for these types finds the table's own: see `dispatch`. Whether there's any is asked before the arguments are worked out.
		through := ""
		if len(own_tparams(f)) > 0 {
			iface := canon(named_type(f.owner, to[:min(len(f.owner.params), len(to))]))
			through = dispatch(e, iface, f, method_args(f, res.from, to), params, ret)
			if lab_enabled && !g.no_text && gf.fc != nil {
				gf.fc.lab_dispatches[e] = {name = through, iface = iface, params = params, ret = ret,
				                          result_ret = said != nil ? said : ret}
			}
			w("%s_made();", through)
		}
		args: []string
		after := make([dynamic]Local, context.temp_allocator)
		if is_bound_call(lending) {
			// A `T` that's the interface itself, where what's lent is still lent, and the table's method keeps a reference of its own.
			lends := e.v.(Call)
			args = make([]string, len(res.slots))
			for slot, i in res.slots {
				if !lends_in_place(lends, lending, i + 1) do args[i] = value_as(slot, params[i])
			}
			for slot, i in res.slots {
				if lends_in_place(lends, lending, i + 1) do args[i] = lend_owned(slot, params[i], true, &after)
			}
			if lends_in_place(lends, lending, 0) do receiver = lend_owned(res.receiver, canon(mono(res.receiver.type)), true, &after)
		} else {
			args = gen_args(res.slots, params, f.decl)
		}
		call := strings.builder_make(context.temp_allocator)
		if through != "" {
			sbprintf(&call, "%s(%s.self, %s.vt", through, receiver, receiver)
		} else {
			fn_cast := strings.builder_make(context.temp_allocator)
			sbprintf(&fn_cast, "(%s (*)(SlObj *", ctype(ret).name)
			for p in params do sbprintf(&fn_cast, ", %s", ctype(p).name)
			strings.write_string(&fn_cast, "))")
			sbprintf(&call, "((%s%s.vt[%d]))(%s.self", strings.to_string(fn_cast), receiver, index, receiver)
			if lab_enabled && !g.no_text && gf.fc != nil && res.receiver != nil {
				iface := canon(mono(res.receiver.type))
				if lab_interface_option(iface) && chain_is_optional(e) do iface = iface.args[0]
				if lab_interface(iface) && iface.info == f.owner {
					// Keep the exact slot and prototype, including inherited methods.
					gf.fc.lab_dispatches[e] = {fn_cast = strings.clone(strings.to_string(fn_cast)), slot = index,
					                          iface = iface, params = params, ret = ret,
					                          result_ret = said != nil ? said : ret}
				}
			}
		}
		take(receiver)
		for a in args {
			take(a)
			sbprintf(&call, ", %s", a)
		}
		strings.write_string(&call, ")")
		name := new_temp(ctype(ret), strings.to_string(call))
		for a in after do release_last_loan(a)
		emit_unwind_check()
		if said != nil do return convert(name, ret, said)
		return name
	}

	gf.at = e // what asked for it, if it's new
	// `nameOf<T>()` is text known once `T` is, so it's that text where it's asked, as a literal is: a library that compares a name with
	// `nameOf<http.HttpError>()` pays what comparing with the name spelled would, with no call and nothing to release.
	if is_name_of(f) {
		text := described_name(canon(to[0]))
		if lab_enabled && !g.no_text do gf.fc.lab_names[e] = strings.clone(text)
		return string_literal(text)
	}
	slots := res.slots
	// An assertion may need the original list to show how it failed.
	if f.owner == bytes_info && f.name == "new" && f.library == "prelude" && f.decl.body == nil && len(slots) == 1 && gf.fc.parts == nil {
		if data, known := literal_bytes(slots[0]); known {
			// Even the empty result has its own lifetime, observable through Weak.
			w("sl_where = %s;", where_text(e.pos))
			name := new_temp(ctype(f.ret), tprintf("sl_string_copy(%s, %d)", c_string(data), len(data)))
			emit_unwind_check()
			return name
		}
	}
	if had, _ := grew_params(f); had > 0 && !gives_past(slots, had) do f, slots = as_it_was(f, had), slots[:min(had, len(slots))]
	// Only a function made without some parameters needs a slot's place mapped back to the call as written.
	written := make([dynamic]int, context.temp_allocator)
	allowed := leavable(f, to)
	if left := left_out(f, slots, res.from, to, allowed); left != 0 {
		kept := make([dynamic]^Expr, context.temp_allocator)
		for slot, i in slots do if i >= 64 || left & (1 << uint(i)) == 0 {
			append(&kept, slot)
			append(&written, i)
		}
		f, slots = without_params(f, left), kept[:]
	}
	// No need to look up leavable again for a function with nothing
	// to omit. A taken default can change the function and its types.
	inst := instance_called(f, res.from, to, may_mix = allowed != 0)
	offset := f.has_self ? 1 : 0
	params := inst.params[offset:]
	lends := e.v.(Call)
	// What's lent in place is read at the call, after everything else here. `analyze_expr` has to walk them in this order too.
	buf: [9]string
	n := len(slots) + offset
	all := n <= len(buf) ? buf[:n] : make([]string, n)
	args := all[offset:]
	// Remember the decision across the two walks. Wide calls can
	// still ask again without allocating a second argument array.
	lent := u64(0)
	for slot, i in slots {
		if !g.no_text do note_given(inst, i, slot, params[i])
		at := len(written) > 0 ? written[i] : i
		if lends_in_place(lends, lending, at + offset) {
			if i < 64 do lent |= 1 << uint(i)
			if lab_enabled && !g.no_text && gf.fc != nil && slot != nil do gf.fc.lab_lent[slot] = true
			continue
		}
		// A closure written in the call to a built-in that's only lent it can't outlive the call, so it goes on the stack, with nothing to allocate or free.
		if slot != nil && f.decl.body == nil && !f.decl.is_extern && param_borrowed(f, i + offset) {
			if lambda, is_lambda := &slot.v.(Lambda); is_lambda do lambda.on_stack = true
		}
		switch {
		case slot != nil:
			if g.lab_split_size > 0 && !g.no_text && inst.f == f && lab_call_only(f, i, slot, params[i]) &&
			   types_equal(canon(mono(slot.type)), canon(params[i])) {
				previous := gf.fc.lab_child
				gf.fc.lab_child = slot
				defer gf.fc.lab_child = previous
				args[i] = value_as(slot, params[i])
				continue
			}
			args[i] = value_as(slot, params[i])
		case f.decl.args[i].default != nil:
			// It was checked with the callee's type parameters, which is what `E? = None` is written in terms of.
			from_before, to_before := gf.fc.from, gf.fc.to
			gf.fc.from, gf.fc.to = res.from, to
			args[i] = value_as(f.decl.args[i].default, params[i])
			if lab_enabled && !g.no_text && f.decl.body != nil {
				args[i] = lab_default_arg(f.decl.args[i].default, params[i], args[i])
			}
			gf.fc.from, gf.fc.to = from_before, to_before
		case:
			args[i] = "0"
		}
	}
	after := make([dynamic]Local, context.temp_allocator)
	if lent != 0 || len(slots) > 64 {
		for slot, i in slots {
			if i < 64 {
				if lent & (1 << uint(i)) == 0 do continue
			} else {
				at := len(written) > 0 ? written[i] : i
				if !lends_in_place(lends, lending, at + offset) do continue
			}
			args[i] = lend_owned(slot, params[i], !param_borrowed(f, i + offset), &after)
		}
	}
	receiver := receiver
	if f.has_self && lends_in_place(lends, lending, 0) {
		if lab_enabled && !g.no_text && gf.fc != nil && res.receiver != nil do gf.fc.lab_lent[res.receiver] = true
		receiver = lend_owned(res.receiver, inst.params[0], !param_borrowed(f, 0), &after)
	}
	in_place := ""
	if len(gf.fc.in_range) > 0 && reuse == "" && immutable_byte_read(f) && len(slots) == 1 && byte_in_range(res.receiver, slots[0]) {
		// Preserve the diagnostic location set by the ordinary non-task call.
		if !g.tasks do w("sl_where = %s;", where_text(e.pos))
		in_place = tprintf("(int64_t)(unsigned char)%s->bytes[%s]", receiver, args[0])
	} else if g.tasks && reuse == "" && f.has_self && param_borrowed(f, 0) {
		in_place = checked_in_place(f, receiver, args, e.pos)
	}
	// In-place checks above visit their own defers. Other calls can
	// unwind before the bound method's result conversion, just as below.
	if discard_temps() {
		if g.tasks && in_place == "" && !never_unwinds(f) do emit_unwind_check()
		if said != nil do return convert("result", inst.ret, said)
		return "result"
	}
	if in_place == "" && builtin_panics(f) do w("sl_where = %s;", where_text(e.pos))
	if lab_enabled && !g.no_text && in_place == "" && (f == res.f || g.made_without[f].f == res.f || g.as_it_was[res.f] == f) &&
	   (!builtin_panics(f) || lab_callers_place(f) || lab_text_location(f) || lab_duration_location(f) || lab_mutlist_checked(f) || lab_scope_checked(f) || lab_atom_write(inst) || lab_shared_checked(f) || lab_channel_send(inst) || lab_expect(f) || lab_bytes_checked(f) || lab_float_checked(f) || lab_decimal_builtin(f)) &&
	   len(inst.params) == len(slots) + offset &&
	   (said == nil || lab_bound_result(said, inst.ret) ||
	    (lab_closure_type(said) && lab_closure_type(inst.ret)) ||
	    (lab_reply_set(said) && lab_result_member(said, inst.ret) >= 0)) &&
	   lab_call_target(f, inst) {
		gf.fc.lab_calls[e] = inst
		if f != lending.f do gf.fc.lab_kept[e] = slice.clone(slots)
	}
	// After the arguments, which can read the field or assign to it, and then this isn't what it holds now.
	if reuse != "" do w("if (%s%s == %s) {{ %s = NULL; sl_release(%s); }}", reuse_when != "" ? tprintf("%s && ", reuse_when) : "", reuse, receiver, reuse, receiver)
	if f.has_self do all[0] = receiver
	for a, i in all do if !param_borrowed(f, i) do take(a)
	ct := ctype(inst.ret)
	callee := inst.lent_name != "" ? inst.lent_name : inst.name
	compact := g.lab_split_size > 0 && (gf.fc.parent != nil || gf.fc.fn_info != nil) && !g.no_text && gf.fc.parts == nil
	discard := compact && gf.fc.lab_discard == e && inst.ret.kind == .Void && said == nil &&
	           in_place == "" && reuse == "" && !chain_is_optional(e)
	start := strings.builder_len(gf.fc.b)
	name := in_place != "" ? new_temp(ct, in_place) : new_call_temp(ct, callee, all, discard)
	check := in_place == "" && !never_unwinds(f) && !(discard && lab_terminal_call(e))
	releases: Lab_Call_Releases
	batch: ^Lab_Call_Releases
	if compact && check && g.tasks && positions_apart && len(after) == 0 &&
	   g.lab_ref_runtime != .Inline && (strings.builder_len(g.protos) + strings.builder_len(g.funcs)) / g.lab_split_size >= 2 {
		batch = &releases
	}
	// Whatever was made to lend it is released now, as it would be in the function had that owned it, not at the end of the statement.
	if f.has_self && param_borrowed(f, 0) do release_pending(receiver, batch)
	for a, i in args {
		if param_borrowed(f, i + offset) do release_pending(a, batch)
	}
	for a in after do release_last_loan(a)
	if check && g.tasks {
		if len(releases) != 0 do lab_release_unwind(releases[:])
		else do emit_unwind_check()
	}
	if said != nil do return convert(name, inst.ret, said)
	return name
}

@(private = "file")
lab_call_target :: proc(f: ^Fn_Info, inst: ^Instance) -> bool {
	return f.decl.body != nil && (len(inst.from) == 0 || lab_simple_instance(inst, caller = gf.emitting)) ||
	       lab_builtin_call(f) || lab_char_callee(inst) || lab_text_builtin(inst) || lab_private_builtin(gf.emitting, inst) || lab_sql_any(gf.emitting, inst) ||
	       lab_pool_cast(gf.emitting, inst) || lab_scope_checked(f) || lab_atom_write(inst) || lab_channel_send(inst) || lab_expect(f) || lab_decimal_builtin(f)
}

// `s.byteAt(i)`, `b.at(i)` and `b.set(i, byte)` of `Bytes` or `MutBytes`, written where they're called in a program with tasks, as `xs[i]` is, so a
// check that passes is followed by nothing. The C function would return after its panic, and the call be followed by a look at `sl_unwinding`.
// Returns what the call would, or "" for any other function.
@(private = "file")
checked_in_place :: proc(f: ^Fn_Info, receiver: string, args: []string, pos: Pos) -> string {
	if f.decl.body != nil || f.owner == nil || f.library != "prelude" || len(args) == 0 do return ""
	byte_at := f.owner.name == "string" && f.name == "byteAt"
	at := (f.owner.name == "Bytes" || f.owner.name == "MutBytes") && f.name == "at"
	set := f.owner.name == "MutBytes" && f.name == "set"
	if !byte_at && !at && !set do return ""
	out_of_range := tprintf("(uint64_t)%s >= (uint64_t)%s->len", args[0], receiver)
	if byte_at {
		emit_failed_check(out_of_range, tprintf("sl_where = %s; sl_string_byte_at(%s, %s);", where_text(pos), receiver, args[0]))
	} else {
		emit_failed_check(out_of_range, tprintf("sl_bytes_index_unfit(%s, %s, %s->len);", where_text(pos), args[0], receiver))
	}
	if set {
		emit_failed_check(tprintf("(uint64_t)%s > 255", args[1]), tprintf("sl_byte_unfit(%s, %s);", where_text(pos), args[1]))
		w("((char *)%s->bytes)[%s] = (char)%s;", receiver, args[0], args[1])
		return "0"
	}
	return tprintf("(int64_t)(unsigned char)%s->bytes[%s]", receiver, args[0])
}

// A prelude function that can't panic, wait or call anything that could, so its task can't have started to stop in it, and a call of it needs no
// look afterwards: `MutList.push`, and one that only compares and reads lengths, as `isEmpty` does.
@(private = "file")
never_unwinds :: proc(f: ^Fn_Info) -> bool {
	// What a type's declaration says, which only makes values. `nameOf` is never called: see `finish_call`.
	if f.owner == nil && f.library == "prelude" {
		switch f.name {
		case "docOf", "interfacesOf", "ownPackages", "ruleOf", "literalsOf", "nameOfValue", "$noRule", "$noLiterals": return true
		// The tree's number made from text that's known to be one, which is a cast and a variant, and the field that isn't there.
		case "$as", "$numbered", "$absent", "$isAbsent": return true
		}
	}
	if f.owner == nil || f.library != "prelude" && !is_decimal_pkg(f.pkg) do return false
	if f.decl.body == nil {
		switch f.owner.name {
		case "MutList":
			return f.name == "push" || f.name == "empty" || f.name == "freeze"
		case "Decimal":
			return f.name == "normalized" || f.name == "abs" || f.name == "$read"
		}
		return false
	}
	if len(f.decl.body.stmts) != 1 do return false
	r, is_return := f.decl.body.stmts[0].v.(Return_Stmt)
	return is_return && r.value != nil && !r.is_skip && !r.is_provide && cant_fail(r.value)
}

// Whether an expression can be worked out without anything that panics or calls: reading what it's given, and comparing numbers.
@(private = "file")
cant_fail :: proc(e: ^Expr) -> bool {
	#partial switch v in e.v {
	case Int_Lit, Float_Lit, Bool_Lit, Char_Lit:
		return true
	case Ident:
		_, is_local := e.res.(Res_Local)
		return is_local
	case Unary:
		return v.op == .Not && cant_fail(v.value)
	case Binary:
		#partial switch v.op {
		case .Eq, .Ne, .Lt, .Gt, .Le, .Ge:
			t := canon(v.left.type)
			return t.kind == .Prim && t.prim != .String && cant_fail(v.left) && cant_fail(v.right)
		case .And, .Or:
			return cant_fail(v.left) && cant_fail(v.right)
		}
	case Field_Expr:
		// What a list, a map, a set, a string or `Bytes` holds its length in. A `Range` works its own out, and can panic.
		if field_optional(v) || v.name != "length" || !cant_fail(v.base) do return false
		t := canon(v.base.type)
		if t.kind == .Prim do return t.prim == .String
		if t.kind != .Named || !t.info.is_prelude do return false
		switch t.info.name {
		case "List", "MutList", "Map", "MutMap", "Set", "MutSet", "Bytes", "MutBytes":
			return true
		}
	case If_Expr:
		if v.let_name != "" || len(if_clauses(v)) > 0 || v.cond == nil || v.otherwise == nil || !cant_fail(v.cond) || !cant_fail_block(v.then) do return false
		if b, is_block := v.otherwise.v.(Block_Expr); is_block do return cant_fail_block(b.block)
		return cant_fail(v.otherwise)
	}
	return false
}

// A block that's only an expression that can't fail.
@(private = "file")
cant_fail_block :: proc(b: ^Block) -> bool {
	if b == nil || len(b.stmts) != 1 do return false
	s, is_expr := b.stmts[0].v.(Expr_Stmt)
	return is_expr && cant_fail(s.expr)
}

@(private = "file")
gen_variant_call :: proc(e: ^Expr, res: Res_Variant_Call) -> string {
	t := Type{kind = .Named, info = res.info, args = concrete_all(res.args)}
	ct := ctype(&t)
	variant := res.info.variants[res.index]
	params := make([]^Type, len(variant.payload))
	for p, i in variant.payload do params[i] = canon_in(p, res.info.params, t.args)
	if discard_temps() {
		for slot, i in res.slots do _ = value_as(slot, params[i])
		if !is_by_value_union(res.info) do _ = drop_of(ct)
		return "variant"
	}
	values := make([]string, len(res.slots), context.temp_allocator)
	for slot, i in res.slots do values[i] = value_as(slot, params[i])
	if is_by_value_union(res.info) {
		start := strings.builder_len(gf.fc.b)
		name := local_name("t")
		w("%s %s = {{.tag = %d}};", ct.name, name, res.index)
		for value, i in values {
			take(value)
			w("%s.as.%s.sl_p%d = %s;", name, c_variant(variant.name), i, value)
		}
		pend(name, ct)
		return name
	}
	struct_name := strings.trim_suffix(ct.name, " *")
	start := strings.builder_len(gf.fc.b)
	name := new_temp(ct, object_alloc(ct, tprintf("sl_alloc(sizeof(%s), %s)", struct_name, drop_of(ct))))
	w("%s->tag = %d;", name, res.index)
	for value, i in values {
		take(value)
		w("%s->as.%s.sl_p%d = %s;", name, c_variant(variant.name), i, value)
	}
	return name
}

@(private = "file")
gen_conversion :: proc(e: ^Expr, v: Call, res: Res_Conversion) -> string {
	value_expr := v.args[0].value
	if res.info.kind == .Prim {
		target := res.info.self_type
		from := canon(mono(value_expr.type))
		from_ct, to_ct := ctype(from), ctype(target)
		if from_ct == to_ct do return gen_expr(value_expr)
		if from.kind == .Prim && from.prim == .Decimal {
			// Only read.
			value := borrow(value_expr)
			if is_float_prim(target.prim) do return aprintf("((%s)sl_dec_to_double(%s))", to_ct.name, value)
			name := new_temp(ctype(t_int), tprintf("SL_DEC_TO_INT(%s, %s)", value, where_text(e.pos)))
			emit_unwind_check()
			if target.prim == .Int || target.prim == .I64 do return name
			narrowed := new_temp(to_ct, tprintf("SL_CONVERT(%s, %s, %s)", to_ct.name, name, where_text(e.pos)))
			emit_unwind_check()
			return narrowed
		}
		value := gen_expr(value_expr)
		take(value)
		if target.prim == .Decimal do return decimal_of(value, from)
		// A `float` too big for an `f32` doesn't fit, as a whole number too big for an `i8` doesn't. One too small to tell from zero is rounded.
		if target.prim == .F32 && from_ct.type.kind == .Prim && from_ct.type.prim == .Float {
			name := local_name("t")
			w("%s %s;", to_ct.name, name)
			emit_failed_check(tprintf("SL_FLOAT_TO_F32_FAILS(%s, &%s, %s)", value, name, where_text(e.pos)), "")
			return name
		}
		// To a float is otherwise a plain cast. From a float truncates, and that and narrowing an integer both trap if the result doesn't fit.
		if target.prim == .Float || target.prim == .F32 || from_ct.type.kind != .Prim {
			return aprintf("((%s)%s)", to_ct.name, value)
		}
		if is_float_prim(from_ct.type.prim) {
			lo, hi := float_to_int_range(target.prim)
			// The `_FAILS` form with or without tasks, as `sl_float_unfit` returns as far as clang knows.
			name := local_name("t")
			w("%s %s;", to_ct.name, name)
			emit_failed_check(tprintf("SL_FLOAT_TO_INT_FAILS(%s, %s, %s, %s, %s, &%s, %s)", to_ct.name, value, lo, hi, c_string(res.info.name), name, where_text(e.pos)), "")
			return name
		}
		return checked_temp(to_ct, "SL_CONVERT", value, where_text(e.pos))
	}
	// New and opaque types are their base in memory. What's given becomes the base first, as a `Cat` does to be held by `type Pet(Shown)`,
	// an `int` by `type U(int | string)`, and a function value that gives something by `type Handler(fn(int))`.
	value := gen_expr(value_expr)
	held := canon(mono(value_expr.type))
	if made := canon(mono(v.asks ? canon(mono(e.type)).args[0] : e.type)); made.kind == .Named && made.info.kind == .Distinct && made.info.base != nil {
		base := canon(subst(made.info.base, made.info.params, made.args))
		value = convert(value, held, base)
		held = base
	}
	if v.asks do return gen_ruled(e, res.info, value, canon(mono(e.type)).args[0], ctype(held))
	if !v.unchecked && !gf.in_decoder do gen_rule_check(e, res.info, value, ctype(held))
	return value
}

// Checks a value's rule once it's made. The rule gets its own reference to the value, as any function does.
@(private = "file")
gen_rule_check :: proc(e: ^Expr, info: ^Named_Info, value: string, ct: ^C_Type, of: ^Type = nil) {
	if e.rule_proved do return
	// `.expect("why")` on a make lends the value to its rule, as the `Result` it stands for would: the panic is what's different.
	ok := asks_rule(e, info, value, ct, of, lend = e == g.expected)
	if ok == "" do return
	why := tprintf("this isn't a valid `%s`, which has to satisfy `%s`", info.name, info.type_decl.rule_text)
	if e == g.expected {
		d := info.type_decl
		why = tprintf("%s: %s", g.expected_why, d.rule_message != "" ? d.rule_message : why)
	}
	if lab_enabled && !g.no_text && (e == g.expected || info.kind == .Distinct || info.kind == .Record) {
		if site, ok := gf.fc.lab_rules[e]; ok && !gf.fc.callers_place && gf.written_at == nil {
			site.why = strings.clone(why)
			gf.fc.lab_rules[e] = site
		}
	}
	w("if (!%s) sl_panic(%s, %s);", ok, where_text(e.pos), c_string(why))
	emit_unwind_check()
}

// Whether a value holds to its type's rule, as a C `bool`, or nothing if the type has no rule. The rule gets its own reference to the value,
// as any function does.
@(private = "file")
asks_rule :: proc(e: ^Expr, info: ^Named_Info, value: string, ct: ^C_Type, of: ^Type = nil, lend := false) -> string {
	rule := rule_of(info)
	if rule == nil do return ""
	// A generic type's rule is asked of the type this value is, which is what the expression that made it is.
	args: []^Type
	if len(rule.tparams) > 0 {
		made := canon(mono(of != nil ? of : e.type))
		if made.kind != .Named || made.info != info || len(made.args) != len(rule.tparams) do return ""
		args = made.args
	}
	inst := instance(rule, rule.tparams, args)
	if lab_enabled && !g.no_text && gf.emitting != nil && (info.kind == .Record || info.kind == .Distinct) {
		gf.fc.lab_rules[e] = {instance = inst}
	}
	// Lent, where the rule only reads it, as a call written out would be. A literal's own check still gives it a reference, as it always has.
	if lend && inst.lent_name != "" && param_borrowed(rule, 0) {
		ok := new_temp(ctype(t_bool), tprintf("%s(%s)", inst.lent_name, value))
		emit_unwind_check()
		return ok
	}
	if retain := retain_of(ct, value); retain != "" do w("%s", retain)
	ok := new_temp(ctype(t_bool), tprintf("%s(%s)", inst.name, value))
	emit_unwind_check()
	return ok
}

@(private = "file")
gen_value_call :: proc(e: ^Expr, v: Call, res: Res_Value_Call) -> string {
	// `a?.run()`, where `run` is a field that holds a function: as with a method, the call only happens if there's a value.
	if field, is_field := v.callee.v.(Field_Expr); is_field && field.base.type != nil {
		base_type := canon(mono(field.base.type))
		if base_type.kind == .Named && base_type.info == option_info && (field_optional(field) || chain_is_optional(field.base)) {
			base := borrow(field.base)
			ct := ctype(mono(e.type))
			nothing := canon(mono(e.type)).kind == .Void
			result := local_name("t")
			if nothing do w("%s %s = 0;", ct.name, result)
			else do w("%s %s = {{.tag = 1}};", ct.name, result)
			w("if (%s.tag == 0) {{", base)
			push_frame()
			t := canon(mono(v.callee.type))
			// With a reference of its own, since its arguments can replace what holds it, and so can the closure while it runs.
			closure := new_owned_copy(ctype(t), field_place(tprintf("%s.as.v_f_Some.sl_p0", base), canon(base_type.args[0]), field.name))
			value := call_closure(closure, t, res)
			if nothing {
				// `a?.run()` with nothing to return.
			} else if ctype(t.ret) == ct {
				take(value)
				w("%s = %s;", result, value)
			} else {
				take(value)
				w("%s.tag = 0;", result)
				w("%s.as.v_f_Some.sl_p0 = %s;", result, value)
			}
			pop_frame()
			w("}}")
			pend(result, ct)
			return result
		}
	}
	// A closure in a `var` field can replace itself while it runs, and mustn't be freed until it finishes, so it needs a reference.
	replaceable := borrows_in_place(v.callee) && !(is_place(v.callee) && stays_put(v.callee))
	callee := replaceable ? gen_expr(v.callee) : borrow(v.callee)
	return call_closure(callee, canon(mono(v.callee.type)), res)
}

@(private = "file")
call_closure :: proc(callee: string, t: ^Type, res: Res_Value_Call) -> string {
	args := gen_args(res.slots, t.params, nil)
	by_pointer := closure_takes_pointer(t.params)
	fn_cast := strings.builder_make(context.temp_allocator)
	sbprintf(&fn_cast, "(%s (*)(SlClosure *", ctype(t.ret).name)
	for p, i in t.params do sbprintf(&fn_cast, by_pointer[i] ? ", const %s *" : ", %s", ctype(p).name)
	strings.write_string(&fn_cast, "))")
	call := strings.builder_make(context.temp_allocator)
	sbprintf(&call, "((%s%s->fn))(%s", strings.to_string(fn_cast), callee, callee)
	for a, i in args {
		take(a)
		if by_pointer[i] do sbprintf(&call, ", (const %s[1]){{%s}}", ctype(t.params[i]).name, a)
		else do sbprintf(&call, ", %s", a)
	}
	strings.write_string(&call, ")")
	name := new_temp(ctype(t.ret), strings.to_string(call))
	emit_unwind_check()
	return name
}

@(private = "file")
gen_record :: proc(e: ^Expr, v: Record_Lit) -> string {
	res := e.res.(Res_Record)
	t := canon(&Type{kind = .Named, info = res.info, args = concrete_all(res.args)})
	ct := ctype(t)

	// What the checker made as a constant, as an `@` path, with nothing in it that's only known when the program runs (`@Order.lines[2]`, but
	// not `@Order.lines[i]`), is laid out once, as a top-level `let`'s value is, so making one never allocates or counts.
	if v.constant {
		name := resolved_data(e) ? constant_data(e, t) : ""
		if lab_enabled && !g.no_text && lab_field_path(t) do gf.fc.lab_paths[e] = {t, name}
		if name != "" do return name
	}

	if res.variant >= 0 && is_enum(res.info) do return unit_object(ct, res.variant)
	declared: []Field = res.info.fields
	if res.variant >= 0 do declared = res.info.variants[res.variant].fields
	// A `StringTemplate`, for the length of the call: immortal, and the closure in it stays pending, to be released after the call.
	if v.on_stack {
		closure := gen_expr(v.fields[0].value)
		id := next_id()
		w("%s record_%d;", strings.trim_suffix(ct.name, " *"), id)
		w("record_%d.h.rc = 1; record_%d.h.flags = SL_IMMORTAL; record_%d.h.size_class = 0; record_%d.h.drop = NULL;", id, id, id, id)
		w("record_%d.%s = %s;", id, c_field(v.fields[0].name), closure)
		name := local_name("t")
		w("%s %s = &record_%d;", ct.name, name, id)
		return name
	}
	discard := discard_temps()
	values: []string
	if !discard do values = make([]string, len(v.fields), context.temp_allocator)
	for field, i in v.fields {
		field_type := t_void
		for f in declared {
			if f.name == field.name do field_type = canon_in(f.type, res.info.params, t.args)
		}
		value: string
		if field.from_default {
			// It was checked with the type's own parameters, which is what `items: List<T> = []` is written in terms of.
			from_before, to_before := gf.fc.from, gf.fc.to
			gf.fc.from, gf.fc.to = res.info.params, t.args
			value = value_as(field.value, field_type)
			gf.fc.from, gf.fc.to = from_before, to_before
		} else {
			value = value_as(field.value, field_type)
		}
		if !discard do values[i] = value
	}

	struct_name := strings.trim_suffix(ct.name, " *")
	if is_by_value_union(res.info) {
		unsupported(e.pos, e.end, "named fields in this union")
		return "0"
	}
	drop := drop_of(ct)
	name := "record"
	if !discard {
		name = new_temp(ct, object_alloc(ct, tprintf("sl_alloc(sizeof(%s), %s)", struct_name, drop)))
		if res.variant >= 0 do w("%s->tag = %d;", name, res.variant)
		for field, i in v.fields {
			take(values[i])
			if res.variant >= 0 {
				w("%s->as.%s.%s = %s;", name, c_variant(res.info.variants[res.variant].name), c_field(field.name), values[i])
			} else {
				w("%s->%s = %s;", name, c_field(field.name), values[i])
			}
		}
	}
	// Made through a type parameter, the type may have no rule, and then it's always `Ok`. A variant has none.
	if v.asks do return gen_ruled(e, res.variant < 0 ? res.info : nil, name, t, ct)
	// A decoder checks the rule itself, so breaking it is a problem to report, not a panic.
	if res.variant < 0 && !gf.in_decoder do gen_rule_check(e, res.info, name, ct)
	return name
}

// A value just made whose rule wasn't asked in a build: an `Ok` if it holds to it, and otherwise an `Err` saying which rule it breaks.
// Without a rule, it's always `Ok`.
@(private = "file")
gen_ruled :: proc(e: ^Expr, info: ^Named_Info, made: string, t: ^Type, ct: ^C_Type) -> string {
	result_ct := ctype(canon(mono(e.type)))
	ok := info != nil ? asks_rule(e, info, made, ct, t, lend = true) : ""
	result := local_name("t")
	take(made)
	w("%s %s = {{.tag = 0}};", result_ct.name, result)
	if ok == "" {
		w("%s.as.v_f_Ok.sl_p0 = %s;", result, made)
	} else {
		w("if (%s) {{ %s.as.v_f_Ok.sl_p0 = %s; }} else {{ %s %s.tag = 1; %s.as.v_f_Err.sl_p0 = %s; }}", ok, result, made, release_of(ct, made), result, result, rule_refusal(info))
	}
	pend(result, result_ct)
	return result
}

// The `Refusal` a type's rule fails with, laid out once as an immortal object, as literal data is, so a failure stores a pointer and
// allocates nothing, as a string literal did. Its code and message are what the rule's `else` says, or `invalid` and "this value isn't valid",
// which is what a decoder tells a client of a rule with none. Its `rule`, for a developer, is the type and the rule as written, and only a rule
// with no `else` has one, as one with an `else` has its own words. A generic type's instances share one, as nothing in it names their arguments.
@(private = "file")
rule_refusal :: proc(info: ^Named_Info) -> string {
	if name, ok := g.refusals[info]; ok do return name
	d := info.type_decl
	code := d.rule_code != "" ? d.rule_code : "invalid"
	message := d.rule_message != "" ? d.rule_message : "this value isn't valid"
	t := named_type(refusal_info, nil)
	rule_field: Field
	for f in refusal_info.fields do if f.name == "rule" do rule_field = f
	option := canon(rule_field.type)
	none, some := -1, -1
	for v, i in option.info.variants {
		if v.name == "None" do none = i
		if v.name == "Some" do some = i
	}
	rule := tprintf("{{.tag = %d}}", none)
	if d.rule_message == "" do rule = tprintf("{{.tag = %d, .as.%s = {{.sl_p0 = %s, }}}}", some, c_variant("Some"), string_literal(tprintf("this isn't a valid `%s`, which has to satisfy `%s`", info.name, d.rule_text)))
	ct := ctype(t)
	body := tprintf(", .%s = %s, .%s = %s, .%s = %s, ", c_field("code"), string_literal(code), c_field("message"), string_literal(message), c_field("rule"), rule)
	id := content_id("const", tprintf("%s {%s", ct.name, body))
	sbprintf(&g.protos, "static %s const_%d = {{%s%s}};\n", strings.trim_suffix(ct.name, " *"), id, IMMORTAL_HEADER, body)
	name := aprintf("(&const_%d)", id)
	g.refusals[info] = name
	return name
}

// `value with { field: x }`: in place if nothing else holds the value, and otherwise a copy.
@(private = "file")
gen_with :: proc(e: ^Expr, v: With_Expr) -> string {
	t := canon(mono(v.base.type))
	ct := ctype(t)
	into := g.with_into
	g.with_into = ""
	to := canon(mono(e.type))
	if v.asks do to = to.args[0]
	// A value of a union whose variants hold nothing has no fields to change, and a copy would be an object that's never let go: it's itself.
	if held := t.kind == .Variant ? parent_of(t) : t; held.kind == .Named && is_enum(held.info) {
		base := gen_expr(v.base)
		// Given other type arguments, it's that type's object for the same variant, which `with` only takes once it's known.
		if ctype(to) != ctype(held) && t.kind == .Variant do base = unit_object(ctype(to), t.variant)
		if v.asks do return gen_ruled(e, to.info, base, to, ctype(to))
		return base
	}
	if to.kind == .Named && t.kind == .Named && ctype(to) != ct {
		made := gen_with_other_args(v, t, to)
		if v.asks do return gen_ruled(e, to.info, made, to, ctype(to))
		return made
	}
	if !v.asks && into != "" && changes_one_of_its_fields(v) do return gen_with_in_place(e, v, into, t, ct)
	base := gen_expr(v.base)
	take(base)
	name := local_name("t")
	w("%s %s = %s;", ct.name, name, base)
	pend(name, ct)

	values := make([dynamic]string, context.temp_allocator)
	for field in v.fields {
		f, _ := find_field(t, field.name)
		append(&values, value_as(field.value, f.type))
	}

	clone := clone_fn(ct, t)
	w("if (!sl_is_unique(%s)) {{ %s c = %s(%s); sl_release(%s); %s = c; }}", name, ct.name, clone, name, name, name)
	for field, i in v.fields {
		f, _ := find_field(t, field.name)
		field_ct := ctype(f.type)
		place := field_place(name, t, field.name)
		if rel := release_of(field_ct, place); rel != "" do w("%s", rel)
		take(values[i])
		w("%s = %s;", place, values[i])
	}
	if v.asks do return gen_ruled(e, t.info, name, t, ct)
	if t.kind == .Named && !gf.in_decoder do gen_rule_check(e, t.info, name, ct)
	return name
}

@(private = "file")
gen_with_in_place :: proc(e: ^Expr, v: With_Expr, into: string, t: ^Type, ct: ^C_Type) -> string {
	field := v.fields[0]
	f, _ := find_field(t, field.name)
	field_ct := ctype(f.type)
	unique := local_name("u")
	w("bool %s = sl_is_unique(%s);", unique, into)
	g.reuse_field, g.reuse_when = field_place(into, t, field.name), unique
	value := value_as(field.value, f.type)
	take(value)
	name := local_name("t")
	clone := clone_fn(ct, t)
	w("%s %s = %s;", ct.name, name, into)
	w("if (%s) {{ %s = NULL; }} else {{ %s = %s(%s); }}", unique, into, name, clone, name)
	place := field_place(name, t, field.name)
	if rel := release_of(field_ct, place); rel != "" do w("%s", rel)
	w("%s = %s;", place, value)
	pend(name, ct)
	if t.kind == .Named && !gf.in_decoder do gen_rule_check(e, t.info, name, ct)
	return name
}

// `with` that gives a `T` another value is another type in C, so it's always a new object, sharing what isn't replaced with the old one.
@(private = "file")
gen_with_other_args :: proc(v: With_Expr, from, to: ^Type) -> string {
	base := gen_expr(v.base)
	values := make([]string, len(to.info.fields), context.temp_allocator)
	for field in v.fields {
		for f, i in to.info.fields {
			if f.name == field.name do values[i] = value_as(field.value, canon_in(f.type, to.info.params, to.args))
		}
	}
	ct := ctype(to)
	name := new_temp(ct, object_alloc(ct, tprintf("sl_alloc(sizeof(%s), %s)", strings.trim_suffix(ct.name, " *"), drop_of(ct))))
	for f, i in to.info.fields {
		if values[i] != "" {
			take(values[i])
			w("%s->%s = %s;", name, c_field(f.name), values[i])
			continue
		}
		place := field_place(base, from, f.name)
		w("%s->%s = %s;", name, c_field(f.name), place)
		if r := retain_of(field_ctype(from, f.type), place); r != "" do w("%s", r)
	}
	return name
}

@(private = "file")
clone_fn :: proc(ct: ^C_Type, t: ^Type) -> string {
	name := aprintf("clone_%d", ct.id)
	if ct.clone do return name
	ct.clone = true
	struct_name := strings.trim_suffix(ct.name, " *")
	sbprintf(&g.protos, "static %s %s(%s from);\n", ct.name, name, ct.name)
	b := strings.builder_make(context.temp_allocator)
	sbprintf(&b, "static %s %s(%s from) {{\n  %s out = %s;\n", ct.name, name, ct.name, ct.name, object_alloc(ct, tprintf("sl_alloc(sizeof(%s), %s)", struct_name, drop_of(ct))))
	// Past the header, as another thread can be changing the count of what's shared.
	body := tprintf("  memcpy((char *)out + sizeof(SlObj), (const char *)from + sizeof(SlObj), sizeof(%s) - sizeof(SlObj));\n", struct_name)
	strings.write_string(&b, ct.root ? tprintf("  size_t at = out->sl_root;\n%s  out->sl_root = at;\n", body) : body)
	base := t
	if base.kind == .Variant do base = parent_of(base)
	if base.info.kind == .Union {
		strings.write_string(&b, "  switch (out->tag) {\n")
		for _, i in base.info.variants {
			sbprintf(&b, "  case %d:\n", i)
			for slot in variant_slots(base, i) {
				if r := retain_of(slot.ct, tprintf("out->as.%s.%s", c_variant(base.info.variants[i].name), slot.name)); r != "" do sbprintf(&b, "    %s\n", r)
			}
			strings.write_string(&b, "    break;\n")
		}
		strings.write_string(&b, "  default: break;\n  }\n")
	} else {
		for f in base.info.fields {
			if r := retain_of(field_ctype(base, f.type), tprintf("out->%s", c_field(f.name))); r != "" do sbprintf(&b, "  %s\n", r)
		}
	}
	strings.write_string(&b, "  return out;\n}\n\n")
	// The ordinary walk can request a clone before lowering replaces its
	// caller. When it already starts at a cut, let the splitter follow it
	// from surviving C (including a later lab replacement bridge).
	start := strings.builder_len(g.funcs)
	strings.write_string(&g.funcs, strings.to_string(b))
	if made := lab_con_clone(&g, ct); made != nil {
		lab_con_cut(start, made.name, made)
	} else if g.lab_split_size > 0 && !g.no_text && (start == 0 || len(g.cuts) > 0 && g.cuts[len(g.cuts)-1].end == start) {
		append(&g.cuts, Cut{reached = {g.reached_from, len(g.reached)}, end = strings.builder_len(g.funcs),
		                    name = name, only_function = name})
	}
	return name
}

/*
Closures. Each lambda is a C function and a struct of what it captures. A generic function's lambda is one for each instance, and many lambdas are the same
anyway, as `() => {}` is. The linker can't keep one of each, as each one's address is taken. So in a build that keeps no names (`merge_closures`), the
struct is named for what it holds and the function for its C, and closures that are the same are one. Nothing goes by which function a closure has: two
closures are equal only if they're the same object, and the runtime finds a closure's drop by its header, never by its function. What's lost is a name in
a backtrace, and a stripped build has none. A build that keeps them names each closure after the function it's in, for a backtrace and a debugger.
*/
@(private = "file")
lambda_environment :: proc(e: ^Expr, id: string, res: Res_Lambda, capture_cts: []^C_Type, lab_entry: bool) -> (string, string) {
	if g.no_text {
		// Reachability can diagnose an unbounded type, and visits can
		// request the concrete layouts of fields. Keep both in order.
		for b, i in res.captures {
			value := mono(b.type)
			if reaches_anything(value) && !b.boxed do _ = visit_of(capture_cts[i], value, "", "")
		}
		return "", "drop"
	}
	// Merged, see "Closures": its struct is named for what's in it, so closures that hold the same things are one struct.
	env := aprintf("Env_%s", id)
	fields := strings.builder_make(context.temp_allocator)
	for ct, i in capture_cts do sbprintf(&fields, "  %s sl_c%d;\n", ct.name, i)
	if merge_closures {
		env = aprintf("Env_%d", stable_id(tprintf("env %s", strings.to_string(fields))))
	} else if lab_entry {
		// Share by exact field types. A leading zero keeps this private
		// id space apart from adapted functions' unpadded Env_<stable_id>
		// within the same reserved family of C names.
		env = aprintf("Env_0%d", stable_id_in(strings.to_string(fields), &g.lab_env_ids))
	}
	if env not_in g.closures_made {
		g.closures_made[env] = true
		sbprintf(&g.types, "typedef struct {{\n  SlClosure c;\n%s}} %s;\n", strings.to_string(fields), env)
	}
	if debug_lines {
		sbprintf(&g.debug_types, "'Env_%s':('env','',[", id)
		for b in res.captures do sbprintf(&g.debug_types, "'%s',", b.name)
		strings.write_string(&g.debug_types, "]),\n")
	}
	drop := strings.builder_make(context.temp_allocator)
	sbprintf(&drop, "\n  %s *x = (%s *)o;\n", env, env)
	for ct, i in capture_cts {
		if rel := release_of(ct, tprintf("x->sl_c%d", i)); rel != "" do sbprintf(&drop, "  %s\n", rel)
	}
	// A closure is only reached through a `fn`, so it can only be on a cycle through what it captured if that could lead to one too.
	trace := strings.builder_make(context.temp_allocator)
	slots := make([]Lab_Mem_Slot, len(capture_cts), context.temp_allocator)
	for b, i in res.captures {
		value := mono(b.type)
		slots[i] = {capture_cts[i], value, tprintf("sl_c%d", i), tprintf(" captures %s%s", b.boxed ? "var " : "", b.name), capture_cts[i].rc, .None}
		if !reaches_anything(value) do continue
		slots[i].visit = b.boxed ? .Object : lab_mem_slot_of(capture_cts[i], value, "", "").visit
		label := c_string(tprintf(" captures %s%s", b.boxed ? "var " : "", b.name))
		if b.boxed {
			sbprintf(&trace, "  visit((SlObj *)x->sl_c%d, %s);\n", i, label)
		} else if v := visit_of(capture_cts[i], value, tprintf("x->sl_c%d", i), label); v != "" {
			sbprintf(&trace, "  %s\n", v)
		}
	}
	shared := make([dynamic]Share_Field, context.temp_allocator)
	layout := strings.builder_make(context.temp_allocator)
	strings.write_string(&layout, "closure")
	for ct, i in capture_cts {
		append(&shared, Share_Field{ct, tprintf("x->sl_c%d", i), ""})
		sbprintf(&layout, ", %s", layout_place(ct))
	}
	env_drop := define_drop({
		own = tprintf("env_%s", id),
		plain_header = 24,
		plain_fields = capture_cts,
		struct_name = env,
		body = strings.to_string(drop),
		share = {struct_name = env, fields = shared[:], plain_header = 24}, // SlClosure
		trace = strings.to_string(trace),
		shape = {kind = .Fields, header = 24, slots = slots},
		label = position_string(c_string(tprintf("closure at %s:%d", path_at(gf.file, e.pos.offset), e.pos.line))),
		layout = strings.to_string(layout),
	})
	return env, env_drop
}

@(private = "file")
gen_lambda :: proc(e: ^Expr, v: Lambda) -> string {
	res := e.res.(Res_Lambda)
	t := canon(mono(e.type))
	reached_from := max(g.reached_from, len(g.reached) - 1) // `reach` leaves out one that's the same as the last
	at := next_id()
	id := aprintf("%s_%d", gf.fc.name, at) // named after the function it's in, and its place there
	ret_ct := ctype(t.ret)

	// What it captures: copies of immutable values, and for a `var` the box it lives in.
	capture_cts := make([]^C_Type, len(res.captures))
	for b, i in res.captures {
		value_ct := ctype(mono(b.type))
		capture_cts[i] = b.boxed ? box_ct(value_ct) : value_ct
	}
	lab_entry := lab_enabled && !g.no_text && !merge_closures && !test_cover && !debug_lines
	env, env_drop := lambda_environment(e, id, res, capture_cts, lab_entry)

	// What it takes, after its name. A merged one's name is only known once its C is.
	takes := strings.builder_make(context.temp_allocator)
	by_pointer := closure_takes_pointer(t.params)
	fn_name: string
	if !g.no_text {
		strings.write_string(&takes, "(SlClosure *self")
		for p, i in t.params do sbprintf(&takes, by_pointer[i] ? ", const %s *sl_p%d" : ", %s sl_a%d", declared_ctype(p), i)
		strings.write_string(&takes, ")")
		fn_name = aprintf("lambda_%s", id)
		if !merge_closures && !lab_entry do sbprintf(&g.protos, "static %s %s%s;\n", ret_ct.name, fn_name, strings.to_string(takes))
	}

	// The function itself, in its own context.
	outer := gf.fc
	ctx := Fn_Ctx {
		from   = outer.from,
		to     = outer.to,
		ret    = t.ret,
		parent = outer,
		name   = id,
		debug  = outer.debug,
		shown  = outer.shown != "" ? tprintf("closure in %s", strings.trim_prefix(outer.shown, "closure in ")) : "",
		since_part = outer.since_part,
	}
	scratch := g.lambda_scratch
	if scratch == nil {
		scratch = new(Fn_Ctx)
		scratch.b = strings.builder_make()
	} else {
		g.lambda_scratch = scratch.parent
	}
	borrow_walk(&ctx, scratch)
	ctx.b = scratch.b
	strings.builder_reset(&ctx.b)
	gf.fc = &ctx
	push_frame()
	if !g.no_text {
		if !lab_entry || len(res.captures) != 0 do sbprintf(&ctx.b, "%s *env = (%s *)self;\n", env, env)
		for p, i in t.params {
			if by_pointer[i] do sbprintf(&ctx.b, "%s sl_a%d = *sl_p%d;\n", declared_ctype(p), i, i)
		}
	}
	for b, i in res.captures {
		ctx.names[b] = b.boxed ? aprintf("env->sl_c%d->v", i) : aprintf("env->sl_c%d", i)
	}
	before_fold := strings.builder_len(ctx.b)
	unasked_captures(&ctx, res.captures, v.body)
	prologue := strings.builder_len(ctx.b)
	for b, i in res.params do declare_owned(b, tprintf("sl_a%d", i))

	if block, is_block := v.body.v.(Block_Expr); is_block {
		discard := canon(t.ret).kind == .Void
		if discard {
			if lab_entry && len(block.block.stmts) != 0 {
				if stmt, ok := block.block.stmts[len(block.block.stmts)-1].v.(Expr_Stmt); ok do ctx.lab_tail = stmt.expr
			}
			emit_block(block.block)
			pop_frame()
			write_boundary("return 0;\n")
		} else {
			result := local_name("r")
			w("%s %s = %s;", ret_ct.name, result, ret_ct.zero)
			emit_block_value(block.block, result, t.ret)
			pop_frame()
			w("return %s;", result)
		}
	} else if canon(t.ret).kind == .Void {
		if lab_entry do ctx.lab_tail = v.body
		mark_line(v.body.pos)
		emit_discarded(v.body)
		flush_temps()
		pop_frame()
		write_boundary("return 0;\n")
	} else {
		mark_line(v.body.pos)
		value := value_as(v.body, t.ret)
		take(value)
		flush_temps()
		result := local_name("r")
		w("%s %s = %s;", ret_ct.name, result, value)
		pop_frame()
		w("return %s;", result)
	}
	write_it := !g.no_text
	lowered_as := "" // the IR function that C enters
	pending: Lab_Callback_Entry
	if lab_entry {
		g.lab_lambda_total += 1
		gap: Lab_Gap
		size := strings.builder_len(ctx.b)
		kept_key: u64
		if g.lab_keeping != nil {
			kept_key = lab_body_key(&ctx, lab_kept_source(g.lab_keeping, gf.file, e.pos, e.end), t.params, t.ret, reached_from)
			for b in res.captures do kept_key = lab_kept_word(kept_key, lab_kept_deep(g.lab_keeping, mono(b.type)) ~ (b.boxed ? 1 : 0))
			// Whether enough C has been written decides how it's entered: see `lab_callback_entry`.
			split := g.lab_split_size > 0 && (strings.builder_len(g.protos) + strings.builder_len(g.funcs)) / g.lab_split_size >= 2
			kept_key = lab_kept_word(kept_key, u64(prologue) << 2 | (v.on_stack ? 1 : 0) | (split ? 2 : 0))
		}
		entry, direct, reused := lab_reuse_lambda(&ctx, kept_key, prologue, &pending)
		if !reused {
			if g.lab_saving != nil do lab_save_begin(&g)
			callbacks := len(g.lab_callbacks)
			entry, direct = lab_lower_lambda(&g, e, v, res, t, by_pointer, prologue, fn_name, capture_cts, &pending, lab_gaps ? &gap : nil)
			if g.lab_saving != nil {
				callback, entered := pending, u8(pending.name != "" ? 1 : 0)
				if len(g.lab_callbacks) > callbacks do callback, entered = g.lab_callbacks[callbacks], 2
				lab_save_end(&g, kept_key, entry != "", direct || entry == "" ? "" : strings.to_string(ctx.b)[prologue:], entry, direct, callback, entered)
			}
		}
		if g.lab_keeping != nil do lab_keep_body(g.lab_keeping, fn_name, kept_key, entry, direct ? "direct" : "typed", tprintf("%v", pending), strings.to_string(ctx.b))
		if entry != "" {
			g.lab_lambda_bodies += 1
			if !direct do lowered_as = entry
			if direct {
				if entry != fn_name do g.lab_lambda_direct += 1
				fn_name, write_it = entry, false
			}
		} else if lab_gaps {
			if gap.pos.line == 0 do gap.pos = e.pos
			if gap.reason == "" do gap.reason = "fallthrough"
			append(&g.lab_fallbacks, Lab_Fallback{fn_name, path_at(gf.file, gap.pos.offset), int(gap.pos.line), size, aprintf("lambda %s", gap.reason), strings.clone(gap.detail)})
		}
		sbprintf(&g.protos, "%s %s %s%s;\n", write_it ? "static" : "extern", ret_ct.name, fn_name, strings.to_string(takes))
	}
	if merge_closures && !g.no_text {
		key := strings.builder_make(context.temp_allocator)
		sbprintf(&key, "lambda %s%s\x00", ret_ct.name, strings.to_string(takes))
		strings.write_string(&key, strings.to_string(ctx.b))
		fn_name = aprintf("lambda_%d", stable_id(strings.to_string(key)))
		write_it = fn_name not_in g.closures_made
		if write_it {
			g.closures_made[fn_name] = true
			sbprintf(&g.protos, "static %s %s%s;\n", ret_ct.name, fn_name, strings.to_string(takes))
		}
	}
	if write_it {
		start := strings.builder_len(g.funcs)
		write_function(tprintf("static %s %s%s", ret_ct.name, fn_name, strings.to_string(takes)), &ctx, e.pos)
		if pending.name != "" {
			append(&g.lab_pending_callbacks, Lab_Pending_Callback{pending, {start, strings.builder_len(g.funcs)}})
		}
		// A place to cut too, as nothing else is half written now, so a function with many closures doesn't make one file much bigger than the rest.
		cut := Cut{reached = {g.reached_from, len(g.reached)}, end = strings.builder_len(g.funcs), name = fn_name}
		indirect := false
		for p in by_pointer do indirect ||= p
		if lowered_as != "" && pending.name == "" && !indirect {
			body: ^Lab_Function
			#reverse for &fn in g.lab do if fn.name == lowered_as {
				body = &fn
				break
			}
			types := make([]^Type, len(res.captures), context.temp_allocator)
			for b, i in res.captures do types[i] = mono(b.type)
			cut.memory = lab_con_lambda(&g, fn_name, body, t, res.captures, capture_cts, ctx.names, types)
		} else if lab_entry && lowered_as == "" && pending.name == "" && !indirect && !test_cover {
			cut.memory = lab_con_idle(&g, fn_name, strings.to_string(ctx.b), t.params, ret_ct)
		}
		if cut.memory != nil {
			// C's text has the closure before it, and what that needed.
			if len(g.cuts) == 0 || g.cuts[len(g.cuts)-1].end < start do append(&g.cuts, Cut{reached = cut.reached, end = start, name = fn_name})
			cut.only_function, cut.kept = fn_name, true
		}
		append(&g.cuts, cut)
	}
	gf.fc = outer
	recycle_walk(&ctx, scratch)
	scratch.b, scratch.parent = ctx.b, g.lambda_scratch
	g.lambda_scratch = scratch
	if discard_temps() {
		_ = ctype(t)
		for b in res.captures do _ = local_place(outer, b)
		return "temp"
	}

	capture_place :: proc(ctx: ^Fn_Ctx, b: ^Binding) -> string {
		place := local_place(ctx, b)
		// Capture the box itself, including inside another closure.
		return b.boxed ? strings.trim_suffix(place, "->v") : place
	}
	// Only a guaranteed split links the optimized reference runtime. For
	// empty and scalar-only captures there's no retain to offset another call.
	compact, refs := false, false
	if lab_entry && !v.on_stack && g.lab_split_size > 0 && g.lab_ref_runtime != .Inline &&
	   (strings.builder_len(g.protos) + strings.builder_len(g.funcs)) / g.lab_split_size >= 2 {
		n := 0
		for ct in capture_cts do if ct.heap && ct.rc && ct.drop == "" do n += 1
		compact = n > 0
		refs = compact && n == len(capture_cts) && n <= 4
	}

	// Making the closure. One that can't outlive the call goes on the stack, immortal so nothing frees it, and releasing what it captured is left for later.
	// Merged, its name is from its place in the function alone, so that function's C is the same wherever it is.
	start := strings.builder_len(outer.b)
	name: string
	// The ordinary C fallback can also keep small, uncounted environments
	// locally. No drop or pending temporary is needed, even on failure.
	local_child := lab_entry && outer.lab_child == e && !v.on_stack && len(capture_cts) <= 8
	if local_child {
		for ct in capture_cts do if ct.rc || ct.drop != "" || ct.name != "bool" && !lab_slot_word(ct) do local_child = false
	}
	if local_child {
		name = local_name("t")
		sbprintf(&outer.b, "%s e%s = {{{{%s, (void *)%s}}", env, name, IMMORTAL_HEADER, fn_name)
		for b in res.captures do sbprintf(&outer.b, ", %s", capture_place(outer, b))
		w("}};\nSlClosure *%s = &e%s.c;", name, name)
	} else if v.on_stack {
		local := merge_closures ? aprintf("env_%d", at) : aprintf("env_%s", id)
		w("%s %s;", env, local)
		w("%s.c.h.rc = 1; %s.c.h.flags = SL_IMMORTAL; %s.c.h.size_class = 0; %s.c.h.drop = NULL;", local, local, local, local)
		stack_ct := new(C_Type)
		stack_ct^ = ctype(t)^
		stack_ct.drop = env_drop
		name = new_temp(stack_ct, tprintf("(%s)&%s", stack_ct.name, local))
	} else if compact {
		lab_env_helpers(&g)
		if refs {
			args := strings.builder_make(context.temp_allocator)
			for b in res.captures do sbprintf(&args, ", %s", capture_place(outer, b))
			name = new_temp(ctype(t), tprintf("fn_0_env%d(%s, (void *)%s%s)", len(capture_cts), env_drop, fn_name, strings.to_string(args)))
		} else {
			name = new_temp(ctype(t), tprintf("fn_0_env(sizeof(%s), %s, (void *)%s)", env, env_drop, fn_name))
		}
	} else {
		name = new_temp(ctype(t), tprintf("sl_alloc(sizeof(%s), %s)", env, env_drop))
	}
	if lab_enabled && !g.no_text && lab_closure_type(t) {
		// Record the physical layout here, where even a captured var has
		// already been replaced by its actual box pointer.
		closure := Lab_Closure{entry = fn_name, env = env, drop = env_drop, captures = len(capture_cts)}
		for ct, i in capture_cts {
			if i == len(closure.slots) do break
			switch ct.name {
			case "bool", "uint8_t", "int8_t":    closure.slots[i] = 1
			case "uint16_t", "int16_t":          closure.slots[i] = 2
			case "uint32_t", "int32_t", "float": closure.slots[i] = 4
			case: closure.slots[i] = lab_slot_word(ct) ? 8 : g.lab_word_unions[ct] ? 16 : 0
			}
		}
		outer.lab_lambdas[e] = closure
		outer.lab_lambdas_by_type[strings.clone(tprintf("%p|%s", e, lab_signature_key(t)))] = closure
	}
	if refs || local_child do return name
	if !compact do w("%s->fn = (void *)%s;", name, fn_name)
	for b, i in res.captures {
		place := capture_place(outer, b)
		if compact && capture_cts[i].heap && capture_cts[i].rc && capture_cts[i].drop == "" {
			w("((%s *)%s)->sl_c%d = lab_ref_get_obj(%s);", env, name, i, place)
			continue
		}
		w("((%s *)%s)->sl_c%d = %s;", env, name, i, place)
		if r := retain_of(capture_cts[i], place); r != "" do w("%s", r)
	}
	return name
}

// The check of sloppy.h's that `arithmetic` writes for `op` on whole numbers, or "" for one that can't panic, or a float's or a `Decimal`'s.
@(private = "file")
checked_arithmetic :: proc(op: Binary_Op, t: ^Type) -> string {
	n := held_number(t)
	if n.kind == .Prim && (is_float_prim(n.prim) || n.prim == .Decimal) do return ""
	#partial switch op {
	case .Add: return "SL_ADD"
	case .Sub: return "SL_SUB"
	case .Mul: return "SL_MUL"
	case .Div: return "SL_DIV"
	case .Rem: return "SL_REM"
	case .Shl: return "SL_SHL"
	case .Shr: return "SL_SHR"
	}
	return ""
}

@(private = "file")
gen_binary :: proc(e: ^Expr, v: Binary) -> string {
	switch v.op {
	case .And, .Or:
		left := gen_expr(v.left)
		result := local_name("t")
		w("bool %s = %s;", result, left)
		w("if (%s%s) {{", v.op == .And ? "" : "!", result)
		push_frame()
		right := gen_expr(v.right)
		w("%s = %s;", result, right)
		pop_frame()
		write_boundary("}\n")
		return result
	case .Coalesce:
		t := canon(mono(e.type))
		ct := ctype(t)
		left := borrow(v.left)
		left_type := canon(mono(v.left.type))
		result := local_name("t")
		w("%s %s = %s;", ct.name, result, ct.zero)
		w("if (%s.tag == 0) {{", left)
		// `a ?? b` where `b` might be empty too keeps `a` as it is, still optional.
		if type_key(t) == type_key(left_type) {
			w("%s = %s;", result, left)
		} else {
			w("%s = %s.as.%s.sl_p0;", result, left, left_type.info == result_info ? "v_f_Ok" : "v_f_Some")
		}
		if r := retain_of(ct, result); r != "" do w("%s", r)
		w("}} else {{")
		push_frame()
		emit_into(v.right, result, t)
		pop_frame()
		w("}}")
		pend(result, ct)
		return result
	case .Eq, .Ne, .Lt, .Gt, .Le, .Ge:
		return gen_comparison(e, v)
	case .Add, .Sub, .Mul, .Div, .Rem, .Add_Wrap, .Sub_Wrap, .Mul_Wrap, .Bit_And, .Bit_Or, .Bit_Xor, .Shl, .Shr:
		t := canon(mono(e.type))
		left, right: string
		own := 0
		if held := held_number(t); held.kind == .Prim && held.prim == .Decimal {
			// Only read, as a comparison's sides are, so a heap form isn't counted up and down again for it. A temporary, as `price * qty`
			// is in `total + price * qty`, is the operation's to let go, which only its cold path has to do.
			left = decimal_of(borrow(v.left), mono(v.left.type))
			// A `T: Arithmetic` made for one divides by a number written out of 2s and 5s, which the checker allows, by multiplying.
			if reciprocal, negative, exact := exact_divisor(v.right); v.op == .Div && exact {
				right = decimal_literal_c(reciprocal, negative)
			} else {
				right = decimal_of(borrow(v.right), mono(v.right.type))
			}
			if take_operand(left) do own |= 1
			if take_operand(right) do own |= 2
		} else {
			left = gen_expr(v.left)
			right = gen_expr(v.right)
		}
		name: string
		if checked := checked_arithmetic(v.op, t); checked != "" {
			name = checked_temp(ctype(t), checked, tprintf("%s, %s", left, right), where_text(e.pos))
		} else {
			name = new_temp(ctype(t), arithmetic(v.op, left, right, t, e.pos, own))
			n := held_number(t)
			// A `Decimal`'s can panic too, and its result is let go on the way out.
			if n.kind == .Prim && n.prim == .Decimal do emit_unwind_check()
		}
		// `Quantity(1) - Quantity(1)` breaks `Quantity`'s rule, which is a panic, as an overflow is.
		if t.kind == .Named do gen_rule_check(e, t.info, name, ctype(t))
		return name
	}
	return "0"
}

@(private = "file")
gen_comparison :: proc(e: ^Expr, v: Binary) -> string {
	result, _, _, _, _ := gen_comparison_sides(e, v)
	return result
}

// The answer, and what was compared, which stays readable until the end of the statement.
@(private = "file")
gen_comparison_sides :: proc(e: ^Expr, v: Binary) -> (answer, left, right: string, left_type, right_type: ^Type) {
	// Comparing two values only reads them, so neither needs owning. Variants compare as their union.
	left_type = canon(mono(v.left.type))
	right_type = canon(mono(v.right.type))
	left = borrow(v.left)
	right = borrow(v.right)
	ct := ctype(left_type)
	if ctype(right_type) != ct {
		// One side is wider, like an error set. Compare as the wider one.
		if f := conversion(right_type, left_type); f != "" {
			r := retain_of(ctype(right_type), right)
			if r != "" do w("%s", r)
			right = new_temp(ct, tprintf("%s(%s)", f, right))
			right_type = left_type
		}
	}
	symbol := ""
	#partial switch v.op {
	case .Eq: symbol = "=="
	case .Ne: symbol = "!="
	case .Lt: symbol = "<"
	case .Gt: symbol = ">"
	case .Le: symbol = "<="
	case .Ge: symbol = ">="
	}
	// Worked out here, not left as text for wherever it's used: `make().n > 0` borrows from a temporary that the end of a statement releases,
	// and a `return` or `let` is written after that release.
	result: string
	can_panic := false
	switch {
	case ct.type.kind == .Prim && ct.type.prim == .Decimal && (v.op == .Eq || v.op == .Ne || order_method(left_type) == nil):
		result = v.op == .Eq || v.op == .Ne ? tprintf("%ssl_dec_eq(%s, %s)", v.op == .Ne ? "!" : "", left, right) : tprintf("sl_dec_cmp(%s, %s) %s 0", left, right, symbol)
	case v.op == .Eq || v.op == .Ne:
		if ct.type.kind == .Prim && !is_string_ct(ct) {
			result = tprintf("%s %s %s", left, symbol, right)
		} else {
			need_eq(ct)
			result = tprintf("%seq_%d(%s, %s)", v.op == .Ne ? "!" : "", ct.id, left, right)
		}
	case is_string_ct(ct) && order_method(left_type) == nil:
		result = tprintf("sl_string_cmp(%s, %s) %s 0", left, right, symbol)
	case ct.type.kind != .Prim || order_method(left_type) != nil:
		result = tprintf("%s(%s, %s) %s 0", cmp_fn(left_type), left, right, symbol)
		can_panic = true
	case:
		result = tprintf("%s %s %s", left, symbol, right)
	}
	answer = new_temp(ctype(t_bool), result)
	if can_panic do emit_unwind_check()
	return
}

@(private = "file")
gen_unary :: proc(e: ^Expr, v: Unary) -> string {
	t := canon(mono(e.type))
	switch v.op {
	case .Not:
		value := gen_expr(v.value)
		result := aprintf("(!%s)", value)
		return result
	case .Bit_Not:
		return aprintf("((%s)~%s)", ctype(t).name, gen_expr(v.value))
	case .Neg:
		if lit, is_int := v.value.v.(Int_Lit); is_int do return checked_literal(e, int_literal(lit.text, t, true), t)
		n := held_number(t)
		// `-12.50` is a literal of its own, so it can go in a constant's data.
		if lit, is_float := v.value.v.(Float_Lit); is_float && n.kind == .Prim && n.prim == .Decimal do return checked_literal(e, decimal_literal_c(lit.text, true), t)
		if n.kind == .Prim && n.prim == .Decimal {
			// `sl_dec_neg` gives a value of its own, so what it negates is only read.
			name := new_temp(ctype(t), tprintf("sl_dec_neg(%s)", borrow(v.value)))
			if t.kind == .Named do gen_rule_check(e, t.info, name, ctype(t))
			return name
		}
		value := gen_expr(v.value)
		name: string
		if n.kind == .Prim && is_float_prim(n.prim) {
			// Written where it's used, so it can go in a constant's data.
			if t.kind != .Named || rule_of(t.info) == nil do return aprintf("(-%s)", value)
			name = new_temp(ctype(t), tprintf("(-%s)", value))
		} else {
			name = checked_temp(ctype(t), "SL_NEG", value, where_text(e.pos))
		}
		if t.kind == .Named do gen_rule_check(e, t.info, name, ctype(t))
		return name
	}
	return "0"
}

@(private = "file")
gen_try :: proc(e: ^Expr, v: Try_Expr) -> string {
	result_type := canon(mono(v.value.type))
	ct := ctype(result_type)
	value := gen_expr(v.value)
	take(value)
	name := local_name("t")
	w("%s %s = %s;", ct.name, name, value)
	w("if (%s.tag != 0) {{", name)
		if gf.fc.in_fixture {
		// Any error type, as a test's `try` takes any error: this says what went wrong, and fails the test that asked.
		err_ct := ctype(result_type.args[1])
		b := local_name("b")
		w("SlBuilder %s; sl_b_init(&%s);", b, b)
		w("%s", interpolate_call(result_type.args[1], tprintf("&%s", b), tprintf("%s.as.v_f_Err.sl_p0", name)))
		if rel := release_of(err_ct, tprintf("%s.as.v_f_Err.sl_p0", name)); rel != "" do w("%s", rel)
		out := local_name("t")
		w("%s %s = {{.tag = 1}};", ctype(canon(gf.fc.ret)).name, out)
		w("%s.as.v_f_Err.sl_p0 = sl_b_finish(&%s);", out, b)
		emit_unwind_all()
		w("return %s;", out)
	} else if gf.fc.in_test {
		err_ct := ctype(result_type.args[1])
		b := local_name("b")
		w("SlBuilder %s; sl_b_init(&%s);", b, b)
		w("%s", interpolate_call(result_type.args[1], tprintf("&%s", b), tprintf("%s.as.v_f_Err.sl_p0", name)))
		w("{{ SlString *s = sl_b_finish(&%s); %sfprintf(stderr, \"%%s: test failed with an error: %%.*s\\n\", %s, (int)s->len, s->bytes); sl_release(s); }}", b, c.fixtures_used ? "if (!sl_skip_reason) " : "", where_text(e.pos))
		if rel := release_of(err_ct, tprintf("%s.as.v_f_Err.sl_p0", name)); rel != "" do w("%s", rel)
		emit_unwind_all()
		w("return false;")
	} else {
		ret := canon(gf.fc.ret)
		ret_ct := ctype(ret)
		err_conv := conversion(result_type.args[1], ret.args[1])
		out := local_name("t")
		w("%s %s = {{.tag = 1}};", ret_ct.name, out)
		w("%s.as.v_f_Err.sl_p0 = %s(%s.as.v_f_Err.sl_p0);", out, err_conv, name)
		emit_unwind_all()
		w("return %s;", out)
	}
	w("}}")
	ok_ct := ctype(result_type.args[0])
	return new_temp(ok_ct, tprintf("%s.as.v_f_Ok.sl_p0", name))
}

@(private = "file")
emit_branch :: proc(e: ^Expr, result: string, type: ^Type) {
	if block, is_block := e.v.(Block_Expr); is_block {
		if result == "" {
			emit_block(block.block)
		} else {
			emit_block_value(block.block, result, type)
		}
		return
	}
	mark_line(e.pos)
	if result == "" {
		emit_discarded(e)
		flush_temps()
		return
	}
	emit_into(e, result, type)
	flush_temps()
}

// Each clause nests in the last, and a failing one falls out to the `else`, so when they all hold, the way out has to jump over it.
@(private = "file")
emit_if_clauses :: proc(v: If_Expr, result: string, type: ^Type) {
	id := next_id()
	w("{{")
	push_frame()
	outer := len(gf.fc.frames)
	for clause in if_clauses(v) {
		if clause.pattern == nil {
			w("if (%s) {{", gen_expr(clause.value))
			push_frame()
			continue
		}
		subject := canon(mono(clause.value.type))
		place := borrow(clause.value)
		w("if (%s) {{", pattern_test(clause.pattern, place, subject))
		push_frame()
		emit_pattern_bindings(clause.pattern, place, subject)
	}
	if result == "" {
		emit_block(v.then)
	} else {
		emit_block_value(v.then, result, type)
	}
	for i := len(gf.fc.frames) - 1; i >= outer; i -= 1 do emit_release_frame(&gf.fc.frames[i], i)
	w("goto if_%d;", id)
	discard_frame()
	w("}}")
	for _ in 1 ..< len(if_clauses(v)) {
		pop_frame()
		w("}}")
	}
	if v.otherwise != nil do emit_otherwise(v, "{", result, type)
	w("if_%d:;", id)
	pop_frame()
	w("}}")
}

@(private = "file")
emit_if :: proc(e: ^Expr, v: If_Expr, result: string, type: ^Type) {
	if len(if_clauses(v)) > 0 {
		emit_if_clauses(v, result, type)
		return
	}
	// A statement that branches on what a `T` is, as `if $isType<In, string>() { ... }`, is decided here, so only the branch taken is written. The other
	// costs nothing, not even the call.
	if v.let_name == "" && result == "" {
		if taken, known := known_condition(v.cond); known {
			if lab_enabled && !g.no_text do gf.fc.lab_taken[e] = taken
			if taken {
				w("{{")
				push_frame()
				emit_block(v.then)
				pop_frame()
				w("}}")
			} else if v.otherwise != nil {
				emit_otherwise(v, "{", result, type)
			}
			return
		}
	}
	// The map writers use both !$isType in a statement and $isType in a
	// value. Record the concrete branch for IR, keeping ordinary discovery.
	if lab_enabled && !g.no_text && v.let_name == "" && v.cond != nil {
		cond := v.cond
		unary, negated := cond.v.(Unary)
		if negated && unary.op == .Not do cond = unary.value
		if res, call := cond.res.(Res_Call); call && res.f != nil && res.f.name == "$isType" {
			if taken, known := known_condition(cond); known do gf.fc.lab_taken[e] = cond == v.cond ? taken : !taken
		}
	}
	// `if let x = p` on a parameter the function was made without, which is `None`: only what's done otherwise, and an `else if` as if
	// it were written where this is.
	if v.let_name != "" && reads_dropped(v.cond) {
		if lab_enabled && !g.no_text do gf.fc.lab_taken[e] = false
		if v.otherwise == nil do return
		if nested, is_if := v.otherwise.v.(If_Expr); is_if {
			emit_if(v.otherwise, nested, result, type)
		} else {
			emit_otherwise(v, "{", result, type)
		}
		return
	}
	write_boundary("{\n")
	push_frame()
	if v.let_name != "" {
		value := borrow(v.cond)
		w("if (%s.tag == 0) {{", value)
		push_frame()
		b := c.bindings[e]
		ct := ctype(mono(b.type))
		place := tprintf("%s.as.v_f_Some.sl_p0", value)
		if r := retain_of(ct, place); r != "" do w("%s", r)
		declare_owned(b, place)
	} else {
		cond := gen_expr(v.cond)
		w("if (%s) {{", cond)
		push_frame()
	}
	if result == "" {
		emit_block(v.then)
	} else {
		emit_block_value(v.then, result, type)
	}
	pop_frame()
	write_boundary("}\n")
	if v.otherwise != nil {
		emit_otherwise(v, "else {", result, type)
	}
	pop_frame()
	write_boundary("}\n")
}

@(private = "file")
emit_otherwise :: proc(v: If_Expr, open: string, result: string, type: ^Type) {
	if open == "else {" do write_boundary("else {\n")
	else do write_boundary("{\n")
	push_frame()
	if nested, is_if := v.otherwise.v.(If_Expr); is_if {
		emit_if(v.otherwise, nested, result, type)
	} else {
		emit_branch(v.otherwise, result, type)
	}
	pop_frame()
	write_boundary("}\n")
}

@(private = "file")
emit_match :: proc(e: ^Expr, v: Match_Expr, result: string, type: ^Type) {
	subject_type := canon(mono(v.subject.type))
	id := next_id()
	w("{{")
	push_frame()
	subject := borrow(v.subject)
	for arm, i in v.arms {
		if asks_for_no_type(arm.pattern, subject_type) {
			if lab_enabled && !g.no_text do gf.fc.lab_misses[arm.pattern] = true
			w("if (0) {{}}")
			continue
		}
		test := pattern_test(arm.pattern, subject, subject_type)
		if lab_enabled && !g.no_text && test == "0" do gf.fc.lab_misses[arm.pattern] = true
		w("if (%s) {{", test)
		push_frame()
		emit_pattern_bindings(arm.pattern, subject, subject_type)
		if arm.guard != nil {
			guard := gen_expr(arm.guard)
			name := local_name("t")
			w("bool %s = %s;", name, guard)
			flush_temps()
			w("if (%s) {{", name)
			emit_branch(arm.body, result, type)
			emit_release_frame(top_frame(), len(gf.fc.frames) - 1)
			frame_exit(id)
			w("}}")
			pop_frame()
		} else {
			emit_branch(arm.body, result, type)
			emit_release_frame(top_frame(), len(gf.fc.frames) - 1)
			discard_frame()
			frame_exit(id)
		}
		w("}}")
		_ = i
	}
	w("sl_panic(%s, \"no arm of this match applied\");", where_text(e.pos))
	emit_unwind_check()
	w("match_%d:;", id)
	pop_frame()
	w("}}")
}

@(private = "file")
frame_exit :: proc(id: int) {
	w("goto match_%d;", id)
}

@(private = "file")
Ctor_Access :: struct {
	cond:    string,
	base:    string, // the prefix before a field or payload's name
	fields:  []Field,
	payload: []^Type,
	owner:   ^Type,
	held:    bool, // a type of one value, whose one payload is `base` itself
}

// Which variant or record a constructor pattern means for this type, and how to test for it and reach inside.
@(private = "file")
ctor_access :: proc(v: Pat_Ctor, place: string, t: ^Type) -> (Ctor_Access, bool) {
	t := canon(t)
	if t.kind == .Variant do t = parent_of(t)
	name := v.parts[len(v.parts) - 1]
	#partial switch t.kind {
	case .Named:
		if v.info != nil && v.info != t.info do return {}, false
		if t.info.kind == .Record {
			if t.info.name != name do return {}, false
			return Ctor_Access{"1", aprintf("%s->", place), t.info.fields, nil, t, false}, true
		}
		if is_one_value(t) {
			if t.info.name != name do return {}, false
			payload := make([]^Type, 1)
			payload[0] = t.info.base
			return Ctor_Access{"1", place, nil, payload, t, true}, true
		}
		if t.info.kind != .Union do return {}, false
		by_value := is_by_value_union(t.info)
		arrow := by_value ? "." : "->"
		for variant, i in t.info.variants {
			if variant.name != name do continue
			cond := aprintf("%s%stag == %d", place, arrow, i)
			base := aprintf("%s%sas.%s.", place, arrow, c_variant(variant.name))
			return Ctor_Access{cond, base, variant.fields, variant.payload, t, false}, true
		}
	case .Set:
		for m, i in type_members(t) {
			inner, ok := ctor_access(v, tprintf("%s.as.sl_m%d", place, i), m)
			if ok {
				inner.cond = aprintf("(%s.tag == %d && %s)", place, i, inner.cond)
				return inner, true
			}
		}
	}
	return {}, false
}

@(private = "file")
payload_place :: proc(access: Ctor_Access, i: int) -> string {
	return access.held ? access.base : tprintf("%ssl_p%d", access.base, i)
}

@(private = "file")
pattern_test :: proc(p: ^Pattern, place: string, t: ^Type) -> string {
	t := canon(t)
	switch v in p.v {
	case Pat_Wild, Pat_Bind:
		return "1"
	case Pat_Lit:
		ct := ctype(t)
		if is_string_ct(ct) {
			return aprintf("sl_string_eq(%s, %s)", place, gen_expr(v.value))
		}
		// A constant can be anything that `==` compares, as `LIMITS =>` is.
		if ct.type.kind != .Prim || ct.type.prim == .Decimal {
			need_eq(ct)
			return aprintf("eq_%d(%s, %s)", ct.id, place, gen_expr(v.value))
		}
		return aprintf("%s == %s", place, gen_expr(v.value))
	case Pat_Typed:
		target := canon(mono(c.pattern_types[p]))
		if asking_for_interface(target, t) {
			if t.kind != .Set {
				if implements_here(t, target) do return "1"
				return could_be_both(t, target) ? tprintf("%s(%s.vt) != 0", held_as(t, target), place) : "0"
			}
			b := strings.builder_make(context.temp_allocator)
			strings.write_string(&b, "(0")
			for m, i in type_members(t) {
				if implements_here(m, target) do sbprintf(&b, " || %s.tag == %d", place, i)
				// The table first, so that with no type that says both C sees a constant, and has nothing of the arm.
				else if could_be_both(m, target) do sbprintf(&b, " || (%s(%s.as.sl_m%d.vt) != 0 && %s.tag == %d)", held_as(canon(m), target), place, i, place, i)
			}
			strings.write_byte(&b, ')')
			return strings.clone(strings.to_string(b))
		}
		if t.kind == .Set {
			if !has_member(t, target) do return "0"
			at := member_index(t, target)
			return aprintf("%s.tag == %d", place, at)
		}
		if target.kind == .Variant {
			owner := t.kind == .Variant ? parent_of(t) : t
			if type_key(owner) != type_key(parent_of(target)) do return "0"
			return aprintf("%s->tag == %d", place, target.variant)
		}
		return type_key(t) == type_key(target) ? "1" : "0"
	case Pat_Range:
		if t.kind == .Prim && t.prim == .Decimal do return aprintf("(sl_dec_cmp(%s, %s) >= 0 && sl_dec_cmp(%s, %s) <= 0)", place, gen_expr(v.from), place, gen_expr(v.to))
		return aprintf("(%s >= %s && %s <= %s)", place, gen_expr(v.from), place, gen_expr(v.to))
	case Pat_Alt:
		b := strings.builder_make(context.temp_allocator)
		strings.write_byte(&b, '(')
		for option, i in v.options {
			if i > 0 do strings.write_string(&b, " || ")
			strings.write_string(&b, pattern_test(option, place, t))
		}
		strings.write_byte(&b, ')')
		return strings.clone(strings.to_string(b))
	case Pat_Ctor:
		access, ok := ctor_access(v, place, t)
		reach_type(t)
		if !ok do return "0"
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, access.cond)
		for a, i in v.args {
			inner := canon_in(access.payload[i], access.owner.info.params, access.owner.args)
			sbprintf(&b, " && %s", pattern_test(a, payload_place(access, i), inner))
		}
		for f in v.fields {
			if f.pattern == nil do continue
			for declared in access.fields {
				if declared.name != f.name do continue
				inner := canon_in(declared.type, access.owner.info.params, access.owner.args)
				sbprintf(&b, " && %s", pattern_test(f.pattern, tprintf("%s%s", access.base, c_field(f.name)), inner))
			}
		}
		return strings.clone(strings.to_string(b))
	}
	return "0"
}

// Patterns copy what they bind, because the subject still owns its contents.
@(private = "file")
bind_copy :: proc(b: ^Binding, place: string) {
	ct := ctype(mono(b.type))
	if r := retain_of(ct, place); r != "" do w("%s", r)
	if filling_alt {
		w("%s = %s;", gf.fc.names[b], place)
	} else {
		declare_owned(b, place)
	}
}

// Set while the options of `A(x) | B(x)` fill in variables that have already been declared.
@(private = "file")
filling_alt: bool

@(private = "file")
emit_pattern_bindings :: proc(p: ^Pattern, place: string, t: ^Type) {
	t := canon(t)
	switch v in p.v {
	case Pat_Wild, Pat_Lit, Pat_Range:
	case Pat_Alt:
		if !pattern_binds(p) do return
		if !filling_alt {
			keys := make([dynamic]rawptr, context.temp_allocator)
			pattern_binding_keys(v.options[0], &keys)
			declared := make(map[^Binding]bool, context.temp_allocator)
			for key in keys {
				b := c.bindings[key]
				if b in declared do continue
				declared[b] = true
				declare_owned(b, zero_literal(ctype(mono(b.type))))
			}
		}
		saved := filling_alt
		filling_alt = true
		for option, i in v.options {
			w("%sif (%s) {{", i > 0 ? "else " : "", pattern_test(option, place, t))
			emit_pattern_bindings(option, place, t)
			w("}}")
		}
		filling_alt = saved
	case Pat_Bind:
		bind_copy(c.bindings[p], place)
	case Pat_Typed:
		target := canon(mono(c.pattern_types[p]))
		binding := c.bindings[p]
		// Save the actual lookup chosen here, including a dispatcher that
		// ends up with no cases. Its definition waits for all the tables.
		lab: Lab_Interface_Match
		if lab_enabled && !g.no_text && lab_interface(target) do lab.target = target
		switch {
		case asking_for_interface(target, t):
			// Each member that implements it gets there its own way. If none does, this arm's test is false, and it only has to compile.
			declare_owned(binding, zero_literal(ctype(target)))
			name := gf.fc.names[binding]
			if t.kind == .Set {
				for m, i in type_members(t) {
					if implements_here(m, target) {
						convert := conversion(m, target)
						w("if (%s.tag == %d) {{ %s }}", place, i, bind_as_interface(name, tprintf("%s.as.sl_m%d", place, i), m, target, convert))
						if lab.target != nil do append(&lab.cases, Lab_Interface_Case{i, convert, false})
					} else if could_be_both(m, target) {
						through := held_as(canon(m), target)
						w("if (%s.tag == %d) {{ %s }}", place, i, bind_held_as(name, tprintf("%s.as.sl_m%d", place, i), target, through))
						if lab.target != nil do append(&lab.cases, Lab_Interface_Case{i, through, true})
					}
				}
			} else if implements_here(t, target) {
				w("%s", bind_as_interface(name, place, t, target, conversion(t, target)))
			} else if could_be_both(t, target) {
				through := held_as(t, target)
				w("%s", bind_held_as(name, place, target, through))
				if lab.target != nil do append(&lab.cases, Lab_Interface_Case{-1, through, true})
			} else {
				lab.target = nil
			}
		case t.kind == .Set && has_member(t, target):
			bind_copy(binding, tprintf("%s.as.sl_m%d", place, member_index(t, target)))
		case t.kind == .Set:
			declare_owned(binding, zero_literal(ctype(target)))
		case target.kind == .Variant || type_key(t) == type_key(target):
			if target.kind == .Variant && type_key(t.kind == .Variant ? parent_of(t) : t) != type_key(parent_of(target)) {
				declare_owned(binding, zero_literal(ctype(target)))
			} else if binding.lent_item && !filling_alt {
				declare_lent(binding, place) // see `lend_typed_clause`
			} else {
				bind_copy(binding, place)
			}
		case:
			declare_owned(binding, zero_literal(ctype(target)))
		}
		if lab.target != nil do gf.fc.lab_matches[p] = lab
	case Pat_Ctor:
		access, ok := ctor_access(v, place, t)
		reach_type(t)
		if !ok do return
		for a, i in v.args {
			inner := canon_in(access.payload[i], access.owner.info.params, access.owner.args)
			emit_pattern_bindings(a, payload_place(access, i), inner)
		}
		for &f in v.fields {
			field_place_text := tprintf("%s%s", access.base, c_field(f.name))
			if f.pattern == nil {
				bind_copy(c.bindings[&f], field_place_text)
				continue
			}
			for declared in access.fields {
				if declared.name != f.name do continue
				inner := canon_in(declared.type, access.owner.info.params, access.owner.args)
				emit_pattern_bindings(f.pattern, field_place_text, inner)
			}
		}
	}
}


// What `lends_in_place` said could be read in place, given to a callee that keeps it (a bound's method can): it gets a reference of its own.
@(private = "file")
lend_owned :: proc(e: ^Expr, want: ^Type, owned: bool, after: ^[dynamic]Local) -> string {
	value := lend_in_place(e, want, after)
	if !owned || conversion(mono(e.type), want) != "" do return value // a conversion made a copy already
	return new_owned_copy(ctype(want), value)
}

// Reads what `lends_in_place` said could be read in place. If this was the local's last use, it's released after the call.
@(private = "file")
lend_in_place :: proc(e: ^Expr, want: ^Type, after: ^[dynamic]Local) -> string {
	place: string
	#partial switch v in e.v {
	case Ident:
		res := e.res.(Res_Local)
		t := mono(res.binding.type)
		ct := ctype(t)
		db := lab_enabled && !g.no_text && lab_movable_owner(t)
		if db do gf.fc.lab_db_lent[e] = true
		place = local_place(gf.fc, res.binding)
		// While an assert is noting what it's made of, the local stays where it is to the end of its block, so a failure can show it.
		if ct.rc && e.moves && !(res.binding in gf.fc.dropped) && !(gf.fc.parts != nil && len(gf.fc.frames) == gf.fc.parts_depth) {
			if lab_enabled && !g.no_text {
				gf.fc.lab_moves[e] = true
				if db do gf.fc.lab_db_moves[e] = true
			}
			append(after, Local{place, ct})
		}
	case Field_Expr:
		place = field_place(borrow(v.base), canon(mono(v.base.type)), v.name)
	case Index_Expr:
		length, items := list_parts(v.base, borrow(v.base))
		index := local_name("i")
		w("int64_t %s = %s;", index, gen_expr(v.index))
		if !loop_in_range(v.base, v.index) do emit_index_check(length, index, e.pos)
		place = tprintf("%s[%s]", items, index)
	}
	if gf.fc.parts != nil do note_part(e, place, true)
	from := mono(e.type)
	if conversion(from, want) != "" do return convert(new_owned_copy(ctype(from), place), from, want)
	return place
}

@(private = "file")
release_last_loan :: proc(a: Local) {
	w("{{ %s old = %s; %s = %s; %s }}", a.ct.name, a.name, a.name, zero_literal(a.ct), release_of(a.ct, "old"))
}

// An unnamed union is whichever member it holds, with nothing on the wire to say so, so reading one goes by what's there: `$unionKind` looks, and each member takes what it can be read from.
// The checker has made sure that's only one of them.
@(private = "file")
marshal_union :: proc(t: ^Type, choice: ^Builtin_Choice) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "  switch (sl_a0.tag) {\n")
	arms := make([dynamic]Builtin_Arm)
	for m, i in type_members(t) {
		append(&arms, Builtin_Arm{i, i, marshal_target_of(m, "$marshal"), ""})
		sbprintf(&b, "  case %d: return %s(sl_a0.as.sl_m%d);\n", i, arms[i].target.name, i)
	}
	choice.arms = arms[:]
	strings.write_string(&b, "  }\n  __builtin_unreachable();\n")
	return strings.clone(strings.to_string(b))
}

@(private = "file")
unmarshal_union :: proc(inst: ^Instance, t: ^Type, choice: ^Builtin_Choice) -> string {
	b := strings.builder_make(context.temp_allocator)
	wire_ct, decoding_ct := ctype(inst.params[0]), ctype(inst.params[1])
	takes: bit_set[Wire_Kind]
	seen := make(map[^Named_Info]bool, context.temp_allocator)
	for m in type_members(t) do takes += wire_kinds(m, &seen)
	choice.asks, choice.takes = instance(marshal_helper("$unionKind"), nil, nil).name, int(transmute(u8)takes)
	sbprintf(&b, "  %s\n  %s\n  switch (%s(sl_a0, sl_a1, %d)) {{\n", retain_of(wire_ct, "sl_a0"), retain_of(decoding_ct, "sl_a1"), choice.asks, choice.takes)
	arms := make([dynamic]Builtin_Arm)
	for m in type_members(t) {
		kinds := wire_kinds(m, &seen)
		for kind in kinds do sbprintf(&b, "  case %d:\n", int(kind))
		member := marshal_target_of(m, "$unmarshal")
		convert := conversion(member.ret, inst.ret)
		for kind in kinds do append(&arms, Builtin_Arm{int(kind), -1, member, convert})
		sbprintf(&b, "    return %s(%s(sl_a0, sl_a1));\n", convert, member.name)
	}
	choice.arms = arms[:]
	sbprintf(&b, "  }}\n  %s\n  %s\n  return (%s)%s;\n", release_of(wire_ct, "sl_a0"), release_of(decoding_ct, "sl_a1"), ctype(inst.ret).name, "{.tag = 1}")
	return strings.clone(strings.to_string(b))
}

// A `List<string>` laid out once, as a constant one is, for a builtin that returns one.
@(private = "file")
constant_strings :: proc(inst: ^Instance, names: []string) -> string {
	ret_ct := ctype(inst.ret)
	items := strings.builder_make(context.temp_allocator)
	made := make([]Lab_Const, len(names))
	for name, i in names {
		literal := string_literal(name)
		made[i] = lab_const_leaf(literal)
		sbprintf(&items, "%s, ", literal)
	}
	item_ct := ctype(canon(inst.ret.args[0]))
	id := content_id("items", tprintf("%s[%d]%s", item_ct.name, len(names), strings.to_string(items)))
	sbprintf(&g.protos, "static %s items_%d[%d]%s;\n", item_ct.name, id, max(len(names), 1), len(names) > 0 ? tprintf(" = {{%s}}", strings.to_string(items)) : "")
	list := content_id("const", tprintf("%s {%d items_%d", ret_ct.name, len(names), id))
	sbprintf(&g.protos, "static %s const_%d = {{%s, .f_length = %d, .cap = %d, .items = items_%d}};\n", strings.trim_suffix(ret_ct.name, " *"), list, IMMORTAL_HEADER, len(names), len(names), id)
	held := aprintf("items_%d", id)
	lab_const_note(&g, {name = held, kind = .Items, ct = item_ct, items = made})
	lab_const_note(&g, {name = aprintf("const_%d", list), kind = .List, ct = ret_ct, count = len(names), value = {name = held}})
	return aprintf("  return (&const_%d);\n", list)
}

// What a function of no parameters returns, laid out as constant data, where its body is only `return` of literal data that's been checked: or "".
@(private = "file")
returned_data :: proc(f: ^Fn_Info) -> string {
	if f.decl == nil || f.decl.body == nil || len(f.decl.body.stmts) != 1 || len(f.decl.args) != 0 || f.state != .Done do return ""
	r, is_return := f.decl.body.stmts[0].v.(Return_Stmt)
	if !is_return || r.value == nil || r.value.type == nil || !is_literal_data(r.value) || !resolved_data(r.value) do return ""
	// Its text is written where it's used, as nothing in it is made at run time, so it needs no function of its own to be in.
	if laid, ok := g.laid_out[f]; ok do return laid
	fc: Fn_Ctx
	saved := gf.fc
	if gf.fc == nil do gf.fc = &fc
	defer gf.fc = saved
	laid := constant_data(r.value, r.value.type)
	g.laid_out[f] = laid
	return laid
}

// What `$mark<Tag, T>()` and `$marked<Tag, T>()` are known by: their two types.
@(private = "file")
mark_key :: proc(inst: ^Instance) -> string {return marked_key(inst.to)}

// An explicit batch, not a rewrite of successive pushes: if any byte doesn't fit, none are written.
// Check the space by subtraction, then take the address only after reserve may have moved it.
@(private = "file")
push_bytes_body :: proc(n: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 1 ..= n {
		sbprintf(&b, "  if ((uint64_t)sl_a%d > 255) {{ sl_byte_unfit(sl_where, sl_a%d);%s return 0; }}\n", i, i, never_back())
	}
	sbprintf(&b, "  if (*sl_mutbytes_room(sl_a0) - sl_a0->len < %d && !sl_mutbytes_reserve(sl_a0, %d)) return 0;\n", n, n)
	strings.write_string(&b, "  unsigned char *start = (unsigned char *)sl_a0->bytes + sl_a0->len;\n")
	for i in 0 ..< n do sbprintf(&b, "  start[%d] = (unsigned char)sl_a%d;\n", i, i + 1)
	sbprintf(&b, "  sl_a0->len += %d;\n  return 0;\n", n)
	return strings.to_string(b)
}

// C bodies for what the prelude declares without one. Every parameter is owned, so each releases what it doesn't keep.
@(private = "file")
builtin_body :: proc(inst: ^Instance, choice: ^Builtin_Choice) -> (string, bool) {
	f := inst.f
	owner := f.owner != nil ? f.owner.name : ""
	key := tprintf("%s.%s", owner, f.name)
	ret_ct := ctype(inst.ret)
	r := ret_ct.name

	// A value held as an interface that says `: Marshal`, written by what its table holds for the type that's there: see `wire_thunk`.
	if f.owner != nil && f.owner.kind == .Interface && f.decl.is_generated && is_wire_method(f.name) {
		index := 0
		for name, i in sorted_methods(f.owner) do if name == f.name do index = i
		b := strings.builder_make(context.temp_allocator)
		sbprintf(&b, "((%s (*)(SlObj *", r)
		for p in inst.params[1:] do sbprintf(&b, ", %s", ctype(p).name)
		sbprintf(&b, "))sl_a0.vt[%d])(sl_a0.self", index)
		for _, i in inst.params[1:] do sbprintf(&b, ", sl_a%d", i + 1)
		strings.write_string(&b, ")")
		return aprintf("  %s%s;\n", r == "void" ? "" : "return ", strings.to_string(b)), true
	}

	switch key {
	case ".$as":
		// Only a `TaskLocal`'s frames hold one type as another, and then it takes a cast.
		if ctype(inst.to[0]) != ret_ct do return aprintf("  return (%s)sl_a0;\n", r), true
		return "  return sl_a0;\n", true
	case ".debug":
		if len(inst.params) > 1 do return debug_cut_body(inst), true
		shown := ctype(inst.to[0])
		if debug_both() {
			return debug_checked_body(inst, interpolate_call(inst.to[0], "&b", "sl_a0", inside = true)), true
		}
		release := release_of(shown, "sl_a0")
		return aprintf("  SlBuilder b;\n  sl_b_init(&b);\n  %s\n%s  return sl_b_finish(&b);\n", interpolate_call(inst.to[0], "&b", "sl_a0", inside = true), release != "" ? tprintf("  %s\n", release) : ""), true
	case ".$isVoid", ".$isType":
		choice.truth = f.name == "$isVoid" ? inst.to[0].kind == .Void : types_equal(canon(inst.to[0]), canon(inst.to[1]))
		return choice.truth ? "  return 1;\n" : "  return 0;\n", true
	case ".$asSame":
		if types_equal(canon(inst.to[0]), canon(inst.to[1])) do return "  return sl_a0;\n", true
		return aprintf("  sl_panic(\"__asSame\", \"`%s` isn't `%s`\");\n", type_name(inst.to[0]), type_name(inst.to[1])), true
	case ".$wireOf":
		choice.forward = wire_target(inst)
		return aprintf("  return %s(sl_a0);\n", choice.forward.name), true
	case ".$locals":
		// One slot, per task if there are tasks. Without them it's here, so a program that uses this and no tasks doesn't link the scheduler.
		if !g.tasks && !g.locals_declared {
			g.locals_declared = true
			strings.write_string(&g.protos, "static SlObj *sl_locals;\n")
			lab_const_note(&g, {name = "sl_locals", kind = .Let, ct = &lab_con_pointer})
		}
		return aprintf("  SlObj *held = %s;\n  %s r = {{.tag = held ? 0 : 1}};\n  if (held) {{\n    sl_retain(held);\n    r.as.v_f_Some.sl_p0 = (void *)held;\n  }}\n  return r;\n", g.tasks ? "sl_task_locals()" : "sl_locals", r), true
	case ".$setLocals":
		if !g.tasks && !g.locals_declared {
			g.locals_declared = true
			strings.write_string(&g.protos, "static SlObj *sl_locals;\n")
			lab_const_note(&g, {name = "sl_locals", kind = .Let, ct = &lab_con_pointer})
		}
		if g.tasks && !g.locals_declared {
			g.locals_declared = true
			frames_for_core()
		}
		offered := g.tasks && g.lab_split_size > 0 ? "sl_offer_frames_for_core(frames_for_core);\n  " : "" // instead of as the program starts, which only C can say
		return aprintf("  SlObj *next = sl_a0.tag == 0 ? (SlObj *)sl_a0.as.v_f_Some.sl_p0 : NULL;\n  %s%s\n  return 0;\n", offered, g.tasks ? "sl_task_set_locals(next);" : "SlObj *was = sl_locals;\n  sl_locals = next;\n  sl_release(was);"), true
	case ".$shownDepth":
		// The task's own, as a type's `marshal` can wait while another task writes JSON. Without tasks there's only one, in a slot here.
		if g.tasks do return "  return sl_task_shown(sl_a0);\n", true
		if !g.shown_declared {
			g.shown_declared = true
			strings.write_string(&g.protos, "static int64_t sl_shown_depth;\n")
			lab_const_note(&g, {name = "sl_shown_depth", kind = .Let, ct = ctype(t_int)})
		}
		return "  sl_shown_depth += sl_a0;\n  return sl_shown_depth;\n", true
	case ".$absent", ".$isAbsent":
		// A `Null` of the tree at an address of its own, which `$isAbsent` tells from the `Null` by. `Null` is `Value`'s first variant.
		if !g.absent_declared {
			g.absent_declared = true
			tree := f.name == "$absent" ? ret_ct : ctype(inst.params[0])
			sbprintf(&g.protos, "static %s sl_absent = {{%s, .tag = 0}};\n", strings.trim_suffix(tree.name, " *"), IMMORTAL_HEADER)
			lab_const_note(&g, {name = "sl_absent", kind = .Variant, ct = tree})
		}
		if f.name == "$absent" do return "  return &sl_absent;\n", true
		return "  return sl_a0 == &sl_absent;\n", true // it only reads it: see `builtin_lends`
	case ".$same":
		return "  bool same = sl_a0 == sl_a1;\n  sl_release(sl_a0);\n  sl_release(sl_a1);\n  return same;\n", true
	case ".$marshal":
		if t := canon(inst.to[0]); t.kind == .Set do return marshal_union(t, choice), true
		choice.forward = marshal_target(inst, "$marshal")
		return aprintf("  return %s(sl_a0);\n", choice.forward.name), true
	case ".$unmarshal":
		if t := canon(inst.to[0]); t.kind == .Set do return unmarshal_union(inst, t, choice), true
		choice.forward = marshal_target(inst, "$unmarshal")
		return aprintf("  return %s(sl_a0, sl_a1);\n", choice.forward.name), true
	case ".$readJson":
		if t := canon(inst.to[0]); t.kind == .Set {
			choice.forward = json_read_none(t)
			return aprintf("  return %s(sl_a0);\n", choice.forward.name), true
		}
		choice.forward = marshal_target(inst, "$readJson")
		return aprintf("  return %s(sl_a0);\n", choice.forward.name), true
	case ".$writeJson", ".$writeJsonSpelled":
		name := f.name
		if t := canon(inst.to[0]); t.kind == .Set {
			b := strings.builder_make(context.temp_allocator)
			strings.write_string(&b, "  switch (sl_a0.tag) {\n")
			arms := make([dynamic]Builtin_Arm)
			for m, i in type_members(t) {
				append(&arms, Builtin_Arm{i, i, marshal_target_of(m, name), ""})
				sbprintf(&b, "  case %d: return %s(sl_a0.as.sl_m%d, sl_a1);\n", i, arms[i].target.name, i)
			}
			choice.arms = arms[:]
			strings.write_string(&b, "  }\n  __builtin_unreachable();\n")
			return strings.clone(strings.to_string(b)), true
		}
		choice.forward = marshal_target(inst, name)
		return aprintf("  return %s(sl_a0, sl_a1);\n", choice.forward.name), true
	case ".$readJsonSpelled":
		if t := canon(inst.to[0]); t.kind == .Set {
			choice.forward = json_read_none(t)
			return aprintf("  return %s(sl_a0);\n", choice.forward.name), true
		}
		choice.forward = marshal_target(inst, "$readJsonSpelled")
		return aprintf("  return %s(sl_a0);\n", choice.forward.name), true
	case ".nameOf":
		return aprintf("  return %s;\n", string_literal(described_name(inst.to[0]))), true
	case ".nameOfValue":
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, "  SlString *out = NULL;\n")
		value_named(&b, inst.to[0], "sl_a0", "  ")
		if release := release_of(ctype(inst.to[0]), "sl_a0"); release != "" do sbprintf(&b, "  %s\n", release)
		strings.write_string(&b, "  return out;\n")
		return strings.clone(strings.to_string(b)), true
	case ".docOf":
		return aprintf("  return %s;\n", string_literal(type_doc(canon(inst.to[0])))), true
	case ".ruleOf", ".literalsOf":
		// What only a type's declaration says, made for it the first time it's asked: see `make_fact_methods`. A type with nothing to say gets the prelude's.
		t := canon(inst.to[0])
		answer := declaration_fact(t, f.name)
		answer_inst: ^Instance
		if answer.owner != nil do answer_inst = instance(answer, t.info.params, t.args)
		else do answer_inst = instance(answer, nil, nil)
		// What's returned is literal data, so it's laid out once, as a top-level `let` of it is, and asking makes and counts nothing.
		if laid := returned_data(answer); laid != "" do return aprintf("  return %s;\n", laid), true
		return aprintf("  return %s();\n", answer_inst.name), true
	case ".ownPackages":
		return constant_strings(inst, own_packages()), true
	case ".interfacesOf":
		// What its declaration says it implements, named as `nameOf` would name each, as a list laid out once.
		names := declared_interfaces(canon(inst.to[0]))
		// The same names are one list, however many types give them.
		same := strings.join(names[:], "\x00")
		if laid, ok := g.interfaces_laid_out[same]; ok do return laid, true
		laid := constant_strings(inst, names[:])
		g.interfaces_laid_out[strings.clone(same)] = laid
		return laid, true
	case ".$mark":
		// Its being in the program is all it does: made only when something reached calls it.
		key := strings.clone(mark_key(inst))
		g.marks[key] = true
		if key not_in marks_known do g.retry_known = true
		return "  return 0;\n", true
	case ".$marked":
		return aprintf("  return %s;\n", mark_key(inst) in marks_known ? "true" : "false"), true
	case ".$variantNames":
		t := canon(inst.to[0])
		names := make([dynamic]string, context.temp_allocator)
		if t.kind == .Named do for v in t.info.variants do append(&names, v.name)
		// A long list, as ISO 4217's currencies are, is said by its count and ends, as a client's error shouldn't be a page.
		if len(names) > 12 do return aprintf("  return %s;\n", string_literal(fmt.tprintf("%d names, from %s to %s", len(names), names[0], names[len(names) - 1]))), true
		return aprintf("  return %s;\n", string_literal(strings.join(names[:], ", ", context.temp_allocator))), true
	case ".$ruleCode", ".$ruleMessage":
		// What a reader says when a record breaks its rule, which only the declaration knows: its `else`.
		t := canon(inst.to[0])
		d := t.kind == .Named ? t.info.type_decl : nil
		text := ""
		if d != nil && d.rule != nil {
			if f.name == "$ruleCode" do text = d.rule_code != "" ? d.rule_code : "invalid"
			else do text = d.rule_message != "" ? d.rule_message : "this value isn't valid"
		}
		return aprintf("  return %s;\n", string_literal(text)), true
	case ".$anyRefused", ".$anySize", ".$anyDraw", ".$anyDrawAs", ".$anyLabel", ".$anyTelling", ".$anyTell", ".$anyGaveUp":
		g.any_used = true
		switch f.name {
		case "$anyRefused": return "  return sl_any_refused();\n", true
		case "$anySize": return "  return sl_any_size();\n", true
		case "$anyDraw": return "  return sl_any_draw(sl_a0);\n", true
		case "$anyDrawAs": return "  return sl_any_draw_as(sl_a0, sl_a1);\n", true
		case "$anyLabel": return "  return sl_any_label();\n", true
		case "$anyTelling": return "  return sl_any_telling();\n", true
		case "$anyGaveUp": return "  sl_any_gave_up();\n  return 0;\n", true
		}
		return "  sl_any_tell(sl_a0, sl_a1);\n  sl_release(sl_a1);\n  sl_release(sl_a0);\n  return 0;\n", true
	case ".$anyNearest":
		return aprintf("  return %d;\n", any_nearest(canon(inst.to[0]))), true
	case ".$ruleBound":
		// One answer for each field, by its position, and each of its bounds: a type with no rule has none, and gets what having none says.
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, "  switch (sl_a0 * 8 + sl_a1) {\n")
		for bounds, i in fields_bounds(canon(inst.to[0])) {
			for n, which in rule_bound_words(bounds) do if n != rule_bound_words(no_bounds())[which] do sbprintf(&b, "  case %d: return %s;\n", i * 8 + which, int64_text(n))
		}
		strings.write_string(&b, "  }\n  switch (sl_a1) {\n")
		for n, which in rule_bound_words(no_bounds()) do sbprintf(&b, "  case %d: return %s;\n", which, int64_text(n))
		strings.write_string(&b, "  }\n  return 0;\n")
		return strings.clone(strings.to_string(b)), true
	case ".$ruleWritten":
		return aprintf("  return %s;\n", string_literal(rule_written(canon(inst.to[0])))), true
	case ".$ruleReads":
		// And the fields the rule reads, as a list laid out once, as a constant one is.
		t := canon(inst.to[0])
		names: []string
		if t.kind == .Named && t.info.type_decl != nil && t.info.type_decl.rule != nil {
			if reads, simple := rule_reads(t.info.type_decl); simple do names = reads
		}
		return constant_strings(inst, names), true
	case ".print":
		return "  sl_print(sl_a0);\n  return 0;\n", true
	case "string.$asciiLower":
		return "  return sl_string_lower(sl_a0);\n", true
	case "string.$asciiUpper":
		return "  return sl_string_upper(sl_a0);\n", true
	case "string.$asciiTrim":
		return "  return sl_string_trim(sl_a0);\n", true
	case "string.$asciiTrimStart":
		return "  return sl_string_trim_ends(sl_a0, true, false);\n", true
	case "string.$asciiTrimEnd":
		return "  return sl_string_trim_ends(sl_a0, false, true);\n", true
	// Unicode's, which link sl_unicode.c. The public case and trim functions are written in Sloppy, and call these on their `ascii:` parameter.
	case "string.$unicodeLower", "string.$unicodeUpper", "string.caseFold", "string.$unicodeTrim", "string.$unicodeTrimStart", "string.$unicodeTrimEnd", "string.equalsIgnoringCase", "string.$normalize", "Char.$unicode", "Char.$unicodeCase", "Char.isWhitespace":
		g.needs_unicode = true
		switch f.name {
		case "$unicodeLower":
			return "  return sl_unicode_lower(sl_a0);\n", true
		case "$unicodeUpper":
			return "  return sl_unicode_upper(sl_a0);\n", true
		case "caseFold":
			return "  return sl_unicode_fold(sl_a0);\n", true
		case "$unicodeTrim", "$unicodeTrimStart", "$unicodeTrimEnd":
			return aprintf("  return sl_unicode_trim(sl_a0, %s, %s);\n", f.name == "$unicodeTrimEnd" ? "false" : "true", f.name == "$unicodeTrimStart" ? "false" : "true"), true
		case "equalsIgnoringCase":
			return "  return sl_unicode_equal_folded(sl_a0, sl_a1);\n", true
		case "$normalize":
			return "  return sl_unicode_normalize(sl_a0, sl_a1);\n", true
		case "$unicode":
			return "  return sl_unicode_props(sl_a0);\n", true
		case "$unicodeCase":
			return "  return sl_unicode_char_case(sl_a0, sl_a1);\n", true
		case:
			return "  return sl_unicode_white(sl_a0);\n", true
		}
	case "string.lastIndexOf":
		return aprintf("  int64_t at = sl_string_last_index_of(sl_a0, sl_a1);\n  %s r = {{.tag = at < 0 ? 1 : 0}};\n  if (at >= 0) r.as.v_f_Some.sl_p0 = at;\n  return r;\n", r), true
	case "float.floor":
		return "  return __builtin_floor(sl_a0);\n", true
	case "float.ceil":
		return "  return __builtin_ceil(sl_a0);\n", true
	case "float.round":
		return "  return __builtin_round(sl_a0);\n", true
	case "float.roundToInt":
		lo, hi := float_to_int_range(.Int)
		return aprintf("  return SL_FLOAT_TO_INT(int64_t, __builtin_round(sl_a0), %s, %s, \"int\", sl_where);\n", lo, hi), true
	case ".exit":
		return "  sl_exit(sl_a0);\n  return 0;\n", true
	case "stdout.write":
		return "  sl_stdout_write(sl_a0);\n  return 0;\n", true
	case "stdout.flush":
		return "  sl_stdout_flush();\n  return 0;\n", true
	case "stderr.write":
		return "  sl_stderr_write(sl_a0, false);\n  return 0;\n", true
	case "stderr.print":
		return "  sl_stderr_write(sl_a0, true);\n  return 0;\n", true
	case "stdin.readLine":
		return aprintf("  SlString *line = sl_stdin_line(%s);\n  %s r = {{.tag = line ? 0 : 1}};\n  if (line) r.as.v_f_Some.sl_p0 = line;\n  return r;\n", g.tasks ? "sl_stdin_read" : "NULL", r), true
	case "stdin.readFromC":
		return g.tasks ? "  sl_stdin_wait_hook = sl_stdin_wait;\n  sl_stdin_read_hook = sl_stdin_read;\n  return 0;\n" : "  return 0;\n", true
	case "stdin.readAll", "stdin.readBytes":
		return aprintf("  SlFileResult x = sl_stdin_all(%s, %s);\n  %s r = {{.tag = x.text ? 0 : 1}};\n  if (x.text) r.as.v_f_Ok.sl_p0 = x.text;\n  else r.as.v_f_Err.sl_p0 = x.error;\n  return r;\n", f.name == "readAll" ? "true" : "false", g.tasks ? "sl_stdin_read" : "NULL", r), true
	case "fs.rename", "fs.remove", "fs.mkdir":
		call := f.name == "rename" ? "sl_fs_rename(sl_a0, sl_a1, %s)" : (f.name == "remove" ? "sl_fs_remove(sl_a0, %s)" : "sl_fs_mkdir(sl_a0, %s)")
		return aprintf("  SlString *e = %s;\n  %s r = {{.tag = e ? 1 : 0}};\n  if (e) r.as.v_f_Err.sl_p0 = e;\n  return r;\n", tprintf(call, fs_runner()), r), true
	case "fs.mtime", "fs.size":
		return aprintf("  int64_t at = 0;\n  SlString *e = sl_fs_%s(sl_a0, &at, %s);\n  %s r = {{.tag = e ? 1 : 0}};\n  if (e) r.as.v_f_Err.sl_p0 = e;\n  else r.as.v_f_Ok.sl_p0 = at;\n  return r;\n", f.name, fs_runner(), r), true
	case "fs.sync":
		return aprintf("  SlString *e = sl_fs_sync(sl_a0, %s);\n  %s r = {{.tag = e ? 1 : 0}};\n  if (e) r.as.v_f_Err.sl_p0 = e;\n  return r;\n", fs_runner(), r), true
	case "fs.$run":
		// Between two steps a task yields, and a cancelled one stops, as at any other wait. Not where yielding is a panic: there C holds everything up as it always has.
		job := release_of(ctype(inst.params[0]), "sl_a0")
		if g.tasks do return aprintf("  if (sl_fs_job_begun(sl_a0->handle) && !sl_task_held()) {{\n    sl_yield();\n    if (sl_unwinding) {{\n      %s\n      return false;\n    }}\n  }}\n  bool more = sl_fs_job_run(sl_a0->handle, sl_blocking_fs);\n  %s\n  return more;\n", job, job), true
		return aprintf("  bool more = sl_fs_job_run(sl_a0->handle, NULL);\n  %s\n  return more;\n", job), true
	case "fs.readAt":
		return aprintf("  SlFileResult x = sl_read_range(sl_a0, sl_a1, sl_a2, %s);\n  %s r = {{.tag = x.text ? 0 : 1}};\n  if (x.text) r.as.v_f_Ok.sl_p0 = x.text;\n  else r.as.v_f_Err.sl_p0 = x.error;\n  return r;\n", fs_runner(), r), true
	case "Option.expect":
		// Copied first: in a program with tasks, showing an error can run a `toString` that lets another task call something else.
		return aprintf("  const char *at = sl_where;\n  if (sl_a0.tag == 0) {{\n    sl_release(sl_a1);\n    return sl_a0.as.v_f_Some.sl_p0;\n  }}\n  sl_panic_string(at, sl_a1);\n  return %s;\n", zero_literal(ret_ct)), true
	case "Result.expect":
		err := inst.params[0].args[1]
		giving_up := g.tasks ? tprintf("  if (sl_unwinding) {{\n    sl_b_free(&b);\n    %s\n    sl_release(sl_a1);\n    return %s;\n  }}\n", release_of(ctype(err), "sl_a0.as.v_f_Err.sl_p0"), zero_literal(ret_ct)) : ""
		return aprintf("  const char *at = sl_where;\n  if (sl_a0.tag == 0) {{\n    sl_release(sl_a1);\n    return sl_a0.as.v_f_Ok.sl_p0;\n  }}\n  SlBuilder b;\n  sl_b_init(&b);\n  sl_b_string(&b, sl_a1);\n  sl_b_text(&b, \": \");\n  %s\n%s  %s\n  sl_release(sl_a1);\n  sl_panic_string(at, sl_b_finish(&b));\n  return %s;\n", interpolate_call(err, "&b", "sl_a0.as.v_f_Err.sl_p0"), giving_up, release_of(ctype(err), "sl_a0.as.v_f_Err.sl_p0"), zero_literal(ret_ct)), true
	case "string.contains":
		return "  return sl_string_contains(sl_a0, sl_a1);\n", true
	case "string.startsWith":
		return "  return sl_string_starts_with(sl_a0, sl_a1);\n", true
	case "string.endsWith":
		return "  return sl_string_ends_with(sl_a0, sl_a1);\n", true
	case "string.replace":
		return "  return sl_string_replace(sl_a0, sl_a1, sl_a2);\n", true
	case "string.slice":
		return "  return sl_string_slice(sl_a0, sl_a1, sl_a2.tag == 0 ? sl_a2.as.v_f_Some.sl_p0 : INT64_MAX);\n", true
	case "float.fixed":
		return "  return sl_float_fixed(sl_a0, sl_a1);\n", true
	case "Decimal.$read":
		return aprintf("  SlDecimal d = {{0, 0}};\n  const char *why = sl_dec_read(&d, sl_a0->bytes, sl_a0->len, sl_a1);\n  %s r = {{.tag = why ? 1 : 0}};\n  if (why) r.as.v_f_Err.sl_p0 = sl_string_copy(why, (int64_t)strlen(why));\n  else r.as.v_f_Ok.sl_p0 = d;\n  return r;\n", r), true
	case "Decimal.fromFloat":
		return aprintf("  %s r = {{.tag = 1}};\n  if (isfinite(sl_a0)) {{\n    SlDecimal d = {{0, 0}};\n    const char *why = sl_dec_from_double(&d, sl_a0);\n    if (why) sl_panic(sl_where, why);\n    r.tag = 0;\n    r.as.v_f_Some.sl_p0 = d;\n  }}\n  return r;\n", r), true
	case "Decimal.round", "Decimal.movePoint", "Decimal.divide":
		call := f.name == "round" ? "sl_dec_round(&r, sl_a0, sl_a1, sl_a2->tag)" : f.name == "movePoint" ? "sl_dec_move_point(&r, sl_a0, sl_a1)" : ""
		if f.name == "divide" {
			// `by` is a `Decimal | int`, and an `int` is made one, which is exact.
			by := canon(inst.params[1])
			whole, exact := "0", "0"
			for m, i in type_members(by) {
				if is_decimal(m) do exact = tprintf("sl_a1.as.sl_m%d", i)
				else do whole = tprintf("sl_a1.as.sl_m%d", i)
			}
			for m, i in type_members(by) do if is_decimal(m) do call = tprintf("sl_dec_divide(&r, sl_a0, sl_a1.tag == %d ? %s : sl_dec_from_int(%s), sl_a2, sl_a3->tag)", i, exact, whole)
		}
		return aprintf("  SlDecimal r = {{0, 0}};\n  const char *why = %s;\n  if (why) sl_panic(sl_where, why);\n  return r;\n", call), true
	case "Decimal.normalized":
		return "  return sl_dec_normalized(sl_a0);\n", true
	case "Decimal.abs":
		return "  return sl_dec_abs(sl_a0);\n", true
	case "float.bits":
		return "  int64_t bits;\n  memcpy(&bits, &sl_a0, sizeof bits);\n  return bits;\n", true
	case "float.fromBits":
		return "  double v;\n  memcpy(&v, &sl_a0, sizeof v);\n  return v;\n", true
	case "float.bits32":
		return "  float narrow = (float)sl_a0;\n  uint32_t bits;\n  memcpy(&bits, &narrow, sizeof bits);\n  return (int64_t)bits;\n", true
	case "float.fromBits32":
		return "  if ((uint64_t)sl_a0 > 0xFFFFFFFFu) {\n    char why[96];\n    snprintf(why, sizeof why, \"%lld isn't the bits of a binary32, which go from 0 to 4294967295\", (long long)sl_a0);\n    sl_panic(sl_where, why);\n  }\n  uint32_t bits = (uint32_t)sl_a0;\n  float narrow;\n  memcpy(&narrow, &bits, sizeof narrow);\n  return (double)narrow;\n", true
	case ".$intRadix":
		return "  return sl_int_radix(sl_a0, sl_a1);\n", true
	case "string.byteAt":
		if !g.tasks do return "  if ((uint64_t)sl_a1 < (uint64_t)sl_a0->len) return (unsigned char)sl_a0->bytes[sl_a1];\n  sl_string_byte_at(sl_a0, sl_a1);\n  __builtin_unreachable();\n", true
		return "  if ((uint64_t)sl_a1 < (uint64_t)sl_a0->len) return (unsigned char)sl_a0->bytes[sl_a1];\n  return sl_string_byte_at(sl_a0, sl_a1);\n", true
	case "string.charAt":
		return "  if ((uint64_t)sl_a1 < (uint64_t)sl_a0->len && (unsigned char)sl_a0->bytes[sl_a1] < 0x80) return (unsigned char)sl_a0->bytes[sl_a1];\n  return sl_string_char_at(sl_a0, sl_a1);\n", true
	case "string.checkOffset":
		return "  if (sl_a1 != sl_a0->len) sl_string_char_at(sl_a0, sl_a1);\n  return 0;\n", true
	case "string.peek":
		return aprintf("  %s r = {{.tag = 1}};\n  if ((uint64_t)sl_a1 < (uint64_t)sl_a0->len && ((unsigned char)sl_a0->bytes[sl_a1] & 0xC0) != 0x80) {{\n    int64_t next;\n    r.tag = 0;\n    r.as.v_f_Some.sl_p0 = sl_char_at(sl_a0, sl_a1, &next);\n  }}\n  return r;\n", r), true
	case "Bytes.new":
		return "  SlString *out = sl_bytes_of(sl_a0->items, sl_a0->f_length);\n  sl_release(sl_a0);\n  return out;\n", true
	case "Bytes.at", "MutBytes.at":
		return aprintf("  if ((uint64_t)sl_a1 < (uint64_t)sl_a0->len) return (unsigned char)sl_a0->bytes[sl_a1];\n  sl_bytes_index_unfit(sl_where, sl_a1, sl_a0->len);%s\n  return 0;\n", never_back()), true
	case "Bytes.toMut":
		return "  return sl_mutbytes_of(sl_a0->bytes, sl_a0->len);\n", true
	case "Bytes.join": // each part's bytes, one after another, as `List<string>.join("")` does a string's
		return "  SlBuilder b;\n  sl_b_init(&b);\n  for (int64_t i = 0; i < sl_a0->f_length; i++) sl_b_string(&b, sl_a0->items[i]);\n  return sl_b_finish(&b);\n", true
	// A `MutBytes` is a string's object with how much room its bytes have in the word after it: see sl_mutbytes_of.
	case "MutBytes.empty":
		return "  return sl_mutbytes_of(NULL, 0);\n", true
	case "MutBytes.$withCapacity":
		return "  return sl_mutbytes_capacity(sl_a0);\n", true
	case "MutBytes.$push2", "MutBytes.$push4", "MutBytes.$push8":
		return push_bytes_body(len(f.params)), true // f.params excludes self
	case "MutBytes.zeroed":
		return "  return sl_mutbytes_zeroed(sl_a0);\n", true
	case "MutBytes.truncate":
		return "  sl_mutbytes_truncate(sl_a0, sl_a1);\n  return 0;\n", true
	case "MutBytes.push":
		return aprintf("  if ((uint64_t)sl_a1 > 255) {{\n    sl_byte_unfit(sl_where, sl_a1);%s\n    return 0;\n  }}\n  if (sl_a0->len == *sl_mutbytes_room(sl_a0) && !sl_mutbytes_reserve(sl_a0, 1)) return 0;\n  ((char *)sl_a0->bytes)[sl_a0->len++] = (char)sl_a1;\n  return 0;\n", never_back()), true
	case "MutBytes.pushAll":
		return "  if (!sl_mutbytes_reserve(sl_a0, sl_a1->len)) return 0;\n  if (sl_a1->len > 0) memcpy((char *)sl_a0->bytes + sl_a0->len, sl_a1->bytes, (size_t)sl_a1->len);\n  sl_a0->len += sl_a1->len;\n  return 0;\n", true
	case "MutBytes.set":
		return aprintf("  if ((uint64_t)sl_a1 >= (uint64_t)sl_a0->len) {{\n    sl_bytes_index_unfit(sl_where, sl_a1, sl_a0->len);%s\n    return 0;\n  }}\n  if ((uint64_t)sl_a2 > 255) {{\n    sl_byte_unfit(sl_where, sl_a2);%s\n    return 0;\n  }}\n  ((char *)sl_a0->bytes)[sl_a1] = (char)sl_a2;\n  return 0;\n", never_back(), never_back()), true
	case "MutBytes.slice":
		return "  return sl_bytes_slice(sl_a0, sl_a1, sl_a2.tag == 0 ? sl_a2.as.v_f_Some.sl_p0 : INT64_MAX);\n", true
	case "MutBytes.freeze":
		return "  return sl_mutbytes_freeze(sl_a0);\n", true
	case "Bytes.slice":
		return "  return sl_bytes_slice(sl_a0, sl_a1, sl_a2.tag == 0 ? sl_a2.as.v_f_Some.sl_p0 : INT64_MAX);\n", true
	case "Bytes.toText":
		return aprintf("  %s r = {{.tag = 1}};\n  if (sl_utf8_valid(sl_a0->bytes, sl_a0->len)) {{\n    r.tag = 0;\n    r.as.v_f_Some.sl_p0 = sl_a0;\n  }} else {{\n    sl_release(sl_a0);\n  }}\n  return r;\n", r), true
	case "Bytes.toTextLossy":
		return "  return sl_string_make_valid(sl_a0);\n", true
	case "Char.code":
		return "  return (int64_t)sl_a0;\n", true
	case "Char.fromCode":
		return aprintf("  %s r = {{.tag = 1}};\n  if (sl_a0 >= 0 && sl_a0 <= 0x10FFFF && (sl_a0 < 0xD800 || sl_a0 > 0xDFFF)) {{\n    r.tag = 0;\n    r.as.v_f_Some.sl_p0 = (uint32_t)sl_a0;\n  }}\n  return r;\n", r), true
	case "string.indexOf":
		return aprintf("  int64_t at = sl_string_index_of(sl_a0, sl_a1, sl_a2);\n  %s r = {{.tag = at < 0 ? 1 : 0}};\n  if (at >= 0) r.as.v_f_Some.sl_p0 = at;\n  return r;\n", r), true
	case "string.toInt", "string.toFloat":
		call := f.name == "toInt" ? "int64_t value = 0;\n  bool ok = sl_string_to_int(sl_a0, sl_a1, &value);" : "double value = 0;\n  bool ok = sl_string_to_float(sl_a0, &value);"
		return aprintf("  %s\n  %s r = {{.tag = ok ? 0 : 1}};\n  if (ok) r.as.v_f_Some.sl_p0 = value;\n  return r;\n", call, r), true
	case "string.words", "string.lines", "string.split":
		call: string
		switch f.name {
		case "words": call = "sl_string_split(sl_a0, false, "
		case "lines": call = "sl_string_split(sl_a0, true, "
		case "split": call = "sl_string_split_on(sl_a0, sl_a1, "
		}
		return aprintf("  sl_T%d *out = list_new_%d(8);\n  %s(SlStringList *)out);\n  return out;\n", ret_ct.id, ret_ct.id, call), true
	case "fs.list", "fs.$entries":
		list := ctype(canon(inst.ret.args[0]))
		return aprintf("  sl_T%d *out = list_new_%d(8);\n  SlString *e = sl_list_dir(sl_a0, %s, (SlStringList *)out, %s);\n  %s r = {{.tag = e ? 1 : 0}};\n  if (e) {{\n    sl_release(out);\n    r.as.v_f_Err.sl_p0 = e;\n  }} else {{\n    r.as.v_f_Ok.sl_p0 = out;\n  }}\n  return r;\n", list.id, list.id, key == "fs.$entries" ? "true" : "false", fs_runner(), r), true
	case "fs.exists":
		return aprintf("  return sl_path_exists(sl_a0, %s);\n", fs_runner()), true
	case "fs.isFile":
		return aprintf("  return sl_path_is_file(sl_a0, %s);\n", fs_runner()), true
	case "fs.isDir":
		return aprintf("  return sl_path_is_dir(sl_a0, %s);\n", fs_runner()), true
	case "fs.realPath":
		return aprintf("  SlString *e = NULL;\n  SlString *out = sl_fs_real_path(sl_a0, &e, %s);\n  %s r = {{.tag = e ? 1 : 0}};\n  if (e) r.as.v_f_Err.sl_p0 = e;\n  else r.as.v_f_Ok.sl_p0 = out;\n  return r;\n", fs_runner(), r), true
	case "env.get":
		return aprintf("  SlString *value = sl_env_get(sl_a0);\n  %s r = {{.tag = value ? 0 : 1}};\n  if (value) r.as.v_f_Some.sl_p0 = value;\n  return r;\n", r), true
	// Here and not in the runtime, so only a program that asks for every variable has this. It's the C library's, so it isn't hidden as what a
	// split build's files declare is.
	case "env.$name":
		return aprintf("  extern __attribute__((visibility(\"default\"))) char **environ;\n  %s r = {{.tag = 1}};\n  for (int64_t i = 0; sl_a0 >= 0 && environ && environ[i]; i++) {{\n    if (i < sl_a0) continue;\n    const char *equals = strchr(environ[i], '=');\n    r.tag = 0;\n    r.as.v_f_Some.sl_p0 = sl_string_copy(environ[i], equals ? (int64_t)(equals - environ[i]) : 0);\n    break;\n  }}\n  return r;\n", r), true
	case ".sleep":
		g.needs_tasks = true
		return "  sl_sleep_ns(sl_a0);\n  return 0;\n", true
	case ".yield":
		g.needs_tasks = true
		return "  sl_yield();\n  return 0;\n", true
	case ".$clockNanos":
		g.needs_tasks = true
		return "  return (int64_t)sl_now_ns();\n", true
	case "program.stopping":
		g.needs_tasks = true
		return "  return sl_program_stopping();\n", true
	case "program.$waitForStop":
		g.needs_tasks = true
		return "  return sl_program_wait_for_stop(sl_a0);\n", true
	case "program.$stopSignal":
		g.needs_tasks = true
		return "  return sl_program_stop_signal();\n", true
	case "program.stop":
		g.needs_tasks = true
		return "  sl_program_stop();\n  return 0;\n", true
	case ".$holdStill":
		g.needs_tasks = true
		return "  sl_hold_still(sl_a0);\n  return 0;\n", true
	case ".hashOf":
		key_ct := ctype(inst.params[0])
		need_hash(key_ct)
		return aprintf("  int64_t h = (int64_t)(hash_%d(sl_a0) & 0x7fffffffffffffffULL);\n  %s\n  return h;\n", key_ct.id, release_of(key_ct, "sl_a0")), true
	case ".$isShared":
		return "  bool shared = (((SlObj *)sl_a0)->flags & SL_SHARED) != 0;\n  sl_release(sl_a0);\n  return shared;\n", true
	case ".$markShared":
		// Only a program that sends something to another core can have anything shared. The runtime sets this pointer when it does, so a program that
		// doesn't never calls it, and doesn't link the code it points to.
		return "  void (*share)(SlObj *) = __atomic_load_n(&sl_share_loudly, __ATOMIC_RELAXED);\n  if (share) share(&sl_a0->h);\n  sl_release(sl_a0);\n  return 0;\n", true
	case ".$atomRead":
		return "  if (SL_UNLIKELY(((SlObj *)sl_a0)->flags & SL_SHARED)) sl_atom_value_lock(sl_a0);\n  sl_release(sl_a0);\n  return 0;\n", true
	case ".$atomReadDone":
		return "  if (SL_UNLIKELY(((SlObj *)sl_a0)->flags & SL_SHARED)) sl_atom_value_unlock(sl_a0);\n  sl_release(sl_a0);\n  return 0;\n", true
	case ".$atomWriteBegin":
		return "  sl_atom_write_begin(sl_a0);\n  sl_release(sl_a0);\n  return 0;\n", true
	case ".$atomWriteEnd":
		return "  sl_atom_write_end(sl_a0);\n  sl_release(sl_a0);\n  return 0;\n", true
	case ".$atomMakeLeaf":
		return "  sl_atom_make_leaf(sl_a0);\n  sl_release(sl_a0);\n  return 0;\n", true
	case ".$parallelStart":
		g.needs_tasks = true
		g.needs_shares = true
		return aprintf("  %s running = sl_parallel_start(sl_a0, sl_a1, sl_a2);\n  sl_release(sl_a0);\n  return running;\n", r), true
	case ".$parallelWait":
		g.needs_tasks = true
		return "  sl_parallel_wait(sl_a0);\n  sl_release(sl_a0);\n  return 0;\n", true
	case ".$askedInABuild":
		return g.asked_in_a_build ? "  return true;\n" : "  return false;\n", true
	case ".$notOnOtherCore":
		g.needs_tasks = true
		return "  if (sl_worker_thread) sl_panic_string_soft(sl_where, sl_a0);\n  else sl_release(sl_a0);\n  return 0;\n", true
	case ".$parallelFor":
		g.needs_tasks = true
		g.needs_shares = true
		return "  sl_parallel_for(sl_a2, sl_a0, sl_a1);\n  sl_release(sl_a2);\n  return 0;\n", true
	case ".$panicHeld":
		g.needs_tasks = true
		return "  sl_panic_held(sl_a0);\n  return 0;\n", true
	// What a `Cancel` holds is the runtime's, behind an `$Erased`, so it's freed like anything else once nothing holds it.
	case ".$cancelNew":
		g.needs_tasks = true
		return aprintf("  return (%s)sl_cancel_new(sl_a0);\n", r), true
	case ".$cancelCancel":
		g.needs_tasks = true
		return "  sl_cancel_cancel((SlCancel *)sl_a0);\n  sl_release(sl_a0);\n  return 0;\n", true
	case ".$cancelState":
		g.needs_tasks = true
		return "  int64_t state = sl_cancel_state((SlCancel *)sl_a0);\n  sl_release(sl_a0);\n  return state;\n", true
	case ".$cancelRun":
		g.needs_tasks = true
		return "  int64_t why = sl_cancel_run((SlCancel *)sl_a0, sl_a1);\n  sl_release(sl_a1);\n  sl_release(sl_a0);\n  return why;\n", true
	case ".$cancelWatch":
		g.needs_tasks = true
		return "  sl_fd_watch_gone((int)sl_a1, (SlCancel *)sl_a0);\n  sl_release(sl_a0);\n  return 0;\n", true
	case ".$cancelUnwatch":
		g.needs_tasks = true
		return "  sl_fd_unwatch_gone((int)sl_a0);\n  return 0;\n", true
	case ".$cancelHeld":
		g.needs_tasks = true
		return "  return (int64_t)(intptr_t)sl_a0;\n", true
	case ".$cancelDue":
		g.needs_tasks = true
		return "  int64_t due = sl_cancel_due((SlCancel *)sl_a0);\n  sl_release(sl_a0);\n  return due;\n", true
	case ".$fixtureUse":
		g.needs_tasks = true
		return aprintf("  SlString *said = NULL;\n  int kind = sl_fixture_ask(sl_a0, &said);\n  sl_release(sl_a0);\n  %s r = {{.tag = kind ? 1 : 0}};\n  if (kind) r.as.v_f_Err.sl_p0 = said; else r.as.v_f_Ok.sl_p0 = said;\n  return r;\n", ret_ct.name), true
	case ".$fixtureHostGive":
		g.needs_tasks = true
		return aprintf("  sl_host_say(\"ok\", sl_a0->bytes, (size_t)sl_a0->len);\n  sl_host_wait();\n  sl_release(sl_a0);\n  %s r = {{.tag = 0}};\n  return r;\n", ret_ct.name), true
	case ".$fixtureHostSkip":
		g.needs_tasks = true
		return aprintf("  sl_host_skipped = true;\n  sl_host_say(\"skip\", sl_a0->bytes, (size_t)sl_a0->len);\n  %s r = {{.tag = 1}};\n  r.as.v_f_Err.sl_p0 = sl_a0;\n  return r;\n", ret_ct.name), true
	case ".catchPanic":
		g.needs_tasks = true
		value := ctype(inst.ret.args[0])
		return aprintf("  %s v = ((%s (*)(SlClosure *))sl_a0->fn)(sl_a0);\n  sl_release(sl_a0);\n  %s r = {{.tag = 0}};\n  if (sl_unwinding == SL_UNWIND_PANIC) {{\n    %s\n    r.tag = 1;\n    r.as.v_f_Err.sl_p0 = sl_take_panic();\n  }} else {{\n    r.as.v_f_Ok.sl_p0 = v;\n  }}\n  return r;\n", value.name, value.name, r, release_of(value, "v")), true
	case ".snapshot":
		return "  sl_snapshot_differs = !sl_snapshot(sl_a0, sl_a1);\n  sl_release(sl_a1);\n  sl_release(sl_a0);\n  return 0;\n", true
	case ".bench":
		// Once, as a test, unless the program is `sloppy test --bench`'s, where it's runtime/counters.c's loop. What a run gives is kept from being
		// optimised away, so a run that only works something out isn't measured as nothing.
		value := ctype(canon(inst.params[1]).ret)
		run := aprintf("%s v = ((%s (*)(SlClosure *))sl_a1->fn)(sl_a1);", value.name, value.name)
		release := release_of(value, "v")
		if !test_bench do return aprintf("  %s\n  %s\n  sl_release(sl_a1);\n  sl_release(sl_a0);\n  return 0;\n", run, release), true
		stop := g.tasks ? aprintf("\n    if (sl_unwinding) {{\n      %s\n      finished = false;\n      break;\n    }}", release) : ""
		return aprintf("  SlBench *b = sl_bench_start(sl_a0->bytes, sl_a0->len);\n  bool finished = true;\n  while (sl_bench_more(b)) {{\n    %s%s\n    sl_bench_keep(&v);\n    %s\n  }}\n  sl_bench_end(b, finished);\n  sl_release(sl_a1);\n  sl_release(sl_a0);\n  return 0;\n", run, stop, release), true
	case "Channel.bounded":
		return aprintf("  return sl_chan_new(sl_a0, sizeof(%s), %s);\n", ctype(inst.ret.args[0]).name, drop_of(ret_ct)), true
	case "fs.readText", "fs.readBytes":
		return aprintf("  SlFileResult x = sl_read_file(sl_a0, %s, %s);\n  %s r = {{.tag = x.text ? 0 : 1}};\n  if (x.text) r.as.v_f_Ok.sl_p0 = x.text;\n  else r.as.v_f_Err.sl_p0 = x.error;\n  return r;\n", f.name == "readText" ? "true" : "false", fs_runner(), r), true
	case "fs.writeText", "fs.create", "fs.append":
		how := f.name == "create" ? "SL_WRITE_CREATE" : f.name == "append" ? "SL_WRITE_APPEND" : "SL_WRITE_OVER"
		write := aprintf("sl_write_file(sl_a0, sl_a1, %s, %s)", how, fs_runner())
		// In a release build, a call without `atomic: true` is inlined with its `false`, so sl_write_atomic isn't linked.
		if f.name == "writeText" {
			g.needs_atomic_or_temp = true
			write = aprintf("sl_a2 ? sl_write_atomic(sl_a0, sl_a1, %s) : %s", fs_runner(), write)
		}
		return aprintf("  SlString *e = %s;\n  %s r = {{.tag = e ? 1 : 0}};\n  if (e) r.as.v_f_Err.sl_p0 = e;\n  return r;\n", write, r), true
	case "fs.$makeTemp":
		g.needs_atomic_or_temp = true
		return aprintf("  SlString *e = NULL;\n  SlString *out = sl_fs_temp(sl_a0, sl_a1, sl_a2, &e, %s);\n  %s r = {{.tag = e ? 1 : 0}};\n  if (e) r.as.v_f_Err.sl_p0 = e;\n  else r.as.v_f_Ok.sl_p0 = out;\n  return r;\n", fs_runner(), r), true
	}

	self_type := len(inst.params) > 0 ? inst.params[0] : inst.ret
	self_ct := ctype(self_type)
	id := self_ct.id
	switch key {
	case "Scope.spawn":
		// Given `on:`, and on this core when that's `None`. Without it, it's `as_it_was`'s, which never links `sl_spawn_on`.
		if len(inst.params) > 2 do return "  if (sl_a2.tag == 0) sl_spawn_on(sl_a0, sl_a1, sl_a2.as.v_f_Some.sl_p0);\n  else sl_scope_spawn(sl_a0, sl_a1);\n  sl_release(sl_a0);\n  return 0;\n", true
		return "  sl_scope_spawn(sl_a0, sl_a1);\n  sl_release(sl_a0);\n  return 0;\n", true
	case "Scope.cancel":
		return "  sl_scope_cancel(sl_a0);\n  sl_release(sl_a0);\n  return 0;\n", true
	case "Scope.onEnd":
		return "  sl_scope_on_end(sl_a0, sl_a1);\n  sl_release(sl_a0);\n  return 0;\n", true
	case "Channel.$trySend":
		return aprintf("  bool ok = sl_chan_try_send(sl_a0, &sl_a1);\n  if (!ok) {{ %s }}\n  sl_release(sl_a0);\n  return ok;\n", release_of(ctype(self_type.args[0]), "sl_a1")), true
	case "Channel.$recvWithin":
		return aprintf("  %s r = {{.tag = 1}};\n  if (sl_chan_recv_within(sl_a0, &r.as.v_f_Some.sl_p0, sl_a1)) r.tag = 0;\n  sl_release(sl_a0);\n  return r;\n", r), true
	case "Channel.$isClosed":
		return "  bool closed = sl_chan_is_closed(sl_a0);\n  sl_release(sl_a0);\n  return closed;\n", true
	case "Channel.$send", "Channel.$sendIfOpen":
		item := ctype(self_type.args[0])
		return aprintf("  bool ok = sl_chan_send(sl_a0, &sl_a1);\n  if (!ok) {{ %s }}\n  sl_release(sl_a0);\n  return %s;\n", release_of(item, "sl_a1"), f.name == "$send" ? "0" : "ok"), true
	case "Channel.recv":
		return aprintf("  %s r = {{.tag = 1}};\n  if (sl_chan_recv(sl_a0, &r.as.v_f_Some.sl_p0)) r.tag = 0;\n  sl_release(sl_a0);\n  return r;\n", r), true
	case "Channel.close":
		return "  sl_chan_close(sl_a0);\n  sl_release(sl_a0);\n  return 0;\n", true
	case "Weak.new":
		return aprintf("  return (%s)sl_weak_new((SlObj *)sl_a0);\n", r), true
	case "Weak.get":
		return aprintf("  %s r = {{.tag = 1}};\n  void *o = sl_weak_get(sl_a0);\n  if (o) {{\n    r.tag = 0;\n    r.as.v_f_Some.sl_p0 = o;\n  }}\n  return r;\n", r), true
	case "List.empty", "MutList.empty":
		return aprintf("  return list_new_%d(0);\n", ret_ct.id), true
	case "List.get", "MutList.get":
		item := ctype(self_type.args[0])
		return aprintf("  %s r = {{.tag = 1}};\n  if (sl_a1 >= 0 && sl_a1 < sl_a0->f_length) {{\n    r.tag = 0;\n    r.as.v_f_Some.sl_p0 = sl_a0->items[sl_a1];\n    %s\n  }}\n  return r;\n", r, retain_of(item, "r.as.v_f_Some.sl_p0")), true
	case "List.add":
		return aprintf("  if (!sl_is_unique(sl_a0)) {{\n    sl_T%d *c = list_copy_%d(sl_a0);\n    sl_release(sl_a0);\n    sl_a0 = c;\n  }}\n  list_push_%d(sl_a0, sl_a1);\n  return sl_a0;\n", id, id, id), true
	case "MutList.push":
		return aprintf("  list_push_%d(sl_a0, sl_a1);\n  return 0;\n", id), true
	case "MutList.freeze":
		// If nothing else can see it, it becomes the immutable list in place, since they have the same layout.
		return aprintf("  if (sl_is_unique(sl_a0)) return (%s)sl_a0;\n  sl_T%d *c = list_copy_%d(sl_a0);\n  c->h.drop = sl_a0->h.drop;\n  sl_release(sl_a0);\n  return (%s)c;\n", r, id, id, r), true
	case "List.toMut":
		// The copy is made as the immutable list, so if a mutable one is registered, this one has to take the mutable drop and be registered too.
		registered := ret_ct.root ? tprintf("  c->h.drop = %s;\n  sl_cycle_root(c);\n", drop_of(ret_ct)) : ""
		return aprintf("  sl_T%d *c = list_copy_%d(sl_a0);\n%s  sl_release(sl_a0);\n  return (%s)c;\n", id, id, registered, r), true
	case "List.join":
		return aprintf("  SlBuilder b;\n  sl_b_init(&b);\n  for (int64_t i = 0; i < sl_a0->f_length; i++) {{\n    if (i > 0) sl_b_string(&b, sl_a1);\n    %s\n  }}\n  return sl_b_finish(&b);\n", interpolate_call(self_type.args[0], "&b", "sl_a0->items[i]")), true
	case "List.sortedBy":
		key_ct := ctype(inst.to[len(inst.to) - 1])
		compare := cmp_fn(inst.to[len(inst.to) - 1])
		if compare == "" do return "  return sl_a0;\n", true // already reported where it's called
		item := ctype(self_type.args[0])
		// The numbers after the keys start on a multiple of 8, where narrow keys may not end.
		return aprintf(`  int64_t n = sl_a0->f_length;
  size_t words = (sizeof(%s) * (size_t)(n + 1) + 7) & ~(size_t)7;
  %s *keys = sl_buf_alloc(words + 2 * sizeof(int64_t) * (size_t)(n + 1));
  if (!keys) abort();
  int64_t *order = (int64_t *)((char *)keys + words);
  int64_t *scratch = order + n + 1;
  for (int64_t i = 0; i < n; i++) {{
    %s
    keys[i] = ((%s (*)(SlClosure *, %s))sl_a1->fn)(sl_a1, sl_a0->items[i]);
    order[i] = i;%s
  }}
  for (int64_t width = 1; width < n; width *= 2) {{
    for (int64_t lo = 0; lo < n; lo += 2 * width) {{
      int64_t mid = lo + width < n ? lo + width : n, hi = lo + 2 * width < n ? lo + 2 * width : n;
      int64_t i = lo, j = mid, k = lo;
      while (i < mid && j < hi) scratch[k++] = %s(keys[order[j]], keys[order[i]]) < 0 ? order[j++] : order[i++];
      while (i < mid) scratch[k++] = order[i++];
      while (j < hi) scratch[k++] = order[j++];
    }}
    int64_t *swap = order; order = scratch; scratch = swap;
  }}
  sl_T%d *out = list_new_%d(n);
  for (int64_t i = 0; i < n; i++) {{
    %s
    list_push_%d(out, sl_a0->items[order[i]]);
    %s
  }}
  sl_buf_free(keys);
  return out;
`, key_ct.name, key_ct.name, retain_of(item, "sl_a0->items[i]"), key_ct.name, item.name, sorted_by_unwind(key_ct), compare, id, id, retain_of(item, "sl_a0->items[order[i]]"), id, release_of(key_ct, "keys[i]")), true

	case "MutList.set":
		return aprintf("  if ((uint64_t)sl_a1 >= (uint64_t)sl_a0->f_length) {{\n    sl_index_unfit(sl_where, sl_a1, sl_a0->f_length);%s\n    %s\n  }} else {{\n    %s old = sl_a0->items[sl_a1];\n    sl_a0->items[sl_a1] = sl_a2;\n    %s\n  }}\n  return 0;\n", never_back(), release_of(ctype(self_type.args[0]), "sl_a2"), ctype(self_type.args[0]).name, release_of(ctype(self_type.args[0]), "old")), true
	case "MutList.pop":
		return aprintf("  %s r = {{.tag = 1}};\n  if (sl_a0->f_length > 0) {{\n    r.tag = 0;\n    r.as.v_f_Some.sl_p0 = sl_a0->items[--sl_a0->f_length];\n  }}\n  return r;\n", r), true
	case "MutList.insert":
		item := ctype(self_type.args[0])
		return aprintf("  if (sl_a1 < 0 || sl_a1 > sl_a0->f_length) {{\n    sl_index_unfit(sl_where, sl_a1, sl_a0->f_length);%s\n    %s\n  }} else {{\n    list_push_%d(sl_a0, sl_a2);\n    memmove(sl_a0->items + sl_a1 + 1, sl_a0->items + sl_a1, sizeof(%s) * (size_t)(sl_a0->f_length - 1 - sl_a1));\n    sl_a0->items[sl_a1] = sl_a2;\n  }}\n  return 0;\n", never_back(), release_of(item, "sl_a2"), id, item.name), true
	case "MutList.remove":
		item := ctype(self_type.args[0])
		return aprintf("  %s out = %s;\n  if ((uint64_t)sl_a1 >= (uint64_t)sl_a0->f_length) {{\n    sl_index_unfit(sl_where, sl_a1, sl_a0->f_length);%s\n  }} else {{\n    out = sl_a0->items[sl_a1];\n    sl_a0->f_length--;\n    memmove(sl_a0->items + sl_a1, sl_a0->items + sl_a1 + 1, sizeof(%s) * (size_t)(sl_a0->f_length - sl_a1));\n  }}\n  return out;\n", item.name, item.zero, never_back(), item.name), true
	case "MutList.clear":
		return aprintf("  while (sl_a0->f_length > 0) {{\n    sl_a0->f_length--;\n    %s\n  }}\n  return 0;\n", release_of(ctype(self_type.args[0]), "sl_a0->items[sl_a0->f_length]")), true

	case "Map.empty", "MutMap.empty", "Set.empty", "MutSet.empty":
		return aprintf("  return table_new_%d();\n", ret_ct.id), true
	case "Map.get", "MutMap.get":
		k := ctype(self_type.args[0])
		v := ctype(self_type.args[1])
		return aprintf("  %s r = {{.tag = 1}};\n  int64_t at = table_find_%d(sl_a0, sl_a1, table_hash_%d(sl_a0, sl_a1));\n  if (at >= 0) {{\n    r.tag = 0;\n    r.as.v_f_Some.sl_p0 = sl_a0->entries[at].v;\n    %s\n  }}\n  return r;\n", r, id, id, retain_of(v, "r.as.v_f_Some.sl_p0")), true
	case "Set.has", "MutSet.has", "Map.has", "MutMap.has":
		k := ctype(self_type.args[0])
		return aprintf("  return table_find_%d(sl_a0, sl_a1, table_hash_%d(sl_a0, sl_a1)) >= 0;\n", id, id), true
	case "Map.put":
		if g.lab_split_size > 0 do g.lab_table_uses[id] += {.Put, .Copy}
		return aprintf("  if (!sl_is_unique(sl_a0)) {{\n    sl_T%d *c = table_copy_%d(sl_a0);\n    sl_release(sl_a0);\n    sl_a0 = c;\n  }}\n  table_put_%d(sl_a0, sl_a1, sl_a2);\n  return sl_a0;\n", id, id, id), true
	case "Set.add":
		if g.lab_split_size > 0 do g.lab_table_uses[id] += {.Put, .Copy}
		return aprintf("  if (!sl_is_unique(sl_a0)) {{\n    sl_T%d *c = table_copy_%d(sl_a0);\n    sl_release(sl_a0);\n    sl_a0 = c;\n  }}\n  table_put_%d(sl_a0, sl_a1, 0);\n  return sl_a0;\n", id, id, id), true
	case "MutMap.put":
		if g.lab_split_size > 0 do g.lab_table_uses[id] += {.Put}
		return aprintf("  table_put_%d(sl_a0, sl_a1, sl_a2);\n  return 0;\n", id), true
	case "MutSet.add":
		if g.lab_split_size > 0 do g.lab_table_uses[id] += {.Put}
		return aprintf("  table_put_%d(sl_a0, sl_a1, 0);\n  return 0;\n", id), true
	case "Map.remove", "Set.remove":
		if g.lab_split_size > 0 do g.lab_table_uses[id] += {.Put, .Copy, .Take}
		return aprintf("  if (!sl_is_unique(sl_a0)) {{\n    sl_T%d *c = table_copy_%d(sl_a0);\n    sl_release(sl_a0);\n    sl_a0 = c;\n  }}\n  int64_t at = table_find_%d(sl_a0, sl_a1, table_hash_%d(sl_a0, sl_a1));\n  %s\n  if (at >= 0) {{\n    %s\n    %s\n  }}\n  return sl_a0;\n", id, id, id, id, release_of(ctype(self_type.args[0]), "sl_a1"), table_entry_release(self_type, "at"), table_remove(self_type, "at")), true
	case "MutMap.remove":
		value := ctype(self_type.args[1])
		if g.lab_split_size > 0 do g.lab_table_uses[id] += {.Take}
		return aprintf("  %s r = {{.tag = 1}};\n  int64_t at = table_find_%d(sl_a0, sl_a1, table_hash_%d(sl_a0, sl_a1));\n  if (at >= 0) {{\n    r.tag = 0;\n    r.as.v_f_Some.sl_p0 = sl_a0->entries[at].v;\n    %s\n    %s\n  }}\n  return r;\n", r, id, id, release_of(ctype(self_type.args[0]), "sl_a0->entries[at].k"), table_remove(self_type, "at")), true
	case "MutSet.remove":
		if g.lab_split_size > 0 do g.lab_table_uses[id] += {.Take}
		return aprintf("  int64_t at = table_find_%d(sl_a0, sl_a1, table_hash_%d(sl_a0, sl_a1));\n  if (at >= 0) {{\n    %s\n    %s\n  }}\n  return at >= 0;\n", id, id, table_entry_release(self_type, "at"), table_remove(self_type, "at")), true
	case "MutMap.clear":
		return aprintf("  for (int64_t i = 0; i < sl_a0->used; i++) {{\n    if (sl_a0->entries[i].hash & SL_ENTRY_DEAD) continue;\n    %s\n  }}\n  sl_a0->used = sl_a0->f_length = 0;\n  memset(sl_a0->index, sl_a0->keyed ? 0xfe : 0xff, sizeof(int32_t) * (size_t)sl_a0->index_cap);\n  if (sl_a0->fill) memset(sl_a0->fill, 0, SL_TABLE_FILL_BYTES(sl_a0->index_cap));\n  return 0;\n", table_entry_release(self_type, "i")), true
	case "Map.keys", "MutMap.keys", "Map.values", "MutMap.values", "Set.toList", "MutSet.toList":
		field, item := "k", ctype(self_type.args[0])
		if f.name == "values" do field, item = "v", ctype(self_type.args[1])
		return aprintf("  sl_T%d *out = list_new_%d(sl_a0->f_length);\n  for (int64_t i = 0; i < sl_a0->used; i++) {{\n    if (sl_a0->entries[i].hash & SL_ENTRY_DEAD) continue;\n    %s\n    list_push_%d(out, sl_a0->entries[i].%s);\n  }}\n  return out;\n", ret_ct.id, ret_ct.id, retain_of(item, tprintf("sl_a0->entries[i].%s", field)), ret_ct.id, field), true
	case "MutSet.freeze":
		if g.lab_split_size > 0 do g.lab_table_uses[id] += {.Put, .Copy}
		return aprintf("  if (sl_is_unique(sl_a0)) return (%s)sl_a0;\n  sl_T%d *c = table_copy_%d(sl_a0);\n  sl_release(sl_a0);\n  return (%s)c;\n", r, id, id, r), true
	case "MutMap.freeze":
		if g.lab_split_size > 0 do g.lab_table_uses[id] += {.Put, .Copy}
		return aprintf("  if (sl_is_unique(sl_a0)) return (%s)sl_a0;\n  sl_T%d *c = table_copy_%d(sl_a0);\n  sl_release(sl_a0);\n  return (%s)c;\n", r, id, id, r), true
	case "Map.entries", "MutMap.entries":
		entry_type := canon(inst.ret.args[0])
		entry := ctype(entry_type)
		k := ctype(self_type.args[0])
		v := ctype(self_type.args[1])
		struct_name := strings.trim_suffix(entry.name, " *")
		return aprintf(`  sl_T%d *out = list_new_%d(sl_a0->f_length);
  for (int64_t i = 0; i < sl_a0->used; i++) {{
    if (sl_a0->entries[i].hash & SL_ENTRY_DEAD) continue;
    %s e = sl_alloc(sizeof(%s), %s);
    e->f_key = sl_a0->entries[i].k;
    e->f_value = sl_a0->entries[i].v;
    %s
    %s
    list_push_%d(out, e);
  }}
  return out;
`, ret_ct.id, ret_ct.id, entry.name, struct_name, drop_of(entry), retain_of(k, "e->f_key"), retain_of(v, "e->f_value"), ret_ct.id), true
	}
	return "", false
}

// What work on another core inherits of a task's `TaskLocal` frames when one holds what can't go there, as a `Weak`: the same frames without that one,
// made anew down to it, for tasks.c to hand on. It's only in a program that holds one, and only called when that happens.
@(private = "file")
frames_for_core :: proc() {
	t := intern(Type{kind = .Named, info = option_info.pkg.types["$LocalFrame"]})
	ct := ctype(t)
	struct_name := strings.trim_suffix(ct.name, " *")
	key, value, rest := t.info.fields[0], t.info.fields[1], t.info.fields[2]
	key_ct, value_ct, rest_ct := field_ctype(t, key.type), field_ctype(t, value.type), field_ctype(t, rest.type)
	strings.write_string(&g.protos, "static SlObj *frames_for_core(SlObj *at, bool (*crosses)(SlObj *));\n")
	start := strings.builder_len(g.funcs)
	sbprintf(&g.funcs, `static SlObj *frames_for_core(SlObj *at, bool (*crosses)(SlObj *)) {{
  if (!at) return NULL;
  %s f = (%s)at;
  SlObj *rest = frames_for_core(f->%s.tag == 0 ? (SlObj *)f->%s.as.v_f_Some.sl_p0 : NULL, crosses);
  if (!crosses((SlObj *)f->%s)) return rest;
  %s n = %s;
  n->%s = f->%s;
  %s
  n->%s = f->%s;
  %s
  n->%s = (%s){{.tag = rest ? 0 : 1}};
  if (rest) n->%s.as.v_f_Some.sl_p0 = (void *)rest;
  return (SlObj *)n;
}}

`, ct.name, ct.name, c_field(rest.name), c_field(rest.name), c_field(value.name), ct.name, object_alloc(ct, tprintf("sl_alloc(sizeof(%s), %s)", struct_name, drop_of(ct))),
		c_field(key.name), c_field(key.name), retain_of(key_ct, tprintf("n->%s", c_field(key.name))),
		c_field(value.name), c_field(value.name), retain_of(value_ct, tprintf("n->%s", c_field(value.name))),
		c_field(rest.name), rest_ct.name, c_field(rest.name))
	if g.lab_split_size == 0 {
		strings.write_string(&g.funcs, "__attribute__((constructor)) static void frames_for_core_offered(void) { sl_frames_for_core = frames_for_core; }\n\n")
	} else do lab_con_cut(start, "frames_for_core", lab_con_frames(&g, t, "frames_for_core"))
}

@(private = "file")
table_entry_release :: proc(t: ^Type, at: string) -> string {
	v := ctype(len(t.args) > 1 ? t.args[1] : t_void)
	return aprintf("%s %s", release_of(ctype(t.args[0]), tprintf("sl_a0->entries[%s].k", at)), release_of(v, tprintf("sl_a0->entries[%s].v", at)))
}

@(private = "file")
table_remove :: proc(t: ^Type, at: string) -> string {
	return aprintf("table_take_%d(sl_a0, %s);", ctype(t).id, at)
}

// If the key function panicked, the keys so far have to be released, and the rest can't be compared.
@(private = "file")
sorted_by_unwind :: proc(key_ct: ^C_Type) -> string {
	if !g.tasks do return ""
	return aprintf("\n    if (sl_unwinding) {{\n      for (int64_t j = 0; j <= i; j++) {{ %s }}\n      sl_buf_free(keys);\n      return NULL;\n    }}", release_of(key_ct, "keys[j]"))
}

Generate_Mode :: enum {
	Program,
	Tests,
	Check, // what's reached from `main` and then from the tests, for their messages, with no C
	Check_Tests, // the same for a package with tests but no `main`
	Rules, // the program a build asks rules of: see `rule_runner.odin`
}

rule_roots: []Rule_Root

// In a fork of the finished rules pass only. Lower after the full walk,
// and keep the dispatch names the parent already put into its requests.
generate_lab_rules :: proc() -> (string, bool) {
	names := rule_root_names[:]
	lab_enabled, positions_apart = true, true
	source, made := generate_rules_c(gf.file, rule_roots)
	if !made || !c_layout.lab || len(names) != len(rule_root_names) do return "", false
	for name, i in names do if name != rule_root_names[i] do return "", false
	return source, true
}

// The C of a program that reads a line for each value, `name<tab>part<tab>part`, and answers with what `$ruleSaid` made of what its rule gave. Nothing if it can't be
// made: a rule that needs tasks is left for when the program runs.
generate_rules_c :: proc(file: ^Source_File, roots: []Rule_Root) -> (text: string, ok: bool) {
	rule_roots = roots
	said := make(map[^Source_File]int, context.temp_allocator)
	for source in files_with_errors(file) do said[source] = len(source.diagnostics)
	// Again for each mark it reaches, as a build does, from the marks the program's own passes found, which are left as they were after.
	kept, kept_ways := marks_known, kept_both_ways
	marks_known, kept_both_ways = make(map[string]bool), make(map[string]u64)
	for mark in kept do marks_known[mark] = true
	for key, ways in kept_ways do kept_both_ways[key] = ways
	for {
		text = generate_pass(file, .Rules, false)
		if !marks_grew() do break
		for source in files_with_errors(file) do resize(&source.diagnostics, said[source] or_else 0)
	}
	marks_known, kept_both_ways = kept, kept_ways
	// What was said before is only values that broke a rule, which `run_pending_rules` makes sure of, and leaves this program as it is.
	grew := false
	for source in files_with_errors(file) do grew = grew || len(source.diagnostics) > (said[source] or_else 0)
	ok = !g.needs_tasks && !grew
	// Whatever it found wrong is the program's to be told once, when it's generated for itself.
	for source in files_with_errors(file) do resize(&source.diagnostics, said[source] or_else 0)
	return
}

// What a rule is kept from while a build asks it: any network, and changing any file. It can still read, as a rule may be about what a file holds.
// `sl_rules_limited` gives NULL once that's so, or what's missing. Then the rules program answers `!` to everything, and the rules wait for when
// the program runs, and `run --limited` refuses to start.
// On Linux it's a seccomp filter that refuses new sockets, and a Landlock ruleset that allows no writing. Neither needs privilege, and Docker's
// default profile allows both, so it's the same in a container. On a Mac it's the system's sandbox, with a profile that denies both. In a page
// there's neither to keep it from.
// What `RULES_LIMITS` and `LIMITED_READS` include from the system, for the top of the C: where they are, a program split into files has everything hidden.
@(private = "file")
LIMITS_INCLUDES :: "#ifndef __wasi__\n#include <fcntl.h>\n#include <sys/stat.h>\n#include <time.h>\n#include <unistd.h>\n#endif\n#ifdef __linux__\n#include <errno.h>\n#include <sys/prctl.h>\n#include <sys/syscall.h>\n#endif\n#ifdef __APPLE__\n#include <sandbox.h>\n#endif\n"

@(private = "file")
emit_rules_main :: proc(b: ^strings.Builder) {
	rule_root_names = make([dynamic]string)
	if len(rule_roots) == 0 do return
	list := ctype(rule_roots[0].f.params[0].type)
	strings.write_string(b, RULES_LIMITS)
	// Before anything of the program's runs, a top-level value included.
	// An answer goes out where the questions came in, and whatever a rule prints goes with what it says when it panics. What it printed is sent on
	// before its answer, so the compiler can drop what a rule that answered printed, and not take it for the next one's. A rule that reads stdin
	// reads nothing, as the questions come in on a copy of it. Where that can't be
	// arranged, as in a page, both are one stream, so an answer also starts with a byte nothing prints, for whoever reads them to go by.
	strings.write_string(b, "int main(void) {\n  int limited = sl_rules_limited() == NULL;\n  FILE *answers = stdout, *questions = stdin;\n#ifndef __wasi__\n  answers = fdopen(dup(1), \"w\");\n  dup2(2, 1);\n  questions = fdopen(dup(0), \"r\");\n  int nothing = open(\"/dev/null\", O_RDONLY);\n  if (nothing >= 0) {\n    dup2(nothing, 0);\n    close(nothing);\n  }\n#endif\n" + LETS_GO_HERE)
	strings.write_string(b, "  char *line = NULL;\n  size_t room = 0;\n  ssize_t n;\n  while ((n = getline(&line, &room, questions)) > 0) {\n    if (!limited) {\n      fputs(\"\\x1e!\\n\", answers);\n      fflush(answers);\n      continue;\n    }\n    if (line[n - 1] == '\\n') line[--n] = 0;\n")
	sbprintf(b, "    sl_T%d *leaves = list_new_%d(4);\n", list.id, list.id)
	strings.write_string(b, "    char *name = line, *at = strchr(line, '\\t');\n    while (at) {\n      *at++ = 0;\n      char *end = strchr(at, '\\t');\n      size_t length = end ? (size_t)(end - at) : strlen(at), kept = 0;\n")
	strings.write_string(b, "      for (size_t i = 0; i < length; i++) {\n        char ch = at[i];\n        if (ch == '\\\\' && i + 1 < length) {\n          ch = at[++i];\n          ch = ch == 'n' ? '\\n' : ch == 't' ? '\\t' : ch == 'r' ? '\\r' : ch;\n        }\n        at[kept++] = ch;\n      }\n")
	sbprintf(b, "      list_push_%d(leaves, sl_string_copy_valid(at, (int64_t)kept));\n      at = end;\n    }\n    SlString *said;\n    if (0) {{\n    }}", list.id)
	for root in rule_roots {
		inst := instance(root.f, root.f.tparams, root.args)
		append(&rule_root_names, strings.clone(inst.name))
		sbprintf(b, " else if (strcmp(name, \"%s\") == 0) {{\n      said = %s(leaves);\n    }}", inst.name, inst.name)
	}
	strings.write_string(b, " else {\n      fputs(\"\\x1e?\\n\", answers);\n      fflush(answers);\n      continue;\n    }\n    fflush(stdout);\n    fputc(0x1e, answers);\n    fwrite(said->bytes, 1, (size_t)said->len, answers);\n    fputc('\\n', answers);\n    fflush(answers);\n  }\n  return 0;\n}\n")
}

// Turns a checked program into C, or reports what's in the way.
generate_c :: proc(file: ^Source_File, mode: Generate_Mode) -> string {
	// Whether a program uses tasks is only known once everything it reaches has been generated. Programs that do are generated again
	// with the checks in, so those that don't pay nothing, not even a branch.
	// The first pass stops as soon as it's known, as everything after would be generated again, and its messages are taken back so
	// the second pass reports them once, in full.
	// The same for `$marked`: a pass takes only what an earlier one found to be marked, so a program with no `$mark` has nothing of what a
	// branch on one holds, not even its types, and in one pass. One that has a mark is generated again knowing it.
	lab_saving_anew = false
	// What's wrong in what it reaches is found first, by the checker, and the C made of it says nothing more.
	if mode == .Program || mode == .Tests do walk_concrete(file, mode == .Program, mode == .Tests)
	said := make(map[^Source_File]int, context.temp_allocator)
	for source in files_with_errors(file) do said[source] = len(source.diagnostics)
	marks_known = make(map[string]bool)
	kept_both_ways = make(map[string]u64)
	// A test program always has them, so it's never generated without them first, unless it measures: see `emit_test_main`.
	tasks := mode == .Tests && !test_measures()
	ahead := mode == .Program && passes_path != ""
	for {
		text: string
		taken: bool
		if ahead {
			ahead = false
			text, tasks, taken = generate_ahead(file)
			for source in files_with_errors(file) do if !taken do resize(&source.diagnostics, said[source])
		}
		if !taken do text = generate_pass(file, mode, tasks)
		// Take this pass's marks even on a restart for tasks, so a server with a mark needn't have a third pass.
		grew := marks_grew()
		if retry_for_tasks(file) {
			tasks = true
		} else if !grew {
			if mode == .Program && !program_has_errors(file) {
				remember_passes(tasks)
				lab_keep_finish(g.lab_keeping)
				if s := g.lab_saving; s != nil {
					if os.get_env("SLOPPY_LAB_KEEP_SAY", context.temp_allocator) == "1" do lab_saving_say(s)
					if !lab_saving_stands(s, g.shifted_ids) {
						lab_saving_anew = true
						for source in files_with_errors(file) do resize(&source.diagnostics, said[source])
						continue
					}
					lab_saving_finish(&g, lab_kept_path)
				}
			}
			return text
		}
		for source in files_with_errors(file) do resize(&source.diagnostics, said[source])
	}
}

retry_for_tasks :: proc(file: ^Source_File) -> bool {
	return !g.tasks && g.needs_tasks && (g.stopped_for_tasks || !program_has_errors(file))
}

// Whether this pass reached a mark the one before didn't, and if so, takes it for the next. Marks only ever grow, so passes come to an end.
marks_grew :: proc() -> bool {
	grew := kept_grew() // and a function called both with a parameter and without it, which the next pass makes once: see `Called_Ways`
	for mark in g.marks {
		if mark in marks_known do continue
		marks_known[strings.clone(mark)] = true
		grew = true
	}
	assert(g.retry_known == grew)
	return grew
}

// What makes an `fs` call: with tasks it's the blocking pool, so a slow disk parks the task that asked and not the thread they share. Without tasks it's made in place.
fs_runner :: proc() -> string {return g.tasks ? "sl_blocking_fs" : "NULL"}

program_uses_tls :: proc() -> bool {return g.needs_tls}
program_uses_fetch_tls :: proc() -> bool {return g.needs_fetch_tls}
program_uses_net_tls :: proc() -> bool {return g.needs_net_tls}
program_uses_http_h2 :: proc() -> bool {return g.needs_http_h2}
program_uses_fetch_h2 :: proc() -> bool {return g.needs_fetch_h2 || g.needs_fetch_tls} // TLS brings it, as ALPN can choose it
program_uses_openssl_crypto :: proc() -> bool {return g.needs_openssl_crypto}
program_uses_argon2 :: proc() -> bool {return g.needs_argon2}
program_uses_atomic_or_temp :: proc() -> bool {return g.needs_atomic_or_temp}
program_uses_unicode :: proc() -> bool {return g.needs_unicode}
program_uses_decimal :: proc() -> bool {return g.uses_decimal}

// What a call passes as a zstd level, as the program's C is made. Written out from 1 to 4, or left to the default, the encoder can be built without the match
// finders for higher levels. Anything else builds them, except a function's own `level` passed on, as `http.zstd` passes its own to `zstd.compressor`: that one
// is decided where that function is called, which `program_zstd_all_levels` checks was here too.
note_zstd_level :: proc(res: Res_Call) {
	i := zstd_level_param(res.f)
	if i < 0 do return
	append(&g.zstd_level_takers, res.f)
	slot := i < len(res.slots) ? res.slots[i] : nil
	if slot == nil do slot = res.f.decl.args[i].default
	if level, written := written_level(slot); written {
		if level < 1 || level > 4 do g.zstd_all_levels = true
		return
	}
	if local, is_local := slot.res.(Res_Local); is_local {
		append(&g.zstd_levels_passed_on, local.binding)
		return
	}
	g.zstd_all_levels = true
}

// One of those functions used as a value, where what it's called with can't be seen.
note_zstd_level_value :: proc(f: ^Fn_Info) {
	if zstd_level_param(f) >= 0 do g.zstd_all_levels = true
}

program_uses_zstd_encoder :: proc() -> bool {return g.needs_zstd_encoder}


// What a build through C would say, short of running a C compiler. No command asks it any more: `check`, `lint`, `fix` and an editor's
// questions ask `check_as_built`, with no C generator. `mistakes_get_the_right_errors` still holds tests/err to it, until the C generator goes.
// A generic function is only really checked once it's generated, and a file with no `main` is fine: it just isn't a program yet.
// It's one pass, with no C kept: what's reached from `main` first, and then what only the tests reach, as a build and a test run would
// generate it. Tasks change the C but not the messages, so there's no second pass for them.
check_generated_code :: proc(file: ^Source_File) {
	f, ok := c.root.fns["main"]
	has_main := ok && f.decl.body != nil && f.owner == nil
	if !has_main && len(c.user_ast.tests) == 0 do return
	walk_concrete(file)
	// Again for each mark found, as a build does, so what a branch on one holds is checked once there's a mark for it.
	marks_known = make(map[string]bool)
	kept_both_ways = make(map[string]u64)
	for {
		// A test program has tasks from the start, as it does when it's built.
		generate_pass(file, has_main ? .Check : .Check_Tests, !has_main)
		if program_has_errors(file) || !marks_grew() do break
	}
	ask_instance_rules(file)
}

// The C types a cut's code can reach into without naming them: `a.b.c` is `a->f_b->f_c`, which names the type of `a` where `a` is declared,
// and nothing in it says what `f_b` points at. Every member that's read is read from an expression, or from a local, whose type C has
// to be told, so these are the types of the expressions generated since the cut's work item started, a closure's with those of the
// function it's in. A type that's a value in C holds what its arguments are, which is read from it with no expression between, so
// those count too. split_c gives a file the whole of each of these, and only the name of a struct it does no more than point at.
@(private = "file")
needs_of :: proc(cut: Cut, seen: []u32, mark: u32) -> []string {
	out := make([dynamic]string)
	add :: proc(t: ^Type, seen: []u32, mark: u32, out: ^[dynamic]string) {
		t := t
		if t == nil do return
		if t.kind == .Variant do t = parent_of(t)
		if !is_interned(t) || seen[t.canon_id - 1] == mark do return
		seen[t.canon_id - 1] = mark
		ct := g.ctype_of[t.canon_id - 1]
		if ct == nil do ct = g.ctypes[type_key(t)] or_else nil
		if ct == nil do return
		end := 0
		for end < len(ct.name) && ct.name[end] != ' ' do end += 1
		append(out, ct.name[:end])
		if ct.heap do return
		for arg in t.args do add(arg, seen, mark, out)
		for member in type_members(t) do add(member, seen, mark, out)
	}
	for id in g.reached[cut.reached[0]:cut.reached[1]] do add(g.interned[id - 1], seen, mark, &out)
	return out[:]
}

// Whether this test program is for `--bench` or `--counters`, which measure the program as it ships.
test_measures :: proc() -> bool {return test_bench || test_counters}

// One of the runtime's or a library's headers, which `-I` finds in the cache, named first. A file of the same name in the program's directory would be
// found before it, through the `-iquote` that's there for the program's own headers, so then it's included as `<...>`, which `-iquote` isn't for.
// The same for `sloppy.c`, which a one-file release build includes.
runtime_include :: proc(out: ^strings.Builder, name: string) {
	strings.write_string(out, runtime_include_line(name))
}

runtime_include_line :: proc(name: string) -> string {
	return path_exists(tprintf("%s/%s", root_package_dir(), name)) ? tprintf("#include <%s>\n", name) : tprintf("#include \"%s\"\n", name)
}

generate_pass :: proc(file: ^Source_File, mode: Generate_Mode, tasks: bool) -> string {
	if ir_only_build {
		fmt.eprintln("IR-only build: attempted to generate C")
		os.exit(1)
	}
	before := enter_phase(.Generate)
	defer enter_phase(before)
	c.generating = true
	defer c.generating = false
	g = Gen {
		tasks = tasks,
		testing = mode == .Tests || mode == .Check_Tests,
		no_text = mode == .Check || mode == .Check_Tests,
		asked_in_a_build = mode == .Rules,
	}
	gen_fn_start(file)
	if lab_enabled && mode == .Program && !debug_lines && !test_cover {
		size := c_split_size()
		g.lab_split_size = size > 0 ? size : SPLIT_BYTES
		// These wide arrays grow together on large programs. Reserve
		// address space for roughly one body per declaration. A sparse
		// build touches only the pages it actually publishes.
		when ODIN_OS == .Linux {
			if context.allocator.procedure == bump_allocator(nil).procedure {
				n := 0
				for pkg in c.packages do if pkg.ast != nil do n += len(pkg.ast.fns)
				if n >= 1024 {
					non_zero_reserve(&g.lab, n + n / 8)
					non_zero_reserve(&g.cuts, n + n / 4)
				}
			}
		}
	}
	if lab_enabled && mode == .Program && !g.no_text {
		g.lab_keeping = lab_keep_start()
		if lab_keep == .Reuse && !lab_gaps do g.lab_saving = lab_saving_start(lab_kept_path, lab_saving_settings())
	}
	if lab_enabled && mode == .Rules do g.lab_split_size = 1 // compile always splits these, even with only one code bucket
	g.types = strings.builder_make()
	g.protos = strings.builder_make()
	g.funcs = strings.builder_make()
	g.traces = strings.builder_make()
	g.trace_protos = strings.builder_make()
	g.cycle_types = strings.builder_make()
	g.debug_types = strings.builder_make()
	g.debug_functions = strings.builder_make()
	g.debug_typedefs = strings.builder_make()

	main_body := strings.builder_make()
	drain :: proc(file: ^Source_File, mode: Generate_Mode) {
		checking := mode == .Check || mode == .Check_Tests
		// Each function leaves its frame stack empty and its locals out of scope. Reuse the space.
		scratch := Fn_Ctx{b = strings.builder_make()}
		for {
			if len(g.work) == 0 && len(g.let_work) == 0 {
				// What a `dispatch` calls for the tables made so far can reach more, until it reaches nothing new.
				if !cover_dispatches() do break
				if len(g.work) == 0 && len(g.let_work) == 0 do continue
			}
			// Only `check` walks past this point. Even without text a build must restart here:
			// the next function might reach a mark it wouldn't see with this pass's marks in effect.
			if g.needs_tasks && !g.tasks && !checking {
				g.stopped_for_tasks = true
				return
			}
			// Finish discovery without writing more bodies, switching only between work items.
			if mode == .Program && g.retry_known do g.no_text = true
			if len(g.work) == 0 {
				emit_let_start(pop(&g.let_work))
				continue
			}
			inst := pop(&g.work)
			emit_instance(inst, &scratch)
			end := strings.builder_len(g.funcs)
			if !g.no_text && (len(g.cuts) == 0 || g.cuts[len(g.cuts)-1].end < end) {
				if g.lab_split_size > 0 && !inst.f.decl.is_fixture && !inst.f.decl.is_extern {
					g.lab_forwards.targets[inst.name] = {inst, len(g.cuts)}
				}
				append(&g.cuts, Cut{reached = {g.reached_from, len(g.reached)}, end = end, name = inst.name})
			}
		}
		write_dispatches()
		gf.file = file
		say_gen_errors()
	}
	switch mode {
	case .Program:
		emit_program_main(file, &main_body)
	case .Tests, .Check_Tests:
		emit_test_main(file, &main_body)
		if since_everything do since_roots()
	case .Rules:
		emit_rules_main(&main_body)
	case .Check:
		emit_program_main(file, &main_body)
		drain(file, mode)
		if program_has_errors(file) || len(c.user_ast.tests) == 0 {
			start_lets()
			return ""
		}
		emit_test_main(file, &main_body)
	}
	drain(file, mode)
	if g.stopped_for_tasks do return ""
	starting := start_lets()
	if g.no_text do return ""
	// The last item can itself have made another pass necessary. Keep the diagnostics above but skip assembly.
	if mode == .Program && (g.retry_known || retry_for_tasks(file)) do return ""

	out := strings.builder_make()
	// Before any header, as `sloppy_pg.h` waits differently in a program with tasks.
	if g.tasks do strings.write_string(&out, "#define SLOPPY_USES_TASKS\n")
	if c.sqlite_decimal do strings.write_string(&out, "#define SL_SQLITE_DECIMAL\n") // see sl_sqlite_open
	if c.libraries_imported["notify"] do strings.write_string(&out, "#define SLOPPY_USES_NOTIFY\n") // what only `import std/notify` calls, at the end of each engine's header
	strings.write_string(&out, "#include <math.h>\n#include <stdio.h>\n#include <stdlib.h>\n#include <string.h>\n")
	runtime_include(&out, "sloppy.h")
	if g.uses_decimal do runtime_include(&out, "sl_decimal.h")
	// The program's own headers are found through `-iquote`, which the build names its directory with, and which `#include "..."` looks in before the
	// runtime's and the libraries' headers, so a `tasks.h` of its own is its own. A package's is named by its path from there, since each might have a
	// `util.h`. One that isn't beside it is the system's, or one a `-I` finds.
	written := make(map[string]bool, context.temp_allocator)
	// What SQL's engines share goes after the engines' own, as it calls whichever the program has. The program's own come first.
	packages := make([dynamic]^Package, context.temp_allocator)
	append(&packages, c.root)
	for pkg in c.packages do if pkg != c.sql_pkg && pkg != c.root do append(&packages, pkg)
	if c.sql_pkg != nil do append(&packages, c.sql_pkg)
	for pkg in packages {
		if pkg.lib != nil do continue
		ast := pkg == c.root ? c.user_ast : pkg.ast
		dir := pkg == c.root ? root_package_dir() : pkg.dir
		for header in ast.includes {
			text := header
			if local := tprintf("%s/%s", dir, header); pkg != c.root && !filepath.is_abs(header) && path_exists(local) {
				whole, _ := filepath.clean(local, context.temp_allocator)
				text, _ = filepath.rel(root_package_dir(), whole, context.temp_allocator)
			}
			if text in written do continue
			written[strings.clone(text)] = true
			sbprintf(&out, "#include \"%s\"\n", text)
		}
	}
	for lib in c.libraries {
		if !program_reaches_library(lib.lib) do continue
		// `sloppy.h` is above already, and a library's extern block can name it, as `json`'s does for what its reader of a `Value` adds to the prelude's.
		for header in lib.ast.includes do if header != "sloppy.h" do runtime_include(&out, header)
	}
	// `main` is written before what it reaches is, so what it calls as it ends is a macro, defined here, where what was reached is known.
	strings.write_string(&out, "#define SL_LIBRARY_ENDS() do {")
	for lib in c.libraries {
		if lib.lib.at_end != "" && program_reaches_library(lib.lib) do sbprintf(&out, " extern void %s(void); %s();", lib.lib.at_end, lib.lib.at_end)
	}
	strings.write_string(&out, " } while (0)\n")
	if g.tasks {
		runtime_include(&out, "tasks.h")
		strings.write_string(&out, "#define sl_panic sl_panic_soft\n#define sl_panic_string sl_panic_string_soft\n")
	}
	// Here and not with what uses them, as what's after this is hidden when the C is split into files, and what's declared in a system header has to stay visible.
	if mode == .Rules || program_limited do strings.write_string(&out, LIMITS_INCLUDES)
	if mode == .Tests && test_cover do strings.write_string(&out, "#include <fcntl.h>\n#include <fnmatch.h>\n#include <sys/mman.h>\n#include <unistd.h>\n")
	// MACHINE_TESTS's, which a program big enough to be split would otherwise declare hidden, and then not link to the C library's.
	if mode == .Tests && machine do strings.write_string(&out, "#include <time.h>\n#include <unistd.h>\n")
	if mode == .Tests && (test_counters || test_bench) do strings.write_string(&out, COUNTERS_H)
	// WASI has no signals, sockets or other processes, and its test `main` asks whatever runs it for what those are for.
	// With the includes, as what's after them is hidden when the C is split into files, and each file that uses these has its own.
	if g.cut_used do strings.write_string(&out, CUT_C)
	if g.test_includes do strings.write_string(&out, "#include <errno.h>\n#include <fcntl.h>\n#include <limits.h>\n#include <time.h>\n#include <unistd.h>\n#ifndef __wasi__\n#include <signal.h>\n#include <sys/mman.h>\n#include <sys/socket.h>\n#include <sys/un.h>\n#include <sys/wait.h>\n#endif\n")
	strings.write_string(&out, "\n")
	layout := C_Layout{includes_end = strings.builder_len(out), entry = g.entry, lab = len(g.lab) > 0}
	main_apart := false
	if len(g.lab) > 0 {
		g.lab_in_bridges = true
		lab_bridges(&g, &out, &layout)
		lab_prune_tables()
		lab_commit_builtins(&g, &layout)
		lab_con_callers(&g)
		if mode == .Program do main_apart = lab_write_main(&main_body, starting)
	}
	// Leave room after the functions for the tail, so appending it doesn't copy the whole program again.
	size := strings.builder_len(out) + strings.builder_len(g.debug_typedefs) + strings.builder_len(g.types) + strings.builder_len(g.protos) + strings.builder_len(g.funcs)
	non_zero_reserve(&out.buf, size + size / 8)
	strings.write_string(&out, strings.to_string(g.debug_typedefs))
	strings.write_string(&out, order_types(strings.to_string(g.types)))
	strings.write_string(&out, "\n")
	layout.protos = strings.builder_len(out)
	strings.write_string(&out, strings.to_string(g.protos))
	settle_unasked()
	for inst in g.folded {
		for i in 0 ..< uint(64) do if inst.says & (1 << i) != 0 do sbprintf(&out, "enum {{ %s_given%d = %d }};\n", inst.name, i, inst.given & (1 << i) != 0 ? 1 : 0)
	}
	strings.write_string(&out, "\n")
	layout.funcs = strings.builder_len(out)
	if len(g.lab_forwards.omit) > 0 {
		lab_write_forwards(&out, strings.to_string(g.funcs), g.cuts[:], &g.lab_forwards)
	} else {
		strings.write_string(&out, debug_lines ? mark_helpers(strings.to_string(g.funcs), g.cuts[:]) : strings.to_string(g.funcs))
	}
	layout.tail = strings.builder_len(out)
	if len(g.lab_loads) + len(g.lab_variant_refs) + len(g.lab_makers) + len(g.lab_updates) + len(g.lab_walks) + len(layout.lab_lifetimes) + len(g.lab_tags) + len(g.lab_stores) > 0 do strings.write_string(&out, LAB_FIELD_ABI)
	if len(g.lab_callbacks) + len(g.lab_walks) > 0 || g.lab_ref_envs do strings.write_string(&out, LAB_CALLBACK_ABI)
	needs_seen := make([]u32, len(g.interned), context.temp_allocator)
	layout.deferred = g.lab_deferred
	layout.cuts = g.cuts
	for &cut, i in layout.cuts {
		// If no body lowered, split_c won't walk helper-to-helper edges
		// (e.g. a live list_copy calling list_new). Keep the cuts as roots.
		if g.lab_split_size > 0 && !layout.lab do cut.only_function = ""
		cut.end += layout.funcs
		cut.needs = needs_of(cut, needs_seen, u32(i) + 1)
	}
	c_layout = layout
	program_embeds = g.embeds
	lab_split := layout.lab && g.lab_split_size > 0 && layout.tail / g.lab_split_size >= 2
	// Only where something could close a cycle, so a program where nothing can has none of the collector.
	if g.has_roots && strings.builder_len(g.cycle_types) > 0 {
		if !lab_split do strings.write_string(&out, strings.to_string(g.trace_protos))
		strings.write_string(&out, "\n")
		if lab_split do lab_write_traces(&out)
		else do strings.write_string(&out, strings.to_string(g.traces))
		sbprintf(&out, "%sconst SlCycleType sl_cycle_types[] = {{\n%s}};\n\n", main_apart ? "" : "static ", strings.to_string(g.cycle_types))
		if !main_apart do strings.write_string(&out, "__attribute__((constructor)) static void sl_cycles_start(void) { sl_cycles_use(sl_cycle_types, sizeof sl_cycle_types / sizeof *sl_cycle_types); }\n\n")
	}
	if g.needs_shares do write_shares(&out, lab_split, main_apart)
	body := strings.to_string(main_body)
	body, _ = strings.replace(body, LETS_GO_HERE, starting, 1)
	if mode == .Tests {
		body, _ = strings.replace(body, ANY_GOES_HERE, g.any_used ? "#pragma GCC visibility push(default)\n" + ANY_C + "#pragma GCC visibility pop\n" : "", 1)
		body, _ = strings.replace(body, ANY_DEADLINE_GOES_HERE, g.any_used ? "    sl_any_deadline_ms = sl_timed_now() + limit_ms;\n" : "", 1)
		body, _ = strings.replace_all(body, SIM_TEST_GOES_HERE, g.any_used ? "sl_any_test" : "sl_sim_test")
	}
	if mode == .Tests && len(c.run_fixtures) > 0 do body, _ = strings.replace(body, FIXTURE_HASHES_GO_HERE, fixture_hashes(strings.to_string(out)), 1)
	if mode == .Tests && test_cover do test_cover_hashes = cover_hashes(strings.to_string(out))
	if mode == .Tests && test_since {
		since_slot_names = g.cover_taken
		// A test program needs each function's number only for what a host says it ran.
		if since_everything || len(c.run_fixtures) > 0 do since_hashes = function_hashes(strings.to_string(out))
		if len(c.run_fixtures) > 0 do body, _ = strings.replace(body, SINCE_NAMES_GO_HERE, since_names_table(), 1)
	}
	if debug_lines do write_debug_script(&out)
	strings.write_string(&out, extern_checks(lab_split && lab_forward_native_supported() && !debug_lines && mode == .Program))
	if !main_apart do strings.write_string(&out, body)
	if debug_lines {
		tail := mark_helpers(strings.clone(strings.to_string(out)[layout.tail:]), nil)
		resize(&out.buf, layout.tail)
		strings.write_string(&out, tail)
	}
	// A slip in one of this file's format strings shows up as `%!(...)`. Better a clear failure than confusing C errors.
	text := strings.to_string(out)
	for at := 0; at < len(text); at += 1 {
		next := strings.index_byte(text[at:], '%')
		if next < 0 do break
		at += next
		if !strings.has_prefix(text[at:], "%!(") do continue
		fmt.panicf("the code generator wrote a garbled format string, near:\n%s", text[max(at - 80, 0):min(at + 80, len(text))])
	}
	return text
}

// `sloppy test --machine`: what a test prints and its failure message go in a file while it runs, and come out as its message, on one line.
// A crash or an exit can end the whole run, which counts as failing, so that test's line is written on the way out.
MACHINE_TESTS :: `#include <time.h>
#include <unistd.h>
static FILE *sl_machine_out;
static FILE *sl_machine_capture;
static const char *sl_machine_name;
static struct timespec sl_machine_began;
static bool sl_machine_says_start; /* so that a report knows which test was running if the run ends during one */
static bool sl_machine_flaky; /* with --repeat, the test failed some of its runs and not all */

static void sl_machine_text(const char *text, size_t length) {
  for (size_t i = 0; i < length; i++) {
    switch (text[i]) {
    case '\t': fputs("\\t", sl_machine_out); break;
    case '\n': fputs("\\n", sl_machine_out); break;
    case '\r': fputs("\\r", sl_machine_out); break;
    case '\\': fputs("\\\\", sl_machine_out); break;
    default: fputc(text[i], sl_machine_out);
    }
  }
}

static void sl_machine_end(bool passed) {
  if (!sl_machine_name) return;
  fflush(stdout);
  fflush(stderr);
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  const long long ms = (long long)(now.tv_sec - sl_machine_began.tv_sec) * 1000 + (now.tv_nsec - sl_machine_began.tv_nsec) / 1000000;
  fprintf(sl_machine_out, "test\t%s\t", !passed ? (sl_machine_flaky ? "flaky" : "fail") : sl_skip_reason ? "skip" : "pass");
  sl_machine_flaky = false;
  sl_machine_text(sl_machine_name, strlen(sl_machine_name));
  fprintf(sl_machine_out, "\t%lld\t", ms);
  if (!passed) {
    static char said[1 << 16];
    const ssize_t got = pread(fileno(sl_machine_capture), said, sizeof said, 0);
    size_t length = got > 0 ? (size_t)got : 0;
    while (length > 0 && (said[length - 1] == '\n' || said[length - 1] == ' ')) length--;
    sl_machine_text(said, length);
  } else if (sl_skip_reason) {
    sl_machine_text(sl_skip_reason, strlen(sl_skip_reason));
    free(sl_skip_reason);
    sl_skip_reason = NULL;
  }
  fputc('\n', sl_machine_out);
  fflush(sl_machine_out);
  sl_machine_name = NULL;
}

static void sl_machine_on_exit(void) { sl_machine_end(false); }

static void sl_machine_start(void) {
  fflush(stdout);
  sl_machine_out = fdopen(dup(1), "w");
  sl_machine_capture = tmpfile();
  sl_machine_says_start = getenv("SLOPPY_TEST_STARTS") != NULL;
  if (!sl_machine_out || !sl_machine_capture) { fprintf(stderr, "sloppy test: can't keep what tests print\n"); exit(1); }
  setvbuf(stdout, NULL, _IONBF, 0); /* so what a test prints and what it says on failing stay in order */
  dup2(fileno(sl_machine_capture), 1);
  dup2(fileno(sl_machine_capture), 2);
  atexit(sl_machine_on_exit);
}

static void sl_machine_begin(const char *name, const char *file, int line) {
  fflush(stdout);
  fflush(stderr);
  if (sl_machine_says_start) {
    fputs("start\t", sl_machine_out);
    sl_machine_text(name, strlen(name));
    fputc('\t', sl_machine_out);
    sl_machine_text(file, strlen(file));
    fprintf(sl_machine_out, "\t%d\n", line);
    fflush(sl_machine_out);
  }
  ftruncate(fileno(sl_machine_capture), 0);
  lseek(fileno(sl_machine_capture), 0, SEEK_SET);
  sl_machine_name = name;
  clock_gettime(CLOCK_MONOTONIC, &sl_machine_began);
}

`

// What a fixture is when it's running: a task of its own, parked at `provide` until the test that made it is over. A fixture that isn't reached has none of this.
FIXTURE_TYPE :: `typedef struct SlFixture {
  struct SlFixture *previous; /* the one that was ready before it, so they end the other way around */
  SlChan *ready, *finish;
  SlScope *scope;
  const char *name;
  void (*drop)(void);
  SlString *panic;
  char *skip;
  bool started, said_ready, has_value;
  bool tasks_panicked; /* one of the tasks of the scope it provides from panicked, while the test had it or as that scope ended */
  bool failed; /* and so the test has, or that scope didn't end in time */
} SlFixture;
`

FIXTURE_DECLARATIONS :: `static SlFixture *sl_fixtures_ready;
static void sl_fixture_start(SlFixture *f, const char *name, SlClosure *task, void (*drop)(void));
static void sl_fixture_ready(SlFixture *f, bool has_value);
static void sl_fixture_provide(SlFixture *f);
static void sl_fixture_hold(SlFixture *f);
static bool sl_fixture_returned(SlFixture *f);
static void sl_fixture_wait(SlFixture *f);
static bool sl_fixtures_ended(bool passed);
`

FIXTURE_RUNTIME :: `static void sl_fixture_drop_channel(SlObj *o) {
  char left;
  while (sl_chan_pop((SlChan *)o, &left)) {}
}

static void sl_fixture_start(SlFixture *f, const char *name, SlClosure *task, void (*drop)(void)) {
  f->started = true;
  f->name = name;
  f->drop = drop;
  f->ready = sl_chan_new(1, 1, sl_fixture_drop_channel);
  f->finish = sl_chan_new(1, 1, sl_fixture_drop_channel);
  f->scope = sl_scope_new();
  sl_scope_spawn(f->scope, task);
}

static void sl_fixture_ready(SlFixture *f, bool has_value) {
  f->said_ready = true;
  f->has_value = has_value;
  f->previous = sl_fixtures_ready;
  sl_fixtures_ready = f;
  sl_chan_close(f->ready);
}

/* Parks until the test that made it is over, and being cancelled comes out of this too. */
static void sl_fixture_provide(SlFixture *f) {
  char nothing;
  sl_fixture_ready(f, true);
  sl_chan_recv(f->finish, &nothing);
}

/* provide as the last statement of a scope: the same, but a panic among that scope's tasks doesn't end it while the test is still using what it gave. That panic
 * comes out at the scope's end, and fails the test. */
static void sl_fixture_hold(SlFixture *f) {
  char nothing;
  sl_fixture_ready(f, true);
  SlDefer held = sl_defer_begin();
  sl_chan_recv(f->finish, &nothing);
  sl_defer_end(held);
  if (sl_task_interrupted()) f->tasks_panicked = true;
}

/* Once its function has returned: whether what it returned is what it gives, because it ended without saying provide. */
static bool sl_fixture_returned(SlFixture *f) {
  if (sl_unwinding == SL_UNWIND_PANIC) {
    SlString *why = sl_take_panic();
    if (f->said_ready && f->tasks_panicked) {
      fprintf(stderr, "a task of the fixture %s panicked, so the test failed: %.*s\n", f->name, (int)why->len, why->bytes);
      f->failed = true;
      sl_release(why);
    } else if (f->said_ready) {
      fprintf(stderr, "the fixture %s panicked while ending, which doesn't change how the test went: %.*s\n", f->name, (int)why->len, why->bytes);
      sl_release(why);
    } else {
      f->panic = why;
      sl_fixture_ready(f, false);
    }
    return false;
  }
  if (sl_unwinding) {
    if (!f->said_ready) sl_fixture_ready(f, false);
    return false;
  }
  return !f->said_ready;
}

static void sl_fixture_wait(SlFixture *f) {
  char nothing;
  sl_chan_recv(f->ready, &nothing);
  if (f->panic) {
    sl_retain(f->panic);
    sl_panic_string_soft(f->name, f->panic);
  }
  if (f->skip) {
    free(sl_skip_reason);
    sl_skip_reason = strdup(f->skip);
  }
}

/* After each test, whichever way it went, the last to be ready going first, as it may be using the others. */
static bool sl_fixtures_ended(bool passed) {
  if (!sl_fixtures_ready) return passed;
  SlDefer held = sl_defer_begin();
  while (sl_fixtures_ready) {
    SlFixture *f = sl_fixtures_ready;
    sl_fixtures_ready = f->previous;
    f->scope->owner = sl_current_task();
    sl_chan_close(f->finish);
    sl_scope_end(f->scope, false);
    if (f->has_value) f->drop();
    sl_release(f->ready);
    sl_release(f->finish);
    sl_release(f->scope);
    if (f->panic) sl_release(f->panic);
    if (f->failed) passed = false;
    free(f->skip);
    *f = (SlFixture){0};
  }
  sl_defer_end(held);
  return passed;
}

`

// What a fixture for the whole run needs in the program: asking the broker, and being the host. This waits on the socket, as a test has nothing else to do while it does.
RUN_FIXTURE_TYPE :: `typedef struct SlAsked { struct SlAsked *next; char *key; char *line; } SlAsked;
`

RUN_FIXTURE_DECLARATIONS :: `static SlAsked *sl_asked;
static char *sl_fixture_self;
static const char *const *sl_fixture_hashes; /* each key, then its hash, and only under --watch */
static bool sl_host_said;
static bool sl_host_skipped;
static bool sl_host_tasks_panicked; /* one of the tasks of the scope it provides from panicked, while tests had it or as that scope ended */
static bool sl_host_failed; /* and so the run has, or the scope it provides from didn't end in time */
static int sl_fixture_ask(SlString *key, SlString **said);
static void sl_host_say(const char *word, const char *text, size_t length);
static void sl_host_wait(void);
static int sl_host_finished(SlString *error);
`

RUN_FIXTURE_RUNTIME :: `#ifdef __wasi__
/* As WebAssembly there's no socket and no other process. Whatever runs this module is the broker: it answers sloppy.fixture, having started the host as
 * another instance of the module, hears what a host provides through sloppy.tell, and says through sloppy.over when the run has ended. */
__attribute__((import_module("sloppy"), import_name("fixture"))) int sl_js_fixture(const char *key, char *line, int room);
__attribute__((import_module("sloppy"), import_name("tell"))) void sl_js_tell(const char *text, int length);
__attribute__((import_module("sloppy"), import_name("over"))) int sl_js_over(void);

/* It writes as much of the line as there's room for, and says how long the line is. */
static char *sl_broker_answer(const char *key) {
  int room = 4096;
  char *line = malloc((size_t)room);
  int length = sl_js_fixture(key, line, room - 1);
  if (length >= room) {
    room = length + 1;
    line = realloc(line, (size_t)room);
    length = sl_js_fixture(key, line, room - 1);
  }
  line[length] = 0;
  return line;
}
#else
static void sl_write_all(int fd, const char *text, size_t length) {
  while (length > 0) {
    ssize_t wrote = write(fd, text, length);
    if (wrote < 0 && errno == EINTR) continue;
    if (wrote <= 0) return;
    text += wrote;
    length -= (size_t)wrote;
  }
}

static char *sl_broker_answer(const char *key) {
  const char *where = getenv("SLOPPY_TEST_BROKER");
  if (!where) return strdup("err\tnothing is keeping fixtures for this run, as it's only started by sloppy test\n");
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  struct sockaddr_un address = {0};
  address.sun_family = AF_UNIX;
  strncpy(address.sun_path, where, sizeof address.sun_path - 1);
  if (fd < 0 || connect(fd, (struct sockaddr *)&address, sizeof address) != 0) return strdup("err\tthe fixtures for this run can't be reached\n");
  char *here = getcwd(NULL, 0);
  const char *hash = "";
  for (const char *const *at = sl_fixture_hashes; at && *at; at += 2) if (strcmp(*at, key) == 0) hash = at[1];
  size_t size = strlen(key) + strlen(sl_fixture_self) + strlen(here) + strlen(hash) + 16;
  char *ask = malloc(size);
  sl_write_all(fd, ask, (size_t)snprintf(ask, size, "use\t%s\t%s\t%s\t%s\n", key, sl_fixture_self, here, hash));
  free(ask);
  free(here);
  size_t have = 0, room = 4096;
  char *line = malloc(room);
  for (;;) {
    if (have + 1 >= room) line = realloc(line, room *= 2);
    ssize_t got = read(fd, line + have, room - have - 1);
    if (got < 0 && errno == EINTR) continue;
    if (got <= 0) break;
    have += (size_t)got;
    if (memchr(line, '\n', have)) break;
  }
  close(fd);
  line[have] = 0;
  return line;
}
#endif

/* The answer's text, undoing what the host did so that it would fit on one line. */
static SlString *sl_answer_text(const char *from) {
  size_t length = strcspn(from, "\n");
  char *text = malloc(length + 1);
  size_t out = 0;
  for (size_t i = 0; i < length; i++) {
    if (from[i] == '\\' && i + 1 < length) {
      i++;
      text[out++] = from[i] == 'n' ? '\n' : from[i] == 'r' ? '\r' : from[i] == 't' ? '\t' : from[i];
    } else {
      text[out++] = from[i];
    }
  }
  SlString *made = sl_string_copy(text, (int64_t)out);
  free(text);
  return made;
}

/* 0 with what it provided as JSON, or 1 with why not. */
static int sl_fixture_ask(SlString *key, SlString **said) {
  char *name = strndup(key->bytes, (size_t)key->len);
  SlAsked *asked = sl_asked;
  while (asked && strcmp(asked->key, name) != 0) asked = asked->next;
  if (asked) {
    free(name);
  } else {
    asked = malloc(sizeof *asked);
    asked->key = name;
    asked->line = sl_broker_answer(name);
    asked->next = sl_asked;
    sl_asked = asked;
  }
  char *tab = strchr(asked->line, '\t');
  *said = sl_answer_text(tab ? tab + 1 : asked->line);
  if (strncmp(asked->line, "ok\t", 3) == 0) return 0;
  if (strncmp(asked->line, "skip\t", 5) == 0) {
    free(sl_skip_reason);
    sl_skip_reason = strndup((*said)->bytes, (size_t)(*said)->len);
  } else if (strncmp(asked->line, "panic\t", 6) == 0) {
    sl_retain(*said);
    sl_panic_string_soft("a fixture for the whole run", *said);
  }
  return 1;
}

/* A word, then the text on one line. */
static void sl_host_say(const char *word, const char *text, size_t length) {
  char *line = malloc(length * 2 + 32);
  size_t out = (size_t)sprintf(line, "%s\t", word);
  for (size_t i = 0; i < length; i++) {
    char c = text[i];
    if (c == '\\' || c == '\n' || c == '\r' || c == '\t') {
      line[out++] = '\\';
      c = c == '\n' ? 'n' : c == '\r' ? 'r' : c == '\t' ? 't' : c;
    }
    line[out++] = c;
  }
  line[out++] = '\n';
#ifdef __wasi__
  sl_js_tell(line, (int)out);
#else
  sl_write_all(3, line, out);
#endif
  free(line);
  sl_host_said = true;
}

/* Until the broker closes its end, while the fixture's other tasks go on. As WebAssembly nothing can wait on a descriptor, so it's asked every so often. A panic
 * among those tasks ends it early: what it gave can't be used now, so the broker hears at once, fails the run, and under --watch sets it up again for the next. */
static void sl_host_waiting(void);
static void sl_host_wait(void) {
  sl_host_waiting();
  if (!sl_task_interrupted()) return;
  sl_host_tasks_panicked = true;
#ifndef __wasi__
  sl_host_say("failed", "", 0); /* as WebAssembly there's no watcher to tell, and the process's end says it */
#endif
}

#ifdef __wasi__
static void sl_host_waiting(void) {
  while (!sl_js_over() && !sl_unwinding) sl_sleep_ms(5);
}
#else
static void sl_host_waiting(void) {
  char drained[64];
  fcntl(0, F_SETFL, fcntl(0, F_GETFL) | O_NONBLOCK);
  sl_fd_register(0);
  for (;;) {
    ssize_t got = read(0, drained, sizeof drained);
    if (got == 0) break;
    if (got > 0) continue;
    if (errno == EINTR) continue;
    if (errno != EAGAIN && errno != EWOULDBLOCK) break;
    if (sl_fd_wait(0, false, 0) == SL_FD_CANCELLED) break;
  }
  sl_fd_forget(0);
}
#endif

/* What the host's process does once the fixture's function has returned. What it says about a failure is only heard if it hasn't already said what it provides. */
static int sl_host_finished(SlString *error) {
  if (sl_unwinding == SL_UNWIND_PANIC) {
    SlString *why = sl_take_panic();
    if (!sl_host_said) {
      sl_host_say("panic", why->bytes, (size_t)why->len);
    } else if (sl_host_tasks_panicked) {
      fprintf(stderr, "a task of a fixture for the whole run panicked, so the run failed: %.*s\n", (int)why->len, why->bytes);
      sl_host_failed = true;
    } else {
      fprintf(stderr, "a fixture for the whole run panicked while ending: %.*s\n", (int)why->len, why->bytes);
    }
    sl_release(why);
  } else if (error && !sl_host_said && sl_skip_reason && strlen(sl_skip_reason) == (size_t)error->len && memcmp(sl_skip_reason, error->bytes, (size_t)error->len) == 0) {
    /* A whole-run fixture it used was skipped, and its try passed that on: so is this one, as one for a test would be. */
    sl_host_skipped = true;
    sl_host_say("skip", error->bytes, (size_t)error->len);
  } else if (error && !sl_host_said) {
    sl_host_say("err", error->bytes, (size_t)error->len);
  } else if (error && !sl_host_skipped) {
    fprintf(stderr, "a fixture for the whole run failed while ending: %.*s\n", (int)error->len, error->bytes);
  }
  sl_tasks_finish();
  return sl_host_failed ? 3 : 0; /* HOST_FAILED in test_broker.odin, which fails the run */
}

`

// With `--no-skips`, what's skipped has failed, as something that has to run here didn't.
SKIP_CHECK :: `static bool sl_skip_checked(bool passed) {
  if (!sl_skip_reason) return passed;
  if (!getenv("SLOPPY_TEST_NO_SKIPS")) return true; /* one that a fixture skipped has failed its try, which is what skipping it looks like */
  fprintf(stderr, "skipped, which --no-skips makes a failure: %s\n", sl_skip_reason);
  free(sl_skip_reason);
  sl_skip_reason = NULL;
  return false;
}

`

// A test with a timeout runs in a child process of its own: it can't be stopped partway in the same process, and the tests after it still have to run.
TIMED_TEST_START :: `#else
static long long sl_timed_now(void) {
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  return (long long)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

static bool sl_timed_gone(pid_t child, int *status) {
  for (;;) {
    pid_t got = waitpid(child, status, WNOHANG);
    if (got == child) return true;
    if (got == 0) return false;
    if (errno != EINTR) { *status = 1; return true; }
  }
}

static void sl_timed_nap(void) {
  struct timespec pause = {0, 2000000};
  nanosleep(&pause, NULL);
}

static bool sl_timed_test(bool (*test)(void), long long limit_ms, const char *limit) {
  char *said = sl_said_page();
  said[0] = 0;
  fflush(stdout);
  fflush(stderr);
  pid_t child = fork();
  if (child < 0) { fprintf(stderr, "sloppy test: can't start this test: %s\n", strerror(errno)); return false; }
  if (child == 0) {
`

// What a skip says, which has to get back from a child a test runs in: memory the parent and its children share. A test with a timeout and each run of
// `--repeat` use it, the first inside the second, and the innermost writes last.
SAID_PAGE :: `#ifndef __wasi__
static char *sl_said_page(void) {
  static char *said;
  if (!said) said = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
  return said;
}
#endif
`

TIMED_TEST_WAIT :: `  long long began = sl_timed_now();
  int status = 0;
  while (!sl_timed_gone(child, &status)) {
    if (sl_timed_now() - began >= limit_ms) {
      fprintf(stderr, "this test took longer than its timeout of %s\n", limit);
      kill(child, SIGTERM);
      for (int i = 0; i < 1000 && !sl_timed_gone(child, &status); i++) {
        if (i == 999) kill(child, SIGKILL);
        sl_timed_nap();
      }
      while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
      return false;
    }
    sl_timed_nap();
  }
`

// WebAssembly has no fork. Whatever runs this module runs the test in another instance of it, started with `--timed` and the test (the same number
// in every instance), and gives up on that instance when its time is up. It returns 0 if the test passed, 1 if it failed, and 2 if it was still running.
TIMED_TEST_WASI :: `#ifdef __wasi__
__attribute__((import_module("sloppy"), import_name("timed"))) int sl_js_timed(int test, int limit_ms, char *said, int room);
__attribute__((import_module("sloppy"), import_name("tell"))) void sl_js_tell(const char *text, int length);

static bool sl_timed_test(bool (*test)(void), long long limit_ms, const char *limit) {
  char said[4096]; /* what a skip says, which has to get back from the other instance */
  said[0] = 0;
  fflush(stdout);
  fflush(stderr);
  int went = sl_js_timed((int)(uintptr_t)test, limit_ms > INT_MAX ? INT_MAX : (int)limit_ms, said, (int)sizeof said - 1);
  if (went == 2) fprintf(stderr, "this test took longer than its timeout of %s\n", limit);
`

// `sloppy test --repeat N`: each run of a test is a child of the test program, so a run that crashes or is killed is one failed run, and the next
// still starts. Each run asks for its fixtures again, so it gets new ones, and a fixture of the whole run is the broker's, as it is for every test.
// What a run prints goes to files of its own, and one run's is shown: the first that failed, or the first if none did.
@(private = "file")
emit_repeat_runtime :: proc(b: ^strings.Builder) {
	strings.write_string(b, REPEAT_TESTS_START)
	strings.write_string(b, "      sl_tasks_after_fork();\n")
	if machine do strings.write_string(b, "      sl_machine_name = NULL; /* this one's parent says how it went */\n")
	strings.write_string(b, "      bool passed = test();\n")
	if machine || g.test_skips do strings.write_string(b, "      if (sl_skip_reason) strncpy(said, sl_skip_reason, 4095);\n")
	// A run ends with `_exit`, which a program's own check for what's still alive never sees, nor LeakSanitizer's at exit. So each run is checked here, as the
	// whole run is at its end, and a leak fails that run: one that only happens sometimes is flaky.
	library_ends := strings.builder_make(context.temp_allocator)
	emit_library_ends(&library_ends)
	for line in strings.split_lines(strings.trim_right(strings.to_string(library_ends), "\n"), context.temp_allocator) do if line != "" do sbprintf(b, "    %s\n", line)
	strings.write_string(b, REPEAT_TESTS_LEAKS)
	strings.write_string(b, REPEAT_TESTS_WAIT)
	// A skip says why the test didn't run, which is only so if no run of it failed.
	if machine || g.test_skips do strings.write_string(b, "  if (said[0] && sl_repeat_failures == 0) sl_skip_reason = strdup(said);\n")
	// An editor gets the count with what the run said, where the console has it on the test's line.
	if machine do strings.write_string(b, "  if (sl_repeat_failures > 0) dprintf(2, \"failed %d of %d runs\\n\", sl_repeat_failures, sl_repeat_ran);\n")
	strings.write_string(b, REPEAT_TESTS_END)
}

REPEAT_TESTS_START :: `#ifdef SL_ASAN
int __lsan_do_recoverable_leak_check(void);
#endif
static int sl_repeats = 1;
static int sl_repeat_ran, sl_repeat_failures; /* of the test that ran last, which a skip can end early */

/* What a run printed, onto this process's descriptor. */
static void sl_repeat_copy(FILE *from, int to) {
  char block[8192];
  off_t at = 0;
  for (;;) {
    ssize_t got = pread(fileno(from), block, sizeof block, at);
    if (got < 0 && errno == EINTR) continue;
    if (got <= 0) return;
    at += got;
    for (ssize_t done = 0; done < got;) {
      ssize_t wrote = write(to, block + done, (size_t)(got - done));
      if (wrote < 0 && errno == EINTR) continue;
      if (wrote <= 0) return;
      done += wrote;
    }
  }
}

static bool sl_repeated(bool (*test)(void)) {
  char *said = sl_said_page();
  said[0] = 0;
  FILE *shown[2] = {NULL, NULL};
  sl_repeat_ran = sl_repeat_failures = 0;
  for (int run = 0; run < sl_repeats && !said[0]; run++, sl_repeat_ran++) {
    FILE *out[2] = {tmpfile(), tmpfile()};
    if (!out[0] || !out[1]) {
      fprintf(stderr, "sloppy test: can't keep what this test prints: %s\n", strerror(errno));
      return false;
    }
    fflush(stdout);
    fflush(stderr);
    pid_t child = fork();
    if (child < 0) {
      fprintf(stderr, "sloppy test: can't start this test: %s\n", strerror(errno));
      return false;
    }
    if (child == 0) {
      dup2(fileno(out[0]), 1);
      dup2(fileno(out[1]), 2);
`

REPEAT_TESTS_LEAKS :: `      if (getenv("SLOPPY_CHECK_LEAKS") && sl_live_objects() != 0) {
        sl_report_leaks();
        passed = false;
      }
#ifdef SL_ASAN
      if (__lsan_do_recoverable_leak_check()) passed = false;
#endif
`

REPEAT_TESTS_WAIT :: `      fflush(stdout);
      fflush(stderr);
      _exit(passed ? 0 : 1);
    }
    int status = 0;
    while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
    bool passed = WIFEXITED(status) && WEXITSTATUS(status) == 0;
    if (WIFSIGNALED(status)) {
      lseek(fileno(out[1]), 0, SEEK_END);
      dprintf(fileno(out[1]), "this run was ended by signal %d: %s\n", WTERMSIG(status), strsignal(WTERMSIG(status)));
    }
    if (!passed) sl_repeat_failures++;
    if (run == 0 || (!passed && sl_repeat_failures == 1)) {
      if (shown[0]) fclose(shown[0]), fclose(shown[1]);
      shown[0] = out[0], shown[1] = out[1];
    } else {
      fclose(out[0]), fclose(out[1]);
    }
  }
`

REPEAT_TESTS_END :: `  fflush(stdout);
  fflush(stderr);
  sl_repeat_copy(shown[0], 1);
  sl_repeat_copy(shown[1], 2);
  fclose(shown[0]), fclose(shown[1]);
  return sl_repeat_failures == 0;
}

/* Failed some of its runs, and not all, counting one that skipped as one that didn't fail. A test that a skip made a failure, with --no-skips, or that
 * never ran, as a scenario tagged @skip doesn't, failed none of them. */
static bool sl_repeat_flaky(bool passed) { return !passed && sl_repeat_failures > 0 && sl_repeat_failures < sl_repeat_ran; }

static void sl_repeat_said(const char *name, bool passed, int *failed, int *flaky) {
  if (passed) {
    printf("ok      %s (%d runs)\n", name, sl_repeat_ran);
  } else if (sl_repeat_flaky(passed)) {
    printf("FLAKY   %s (%d of %d runs failed)\n", name, sl_repeat_failures, sl_repeat_ran);
    (*flaky)++;
  } else {
    if (sl_repeat_failures > 0) printf("FAILED  %s (%d of %d runs failed)\n", name, sl_repeat_failures, sl_repeat_ran);
    else printf("FAILED  %s\n", name);
    (*failed)++;
  }
}

`

// What an imported library holds until the end, released before anything counts what's still alive.
@(private = "file")
emit_library_ends :: proc(b: ^strings.Builder) {
	for lib in c.libraries {
		if lib.lib.at_end != "" {
			strings.write_string(b, "  SL_LIBRARY_ENDS();\n")
			return
		}
	}
}

// What a program's `main` failed with, after `error: `, as a server's log says an error (`whatFailed` in lib/http.slop): its type's name,
// as `nameOfValue` says it, then what `debug` writes of it, without the name that starts with, so its own `debug` or else its own text or
// its fields, a `Redacted` one as `***`, and what's held as an interface as that would be. A `url.Url` says no password. An `Error` and a
// primitive are said as they always were, without a name, which would say nothing `error: ` doesn't: `error: the file isn't there`.
@(private = "file")
failed_text :: proc(t: ^Type, b, value: string) -> string {
	if says_failed_as_text(t) do return interpolate_call(t, b, value)
	named := strings.builder_make(context.temp_allocator)
	failed_named(&named, t, value, "    ")
	return tprintf("{{\n    SlString *out = NULL;\n%s    SlBuilder shown;\n    sl_b_init(&shown);\n    %s\n    SlString *said = sl_b_finish(&shown);\n    sl_main_named(%s, out, said);\n    sl_release(said);\n    }}", strings.to_string(named), interpolate_call(t, "&shown", value, inside = true), b)
}

// C that sets `out` to the name `failed_text` puts first, as `value_named` does, or leaves it `NULL` for what has none.
@(private = "file")
failed_named :: proc(b: ^strings.Builder, t: ^Type, value, indent: string) {
	t := canon(t)
	if t.kind == .Set {
		sbprintf(b, "%sswitch (%s.tag) {{\n", indent, value)
		for m, i in type_members(t) {
			sbprintf(b, "%scase %d:\n", indent, i)
			failed_named(b, m, tprintf("%s.as.sl_m%d", value, i), tprintf("%s  ", indent))
			sbprintf(b, "%s  break;\n", indent)
		}
		sbprintf(b, "%s}}\n", indent)
		return
	}
	if says_failed_as_text(t) do return
	value_named(b, t, value, indent)
}

// The name `failed_text` puts first, then what `debug` wrote of the value, without the name if it starts with it as `debug` writes one,
// unqualified and without type arguments, followed by ` {`, `(` or nothing, and otherwise after `: `. As `sl_http_named` in lib/http.h.
MAIN_NAMED :: `static void sl_main_named(SlBuilder *b, SlString *name, SlString *text) {
  if (name) {
    const char *end = memchr(name->bytes, '<', (size_t)name->len), *bare;
    if (!end) end = name->bytes + name->len;
    for (bare = end; bare > name->bytes && bare[-1] != '.';) bare--;
    const size_t n = (size_t)(end - bare);
    sl_b_string(b, name);
    if ((size_t)text->len >= n && memcmp(text->bytes, bare, n) == 0 && ((size_t)text->len == n || text->bytes[n] == ' ' || text->bytes[n] == '(')) {
      sl_b_bytes(b, text->bytes + n, text->len - (int64_t)n);
      return;
    }
    sl_b_text(b, ": ");
  }
  sl_b_string(b, text);
}

`

@(private = "file")
emit_program_main :: proc(file: ^Source_File, b: ^strings.Builder) {
	f, ok := c.root.fns["main"]
	if !ok || f.decl.body == nil || f.owner != nil {
		report(file, Pos{0, 1, 1}, 1, "this program needs a `fn main()` to run", "`sloppy check` only checks it, and `sloppy test` runs its tests.")
		return
	}
	reached := len(g.reached)
	inst := instance(f, nil, nil)
	g.entry = inst.name
	defer g.lab_main = {inst, {reached, len(g.reached)}}
	ret := canon(inst.ret)
	if program_limited {
		strings.write_string(b, RULES_LIMITS)
		strings.write_string(b, LIMITED_READS)
	}
	if ret.kind == .Named && ret.info == result_info && !says_failed_as_text(ret.args[1]) do strings.write_string(b, MAIN_NAMED)
	strings.write_string(b, "int main(int argc, char **argv) {\n")
	if program_limited do strings.write_string(b, "  sl_limited_reads_start();\n  const char *unlimited = sl_rules_limited();\n  if (unlimited) {\n    fprintf(stderr, \"sloppy: --limited can't keep this program from the network and from changing files. %s\\n\", unlimited);\n    return 1;\n  }\n")
	strings.write_string(b, LETS_GO_HERE)
	args := ""
	if len(f.params) == 1 {
		list := ctype(f.params[0].type)
		sbprintf(b, "  sl_T%d *args = list_new_%d(argc);\n  for (int i = 1; i < argc; i++) list_push_%d(args, sl_string_copy_valid(argv[i], (int64_t)strlen(argv[i])));\n", list.id, list.id, list.id)
		args = "args" // the checker said if it's anything but a `List<string>`: see check_main_signature
	}
	if ret.kind == .Named && ret.info == result_info {
		ret_ct := ctype(ret)
		err := ctype(ret.args[1])
		shown := failed_text(ret.args[1], "&text", "result.as.v_f_Err.sl_p0")
		sbprintf(b, "  %s result = %s(%s);\n  if (result.tag != 0) {{\n    SlBuilder text;\n    sl_b_init(&text);\n    %s\n    SlString *s = sl_b_finish(&text);\n    fflush(stdout);%s\n    fprintf(stderr, \"error: %%.*s\\n\", (int)s->len, s->bytes);\n    sl_release(s);\n    %s\n    return 1;\n  }}\n  %s\n", ret_ct.name, inst.name, args, shown, g.tasks ? "\n    if (sl_unwinding) exit(101);" : "", release_of(err, "result.as.v_f_Err.sl_p0"), release_of(ctype(ret.args[0]), "result.as.v_f_Ok.sl_p0"))
	} else {
		ret_ct := ctype(ret)
		sbprintf(b, "  %s result = %s(%s);\n  %s\n", ret_ct.name, inst.name, args, release_of(ret_ct, "result"))
	}
	if g.tasks do strings.write_string(b, "  bool panicked = sl_tasks_finish();\n")
	emit_library_ends(b)
	strings.write_string(b, "  fflush(stdout);\n")
	strings.write_string(b, LEAK_CHECK)
	strings.write_string(b, g.tasks ? "  return panicked ? 101 : 0;\n}\n" : "  return 0;\n}\n")
}

// C's `main` among the functions, where IR can have its place, and not after them. It gives the runtime the tables that a constructor would.
@(private = "file")
lab_write_main :: proc(body: ^strings.Builder, starting: string) -> bool {
	inst := g.lab_main.inst
	if inst == nil || program_limited || debug_lines || g.lab_ref_runtime != .Shared do return false
	ends := make([dynamic]string, context.temp_allocator)
	for lib in c.libraries do if lib.lib.at_end != "" && program_reaches_library(lib.lib) do append(&ends, lib.lib.at_end)
	cycles := g.has_roots ? strings.count(strings.to_string(g.cycle_types), "\n") : 0
	memory := lab_con_main(&g, inst, starting != "", cycles, ends[:])
	if memory == nil do return false
	uses := cycles > 0 ? tprintf("  extern const SlCycleType sl_cycle_types[];\n  sl_cycles_use(sl_cycle_types, %d);\n", cycles) : ""
	if g.needs_shares do uses = tprintf("%s  extern const SlShareType sl_share_types[];\n  extern const int sl_share_count;\n  sl_shares_use(sl_share_types, sl_share_count);\n", uses)
	text, _ := strings.replace(strings.to_string(body^), LETS_GO_HERE, tprintf("%s%s", uses, starting), 1)
	start := strings.builder_len(g.funcs)
	if start > 0 && (len(g.cuts) == 0 || g.cuts[len(g.cuts)-1].end < start) do append(&g.cuts, Cut{reached = g.lab_main.reached, end = start, name = "before_main"})
	strings.write_string(&g.funcs, text)
	append(&g.cuts, Cut{reached = g.lab_main.reached, end = strings.builder_len(g.funcs), name = "main", only_function = "main", memory = memory})
	return true
}

@(private = "file")
emit_test_main :: proc(file: ^Source_File, b: ^strings.Builder) {
	// Every test program has tasks, whatever its tests do. A failed `assert`, a `snapshot` that differs or a panic in a function a test calls
	// then unwinds to the test and fails only that one, where without them it could only end the run. `generate_c` starts a test program
	// with them, so this only says so for `check`. A run that measures, with `--bench` or `--counters`, measures what the program ships with,
	// and has tasks only where that needs them, or a fixture, a `sim test` or a scenario does: there, a failure in a helper ends the run.
	if !test_measures() do g.needs_tasks = true
	if c.fixtures_used {
		g.needs_tasks = true
		g.test_skips = true
	}
	for d in c.user_ast.tests do g.needs_tasks = g.needs_tasks || d.is_sim || d.from_feature
	tag_skips := false
	for d in c.user_ast.tests do tag_skips = tag_skips || d.skipped != ""
	g.test_skips = g.test_skips || tag_skips
	names := make([dynamic]string)
	tests := make([dynamic]^Test_Decl)
	// All of them, whichever were asked for, as the choice is passed to the program when it runs: asking for others builds nothing.
	asked_for := 0
	for d in c.user_ast.tests {
		append(&tests, d)
		in_files := len(test_files) == 0
		for name in test_files do in_files = in_files || name == filepath.base(path_at(file, d.pos.offset))
		if in_files && strings.contains(d.name, test_filter) && tags_choose(d.tags) do asked_for += 1
	}
	if asked_for == 0 && (test_filter != "" || len(test_tags) + len(test_except_tags) > 0) {
		known := make(map[string]bool, context.temp_allocator)
		for d in c.user_ast.tests do for tag in d.tags do known[tag] = true
		message, help := nothing_chosen(known)
		report(file, Pos{0, 1, 1}, 1, message, help)
	}
	benches := make([dynamic]bool)
	for d in tests {
		name := aprintf("test_%d", content_id("test", d.name))
		append(&names, name)
		sbprintf(&g.protos, "static bool %s(void);\n", name)
		g.benched = false
		emit_test(d, name)
		append(&benches, g.benched)
		// Each test is a place to cut the C, as each function is, or a debug build's first file would hold all of them.
		append(&g.cuts, Cut{reached = {g.reached_from, len(g.reached)}, end = strings.builder_len(g.funcs), name = name})
	}
	// Only fixture hosts below can reach more code. Otherwise the rest is just the test runner.
	if g.no_text && len(c.run_fixtures) == 0 do return
	if machine || g.test_skips do strings.write_string(&g.protos, "static char *sl_skip_reason;\n")
	from_features := false
	for d in tests do from_features = from_features || d.from_feature
	if tag_skips do strings.write_string(b, "static bool sl_tag_skipped(const char *why) {\n  free(sl_skip_reason);\n  sl_skip_reason = strdup(why);\n  return true;\n}\n")
	if from_features {
		strings.write_string(&g.protos, "static const char *sl_step_at;\n")
		// A skip ends a test as a failure does, and isn't one.
		sbprintf(b, "static bool sl_step_said(bool passed) {{\n  if (!passed && sl_step_at%s) fprintf(stderr, \"%%s\\n\", sl_step_at);\n  sl_step_at = NULL;\n  return passed;\n}}\n", machine || g.test_skips ? " && !sl_skip_reason" : "")
	}
	test_call :: proc(name: string) -> string {
		ran := c.fixtures_used ? tprintf("sl_fixtures_ended(%s())", name) : tprintf("%s()", name)
		return g.tasks ? tprintf("%s & !sl_tasks_finish()", ran) : ran
	}
	if c.fixtures_used && g.tasks do ensure_fixture_runtime()
	for d in tests do g.test_includes = g.test_includes || d.timeout_ms > 0
	if len(c.run_fixtures) > 0 do g.test_includes = true
	if len(c.run_fixtures) > 0 && g.tasks {
		strings.write_string(&g.types, RUN_FIXTURE_TYPE)
		strings.write_string(&g.protos, RUN_FIXTURE_DECLARATIONS)
		strings.write_string(&g.funcs, RUN_FIXTURE_RUNTIME)
		append(&g.cuts, Cut{reached = {g.reached_from, len(g.reached)}, end = strings.builder_len(g.funcs), name = "sl_run_fixture_runtime"})
	}
	if machine do strings.write_string(b, MACHINE_TESTS)
	if g.test_skips do strings.write_string(b, SKIP_CHECK)
	// A `sim test` runs once per seed, and each run is the test plus its cleanup.
	seeded_call :: proc(d: ^Test_Decl, name: string) -> string {
		return d.is_sim && g.tasks ? tprintf("%s(%s_seed)", SIM_TEST_GOES_HERE, name) : test_call(name)
	}
	for d, i in tests {
		if d.is_sim && g.tasks do sbprintf(b, "static bool %s_seed(void) {{ return %s; }}\n", names[i], test_call(names[i]))
	}
	repeating := test_repeat > 1
	timed := false
	for d in tests do timed = timed || d.timeout_ms > 0
	if repeating || timed do strings.write_string(b, SAID_PAGE)
	any_timed := false
	for d, i in tests {
		if d.timeout_ms == 0 do continue
		if !any_timed {
			any_timed = true
			strings.write_string(b, TIMED_TEST_WASI)
			if g.test_skips do strings.write_string(b, "  if (said[0]) sl_skip_reason = strdup(said);\n")
			strings.write_string(b, "  return went == 0;\n}\n")
			strings.write_string(b, TIMED_TEST_START)
			if g.tasks do strings.write_string(b, "    sl_tasks_after_fork();\n")
			if machine do strings.write_string(b, "    sl_machine_name = NULL; /* this one's parent says how it went */\n")
			strings.write_string(b, ANY_DEADLINE_GOES_HERE + "    bool passed = test();\n")
			if g.test_skips do strings.write_string(b, "    if (sl_skip_reason) strncpy(said, sl_skip_reason, 4095);\n")
			strings.write_string(b, "    fflush(stdout);\n    fflush(stderr);\n    _exit(passed ? 0 : 1);\n  }\n")
			strings.write_string(b, TIMED_TEST_WAIT)
			if g.test_skips do strings.write_string(b, "  if (said[0]) sl_skip_reason = strdup(said);\n")
			strings.write_string(b, "  return WIFEXITED(status) && WEXITSTATUS(status) == 0;\n}\n#endif\n\n")
		}
		sbprintf(b, "static bool %s_limited(void) {{ return sl_snapshot_checked(%s); }}\n", names[i], seeded_call(d, names[i]))
	}
	// A panic ends the test it's in, and unwinds to here.
	// One whose snapshot differed where nothing looked, as when it was called through a function's value, has failed too.
	once_call :: proc(d: ^Test_Decl, name: string) -> string {
		call := tprintf("sl_snapshot_checked(%s)", seeded_call(d, name))
		if d.timeout_ms > 0 do call = tprintf("sl_timed_test(%s_limited, %d, %s)", name, d.timeout_ms, c_string(d.timeout_text))
		if d.from_feature do call = tprintf("sl_step_said(%s)", call)
		return call
	}
	if repeating {
		g.test_includes = true
		emit_repeat_runtime(b)
		for d, i in tests do sbprintf(b, "static bool %s_once(void) {{ return %s; }}\n", names[i], once_call(d, names[i]))
	}
	// `--only TEXT` and `--file NAME` choose tests, by name and by which of the package's files they're in, and `--shard 1/4` runs the second of every four of those,
	// for `sloppy test --jobs 4`.
	strings.write_string(b, TEST_CHOSEN)
	if test_cover do strings.write_string(b, TEST_COVER)
	if test_since && len(c.run_fixtures) > 0 do strings.write_string(b, SINCE_HOSTED)
	{
		// Every test program has this, as a call to `snapshot` can be in a function that's written after this, or behind a function's value.
		// As for the counters below: what it declares for the first time has to be visible to the linker.
		strings.write_string(b, "#pragma GCC visibility push(default)\n")
		strings.write_string(b, SNAPSHOT_C)
		strings.write_string(b, "#pragma GCC visibility pop\n")
		// And runtime/any.c, only once it's known that something reached calls `any`.
		strings.write_string(b, ANY_GOES_HERE)
	}

	counting := test_counters && !test_bench
	if test_counters || test_bench {
		code, _ := strings.replace(COUNTERS_C, "#include \"counters.h\"\n", "", 1)
		// The program's own C is hidden by now, and so would be what the system headers in this declare for the first time, which the linker then can't find
		// in libc. That's so when a library's C is compiled on its own, as with `import std/fetch`, and the program's file has fewer headers before it.
		strings.write_string(b, "#pragma GCC visibility push(default)\n")
		strings.write_string(b, code)
		strings.write_string(b, "#pragma GCC visibility pop\n")
		if counting do strings.write_string(b, "static bool sl_counters_test_ended(bool passed) { sl_counters_test_end(); return passed; }\n\n")
	}
	// Before the first test, and in a process for a fixture of the whole run. A `sim test` runs after, so these are made outside its clock and network.
	strings.write_string(b, "int main(int argc, char **argv) {\n")
	if test_cover do strings.write_string(b, "  sl_cover_start();\n")
	strings.write_string(b, LETS_GO_HERE + "  int failed = 0, ran = 0, chosen = 0, shard = 0, shards = 1;\n")
	if g.test_skips do strings.write_string(b, "  int skipped = 0;\n")
	strings.write_string(b, "  for (int i = 1; i + 1 < argc; i += 2) if (strcmp(argv[i], \"--shard\") == 0 && (sscanf(argv[i + 1], \"%d/%d\", &shard, &shards) != 2 || shards < 1 || shard < 0)) shard = 0, shards = 1;\n")
	if repeating do strings.write_string(b, "  int flaky = 0;\n  for (int i = 1; i + 1 < argc; i += 2) if (strcmp(argv[i], \"--repeat\") == 0 && atoi(argv[i + 1]) > 0) sl_repeats = atoi(argv[i + 1]);\n")
	if len(c.run_fixtures) > 0 {
		strings.write_string(b, "  static const char *const hashes[] = {" + FIXTURE_HASHES_GO_HERE + "NULL};\n  sl_fixture_hashes = hashes;\n")
		strings.write_string(b, "  sl_fixture_self = realpath(argv[0], NULL);\n  if (argc == 3 && strcmp(argv[1], \"--fixture\") == 0) {\n    bool hosted = false;\n    int failed = 0;\n")
		// A host ends as the tests do: what it failed with is released once it's been said, and so is what its libraries hold, before what's left is counted.
		for f in c.run_fixtures {
			host := instance(f.pkg.fns[strings.trim_prefix(f.name, "$fixture_use_")], nil, nil)
			ret := ctype(host.ret)
			sbprintf(b, "    if (strcmp(argv[2], %s) == 0) {{ %s r = %s(); failed = sl_host_finished(r.tag != 0 ? (SlString *)r.as.v_f_Err.sl_p0 : NULL); %s hosted = true;%s }}\n", c_string(f.decl.fixture_key), ret.name, host.name, release_of(ret, "r"), test_since ? tprintf(" sl_cover_hosted(argv[2], %s);", c_string(host.name)) : "")
		}
		strings.write_string(b, "    if (!hosted) {\n      fprintf(stderr, \"this program has no fixture %s\\n\", argv[2]);\n      return 1;\n    }\n")
		emit_library_ends(b)
		strings.write_string(b, LEAK_CHECK)
		strings.write_string(b, "    return failed;\n  }\n")
	}
	if any_timed {
		// The other instance, for one test with a timeout: its exit says how the test went, and nothing in it is counted here.
		strings.write_string(b, "#ifdef __wasi__\n  if (argc == 3 && strcmp(argv[1], \"--timed\") == 0) {\n    bool passed = ((bool (*)(void))(uintptr_t)strtoul(argv[2], NULL, 10))();\n")
		if g.test_skips do strings.write_string(b, "    if (sl_skip_reason) sl_js_tell(sl_skip_reason, (int)strlen(sl_skip_reason));\n")
		strings.write_string(b, "    fflush(stdout);\n    fflush(stderr);\n    return passed ? 0 : 1;\n  }\n#endif\n")
	}
	if machine do strings.write_string(b, "  sl_machine_start();\n")
	if machine && (test_counters || test_bench) do strings.write_string(b, "  sl_counters_out = sl_machine_out;\n  sl_counters_machine = true;\n")
	// What ran before the first test is what every test starts from.
	if test_cover do strings.write_string(b, "  for (int i = 1; i + 1 < argc; i += 2) if (strcmp(argv[i], \"--leave\") == 0) sl_cover_leave(argv[i + 1]);\n  sl_cover_dump(\"start\", \"\", true);\n")
	for d, i in tests {
		// `--bench` runs only what measures something.
		if test_bench && !benches[i] do continue
		call := repeating ? tprintf("sl_repeated(%s_once)", names[i]) : once_call(d, names[i])
		// A scenario tagged `@skip` is checked as any other, and said to be skipped rather than run.
		if d.skipped != "" do call = tprintf("sl_tag_skipped(%s)", c_string(d.skipped))
		if g.test_skips do call = tprintf("sl_skip_checked(%s)", call)
		// Counted from just before the test to just after, so what's said about it doesn't count.
		if counting do call = tprintf("(sl_counters_test_begin(), sl_counters_test_ended(%s))", call)
		count_skip := g.test_skips ? "if (passed && sl_skip_reason) skipped++; " : ""
		left := test_cover ? tprintf(" && !sl_cover_left(%s)", c_string(d.name)) : ""
		tags := len(d.tags) > 0 ? tprintf(" %s ", strings.join(d.tags, " ", context.temp_allocator)) : ""
		sbprintf(b, "  if (sl_test_chosen(argc, argv, %s, %s, %s)%s && chosen++ %% shards == shard) {{\n    ran++;\n", c_string(d.name), c_string(filepath.base(path_at(file, d.pos.offset))), c_string(tags), left)
		if test_counters || test_bench do sbprintf(b, "    sl_counters_test = %s;\n", c_string(d.name))
		{
			// Where its snapshots are kept, wherever the test program is run from.
			source := path_at(file, d.pos.offset)
			if whole, err := absolute_path(source, context.temp_allocator); err == nil do source = whole
			sbprintf(b, "    sl_test_source = %s;\n", c_string(source))
		}
		// A scenario tagged `@skip` never runs, and mustn't be said with the last test's runs.
		if repeating do strings.write_string(b, "    sl_repeat_ran = sl_repeat_failures = 0;\n")
		if test_cover do sbprintf(b, "    int failed_before = failed%s;\n", g.test_skips ? ", skipped_before = skipped" : "")
		if machine && repeating {
			sbprintf(b, "    sl_machine_begin(%s, %s, %d);\n    {{ bool passed = %s; %sbool was_flaky = sl_repeat_flaky(passed); sl_machine_flaky = was_flaky; sl_machine_end(passed); if (was_flaky) flaky++; else if (!passed) failed++; }}\n", c_string(d.name), c_string(path_at(file, d.pos.offset)), d.pos.line, call, count_skip)
		} else if machine {
			sbprintf(b, "    sl_machine_begin(%s, %s, %d);\n    {{ bool passed = %s; %ssl_machine_end(passed); if (!passed) failed++; }}\n", c_string(d.name), c_string(path_at(file, d.pos.offset)), d.pos.line, call, count_skip)
		} else if repeating {
			name := c_string(d.name)
			skip := g.test_skips ? tprintf("if (passed && sl_skip_reason) {{ printf(\"SKIP    %%s: %%s\\n\", %s, sl_skip_reason); free(sl_skip_reason); sl_skip_reason = NULL; skipped++; }} else ", name) : ""
			sbprintf(b, "    {{ bool passed = %s; %ssl_repeat_said(%s, passed, &failed, &flaky); }}\n    fflush(stdout);\n", call, skip, name)
		} else if g.test_skips {
			name := c_string(d.name)
			sbprintf(b, "    if (%s) {{ if (sl_skip_reason) {{ printf(\"SKIP    %%s: %%s\\n\", %s, sl_skip_reason); free(sl_skip_reason); sl_skip_reason = NULL; skipped++; }} else printf(\"ok      %%s\\n\", %s); }} else {{ printf(\"FAILED  %%s\\n\", %s); failed++; }}\n    fflush(stdout);\n", call, name, name, name)
		} else {
			// Flushed each time, or a test that hangs and gets killed takes the results of all the others with it.
			sbprintf(b, "    if (%s) {{ printf(\"ok      %%s\\n\", %s); }} else {{ printf(\"FAILED  %%s\\n\", %s); failed++; }}\n    fflush(stdout);\n", call, c_string(d.name), c_string(d.name))
		}
		if counting do strings.write_string(b, "    sl_counters_test_say();\n")
		// A `time.TestClock` holds the clock only for the test that made it, and a `program.stop()` applies only to the test that called it.
		if test_cover do sbprintf(b, "    sl_cover_dump(\"test\", %s, failed == failed_before%s);\n", c_string(d.name), g.test_skips ? " && skipped == skipped_before" : "")
		strings.write_string(b, g.tasks ? "    sl_clock_release();\n    sl_program_stop_release();\n  }\n" : "    sl_clock_release();\n  }\n")
	}
	// With `--repeat`, a test that failed some of its runs and not all is flaky, and counted apart from those that failed every time. The machine's
	// summary has that last, so what reads only the fields before it reads them as before.
	skipped := g.test_skips ? " - skipped" : ""
	if machine && repeating {
		sbprintf(b, "  fprintf(sl_machine_out, \"summary\\t%%d\\t%%d\\t1\\t0\\t%%d\\n\", ran - failed - flaky%s, failed, flaky);\n  fflush(sl_machine_out);\n", skipped)
	} else if machine {
		sbprintf(b, "  fprintf(sl_machine_out, \"summary\\t%%d\\t%%d\\t1\\t0\\n\", ran - failed%s, failed);\n  fflush(sl_machine_out);\n", skipped)
	} else if repeating {
		sbprintf(b, "  printf(\"%%d passed, %%d failed, %%d flaky\\n\", ran - failed - flaky%s, failed, flaky);\n  fflush(stdout);\n", skipped)
	} else {
		sbprintf(b, "  printf(\"%%d passed, %%d failed\\n\", ran - failed%s, failed);\n  fflush(stdout);\n", skipped)
	}
	emit_library_ends(b)
	strings.write_string(b, LEAK_CHECK)
	strings.write_string(b, repeating ? "  return failed || flaky ? 1 : 0;\n}\n" : "  return failed ? 1 : 0;\n}\n")
}

TEST_CHOSEN :: `/* Whether " NAME " is in a scenario's tags, which are written with a space before and after each. */
static bool sl_test_tagged(const char *tags, const char *name) {
  size_t length = strlen(name);
  for (const char *at = strstr(tags, name); at; at = strstr(at + 1, name)) {
    if (at > tags && at[-1] == ' ' && at[length] == ' ') return true;
  }
  return false;
}

static bool sl_test_chosen(int argc, char **argv, const char *name, const char *file, const char *tags) {
  bool files = false, in_one = false, tagged = false, has_tag = false;
  for (int i = 1; i + 1 < argc; i += 2) {
    if (strcmp(argv[i], "--only") == 0 && !strstr(name, argv[i + 1])) return false;
    if (strcmp(argv[i], "--file") == 0) {
      files = true;
      if (strcmp(argv[i + 1], file) == 0) in_one = true;
    }
    if (strcmp(argv[i], "--except-tag") == 0 && sl_test_tagged(tags, argv[i + 1])) return false;
    if (strcmp(argv[i], "--tag") == 0) {
      tagged = true;
      if (sl_test_tagged(tags, argv[i + 1])) has_tag = true;
    }
  }
  return (!files || in_one) && (!tagged || has_tag);
}

`

// A test program's fixtures for the whole run, each with a hash of the code it runs, so a watcher's broker can tell when one it keeps is out of date. The hash is over
// the C, as that's a function with everything that decides it, such as a schema's migrations, and it's only worked out for a watcher. Asking for a fixture only asks the
// broker, so what's done with the answer doesn't show that one depends on another, and that's said here.
FIXTURE_HASHES_GO_HERE :: "/*fixture hashes*/"

// Where `main` starts the top-level `let`s worked out at start, known only once everything's been generated. With none, it's empty.
LETS_GO_HERE :: "/*lets*/"

// Where runtime/any.c goes in a test program, and what runs a `sim test`'s seeds, which shrinks a failure if something reached calls `any`. Both are
// known only once everything's been generated, and a program that doesn't call it gets exactly what it would without them.
ANY_GOES_HERE :: "/*any*/"
SIM_TEST_GOES_HERE :: "/*sim test*/"
// And where a test with a timeout, in the process that's given it, says when that is, so shrinking stops in time to say what it found.
ANY_DEADLINE_GOES_HERE :: "/*any deadline*/"
@(private = "file")
fixture_hashes :: proc(program: string) -> string {
	if watch_inputs_fd < 0 do return ""
	definitions := c_definitions(program)
	asks := make(map[string]string, context.temp_allocator)
	hosts := make(map[^Fn_Info]string, context.temp_allocator)
	for f in c.run_fixtures {
		hosts[f] = instance(f.pkg.fns[strings.trim_prefix(f.name, "$fixture_use_")], nil, nil).name
		if asked, ok := g.plain_instances[f]; ok do asks[asked.name] = hosts[f]
	}
	b := strings.builder_make()
	for f in c.run_fixtures do sbprintf(&b, "%s, \"%x\", ", c_string(f.decl.fixture_key), c_closure_hash(definitions, hosts[f], asks))
	return strings.to_string(b)
}

// For each function's coverage byte, a number that changes if the function does, or if anything it mentions that has no byte of its own does: a test would do the
// same again if that holds for every function it entered. A fixture of the whole run counts only as the request for it, as it runs elsewhere.
@(private = "file")
cover_hashes :: proc(program: string) -> []u64 {
	definitions := c_definitions(program)
	sums := make([]u64, COVER_SLOTS)
	for name, number in hashes_by_function(definitions, cover_functions) do sums[cover_functions[name]] += number
	return sums
}

// As `cover_hashes`, but a number for each function rather than each byte, without the line that sets its byte, as which byte it has can change
// with an edit elsewhere, and without where the repository is. For `--since`: what's written by someone and differs from the same program at another
// commit has changed. A function that's made for one someone wrote, as a query's or a rule's, has no number of its own here, as no report names it: it's
// part of every function that mentions it.
@(private = "file")
function_hashes :: proc(program: string) -> map[string]u64 {
	definitions := c_definitions(program)
	stripped := make(map[string]string, len(definitions))
	for name, text in definitions do stripped[name] = since_without_top(text)
	stops := make(map[string]int, len(g.cover_taken))
	for slot, name in g.cover_taken {
		if text, found := stripped[name]; found do stripped[name], _ = strings.replace(text, tprintf("sl_cover[%d] = 1;", slot), "", 1)
		if name not_in since_parts do stops[name] = slot
	}
	return hashes_by_function(stripped, stops)
}

// For each of `stops` that's in the program, a number that changes if its C does, or that of anything it mentions that isn't one of them. A fixture of the
// whole run counts as everything its host is made of, for the function that asks for it.
@(private = "file")
hashes_by_function :: proc(definitions: map[string]string, stops: map[string]int) -> map[string]u64 {
	asks := make(map[string]string, context.temp_allocator)
	for f in c.run_fixtures {
		host := instance(f.pkg.fns[strings.trim_prefix(f.name, "$fixture_use_")], nil, nil).name
		if asked, ok := g.plain_instances[f]; ok do asks[asked.name] = host
	}
	nodes := c_graph(definitions)
	for asked, host in asks do if node, found := nodes[asked]; found do node.more = c_closure_hash(definitions, host, asks)
	for name in stops do if node, found := nodes[name]; found do node.stop = true
	sums := make(map[string]u64, len(stops))
	asking := 0
	for name in stops {
		node := nodes[name] or_continue
		asking += 1
		sums[name] = c_graph_hash(node, asking)
	}
	return sums
}

// For a fixture of the whole run, whose host is a process of its own: each byte's function and its number from `function_hashes`, so the host can say by
// name what it ran, whichever package's program it's started from.
@(private = "file")
since_names_table :: proc() -> string {
	b := strings.builder_make()
	for slot, name in g.cover_taken do sbprintf(&b, "{{%d, %s, 0x%xull}}, ", slot, c_string(name), since_hashes[name])
	return strings.to_string(b)
}

@(private = "file")
emit_test :: proc(d: ^Test_Decl, name: string) {
	gf.current_depth = 0
	live_start()
	live := make(Live)
	// A new list each time and not the last one emptied: the last program's memory may be gone, as a test's or the language server's is after it.
	gf.test_loops = {analyzing = true, around = make([dynamic]^Stmt)}
	analyze_block(d.body, &live)
	gf.test_loops.analyzing = false
	ctx := Fn_Ctx {
		ret     = t_void,
		in_test = true,
		name    = name,
		debug   = debug_lines,
		test_name = d.name,
	}
	ctx.b = strings.builder_make()
	saved := gf.fc
	gf.fc = &ctx
	defer gf.fc = saved
	if gf.test_loops.asserted {
		ctx.failed = "sl_test_failed"
		w("bool sl_test_failed = false;")
	}
	push_frame()
	if d.from_feature {
		// Its tags and `@skip` change how it's called, and not what it does, so they're in its C too, for a watched run to see they changed. They're
		// a string, which is escaped, and never a comment, which what a tag holds could end.
		if len(d.tags) > 0 do w("(void)%s;", c_string(tprintf("%s%s", strings.join(d.tags, " ", context.temp_allocator), d.skipped != "" ? ", skipped" : "")))
		// Each statement of a scenario's test is a line of its `.feature` file, which a failure names: see `sl_step_said`.
		for s in d.body.stmts {
			text := gf.file.text[s.pos.offset:]
			if newline := strings.index_byte(text, '\n'); newline >= 0 do text = text[:newline]
			w("sl_step_at = %s;", c_string(tprintf("%s:%d: the scenario failed at `%s`", path_at(gf.file, s.pos.offset), s.pos.line, strings.trim_space(text))))
			emit_stmt(s)
			if gf.fc.cut {
				gf.fc.cut = false
				break
			}
		}
	} else {
		emit_block_stmts(d.body)
	}
	pop_frame()
	w("return %s;", ctx.failed != "" ? "!sl_test_failed" : "true")
	write_function(tprintf("static bool %s(void)", name), &ctx, d.pos)
}
