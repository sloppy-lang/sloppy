package sloppy

import "core:slice"
import "core:strings"

// C callers borrow their captures. Unlike the IR makers, these constructors
// must retain each one, including repeated references to the same object.
// Keep both the entry and the drop (which can identify a cycle) per site.
lab_env_helpers :: proc(g: ^Gen) {
	if g.lab_ref_envs do return
	g.lab_ref_envs = true
	g.lab_ref_runtime = .Shared
	strings.write_string(&g.protos, `extern SlClosure *fn_0_env(size_t, void (*)(SlObj *), void *);
extern SlClosure *fn_0_env1(void (*)(SlObj *), void *, void *);
extern SlClosure *fn_0_env2(void (*)(SlObj *), void *, void *, void *);
extern SlClosure *fn_0_env3(void (*)(SlObj *), void *, void *, void *, void *);
extern SlClosure *fn_0_env4(void (*)(SlObj *), void *, void *, void *, void *, void *);
extern void *lab_ref_get_obj(void *);
`)
}

// The lab pointer layout is a closure followed by consecutive object
// pointers. Write bytes rather than aliasing their concrete types as void **.
LAB_REF_ENVS :: `
_Static_assert(sizeof(SlClosure)==24 && sizeof(void *)==8 && _Alignof(void *)==8, "closure layout");
SlClosure *fn_0_env(size_t size, void (*drop)(SlObj *), void *fn) {
  SlClosure *c = sl_alloc(size, drop);
  c->fn = fn;
  return c;
}
static inline void capture_ref(SlClosure *c, size_t i, void *p) {
  unsigned char *dst = (unsigned char *)c + sizeof(*c) + i * sizeof(p);
  for (size_t j = 0; j < sizeof(p); ++j) dst[j] = ((unsigned char *)&p)[j];
  sl_retain(p);
}
SlClosure *fn_0_env1(void (*drop)(SlObj *), void *fn, void *a) {
  SlClosure *c = fn_0_env(sizeof(*c) + sizeof(void *), drop, fn);
  capture_ref(c, 0, a);
  return c;
}
SlClosure *fn_0_env2(void (*drop)(SlObj *), void *fn, void *a, void *b) {
  SlClosure *c = fn_0_env(sizeof(*c) + 2*sizeof(void *), drop, fn);
  capture_ref(c, 0, a); capture_ref(c, 1, b);
  return c;
}
SlClosure *fn_0_env3(void (*drop)(SlObj *), void *fn, void *a, void *b, void *d) {
  SlClosure *c = fn_0_env(sizeof(*c) + 3*sizeof(void *), drop, fn);
  capture_ref(c, 0, a); capture_ref(c, 1, b); capture_ref(c, 2, d);
  return c;
}
SlClosure *fn_0_env4(void (*drop)(SlObj *), void *fn, void *a, void *b, void *d, void *e) {
  SlClosure *c = fn_0_env(sizeof(*c) + 4*sizeof(void *), drop, fn);
  capture_ref(c, 0, a); capture_ref(c, 1, b); capture_ref(c, 2, d); capture_ref(c, 3, e);
  return c;
}
`

// A callback receives the actual C values. Some IR objects are boxes
// around inline C values, and some IR integers are really pointer bits.
// Neither has this calling convention.
lab_lambda_kind :: proc(t: ^Type) -> Lab_Kind {
	if lab_simple_type(t) do return lab_kind(t)
	if !lab_result_closed(t) || !lab_move_slot_type(t) || lab_movable_owner(t) do return .Void
	ct := lab_box_ctype(t)
	if !ct.heap || !ct.rc do return .Void
	kind := lab_kind(t)
	if kind == .Obj && !lab_verify_layout(kind, lab_record_key(t)) do return .Void
	return kind
}

// Results a typed entry turns back into C, beyond lab_lambda_kind's.
lab_callback_result :: proc(t: ^Type) -> bool {
	if !lab_result_closed(t) || lab_raw_pointer(t) do return false
	if lab_movable_owner(t) do return lab_kind(t) == .Obj && lab_box_ctype(t).heap
	if lab_option_type(t) && !lab_ref_option(t) do return !lab_raw_pointer(prune(t.args[0]))
	return lab_float_word(t) || lab_char_type(t) || lab_number_type(t) || lab_ref_option(t) ||
	       lab_result_inner(t) || lab_enum(t)
}

lab_callback_return :: proc(b: ^strings.Builder, t: ^Type) {
	name := lab_box_ctype(t).name
	switch {
	case lab_float_word(t):
		strings.write_string(b, "double out; memcpy(&out, &r, sizeof out); return out;\n")
	case lab_f32_type(t):
		strings.write_string(b, "uint32_t bits = (uint32_t)r; float out; memcpy(&out, &bits, sizeof out); return out;\n")
	case lab_movable_owner(t) && !lab_ref_option(t):
		strings.write_string(b, "return r;\n")
	case lab_ref_option(t):
		sbprintf(b, "%s out = {{.tag = r == NULL}}; if (r) out.as.v_f_Some.sl_p0 = r; return out;\n", name)
	case lab_option_type(t):
		sbprintf(b, "%s out = {{.tag = r.tag}}; out.as.v_f_Some.sl_p0 = r.value; return out;\n", name)
	case lab_char_type(t) || lab_number_type(t) || lab_enum(t):
		strings.write_string(b, "return r;\n")
	case:
		lab_result_unbox(b, lab_result_box(t))
	}
}

// A payload that's inline in C, and what it's called there. An argument
// moves into the box; a capture stays the environment's, so it's copied.
Lab_Callback_Box :: struct {
	name, from: string,
	type:       ^C_Type,
	moves:      bool,
}

// Whether a lowered closure body takes one of these in a box, which what C enters makes.
lab_callback_boxed :: proc(t: ^Type) -> bool {
	if lab_float_word(t) || lab_ref_option(t) || lab_option_type(t) || lab_number_type(t) || lab_char_type(t) do return false
	return lab_result_inner(t)
}

// Bind a capture or parameter that isn't one plain word in C. `name` is
// the C value the typed entry reads it from.
lab_callback_word :: proc(l: ^Lab_Lowering, b: ^Binding, t: ^Type, name: string, takes: bool, words, keys: ^[dynamic]string, boxes: ^[dynamic]Lab_Callback_Box) -> bool {
	if !lab_result_closed(t) || lab_f32_type(t) do return false
	switch {
	case lab_unit_param(t):
		l.locals[b] = lab_argument(l, .I64, false)
		if l.gen.ir_only == nil do append(words, name)
		append(keys, "")
	case lab_ref_option(t), l.gen.ir_only != nil && lab_interface_option(t):
		l.locals[b] = lab_argument(l, .Obj, takes)
		if l.gen.ir_only == nil do append(words, aprintf("%s.tag == 0 ? %s.as.v_f_Some.sl_p0 : NULL", name, name))
		append(keys, lab_record_key(t))
	case lab_option_type(t):
		if lab_raw_pointer(prune(t.args[0])) do return false
		present := lab_argument(l, .Bool, false)
		l.options[b] = {present, lab_argument(l, .I64, false)}
		if l.gen.ir_only == nil do append(words, aprintf("%s.tag == 0", name), aprintf("%s.tag == 0 ? %s.as.v_f_Some.sl_p0 : 0", name, name))
		append(keys, "", "")
	case lab_number_type(t):
		l.numbers[b] = lab_argument(l, .I64, false)
		if l.gen.ir_only == nil do append(words, name)
		append(keys, "")
	case lab_char_type(t):
		l.chars[b] = lab_argument(l, .I64, false)
		if l.gen.ir_only == nil do append(words, name)
		append(keys, "")
	case lab_callback_boxed(t):
		// IR borrows a box, which the entry makes and lets go of.
		l.locals[b] = lab_argument(l, .Obj, false)
		if l.gen.ir_only == nil {
			box := aprintf("box%d", len(boxes))
			append(boxes, Lab_Callback_Box{box, name, lab_result_box(t), takes})
			append(words, box)
		}
		append(keys, lab_record_key(t))
	case:
		// An enum is an immortal object. A handle that only moves, as a
		// Db, is the environment's, and is lent for the call. One that's
		// an argument is the body's, which closes it.
		kind, ct := lab_kind(t, l.private_owner), lab_box_ctype(t)
		if kind != .Obj || !ct.heap || takes && !lab_enum(t) && !lab_movable_owner(t) do return false
		key := lab_record_key(t)
		if !lab_verify_layout(kind, key) do return false
		l.locals[b] = lab_argument(l, kind, takes)
		if l.gen.ir_only == nil do append(words, name)
		append(keys, key)
	}
	return true
}

// Run after the ordinary walk, with this closure's selected calls, moves
// and nested constructors still in scope. The outer method's special entry
// conventions (self, caller place, SQL, etc.) don't apply to the callback.
lab_lower_lambda :: proc(g: ^Gen, e: ^Expr, v: Lambda, res: Res_Lambda, t: ^Type, indirect: []bool, prologue: int, entry: string, captures: []^C_Type, pending: ^Lab_Callback_Entry, gap: ^Lab_Gap = nil) -> (symbol: string, direct: bool) {
	ctx := gf.fc
	n := len(res.captures)
	if gap != nil do gap.reason = slice.contains(indirect, true) ? "indirect parameter" : "lambda entry"
	if g.grew_said || ctx.callers_place || len(t.params) != len(res.params) ||
	   n + len(t.params) >= LAB_MAX_PARAMS || slice.contains(indirect, true) {
		return "", false
	}
	// One that never returns has nothing to say either.
	discard := t.ret.kind == .Void || t.ret.kind == .Never
	ret := discard ? t_void : t.ret
	result := discard ? .I64 : lab_lambda_kind(t.ret)
	// Anything else an ordinary function takes or returns goes through a
	// typed C entry, which translates it as that function's does.
	typed := false
	if result == .Void && lab_callback_result(t.ret) {
		result, typed = lab_float_word(t.ret) ? .I64 : lab_result_value_kind(t.ret), true
	}
	if result == .Void {
		if gap != nil do gap.reason, gap.detail = "result", type_name(t.ret)
		return "", false
	}
	if gap != nil do gap.reason = ""

	// With no captures, keep the borrowed self slot and use the IR
	// symbol as the entry itself. SlUnit still needs a narrowing adapter.
	bare := g.ir_only == nil && n == 0 && !discard && !typed && len(t.params) < LAB_MAX_ENTRY
	for p in t.params do if lab_lambda_kind(p) == .Void do bare = false
	params: [LAB_MAX_PARAMS]^Type
	first := bare ? 1 : n
	decl := Fn_Decl{pos = e.pos}
	f := Fn_Info{decl = &decl, ret = ret, state = .Done, borrow_state = .Done}
	inst := Instance{f = &f, ret = ret, from = ctx.from, to = ctx.to, params = params[:first+len(t.params)]}
	outer := gf.emitting
	// Strict discovery can enqueue bodies whose diagnostics outlive this
	// stack frame. Let them point to the enclosing persistent instance.
	if g.ir_only != nil {
		// A nested literal still belongs to the package that checked it,
		// including when constructing its own mutable opaque records.
		if outer != nil do f.pkg = outer.f.pkg
		inst.asked_by = outer
		if outer != nil && outer.name == "" do inst.asked_by = outer.asked_by
	}
	gf.emitting = &inst
	defer gf.emitting = outer
	l := lab_lowering_take()
	lab_begin_body(l, g, e.pos)
	defer lab_lowering_done(l)
	if g.ir_only != nil {
		lab_ir_weak_slots(l, nil, v.body)
		// Weak.new can see an outer local here. The entry only borrows
		// that capture; its owner must survive repeated invocations.
		for b in res.captures do delete_key(&l.move_bindings, b)
	}
	l.fn.result = result
	l.gap = gap
	l.captures = res.captures
	// A function in an atom's own method sees the same cell that does.
	if outer != nil do l.private_owner = lab_private_owner(outer)
	if bare {
		params[0] = t
		lab_argument(l, .Obj, false)
	}
	// Both entries need the layout keys. Only the mixed path needs
	// expressions for the C wrapper's argument words and temporary boxes.
	words := make([dynamic]string, context.temp_allocator)
	keys := make([dynamic]string, context.temp_allocator)
	boxes := make([dynamic]Lab_Callback_Box, context.temp_allocator)
	append(&keys, result == .Obj ? lab_record_key(t.ret) : "")
	if bare do append(&keys, lab_record_key(t))
	for b, i in res.captures {
		if gap != nil && b != nil do gap.reason, gap.detail = b.boxed || b.is_var ? "mutable capture" : "capture", type_name(b.type)
		if b == nil || b in l.move_bindings do return "", false
		params[i] = lab_call_type(lab_binding_type(l, b)) // `let n = if b { 1 } else { 2 }` is still a literal
		name := ctx.names[b]
		if b.boxed {
			// The environment holds the same box the enclosing function does.
			meta, ok := lab_box_meta(g, params[i])
			if !ok do return "", false
			l.box_locals[b] = Lab_Box_Local{lab_argument(l, .Obj, false), meta}
			l.box_sites[meta.name] = meta
			if g.ir_only == nil do append(&words, strings.trim_suffix(name, "->v"))
			append(&keys, meta.key)
			typed = true
			continue
		}
		if b.is_var do return "", false
		// Captures always go through an adapter. As for ordinary
		// functions, keep double bits and nominal ints in their own
		// binding maps, without widening the direct callback ABI.
		if lab_float_word(params[i]) || lab_f32_type(params[i]) {
			if lab_f32_type(params[i]) {
				l.numbers[b] = lab_argument(l, .I64, false)
				typed = true
			} else do l.floats[b] = lab_argument(l, .I64, false)
			if g.ir_only == nil do append(&words, aprintf("bits%d", i))
			append(&keys, "")
			continue
		}
		if lab_nominal_int(params[i]) && lab_nominal_int_base(params[i]) == t_int {
			l.numbers[b] = lab_argument(l, .I64, false)
			if g.ir_only == nil do append(&words, name)
			append(&keys, "")
			continue
		}
		kind := lab_lambda_kind(params[i])
		if kind == .Void {
			if !lab_callback_word(l, b, params[i], name, false, &words, &keys, &boxes) do return "", false
			typed = true
			continue
		}
		l.locals[b] = lab_argument(l, kind, false)
		if g.ir_only == nil do append(&words, name)
		append(&keys, kind == .Obj ? lab_record_key(params[i]) : "")
	}
	for b, i in res.params {
		p := t.params[i]
		if gap != nil do gap.reason, gap.detail = "parameter", type_name(p)
		if b == nil || b.boxed || b.is_var do return "", false
		actual := lab_call_type(lab_binding_type(l, b))
		// Pool.use's signature has the engine Db; the checked binding still names the schema. A named schema's
		// handle is its engine's, on PostgreSQL as on SQLite.
		if !types_equal(actual, lab_call_type(p)) &&
		   !(g.ir_only != nil && lab_schema_handle(p, actual) &&
		     (p.info.pkg == c.sql_engines["sqlite"] || p.info.pkg == c.sql_engines["postgres"])) {
			return "", false
		}
		params[first+i] = p
		kind, name := lab_lambda_kind(p), ""
		if g.ir_only == nil do name = aprintf("sl_a%d", i)
		if lab_float_word(p) || lab_f32_type(p) {
			if lab_f32_type(p) do l.numbers[b] = lab_argument(l, .I64, false)
			else do l.floats[b] = lab_argument(l, .I64, false)
			if g.ir_only == nil do append(&words, aprintf("bits_a%d", i))
			append(&keys, "")
			typed = true
			continue
		}
		if kind == .Void {
			if !lab_callback_word(l, b, p, name, true, &words, &keys, &boxes) do return "", false
			typed = true
			continue
		}
		l.locals[b] = lab_argument(l, kind, lab_reference(kind))
		if g.ir_only == nil do append(&words, name)
		append(&keys, kind == .Obj ? lab_record_key(p) : "")
	}
	if len(l.fn.params) > LAB_MAX_PARAMS do return "", false
	// An entry written without C has to reach every capture with a short offset.
	if len(l.fn.params) > LAB_MAX_ENTRY do typed = true
	if gap != nil do gap.reason, gap.detail = "", ""
	for param, i in res.params {
		if !lab_movable_owner(t.params[i]) do continue
		id := l.locals[param]
		if at, ok := slice.linear_search(l.owned[:], id); ok {
			slot := lab_db_slot(l, param, id)
			l.locals[param], l.owned[at] = slot, slot
		}
	}
	// Bind every owner before the first non-argument instruction. A
	// moved argument must stop keeping its referent alive at that read.
	for &id in l.owned {
		b: ^Binding
		for param in res.params do if at, ok := l.locals[param]; ok && at == id do b = param
		if b == nil || b not_in l.move_bindings || l.fn.code[id].op == .Slot do continue
		slot := lab_join_slot(l, l.fn.code[id].kind)
		lab_add(l, {op = .Store, a = slot, b = id})
		id, l.locals[b] = slot, slot
	}
	if lambda_appends(v) {
		if len(res.params) != 1 || res.params[0] not_in l.locals do return "", false
		l.onto, l.onto_list = v.body, l.locals[res.params[0]]
	} else do lab_cover_lambda(l, e, &inst)
	lab_scan_defer_expr(l, v.body)
	// An identity default such as `fn(E): E = e => e` can specialize to
	// never. Its parameter is a unit word, not a statement to discard.
	_, local := v.body.res.(Res_Local)
	if discard && !(g.ir_only != nil && t.ret.kind == .Never && local) {
		stmt := Stmt{pos = v.body.pos, v = Expr_Stmt{expr = v.body}}
		block := Block{stmts = {&stmt}}
		falls, ok := lab_sequence(l, &block, nil, false)
		if !ok || falls && !lab_return(l, nil) do return "", false
	} else if !lab_return(l, v.body) do return "", false
	// A C entry can pay for itself when its body can call other IR
	// definitions directly. For a leaf it just adds a call per invocation.
	// Where the program is split the entry is IR too, and there's no C left
	// for it to be compiled with.
	if gap != nil do gap.reason = "leaf"
	if g.ir_only == nil && !bare && g.lab_split_size == 0 {
		worth := false
		// Float arithmetic and boxes are calls here, but inline in C.
		for call in l.fn.calls {
			if call.instance not_in l.float_ops && !strings.has_prefix(call.instance, "fn_box_") do worth = true
		}
		if !worth do return "", false
	}
	if gap != nil do gap.reason = "incomplete"
	if !lab_complete(l) do return "", false
	for key in keys do if key != "" {
		l.fn.records = slice.clone(keys[:])
		break
	}
	l.fn.name = aprintf("lab_fn_lambda_%s", ctx.name)
	// What it's in, past the closures around it, which have no name: `closure in main`.
	if g.ir_only != nil do for in_fn := inst.asked_by; in_fn != nil; in_fn = in_fn.asked_by {
		if outer := lab_display_name(in_fn.f); outer != "" do l.fn.display = lambda_appends(v) ? outer : aprintf("closure in %s", outer)
		if in_fn.name != "" do break
	}
	if !lambda_appends(v) do lab_cover_lambda_named(l)
	if g.ir_only != nil do return l.fn.name, lab_ir_lowered(l)
	lab_publish_body(l)
	if bare do return l.fn.name, true
	// Keep the wrapper's symbol and typed prototype. Cached callers and
	// makers refer to that name whichever side of the split provides it.
	if !typed && lab_callback_entry(g, entry, &inst, &l.fn, res.captures, captures, pending) do return entry, true

	// Keep the ordinary prologue, including any folded capture. The
	// environment still owns its fields. Callback arguments transfer.
	resize(&ctx.b.buf, prologue)
	for b, i in res.captures {
		if !b.boxed && (lab_float_word(params[i]) || lab_f32_type(params[i])) {
			sbprintf(&ctx.b, "%s bits%d; memcpy(&bits%d, &%s, sizeof bits%d);\n", lab_f32_type(params[i]) ? "uint32_t" : "int64_t", i, i, ctx.names[b], i)
		}
	}
	for p, i in t.params {
		if lab_float_word(p) || lab_f32_type(p) do sbprintf(&ctx.b, "%s bits_a%d; memcpy(&bits_a%d, &sl_a%d, sizeof bits_a%d);\n", lab_f32_type(p) ? "uint32_t" : "int64_t", i, i, i, i)
	}
	sbprintf(&ctx.b, "extern %s %s(", lab_c_type(result), l.fn.name)
	for kind, i in l.fn.params do sbprintf(&ctx.b, "%s%s", i > 0 ? ", " : "", lab_c_type(kind))
	if len(l.fn.params) == 0 do strings.write_string(&ctx.b, "void")
	translate := !discard && lab_lambda_kind(t.ret) == .Void
	strings.write_string(&ctx.b, ");\n")
	for box in boxes {
		ct := box.type
		sbprintf(&ctx.b, "%s *%s = sl_alloc(sizeof(*%s), %s); %s->v = %s;", ct.held, box.name, box.name, ct.rc ? ct.held_drop : "NULL", box.name, box.from)
		if !box.moves do lab_retain_held(&ctx.b, ct, tprintf("%s->v", box.name))
		strings.write_string(&ctx.b, "\n")
	}
	sbprintf(&ctx.b, "%s%s(", translate || len(boxes) != 0 ? tprintf("%s r = ", lab_c_type(result)) : "return ", l.fn.name)
	for word, i in words do sbprintf(&ctx.b, "%s%s", i > 0 ? ", " : "", word)
	strings.write_string(&ctx.b, ");\n")
	for box in boxes do sbprintf(&ctx.b, "sl_release(%s); ", box.name)
	if translate do lab_callback_return(&ctx.b, t.ret)
	else if len(boxes) != 0 do strings.write_string(&ctx.b, "return r;\n")
	return l.fn.name, false
}

// SysV integer registers only. Replacing self with one capture also
// preserves any incoming stack arguments. Other shifts must fit entirely
// in registers. Negative offsets denote a one-byte bool, never a word.
Lab_Callback_Entry :: struct {
	name, target: string,
	count, args: int,
	offsets: [LAB_MAX_ENTRY]int,
	unit: bool, // SlUnit result widened to int64_t: narrow the low byte
	u32: bool,  // uint32_t result widened to int64_t: zero its upper half
	option: bool, // nullable reference to a two-word C Option
}

Lab_Pending_Callback :: struct {
	entry: Lab_Callback_Entry,
	span: [2]int,
}

// The first callbacks were seen before a split was certain. Drop their
// wrappers only if the remaining committed bodies alone guarantee a split.
// As for all split functions, the splitter exports the static prototype.
lab_commit_callbacks :: proc(g: ^Gen) {
	if len(g.lab_pending_callbacks) == 0 do return
	size := strings.builder_len(g.funcs)
	for p in g.lab_pending_callbacks do size -= p.span[1] - p.span[0]
	if size / g.lab_split_size < 2 do return
	for p in g.lab_pending_callbacks {
		append(&g.lab_callbacks, p.entry)
		append(&g.lab_forwards.omit, p.span)
	}
}

lab_callback_entry :: proc(g: ^Gen, entry: string, inst: ^Instance, fn: ^Lab_Function, bindings: []^Binding, captures: []^C_Type, pending: ^Lab_Callback_Entry) -> bool {
	n := len(captures)
	args := len(inst.params) - n
	if g.lab_split_size == 0 do return false
	if n + args > LAB_MAX_ENTRY do return false
	cb := Lab_Callback_Entry{name = entry, target = fn.name, count = n, args = args, unit = inst.ret.kind == .Void}
	if cb.unit {
		if fn.result != .I64 || lab_box_ctype(inst.ret).name != "SlUnit" do return false
	} else if !lab_forward_type(inst.ret, fn.result, lab_verify_key(fn.records, 0)) do return false
	offset := 24 // SlClosure, followed by the actual fields emitted in codegen
	for p, i in inst.params {
		kind := fn.params[i]
		if fn.takes[i] != (i >= n && lab_reference(kind)) do return false
		if i < n && lab_float_word(p) {
			if kind != .I64 || captures[i].name != "double" do return false
		} else if !lab_forward_type(p, kind, lab_verify_key(fn.records, i+1)) do return false
		if i >= n do continue
		// Folded defaults have a local in place of the direct field read.
		if captures[i] != lab_box_ctype(p) || gf.fc.names[bindings[i]] != tprintf("env->sl_c%d", i) do return false
		if kind == .Bool {
			cb.offsets[i] = -offset
			offset += 1
		} else {
			offset = (offset+7) &~ 7
			cb.offsets[i] = offset
			offset += 8
		}
	}
	if (strings.builder_len(g.protos) + strings.builder_len(g.funcs)) / g.lab_split_size < 2 {
		pending^ = cb
		return false
	}
	append(&g.lab_callbacks, cb)
	return true
}

LAB_CALLBACK_ABI :: `_Static_assert(sizeof(SlClosure) == 24 && offsetof(SlClosure, fn) == 16 &&
  sizeof(SlBuilder) == 144 && _Alignof(SlBuilder) == 8 &&
  sizeof(bool) == 1 && sizeof(SlUnit) == 1 && sizeof(void *) == 8 && sizeof(double) == 8 &&
  _Alignof(void *) == 8 && _Alignof(double) == 8 && _Alignof(int64_t) == 8 &&
  sizeof(struct { SlClosure c; bool b; double d; bool f; void *p; }) == 56, "lab callback layout");
`

// Function types share one C layout, so a default lambda's signature needs
// its own key across calls that substitute different argument types.
lab_signature_key :: proc(t: ^Type) -> string {
	t := prune(t)
	if t == nil || t.kind != .Fn do return type_key(t)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "fn(")
	for p, i in t.params {
		if i > 0 do strings.write_byte(&b, ',')
		strings.write_string(&b, lab_signature_key(p))
	}
	strings.write_string(&b, ")->")
	strings.write_string(&b, lab_signature_key(t.ret))
	return strings.to_string(b)
}

// A callback can take or return a closure without invoking that closure.
lab_callback_value :: proc(t: ^Type) -> bool {
	t := prune(t)
	return lab_instance_value(t) || lab_closure_type(t) || lab_number_type(t) || lab_union(t) ||
	       lab_float_type(t) || lab_f32_type(t) || lab_interface(t) || lab_held_wrapper(t) || ir_only_build && (lab_word_number(t) || lab_decimal_type(t))
}

// Self occupies the first argument slot.
lab_callback :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || t.kind != .Fn || lab_arity(t.params) + 1 > LAB_MAX_ENTRY do return false
	for p in t.params do if !lab_callback_value(p) do return false
	ret := prune(t.ret)
	return ret.kind == .Void || lab_callback_value(ret) || len(t.params) == 0 && lab_result_abi(ret)
}

lab_closure_type :: proc(t: ^Type) -> bool {
	t := prune(t)
	// Passing a closure doesn't invoke it. Its environment and entry stay
	// paired even when the return type needs an aggregate ABI in C.
	return t != nil && t.kind == .Fn && lab_result_closed(t)
}

// Recorded per expression in the ordinary walk, after the body was emitted.
// The IR only needs a typed constructor; it never sees the environment.
Lab_Closure :: struct {
	entry, env, drop: string,
	slots: [LAB_MAX_PARAMS]u8, // the bytes each capture takes in the environment: 8, 1, 16 for a nullable word, or 0 if it's none of these
	captures: int,
	signature: ^Type,
	options: []^Type, // captures restored to the environment's by-value C layout
	list: string, // borrowed immutable list supplying the single argument
	boxed: ^C_Type, // by-value result held across the guard before a push
	atom_option: ^Type, // what Atom.modify gives, which is boxed for the IR if it's of floats
}

// Only the callback ABI itself: no list fetch, payload copy, option
// packing, pointer-to-aggregate parameter or SlUnit result widening.
// lab_lambda_kind admits int, bool, string and direct counted pointers.
lab_native_indirect :: proc(c: Lab_Closure, call: ^Lab_Call) -> bool {
	if c.signature == nil do return false
	t := lab_canon(c.signature) // an inferred literal can survive in one
	if t.kind != .Fn || c.list != "" || c.boxed != nil || call.deferred || call.no_release ||
	   len(call.params) != len(t.params)+1 || len(call.takes) != len(call.params) ||
	   call.params[0] != .Obj || call.takes[0] || call.result == .Void || lab_lambda_kind(t.ret) != call.result {
		return false
	}
	for p, i in t.params {
		kind := lab_lambda_kind(p)
		if kind == .Void || kind != call.params[i+1] || call.takes[i+1] != lab_reference(kind) do return false
	}
	return true
}

lab_closure_maker :: proc(g: ^Gen, call: ^Lab_Call) -> bool {
	c := g.lab_closures[call.instance]
	n := len(call.params)
	if c.captures != n || n > 12 || len(call.records) != n+1 ||
	   c.entry == "" || c.drop == "" || call.instance != tprintf("fn_make_%s", c.entry) {
		return false
	}
	// The stub stores each argument in its field, as the C does. With only words they're one after another, which is what it does unasked.
	m := Lab_Maker{call.symbol, c.entry, c.drop == "NULL" ? "" : c.drop, n, .Closure, {}}
	at, words := 24, true
	for kind, i in call.params {
		if call.takes[i] != lab_reference(kind) do return false
		size := int(c.slots[i])
		t := c.options != nil ? c.options[i] : nil
		switch {
		case size == 0, size == 2, size == 4: return false
		case t == nil: if (size == 1) != (kind == .Bool) || size == 16 do return false
		case lab_float_word(t): if size != 8 || kind != .I64 do return false
		case lab_ref_option(t):
			f := lab_box_ctype(t)
			// The same bound as a record's, for the stub's one byte of unwind advance.
			if size != 16 || n > 8 || kind != .Obj || call.records[i+1] != lab_layout_id(f.id) || !lab_ref_option_slot(g, t, f) do return false
			m.options |= 1 << uint(i)
		case: return false
		}
		if size != 8 do words = false
		align := min(size, 8)
		at = (at + align-1) &~ (align-1)
		m.offsets[i] = i16(size == 1 ? -at : at)
		at += size
	}
	m.size = (at+7) &~ 7
	if m.size > 248 do return false
	if words do m.layout = {}
	append(&g.lab_makers, m)
	return true
}

lab_closure_convert :: proc(l: ^Lab_Lowering, e: ^Expr, id: int, from, to: ^Type) -> (result: int, success: bool) {
	if types_equal(from, to) do return id, true
	if l.early || !lab_closure_type(from) || !lab_closure_type(to) do return 0, false
	// Inferred literal parameters (e.g. [1].map) have already defaulted
	// in the entry and its layout key, but not always in the checked tree.
	if l.gen.ir_only != nil && types_equal(lab_canon(from), lab_canon(to)) do return id, true
	key_from, key_to := lab_record_key(from), lab_record_key(to)
	call := Lab_Call{instance = aprintf("fn_closure_conv_%s_%d", gf.fc.name, len(l.fn.calls)),
	                 result = .Obj, params = slice.clone([]Lab_Kind{.Obj}), takes = slice.clone([]bool{true}),
	                 records = slice.clone([]string{key_to, key_from}), args = slice.clone([]int{id})}
	return lab_shape_call(l, {.ClosureConvert, to, 0, 0, "", from}, call, int(e.pos.line)), true
}

lab_closure_value :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: int, success: bool) {
	if l.early do return 0, false
	if v, ok := e.v.(Index_Expr); ok && !v.optional do return lab_list_read(l, e, v.base, v.index)
	if v, ok := e.v.(If_Expr); ok do return lab_if_value(l, e, v, .Obj, result_type = lab_body_type(l, e))
	if v, ok := e.v.(Match_Expr); ok do return lab_match_value(l, v, .Obj, result_type = lab_body_type(l, e))
	if v, ok := e.v.(Block_Expr); ok {
		outer := len(l.owned)
		append(&l.owned, ..l.temps[:])
		clear(&l.temps)
		join := Lab_Match_Join{slot = lab_join_slot(l, .Obj), present = -1, kind = .Obj, result_type = lab_body_type(l, e)}
		falls := lab_sequence(l, v.block, nil, false, &join) or_return
		if !falls do return 0, false
		append(&l.temps, ..l.owned[outer:])
		resize(&l.owned, outer)
		return lab_join_value(l, join.slot, join.kind), true
	}
	if name, ok := gf.fc.lab_thunks[e]; ok {
		// Reuse the immortal closure selected by the ordinary walk.
		call := Lab_Call{instance = aprintf("fn_thunk_%s_%d", gf.fc.name, len(l.fn.calls)), result = .Obj, records = make([]string, 1)}
		call.records[0] = lab_record_key(lab_body_type(l, e))
		l.globals[call.instance] = name
		return lab_text_call(l, e, call), true
	}
	// A factory returns the whole closure, not the result of calling its
	// entry. lab_call checks the exact return type, even for opaque entries.
	if _, ok := e.res.(Res_Call); ok && lab_result_closed(lab_body_type(l, e)) {
		op := lab_call(l, e, false) or_return
		return lab_invoke(l, op), true
	}
	if res, ok := e.res.(Res_Value_Call); ok {
		if v, call := e.v.(Call); call do return lab_indirect(l, e, v, res)
	}
	if attempt, ok := e.v.(Try_Expr); ok && !l.early do return lab_result_try(l, attempt.value)
	if local, ok := e.res.(Res_Local); ok {
		b := local.binding
		if b != nil && b.boxed && b in l.box_locals do return lab_box_get(l, e, b)
		id, found := l.locals[b]
		if !found || b == nil || !types_equal(lab_binding_type(l, b), lab_body_type(l, e)) do return 0, false
		if l.fn.code[id].op == .Slot {
			if l.early do return 0, false
			if e in gf.fc.lab_moves do return lab_move_slot_local(l, e, id, .Obj), true
			id = lab_local_read(l, id, .Obj)
		}
		return id, l.fn.code[id].kind == .Obj
	}
	captures: []^Binding
	if res, lambda := e.res.(Res_Lambda); lambda {
		captures = res.captures
	} else if _, named := e.res.(Res_Fn); !named || l.gen.ir_only == nil do return 0, false
	closure, made := gf.fc.lab_lambdas[e]
	if l.gen.ir_only != nil {
		closure = lab_ir_lambda(l, e) or_return
		made = true
	} else if _, default := l.default_types[e]; default {
		t := lab_body_type(l, e)
		if selected, ok := gf.fc.lab_lambdas_by_type[aprintf("%p|%s", e, lab_signature_key(t))]; ok {
			closure, made = selected, true
		}
	}
	if !made || len(captures) > LAB_MAX_PARAMS do return 0, false
	n := len(captures)
	name := aprintf("fn_make_%s", closure.entry)
	// A lazy renderer can capture several inline options. Their presence
	// bits follow all the values, as for record construction.
	arity := n
	for b in captures do if !b.boxed && lab_option_type(lab_binding_type(l, b)) do arity += 1
	// More than LAB_MAX_ENTRY of them aren't for a writer's own short constructors.
	if arity > LAB_MAX_PARAMS do return 0, false
	call := Lab_Call{instance = name, symbol = name, result = .Obj, records = make([]string, arity + 1),
	                 params = make([]Lab_Kind, arity), takes = make([]bool, arity), args = make([]int, arity)}
	call.records[0] = lab_record_key(lab_body_type(l, e))
	bit := n
	for b, i in captures {
		if b.boxed {
			local, ok := l.box_locals[b]
			if !ok do return 0, false
			call.params[i], call.args[i], call.takes[i] = .Obj, local.id, true
			call.records[i + 1] = local.meta.key
			continue
		}
		if b.is_var do return 0, false
		t := lab_binding_type(l, b)
		if lab_char_type(t) || lab_number_prim(t) && !lab_f32_type(t) {
			id, ok := l.chars[b]
			if !lab_char_type(t) do id, ok = l.numbers[b]
			if !ok && (b in l.list_slots || b in l.locals) {
				// A loop's item, which is read from its list each time, as a float's is below, or kept as a local.
				read := new(Expr)
				read^ = {pos = e.pos, type = b.type, v = Ident{name = b.name}, res = Res_Local{binding = b}}
				if lab_char_type(t) do id, ok = lab_char_value(l, read)
				else do id, ok = lab_number_value(l, read, t)
			}
			if !ok do return 0, false
			call.params[i], call.args[i] = .I64, id
			continue
		}
		if lab_nominal_int(t) {
			id, ok := l.numbers[b]
			if !ok do return 0, false
			call.params[i], call.args[i] = .I64, id
			continue
		}
		if lab_option_type(t) || lab_float_word(t) || lab_f32_type(t) {
			if closure.options == nil do closure.options = make([]^Type, n)
			closure.options[i] = t
			call.params[i] = .I64
			if lab_option_type(t) {
				opt, ok := l.options[b]
				if !ok && (b in l.list_slots || b in l.locals) {
					// A loop's item, read as any option is.
					read := new(Expr)
					read^ = {pos = e.pos, type = b.type, v = Ident{name = b.name}, res = Res_Local{binding = b}}
					opt, ok = lab_option(l, read)
				}
				if !ok do return 0, false
				call.args[i], call.params[bit], call.args[bit] = opt.value, .Bool, opt.present
				bit += 1
			} else {
				bits, ok := l.floats[b]
				if lab_f32_type(t) do bits, ok = l.numbers[b]
				if !ok && b in l.list_slots {
					// A loop's item that's read from its list each time.
					read := new(Expr)
					read^ = {pos = e.pos, type = b.type, v = Ident{name = b.name}, res = Res_Local{binding = b}}
					bits, ok = lab_float_value(l, read)
				}
				if !ok do return 0, false
				call.args[i] = bits
			}
			continue
		}
		id, ok := l.locals[b]
		if !ok do return 0, false
		if (l.fn.code[id].kind == .Obj_Slot || l.fn.code[id].kind == .Str_Slot) && l.fn.code[id].op == .Slot {
			id = lab_local_read(l, id, l.fn.code[id].kind == .Str_Slot ? .Str : .Obj)
		}
		if lab_ref_option(t) || lab_aggregate_arg(t) {
			if l.fn.code[id].kind != .Obj do return 0, false
			if closure.options == nil do closure.options = make([]^Type, n)
			closure.options[i] = t
			call.params[i], call.args[i], call.takes[i] = .Obj, id, lab_ref_option(t)
			call.records[i + 1] = lab_record_key(t)
			continue
		}
		kind := lab_kind(t, l.private_owner)
		if t.kind == .Void do kind = .I64 // e.g. the item captured by Channel<void>.send
		if kind != l.fn.code[id].kind do return 0, false
		#partial switch kind {
		case .I64, .Bool, .Str:
		case .Obj:
			if !lab_instance_type(t) && !lab_closure_type(t) && !lab_erased(t) && !lab_union(t) && !lab_enum(t) &&
			   !(l.gen.ir_only != nil && lab_atom_cell(t, l.private_owner)) {return 0, false}
			call.records[i + 1] = lab_record_key(t)
		case: return 0, false
		}
		// Take a copy of each reference for the existing environment drop.
		call.params[i], call.args[i], call.takes[i] = kind, id, lab_reference(kind)
	}
	l.closures[name] = closure
	// A lambda that captures nothing is one immortal object, as the ordinary C's static closure is: see lab_ir_closure_entry.
	if _, lambda := e.res.(Res_Lambda); lambda && arity == 0 && l.gen.ir_only != nil do call.immortal = true
	append(&l.fn.calls, call)
	return lab_invoke(l, {op = .Call, kind = .Obj, a = len(l.fn.calls) - 1, line = int(e.pos.line)}), true
}

// Like call_closure, borrow self across argument evaluation and the call.
// lab_invoke guards the result and keeps a fresh closure on the cleanup path.
lab_indirect :: proc(l: ^Lab_Lowering, e: ^Expr, v: Call, res: Res_Value_Call, pushed: ^C_Type = nil) -> (result: int, success: bool) {
	t := lab_body_type(l, v.callee)
	if l.early || call_made(v) != nil || !lab_closure_type(t) || !types_equal(t.ret, lab_body_type(l, e)) ||
	   len(res.slots) != len(t.params) {
		return 0, false
	}
	self := lab_expr(l, v.callee) or_return
	return lab_indirect_call(l, e, v, res, self, pushed)
}

// The caller already evaluated the closure's self value. It is borrowed
// for the call; a fresh copy from a mutable field is owned by its caller.
lab_indirect_call :: proc(l: ^Lab_Lowering, e: ^Expr, v: Call, res: Res_Value_Call, self: int, pushed: ^C_Type = nil) -> (result: int, success: bool) {
	t := lab_body_type(l, v.callee)
	if l.early || !lab_closure_type(t) || len(res.slots) != len(t.params) do return 0, false
	if l.gen.ir_only != nil && !lab_ir_signature(l.gen, lab_canon(t)) do return 0, false
	n := 1 + lab_arity(t.params)
	if n > LAB_MAX_ENTRY do return 0, false
	// For a unary entry only, the list and index can replace the argument.
	// Match the binding itself as well as the expression: a conversion
	// would need to run before the entry takes its copy.
	slot: Lab_List_Slot
	if len(res.slots) == 1 && res.slots[0] != nil {
		if local, ok := res.slots[0].res.(Res_Local); ok {
			slot = l.list_slots[local.binding]
			if slot.key != "" && !types_equal(lab_binding_type(l, local.binding), t.params[0]) do return 0, false
		}
	}
	if slot.key != "" do n = 3
	held := pushed == nil && slot.key == "" && lab_aggregate_arg(t.ret)
	slot_held := pushed == nil && slot.key != "" && lab_aggregate_arg(t.ret)
	float_ret := lab_float_type(t.ret) || l.gen.ir_only != nil && lab_float_word(t.ret)
	if pushed == nil && !held && !slot_held && !lab_callback_value(t.ret) && !float_ret && !lab_number_type(t.ret) &&
	   !lab_char_type(t.ret) && !lab_json_wrapper(t.ret) && t.ret.kind != .Void {
		return 0, false
	}
	call := Lab_Call{result = lab_kind(t.ret),
	                 params = make([]Lab_Kind, n), takes = make([]bool, n),
	                 records = make([]string, n + 1), args = make([]int, n)}
	call.params[0], call.args[0], call.records[1] = .Obj, self, lab_record_key(t)
	// The typed bridge widens SlUnit and Char and splits option results
	// just like a direct call. lab_invoke still guards a callback panic.
	if prune(t.ret).kind == .Void || lab_char_type(t.ret) || float_ret || lab_number_type(t.ret) do call.result = .I64
	if held || lab_ref_option(t.ret) do call.result = .Obj
	boxed: ^C_Type
	if pushed != nil {
		if lab_float_type(t.ret) {
			call.result = .I64
		} else {
			call.result, call.records[0] = .Obj, aprintf("T%d", pushed.id)
			if !pushed.heap do boxed = pushed
		}
	} else if slot_held {
		call.result, call.records[0] = .Obj, lab_record_key(t.ret)
		boxed = lab_item_type(t.ret)
		if boxed == nil do return 0, false
	} else if call.result == .Obj do call.records[0] = lab_record_key(t.ret)
	if slot.key != "" {
		if !types_equal(t.params[0], lab_body_type(l, res.slots[0])) do return 0, false
		call.params[1], call.args[1], call.records[2] = .Obj, slot.holder, slot.key
		call.params[2], call.args[2] = .I64, slot.index
	} else {
		at := 1
		for arg, i in res.slots {
			if arg == nil do return 0, false
			lab_ir_move_argument(l, arg)
			p, actual := t.params[i], lab_body_type(l, arg)
			if lab_float_type(p) || l.gen.ir_only != nil && lab_float_word(p) {
				call.params[at] = .I64
				call.args[at] = lab_float_value(l, arg) or_return
				at += 1
				continue
			}
			if lab_reply_set(p) && !types_equal(p, actual) {
				// One of a set's members, or a set of fewer.
				append(&l.held_types, p)
				call.params[at], call.records[at+1] = .Obj, lab_record_key(p)
				call.args[at] = lab_set_expr(l, arg, p) or_return
				at += 1
				continue
			}
			if !types_equal(p, actual) && !(p.kind == .Named && actual.kind == .Variant && (lab_enum(p) || lab_union(p)) && lab_same_object(p, actual)) {
				return 0, false
			}
			if lab_reply_set(p) {
				// Redirects.run takes a Body by value; an error handler can
				// likewise take a Set. Lend its box; the entry receives the
				// inline tagged value.
				append(&l.held_types, p)
				call.params[at], call.records[at+1] = .Obj, lab_record_key(p)
				call.args[at] = lab_set_value(l, arg) or_return
				at += 1
				continue
			}
			if lab_interface(p) {
				append(&l.held_types, p)
				call.params[at], call.records[at+1] = .Obj, lab_record_key(p)
				call.args[at] = lab_maybe_interface(l, arg, p) or_return
				at += 1
				continue
			}
			if l.gen.ir_only != nil && lab_interface_option(p) {
				call.params[at], call.records[at+1], call.takes[at] = .Obj, lab_record_key(p), true
				call.args[at] = lab_ref_value(l, arg) or_return
				at += 1
				continue
			}
			if lab_held_wrapper(p) {
				if !types_equal(p, actual) do return 0, false
				append(&l.held_types, p)
				call.params[at], call.records[at+1] = .Obj, lab_record_key(p)
				call.args[at] = lab_expr(l, arg) or_return
				at += 1
				continue
			}
			if lab_unit_param(p) {
				call.params[at] = .I64
				call.args[at] = lab_expr(l, arg) or_return
				at += 1
				continue
			}
			if !lab_callback_value(p) && !lab_boxed_number(p) && !lab_number_type(p) && !lab_char_type(p) &&
			   !lab_json_wrapper(p) && !lab_aggregate_arg(p) && (held || !lab_float_word(p)) {
				return 0, false
			}
			at = lab_taken_argument(l, &call, at, t.params[i], arg) or_return
		}
	}
	// An argument can itself call a closure with a different prototype.
	// Allocate the bridge name only once those calls have their indices.
	name := aprintf("fn_indirect_%s_%d", gf.fc.name, len(l.fn.calls))
	call.instance, call.symbol = name, name
	if held {
		l.results[name] = {op = .Indirect, type = t.ret, signature = t}
	} else do l.closures[name] = {signature = t, list = slot.key, boxed = boxed}
	append(&l.fn.calls, call)
	kind := call.result == .Optional ? .I64 : call.result
	return lab_invoke(l, {op = .Call, kind = kind, a = len(l.fn.calls) - 1, line = int(e.pos.line)}), true
}

lab_closure_bridge :: proc(g: ^Gen, out: ^strings.Builder, name: string, call: Lab_Call) -> bool {
	closure, ok := g.lab_closures[name]
	if !ok do return false
	if strings.has_prefix(name, "fn_atom_hold_") {
		lab_atom_hold_bridge(out, closure, call)
		return true
	}
	if strings.has_prefix(name, "fn_cancel_run_") {
		lab_cancel_bridge(out, closure)
		return true
	}
	if closure.signature != nil {
		lab_callback_bridge(out, closure)
		return true
	}
	sbprintf(out, "%s *r = sl_alloc(sizeof(%s), %s); r->c.fn = (void *)%s; ", closure.env, closure.env, closure.drop, closure.entry)
	n := closure.options != nil ? len(closure.options) : len(call.params)
	bit := n
	for i in 0..<n {
		if closure.options != nil && closure.options[i] != nil {
			lab_inline_store(out, closure.options[i], tprintf("r->sl_c%d", i), i, bit)
			if lab_option_type(closure.options[i]) do bit += 1
		} else do sbprintf(out, "r->sl_c%d = sl_a%d; ", i, i)
	}
	strings.write_string(out, "return &r->c; }\n")
	return true
}

// `a?.field(args)`, where `field` holds a function. Only the present edge
// evaluates the arguments; a mutable field is copied before they run.
Lab_Lifted_Indirect :: struct {
	base_expr: ^Expr,
	inner:     ^Type,
	fn_type:   ^Type,
	field:     Field,
	base_id:   int,
	present:   int,
	pos:       Pos,
}

lab_optional_indirect_site :: proc(l: ^Lab_Lowering, e: ^Expr) -> bool {
	v, call := e.v.(Call)
	if !call do return false
	if _, ok := e.res.(Res_Value_Call); !ok do return false
	field, is_field := v.callee.v.(Field_Expr)
	if !is_field do return false
	base_type := lab_body_type(l, field.base)
	return base_type != nil && base_type.kind == .Named && base_type.info == option_info &&
	       len(base_type.args) == 1 && (field_optional(field) || chain_is_optional(field.base)) &&
	       lab_ref_option(base_type)
}

lab_lifted_indirect_base :: proc(l: ^Lab_Lowering, e: ^Expr, v: Call, res: Res_Value_Call) -> (st: Lab_Lifted_Indirect, ok: bool) {
	if l.early || call_made(v) != nil do return {}, false
	field, is_field := v.callee.v.(Field_Expr)
	if !is_field do return {}, false
	base_type := lab_body_type(l, field.base)
	if base_type == nil || base_type.kind != .Named || base_type.info != option_info || len(base_type.args) != 1 ||
	   !(field_optional(field) || chain_is_optional(field.base)) || !lab_ref_option(base_type) {
		return {}, false
	}
	t := lab_body_type(l, v.callee)
	if !lab_closure_type(t) || len(res.slots) != len(t.params) do return {}, false
	inner := prune(base_type.args[0])
	is_record := inner.kind == .Named && inner.info.kind == .Record && lab_kind(inner, l.private_owner) == .Obj &&
	             c_struct_of(inner) == nil && len(inner.args) == len(inner.info.params)
	is_union := lab_union(inner)
	if !is_record && !is_union do return {}, false
	fld, found := find_field(inner, field.name)
	if !found || !types_equal(fld.type, t) do return {}, false
	if is_union && fld.is_var do return {}, false
	id := lab_ref_value(l, field.base) or_return
	present := lab_ref_present(l, field.base, id)
	st = {field.base, inner, t, fld, id, present, e.pos}
	return st, true
}

lab_lifted_indirect_closure :: proc(l: ^Lab_Lowering, st: Lab_Lifted_Indirect) -> (int, bool) {
	if !lab_field_layout(l, st.inner) do return 0, false
	inner := lab_ref_get(l, st.base_expr, st.base_id)
	closure: int
	if lab_union(st.inner) {
		key := lab_record_key(st.inner)
		call := Lab_Call{instance = aprintf("fn_union_field_%s_%s_%d", key, lab_member(st.field.name), len(l.fn.calls)),
		                 result = .Obj, params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1),
		                 records = slice.clone([]string{lab_record_key(st.fn_type), key}), args = slice.clone([]int{inner})}
		closure = lab_shape_call(l, {.UnionField, st.inner, 0, 0, st.field.name, st.fn_type}, call, int(st.pos.line))
	} else {
		get := Lab_Field{owner = lab_record_key(st.inner), member = lab_member(st.field.name),
		                 result = .Obj, record = lab_record_key(st.fn_type), mutable = st.field.is_var}
		closure = lab_project(l, inner, get)
	}
	if !st.field.is_var {
		lab_add(l, {op = .Retain, a = closure})
		append(&l.temps, closure)
	}
	return closure, true
}

// Boxed and nullable results of an optional function-field call.
lab_indirect_optional :: proc(l: ^Lab_Lowering, e: ^Expr, v: Call, res: Res_Value_Call) -> (result: int, success: bool) {
	st, ok := lab_lifted_indirect_base(l, e, v, res)
	if !ok do return 0, false
	et := lab_body_type(l, e)
	if et.kind == .Void {
		zero := lab_add(l, {op = .Const, kind = .I64})
		miss := lab_add(l, {op = .Unless, a = st.present, target = -1})
		start := len(l.temps)
		closure, valid := lab_lifted_indirect_closure(l, st)
		if !valid do return 0, false
		_, called := lab_indirect_call(l, e, v, res, closure)
		if !called do return 0, false
		lab_release(l, l.temps[start:])
		resize(&l.temps, start)
		l.fn.code[miss].target = len(l.fn.code)
		return zero, true
	}
	if lab_ref_option(et) {
		slot := lab_join_slot(l, .Obj)
		miss := lab_add(l, {op = .Unless, a = st.present, target = -1})
		start := len(l.temps)
		closure, valid := lab_lifted_indirect_closure(l, st)
		if !valid do return 0, false
		id, called := lab_indirect_call(l, e, v, res, closure)
		if !called do return 0, false
		ret := st.fn_type.ret
		if !lab_ref_option(ret) do id = lab_ref_some(l, e, et, id)
		lab_take(l, id)
		lab_join_store(l, slot, id, .Obj)
		lab_release(l, l.temps[start:])
		resize(&l.temps, start)
		done := lab_add(l, {op = .Jump})
		l.fn.code[miss].target = len(l.fn.code)
		none := lab_ref_none(l, e, lab_record_key(et))
		lab_take(l, none)
		lab_join_store(l, slot, none, .Obj)
		l.fn.code[done].target = len(l.fn.code)
		return lab_join_value(l, slot, .Obj), true
	}
	if lab_held_option(et) {
		slot := lab_join_slot(l, .Obj)
		miss := lab_add(l, {op = .Unless, a = st.present, target = -1})
		start := len(l.temps)
		closure, valid := lab_lifted_indirect_closure(l, st)
		if !valid do return 0, false
		id, called := lab_indirect_call(l, e, v, res, closure)
		if !called do return 0, false
		ret := st.fn_type.ret
		if !types_equal(et, ret) {
			if lab_result_option(et) || lab_set_option(et) {
				if !lab_aggregate_arg(ret) do return 0, false
				id = lab_result_part(l, e, .Ok, id)
			} else if lab_numeric_option(et) && (lab_float_type(ret) || lab_f32_type(ret) || lab_number_type(ret)) {
				id = lab_result_part(l, e, .Some_Word, id)
			} else if lab_nested_option(et) {
				if lab_option_type(ret) {
					opt := lab_option_pair(l, id)
					id = lab_result_part(l, e, .Ok, opt.value, present = opt.present)
				} else do id = lab_result_part(l, e, .Ok, id)
			} else do return 0, false
		}
		lab_take(l, id)
		lab_join_store(l, slot, id, .Obj)
		lab_release(l, l.temps[start:])
		resize(&l.temps, start)
		done := lab_add(l, {op = .Jump})
		l.fn.code[miss].target = len(l.fn.code)
		none := lab_result_part(l, e, .None, -1)
		lab_take(l, none)
		lab_join_store(l, slot, none, .Obj)
		l.fn.code[done].target = len(l.fn.code)
		return lab_join_value(l, slot, .Obj), true
	}
	return 0, false
}

// A scalar optional result is two words, as for lab_option.
lab_indirect_optional_pair :: proc(l: ^Lab_Lowering, e: ^Expr, v: Call, res: Res_Value_Call) -> (result: Lab_Option, success: bool) {
	st, ok := lab_lifted_indirect_base(l, e, v, res)
	if !ok do return {}, false
	et := lab_body_type(l, e)
	if !lab_option_type(et) do return {}, false
	slot_present := lab_join_slot(l, .Bool)
	slot_value := lab_join_slot(l, .I64)
	miss := lab_add(l, {op = .Unless, a = st.present, target = -1})
	start := len(l.temps)
	closure, valid := lab_lifted_indirect_closure(l, st)
	if !valid do return {}, false
	id, called := lab_indirect_call(l, e, v, res, closure)
	if !called do return {}, false
	ret := st.fn_type.ret
	if lab_option_type(ret) {
		opt := lab_option_pair(l, id)
		lab_join_store(l, slot_present, opt.present, .Bool)
		lab_add(l, {op = .Store, a = slot_value, b = opt.value})
	} else {
		if !lab_option_word(ret) do return {}, false
		lab_join_store(l, slot_present, st.present, .Bool)
		lab_join_store(l, slot_value, id, l.fn.code[id].kind)
	}
	lab_release(l, l.temps[start:])
	resize(&l.temps, start)
	l.fn.code[miss].target = len(l.fn.code)
	return {lab_join_value(l, slot_present, .Bool), lab_join_value(l, slot_value, .I64)}, true
}
