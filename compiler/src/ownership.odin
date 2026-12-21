package sloppy

// Liveness and ownership: which parameters a function only reads and so is lent, what's live where, and what can be changed in place.
// Apart from codegen.odin so they outlive the C generator.

import "base:intrinsics"
import "core:slice"
import "core:strings"

// One of the built-ins that copy what they're called on if anything else holds it, and run no Sloppy.
makes_a_changed_copy :: proc(res: Res_Call) -> bool {
	if res.receiver == nil || res.f.decl.body != nil || res.f.owner == nil || !res.f.owner.is_prelude do return false
	switch tprintf("%s.%s", res.f.owner.name, res.f.name) {
	case "List.add", "Map.put", "Map.remove", "Set.add", "Set.remove": return true
	}
	return false
}

// Whether two expressions are the same local or the same chain of fields off it, so reading one is reading the other.
same_place :: proc(a, b: ^Expr) -> bool {
	#partial switch x in a.v {
	case Ident:
		y, is_ident := b.v.(Ident)
		res_a, a_local := a.res.(Res_Local)
		res_b, b_local := b.res.(Res_Local)
		return is_ident && x.name == y.name && a_local && b_local && res_a.binding == res_b.binding
	case Field_Expr:
		y, is_field := b.v.(Field_Expr)
		return is_field && !field_optional(x) && !field_optional(y) && x.name == y.name && same_place(x.base, y.base)
	}
	return false
}

// `self.xs = self.xs.add(x)`, which would copy the list every time, because the field still holds it while it's being added to. A local gets
// this by moving, except one a closure can see. These built-ins run no Sloppy, so nothing can see the field empty in between.
replaces_receiver :: proc(v: Assign_Stmt) -> bool {
	res, is_call := v.value.res.(Res_Call)
	if !is_call || !makes_a_changed_copy(res) do return false
	if target, is_local := v.target.res.(Res_Local); is_local && !target.binding.boxed do return false
	return same_place(v.target, res.receiver)
}

// What a `for` names for each item: its position, if it has one, and then the item, or the names its pattern gives the pieces of it.
loop_bindings :: proc(s: ^Stmt, out: ^[dynamic]^Binding) {
	v := s.v.(For_Stmt)
	if for_index_name(v) != "" && for_index_name(v) != "_" do append(out, c.bindings[rawptr(uintptr(s) + 2)])
	if !strings.has_prefix(v.name, "$item") {
		if v.name != "_" do append(out, c.bindings[s])
		return
	}
	// The pattern is a `let` at the top of the body: see the parser.
	let := v.body.stmts[0].v.(Let_Stmt)
	keys := make([dynamic]rawptr, context.temp_allocator)
	pattern_binding_keys(let_pattern(let), &keys)
	for key in keys {
		b, ok := c.bindings[key]
		if !ok || b.name == "_" || slice.contains(out[:], b) do continue
		append(out, b)
	}
}

// `id.value`, which reads what a type of one value holds. That's `id` in memory, so it's `id`'s place, to borrow from as `self` in a rule was,
// and when it's kept, it's `id` itself, moved if that's its last use, as `int(id)` was.
is_held_read :: proc(e: ^Expr) -> bool {
	v, is_field := e.v.(Field_Expr)
	if !is_field || field_optional(v) || v.base.type == nil do return false
	return reads_held(prune(v.base.type), v.name)
}

// A pattern that takes something apart reaches into its type too, with no expression of that type for `reach` to see: a tuple inside a
// variant's payload, as `.Item((settings, problems))` has, is only ever a place.
reach_type :: proc(type: ^Type) {
	if g.no_text || type == nil || type.kind == .Prim do return
	t := mono(type)
	if t.canon_id == 0 || t.kind == .Prim do return
	if n := len(g.reached); n > g.reached_from && g.reached[n - 1] == t.canon_id do return
	append(&g.reached, t.canon_id)
}

// Reading a field: a record's directly, and one that every variant has by checking which variant it is.
field_place :: proc(base: string, t: ^Type, name: string, pos := Pos{}) -> string {
	if discard_temps() do return "field"
	t := canon(t)
	#partial switch t.kind {
	case .Prim:
		if t.prim == .Decimal do return tprintf("sl_dec_%s_of(%s)", name, base)
		return tprintf("%s->len", base)
	case .Named, .Variant:
		// Worked out from its ends, as nothing stores it.
		if t.info.is_prelude && t.info.name == "Range" && name == "length" do return tprintf("SL_RANGE_LENGTH(%s->f_from, %s->f_to, %s->f_inclusive, %s)", base, base, base, where_text(pos))
		if t.info.kind == .Record {
			place := tprintf("%s->%s", base, c_field(name))
			return place
		}
		if reads_held(t, name) do return base
		if t.info.is_prelude && (t.info.name == "Bytes" || t.info.name == "MutBytes") && name == "length" do return tprintf("%s->len", base)
		if t.kind == .Variant {
			variant := t.info.variants[t.variant]
			// `square[0]`, what it holds by position.
			if len(variant.payload) > 0 && len(name) > 0 && name[0] >= '0' && name[0] <= '9' do return tprintf("%s%sas.%s.sl_p%s", base, is_by_value_union(t.info) ? "." : "->", c_variant(variant.name), name)
			return tprintf("%s->as.%s.%s", base, c_variant(variant.name), c_field(name))
		}
		// Whichever variants have it. The checker made sure the value can only be one of those.
		b := strings.builder_make(context.temp_allocator)
		count := 0
		for variant, i in t.info.variants {
			has := false
			for f in variant.fields do has = has || f.name == name
			if !has do continue
			if count > 0 do strings.write_string(&b, " : ")
			sbprintf(&b, "%s->tag == %d ? %s->as.%s.%s", base, i, base, c_variant(variant.name), c_field(name))
			count += 1
		}
		text := strings.to_string(b)
		// The last option needs no test.
		last := strings.last_index(text, "?")
		if count > 0 {
			last_colon := strings.last_index(text, " : ")
			head := last_colon >= 0 ? strings.concatenate({text[:last_colon], " : "}) : ""
			return strings.clone(tprintf("(%s%s)", head, strings.trim_space(text[last + 1:])))
		}
	case .Set:
		b := strings.builder_make(context.temp_allocator)
		strings.write_byte(&b, '(')
		for m, i in type_members(t) {
			inner := field_place(tprintf("%s.as.sl_m%d", base, i), m, name)
			if i < len(type_members(t)) - 1 {
				sbprintf(&b, "%s.tag == %d ? %s : ", base, i, inner)
			} else {
				strings.write_string(&b, inner)
			}
		}
		strings.write_byte(&b, ')')
		return strings.clone(strings.to_string(b))
	}
	return "0 /* no such field */"
}

// The lists in `xs[i]` whose check `loop_in_range` left out, so `sloppy loops` says nothing of them. Only kept for that.
index_check_left_out: map[^Expr]bool

// `r = r with { names: r.names.put(k, v) }`, which would copy the map every time, because the record still holds it while it's being added to. If nothing else has the
// record, nothing can see it either, so the map's taken out of it for the call, and the record itself is reused.
changes_one_of_its_fields :: proc(v: With_Expr) -> bool {
	if len(v.fields) != 1 do return false
	value := v.fields[0].value
	res, is_call := value.res.(Res_Call)
	if !is_call || !makes_a_changed_copy(res) do return false
	receiver, is_field := res.receiver.v.(Field_Expr)
	return is_field && !field_optional(receiver) && receiver.name == v.fields[0].name && same_place(receiver.base, v.base)
}

// Which walk through a function the numbers are for, and how many it's given out. A local is numbered when first seen, as a function's
// declarations aren't listed anywhere, and its number holds only for that walk.
@(private = "file")
live_walk: int
@(private = "file")
live_slots: int

live_start :: proc() {
	live_walk += 1
	live_slots = 0
}

@(private = "file")
live_slot :: proc(b: ^Binding) -> (word: int, bit: u64) {
	if b.live_walk != live_walk {
		b.live_walk = live_walk
		b.live_slot = live_slots
		live_slots += 1
	}
	return b.live_slot >> 6, 1 << u64(b.live_slot & 63)
}

@(private = "file")
live_has :: proc(live: Live, b: ^Binding) -> bool {
	word, bit := live_slot(b)
	return word < len(live) && live[word] & bit != 0
}

@(private = "file")
live_add :: proc(live: ^Live, b: ^Binding) {
	word, bit := live_slot(b)
	for len(live) <= word do append(live, 0)
	live[word] |= bit
}

@(private = "file")
live_remove :: proc(live: ^Live, b: ^Binding) {
	if b == nil do return
	word, bit := live_slot(b)
	if word < len(live) do live[word] &~= bit
}

// How many are live, which only grows as a loop's body is walked again.
@(private = "file")
live_count :: proc(live: Live) -> int {
	n := 0
	for word in live do n += int(intrinsics.count_ones(word))
	return n
}

@(private = "file")
live_copy :: proc(live: Live) -> Live {
	out := make(Live, len(live))
	copy(out[:], live[:])
	return out
}

@(private = "file")
live_union :: proc(into: ^Live, other: Live) {
	for len(into) < len(other) do append(into, 0)
	for word, i in other do into[i] |= word
}

analyze_fn :: proc(f: ^Fn_Info) {
	if f.analyzed do return
	lab_tree_write("analysis", f)
	f.analyzed = true
	if f.decl.body == nil do return
	param_borrowed(f, 0) // so that it knows, before this looks, which of its parameters can't be moved
	gf.current_depth = 0
	live_start()
	live := make(Live)
	analyze_block(f.decl.body, &live)
}

@(private = "file")
analyze_test_loop :: proc(s: ^Stmt) -> bool {
	if !gf.test_loops.analyzing || gf.current_depth != 0 do return false
	append(&gf.test_loops.around, s)
	return true
}

analyze_block :: proc(b: ^Block, live: ^Live) {
	// First, because the walk backwards reaches what comes after a `defer` before the `defer`.
	for s in b.stmts {
		d, is_defer := s.v.(Defer_Stmt)
		if !is_defer do continue
		saved := gf.reading_defer
		gf.reading_defer = true
		ignored := make(Live)
		analyze_expr(d.expr, &ignored)
		gf.reading_defer = saved
	}
	for i := len(b.stmts) - 1; i >= 0; i -= 1 do analyze_stmt(b.stmts[i], live)
}

// Whether `borrow` hands this back as text to read later, after the rest of the expression has run, so its locals have to survive that.
borrows_in_place :: proc(e: ^Expr) -> bool {
	#partial switch v in e.v {
	case Ident:
		_, is_local := e.res.(Res_Local)
		return is_local
	case Field_Expr:
		if field_optional(v) || chain_is_optional(e) do return false
		#partial switch _ in e.res {
		case Res_Unit, Res_Fn, Res_Const:
			return false
		}
		return borrows_in_place(v.base)
	}
	return false
}

// `first` is borrowed, and `then` is worked out before it's read. Walking backwards, what's read last comes first.
@(private = "file")
analyze_borrowed :: proc(first, then: ^Expr, live: ^Live) {
	if borrows_in_place(first) {
		analyze_expr(first, live)
		analyze_expr(then, live)
	} else {
		analyze_expr(then, live)
		analyze_expr(first, live)
	}
}

// Twice, as what the second iteration needs is only known from the first. `live` holds what's needed at the top of the loop.
@(private = "file")
analyze_loop :: proc(body: ^Block, binding: ^Binding, cond: ^Expr, live: ^Live) {
	saved := gf.current_loop
	after := live_copy(live^)
	for _ in 0 ..< 2 {
		before := live_count(live^)
		gf.current_loop = {after, live^}
		inner := live_copy(live^)
		analyze_block(body, &inner)
		live_remove(&inner, binding)
		// The condition can go either way, and its last use isn't the last if the loop ends there, however sure the body is to assign it again.
		live_union(&inner, after)
		analyze_expr(cond, &inner)
		live_union(live, inner)
		// Going around again would see the same thing. Nothing is asked twice, or nested loops would take twice as long for each level deeper.
		if live_count(live^) == before do break
	}
	gf.current_loop = saved
}

@(private = "file")
analyze_stmt :: proc(s: ^Stmt, live: ^Live) {
	switch v in s.v {
	case Let_Stmt:
		if b, ok := c.bindings[s]; ok do live_remove(live, b)
		if let_pattern(v) != nil do forget_pattern(let_pattern(v), live)
		if v.otherwise != nil {
			branch := make(Live)
			analyze_block(v.otherwise, &branch)
			live_union(live, branch)
		}
		analyze_expr(v.value, live)
	case Assign_Stmt:
		#partial switch target in v.target.v {
		case Ident:
			if res, ok := v.target.res.(Res_Local); ok && v.op == .Set && !res.binding.boxed do live_remove(live, res.binding)
			if v.op != .Set do analyze_expr(v.target, live)
		case Field_Expr:
			// A base that isn't a place, like `app.tab()` in `app.tab().n = app.tab().n - 1`, runs before the value, so it's the value that
			// has the last use of `app`.
			analyze_borrowed(target.base, v.value, live)
			return
		case Index_Expr:
			// In the order gen_assign reads them, backwards.
			if borrows_in_place(target.base) do analyze_expr(target.base, live)
			analyze_expr(v.value, live)
			analyze_expr(target.index, live)
			if !borrows_in_place(target.base) do analyze_expr(target.base, live)
			return
		}
		analyze_expr(v.value, live)
	case Expr_Stmt:
		analyze_expr(v.expr, live)
	case Return_Stmt:
		clear(live)
		if v.value != nil do analyze_expr(v.value, live)
	case Jump_Stmt:
		clear(live)
		live_union(live, v.is_continue ? gf.current_loop.head : gf.current_loop.after)
	case While_Stmt:
		pushed := analyze_test_loop(s)
		analyze_loop(v.body, c.bindings[s], v.cond, live)
		if pushed do pop(&gf.test_loops.around)
	case For_Stmt:
		lend_loop_item(c.bindings[s], v)
		pushed := analyze_test_loop(s)
		analyze_loop(v.body, c.bindings[s], nil, live)
		if pushed do pop(&gf.test_loops.around)
		analyze_expr(v.iterable, live)
	case Defer_Stmt:
		analyze_expr(v.expr, live)
	case Assert_Stmt:
		around := gf.test_loops.around[:]
		if gf.test_loops.analyzing && gf.current_depth == 0 && len(around) > 0 {
			if _, in_for := around[len(around) - 1].v.(For_Stmt); in_for {
				gf.test_loops.asserted = true
				names := make([dynamic]^Binding, context.temp_allocator)
				for l in around do if _, is_for := l.v.(For_Stmt); is_for do loop_bindings(l, &names)
				for b in names do live_add(live, b)
			}
		}
		analyze_expr(v.cond, live)
	case Scope_Stmt:
		analyze_block(v.body, live)
	}
}

@(private = "file")
forget_pattern :: proc(p: ^Pattern, live: ^Live) {
	keys := make([dynamic]rawptr, context.temp_allocator)
	pattern_binding_keys(p, &keys)
	for key in keys {
		if b, ok := c.bindings[key]; ok do live_remove(live, b)
	}
}

@(private = "file")
analyze_exprs_reversed :: proc(exprs: []^Expr, live: ^Live) {
	for i := len(exprs) - 1; i >= 0; i -= 1 {
		if exprs[i] != nil do analyze_expr(exprs[i], live)
	}
}

analyze_expr :: proc(e: ^Expr, live: ^Live) {
	if e == nil do return
	switch v in e.v {
	case Int_Lit, Char_Lit, Float_Lit, Bool_Lit, Dot_Name, Path_Expr, Into_Expr: // a path is a `FieldPath` literal by now, and `into` a literal
	case String_Lit:
		for i := len(v.parts) - 1; i >= 0; i -= 1 do analyze_expr(v.parts[i], live)
	case List_Lit:
		analyze_exprs_reversed(v.items, live)
	case Ident:
		if res, ok := e.res.(Res_Local); ok {
			b := res.binding
			if gf.reading_defer do b.no_move = true
			e.moves = b.lambda_depth == gf.current_depth && !b.boxed && !b.no_move && !live_has(live^, b)
			live_add(live, b)
		}
	case Field_Expr:
		analyze_expr(v.base, live)
	case Call:
		switch res in e.res {
		case Res_Call:
			// An optional call's arguments only run if there's a value, so they're a branch.
			callee, _ := v.callee.v.(Field_Expr)
			optional := res.receiver != nil && (field_optional(callee) || chain_is_optional(res.receiver))
			if optional {
				branch := live_copy(live^)
				analyze_exprs_reversed(res.slots, &branch)
				live_union(live, branch)
				if res.receiver != nil do analyze_expr(res.receiver, live)
				break
			}
			// What's lent in place is read at the call, after everything else here, so it comes first walking backwards.
			offset := res.f.has_self ? 1 : 0
			if res.receiver != nil && lends_in_place(v, res, 0) do analyze_expr(res.receiver, live)
			for i := len(res.slots) - 1; i >= 0; i -= 1 {
				if lends_in_place(v, res, i + offset) do analyze_expr(res.slots[i], live)
			}
			for i := len(res.slots) - 1; i >= 0; i -= 1 {
				if res.slots[i] != nil && !lends_in_place(v, res, i + offset) do analyze_expr(res.slots[i], live)
			}
			if res.receiver != nil && !lends_in_place(v, res, 0) do analyze_expr(res.receiver, live)
		case Res_Variant_Call:
			analyze_exprs_reversed(res.slots, live)
		case Res_Value_Call:
			// As with an optional method call, the arguments of `a?.run(x)` are a branch.
			if chain_is_optional(v.callee) {
				branch := live_copy(live^)
				analyze_exprs_reversed(res.slots, &branch)
				live_union(live, branch)
				analyze_expr(v.callee, live)
				break
			}
			if borrows_in_place(v.callee) do analyze_expr(v.callee, live)
			analyze_exprs_reversed(res.slots, live)
			if !borrows_in_place(v.callee) do analyze_expr(v.callee, live)
		case Res_Conversion:
			if len(v.args) > 0 do analyze_expr(v.args[0].value, live)
		case Res_Local, Res_Const, Res_Fn, Res_Unit, Res_Record, Res_Lambda:
		}
	case Record_Lit:
		for i := len(v.fields) - 1; i >= 0; i -= 1 do analyze_expr(v.fields[i].value, live)
	case With_Expr:
		for i := len(v.fields) - 1; i >= 0; i -= 1 do analyze_expr(v.fields[i].value, live)
		analyze_expr(v.base, live)
	case Lambda:
		// The closure copies what it captures, and its body is analyzed on its own: a capture can run any number of times.
		res := e.res.(Res_Lambda)
		saved := gf.current_depth
		gf.current_depth = saved + 1
		inner := make(Live)
		analyze_expr(v.body, &inner)
		gf.current_depth = saved
		for b in res.captures do live_add(live, b)
	case Binary:
		#partial switch v.op {
		case .And, .Or, .Coalesce:
			branch := live_copy(live^)
			analyze_expr(v.right, &branch)
			live_union(live, branch)
			analyze_expr(v.left, live)
		case .Eq, .Ne, .Lt, .Gt, .Le, .Ge:
			analyze_borrowed(v.left, v.right, live)
		case:
			analyze_expr(v.right, live)
			analyze_expr(v.left, live)
		}
	case Unary:
		analyze_expr(v.value, live)
	case Try_Expr:
		analyze_expr(v.value, live)
	case If_Expr:
		if len(if_clauses(v)) > 0 {
			lend_typed_clause(v)
			// Each clause that fails goes to the `else`, and what it binds has only just been made.
			otherwise := live_copy(live^)
			if v.otherwise != nil do analyze_expr(v.otherwise, &otherwise)
			current := live_copy(live^)
			analyze_block(v.then, &current)
			for i := len(if_clauses(v)) - 1; i >= 0; i -= 1 {
				if if_clauses(v)[i].pattern != nil do forget_pattern(if_clauses(v)[i].pattern, &current)
				live_union(&current, otherwise)
				analyze_expr(if_clauses(v)[i].value, &current)
			}
			live_union(live, current)
			return
		}
		then := live_copy(live^)
		analyze_block(v.then, &then)
		if v.let_name != "" do live_remove(&then, c.bindings[e])
		if v.otherwise != nil {
			otherwise := live_copy(live^)
			analyze_expr(v.otherwise, &otherwise)
			live_union(live, otherwise)
		}
		live_union(live, then)
		analyze_expr(v.cond, live)
	case Match_Type: // never generated: see comptime.odin
	case Match_Expr:
		// Later arms run if an earlier arm's guard fails, so what they need is live during that guard.
		exit := live_copy(live^)
		accumulated := make(Live)
		for i := len(v.arms) - 1; i >= 0; i -= 1 {
			arm := v.arms[i]
			branch := live_copy(exit)
			analyze_expr(arm.body, &branch)
			if arm.guard != nil {
				live_union(&branch, accumulated)
				// The next arm's test reads the subject too, so the guard can't be what uses it up.
				if borrows_in_place(v.subject) do analyze_expr(v.subject, &branch)
				analyze_expr(arm.guard, &branch)
			}
			live_union(&accumulated, branch)
		}
		live_union(live, accumulated)
		analyze_expr(v.subject, live)
	case Is_Expr:
		analyze_expr(v.value, live)
	case Block_Expr:
		analyze_block(v.block, live)
	case Range_Expr:
		analyze_expr(v.to, live)
		analyze_expr(v.from, live)
	case Index_Expr:
		analyze_borrowed(v.base, v.index, live)
	}
}

/*
Borrowing: a parameter a function only reads needs no reference of its own, because whoever called it holds one until it returns. That saves a retain and
a release per call, and for something like `text.byteAt(i)` in a loop it's most of what the loop costs.

Why it's safe:
- Any parameter can be borrowed, whatever the function does with it. The function holds no reference, so a read that needs one (returning it, storing it,
  passing it to something that keeps it) retains first. So the inference here only decides speed, never correctness, and getting it wrong copies at worst.
- A function holding a lent reference never sees it as unique, because the only way to get something to pass to `List.add` or `with` is to retain
  it. So nothing is updated in place while a caller relies on it staying as it was.
- The caller's side needs care. It has to hold what it lends for the whole call, and `lends_in_place` decides when it can do that without making a
  reference for the purpose. Anything else is evaluated as usual into an owned temporary, lent, and released straight after.
*/

// Built-ins that only read their arguments, as a mask by position with self first. `leaf` says it runs no Sloppy code, so nothing can change while it runs:
// these don't call back, and have no `toString`, `compare` or `==` of a program's own to run.
@(private = "file")
builtin_lends :: proc(f: ^Fn_Info) -> (mask: u8, leaf: bool) {
	if f.decl.body != nil || f.decl.is_extern do return 0, false
	switch tprintf("%s.%s", f.owner != nil ? f.owner.name : "", f.name) {
	case "string.byteAt", "string.charAt", "string.checkOffset", "string.peek", "string.toInt", "string.toFloat", "string.words", "string.lines", "string.slice", "Bytes.at", "Bytes.slice", "Bytes.toMut", "Bytes.join":
		return 1, true
	case "string.$asciiTrim", "string.$asciiTrimStart", "string.$asciiTrimEnd", "string.$unicodeTrim", "string.$unicodeTrimStart", "string.$unicodeTrimEnd", "string.$normalize":
		return 1, true
	case "string.equalsIgnoringCase":
		return 3, true
	case "MutBytes.$push2", "MutBytes.$push4", "MutBytes.$push8", "MutBytes.push", "MutBytes.truncate", "MutBytes.at", "MutBytes.set", "MutBytes.slice", "Decimal.$read", "Decimal.round", "Decimal.movePoint", "Decimal.normalized", "Decimal.abs":
		return 1, true
	case "Decimal.divide":
		return 3, true
	case "string.contains", "string.startsWith", "string.endsWith", "string.indexOf", "string.lastIndexOf", "string.split", "MutBytes.pushAll":
		return 3, true
	case "List.get", "MutList.get", "MutList.push", "MutList.set", "MutList.pop", "MutList.insert", "MutList.remove", "MutList.clear", "MutMap.clear", "Map.keys", "MutMap.keys", "Map.values", "MutMap.values", "Map.entries", "MutMap.entries", "Set.toList", "MutSet.toList":
		return 1, true
	case "List.join", "List.sortedBy", "Map.get", "MutMap.get", "Map.has", "MutMap.has", "Set.has", "MutSet.has", "MutMap.remove", "MutSet.remove":
		return 3, false
	case "MutMap.put", "MutSet.add":
		return 1, false
	case "Weak.new", "Weak.get":
		return 1, true
	case ".$isAbsent": // only its address is looked at
		return 1, true
	case ".$holdStill": // the runtime calls what it's given and keeps none of it, so a closure written in the call goes on the stack: see `gen_call`
		return 1, false
	case ".debug": // with limits, which runtime/cut.c is lent; without, it's the one `as_it_was` makes, and its C is as it was
		if len(f.params) > 1 do return 1, false
	}
	return 0, false
}

// Whether this parameter of this function is lent, with self first.
param_borrowed :: proc(f: ^Fn_Info, index: int) -> bool {
	f := f.taken != nil ? f.taken : f // a default a type took is lent what the default is
	if f.borrow_state == .Unchecked {
		// Analysis, which a strict pass does for what a function's body names before lowering it (`lab_ir_analyze_ahead`). One that
		// lowering comes to that its body doesn't name, as the `toString` a `${}` calls in a nested template, is worked out behind a door.
		lab_door(.Borrows)
		defer lab_door_close()
		infer_borrows(f)
	}
	// Still being worked out means recursion through another function, which then treats it as owned. That's only slower.
	return f.borrow_state == .Done && index < len(f.borrows) && f.borrows[index]
}

@(private = "file")
Read_Walk :: struct {
	f:        ^Fn_Info,
	id:       int, // which walk this is, as a parameter's binding says it's one of this walk's with it: see `walk_param`
	consumed: []bool,
	captures: ^[dynamic]^Expr,
	weak:     ^Lab_Lowering,
}

// A last use at a call can make a weak reference expire before the end
// of the block. Reserve a movable slot before lowering either branch.
lab_ir_weak_slots :: proc(l: ^Lab_Lowering, block: ^Block, body: ^Expr = nil) {
	walk := Read_Walk{id = NO_READ_WALK, weak = l}
	if block != nil do walk_block(&walk, block)
	else do walk_expr(&walk, body, true)
}

// In source order, including reads which only lend their argument.
lab_defer_reads :: proc(block: ^Block) -> [dynamic]^Expr {
	reads: [dynamic]^Expr
	walk := Read_Walk{id = NO_READ_WALK, captures = &reads}
	walk_block(&walk, block)
	return reads
}

// A number for each walk, as one walk can start another, for a function the first one calls.
@(private = "file")
read_walks: int

// The number of a walk with no parameters, which no binding is stamped with, so it needs none of its own. Lowering walks only so, for
// what a body reads (`lab_ir_weak_slots`, `lab_defer_reads`), and writes nothing of the checker's while it does: a walk that stamps
// bindings (`infer_borrows`, `lend_loop_item`, `lend_typed_clause`) is analysis, done once for each function.
@(private = "file")
NO_READ_WALK :: -1

// Makes this binding the walk's parameter at this index.
@(private = "file")
walk_param :: proc(walk: ^Read_Walk, b: ^Binding, index: int) {
	b.read_walk = walk.id
	b.read_index = index
}

@(private = "file")
infer_borrows :: proc(f: ^Fn_Info) {
	lab_tree_write("borrows", f)
	f.borrow_state = .Checking
	defer f.borrow_state = .Done
	count := len(f.params) + (f.has_self ? 1 : 0)
	f.borrows = make([]bool, count)
	if f.decl.is_extern || (f.owner != nil && f.owner.kind == .Interface) do return
	if f.decl.body == nil {
		mask, _ := builtin_lends(f)
		for i in 0 ..< count do f.borrows[i] = mask & (1 << u8(i)) != 0
		return
	}
	read_walks += 1
	walk := Read_Walk{f = f, id = read_walks, consumed = make([]bool, count)}
	params := make([]^Binding, count, context.temp_allocator)
	offset := f.has_self ? 1 : 0
	if f.has_self do params[0] = f.self_binding
	for b, i in f.bindings do params[i + offset] = b
	for b, i in params {
		if b == nil do continue
		walk_param(&walk, b, i)
		// One that a closure can reassign, or one that changes, isn't something to read all the way through the call.
		if b.is_var || b.boxed do walk.consumed[i] = true
	}
	walk_block(&walk, f.decl.body)
	for b, i in params {
		if b == nil do continue
		f.borrows[i] = !walk.consumed[i]
		if f.borrows[i] do b.no_move = true // it's not this function's to move
	}
}

// A loop over a `List` holds the list, which can't change while it does, so it holds every item too. A body that only reads its item needs no reference of its own.
@(private = "file")
lend_loop_item :: proc(b: ^Binding, v: For_Stmt) {
	t := prune(v.iterable.type)
	if b.is_var || b.boxed || t == nil || t.kind != .Named || !t.info.is_prelude || t.info.name != "List" do return
	read_walks += 1
	walk := Read_Walk{id = read_walks, consumed = make([]bool, 1)}
	walk_param(&walk, b, 0)
	walk_block(&walk, v.body)
	if walk.consumed[0] do return
	b.lent_item = true
	b.no_move = true
}

// `if let x: Shape.Circle = shape` names what `shape` holds, as that variant. If the block only reads `x`, and doesn't give `shape` away,
// `shape` holds it for as long as `x` is there, so `x` needs no reference of its own. It's what a union's JSON writer asks of each variant.
@(private = "file")
lend_typed_clause :: proc(v: If_Expr) {
	if len(if_clauses(v)) != 1 || if_clauses(v)[0].pattern == nil do return
	if _, is_typed := if_clauses(v)[0].pattern.v.(Pat_Typed); !is_typed do return
	x := c.bindings[if_clauses(v)[0].pattern]
	res, is_local := if_clauses(v)[0].value.res.(Res_Local)
	if x == nil || !is_local || x.boxed do return
	if _, is_name := if_clauses(v)[0].value.v.(Ident); !is_name do return
	held := res.binding
	if held.is_var || held.boxed do return
	read_walks += 1
	walk := Read_Walk{id = read_walks, consumed = make([]bool, 2)}
	walk_param(&walk, x, 0)
	walk_param(&walk, held, 1)
	walk_block(&walk, v.then)
	if walk.consumed[0] || walk.consumed[1] do return
	x.lent_item = true
	x.no_move = true
}

@(private = "file")
walk_block :: proc(walk: ^Read_Walk, b: ^Block) {
	for s in b.stmts do walk_stmt(walk, s)
}

@(private = "file")
walk_stmt :: proc(walk: ^Read_Walk, s: ^Stmt) {
	switch v in s.v {
	case Let_Stmt:
		walk_expr(walk, v.value, true)
		if v.otherwise != nil do walk_block(walk, v.otherwise)
	case Assign_Stmt:
		#partial switch target in v.target.v {
		case Ident:
			walk_expr(walk, v.target, true)
		case Field_Expr:
			walk_expr(walk, target.base, false)
		case Index_Expr:
			walk_expr(walk, target.base, false)
			walk_expr(walk, target.index, true)
		}
		walk_expr(walk, v.value, true)
	case Expr_Stmt:
		walk_expr(walk, v.expr, true)
	case Return_Stmt:
		if v.value != nil do walk_expr(walk, v.value, true)
	case Jump_Stmt:
	case While_Stmt:
		walk_expr(walk, v.cond, true)
		walk_block(walk, v.body)
	case For_Stmt:
		walk_expr(walk, v.iterable, false) // the loop holds a copy
		walk_block(walk, v.body)
	case Defer_Stmt:
		walk_expr(walk, v.expr, true)
	case Assert_Stmt:
		walk_expr(walk, v.cond, true)
	case Scope_Stmt:
		walk_block(walk, v.body)
	}
}

// `keeps` says this expression's value must be owned by whatever receives it. Anything not known to be only a read counts as that.
@(private = "file")
walk_expr :: proc(walk: ^Read_Walk, e: ^Expr, keeps: bool) {
	if e == nil do return
	switch v in e.v {
	case Int_Lit, Char_Lit, Float_Lit, Bool_Lit, Dot_Name, Path_Expr, Into_Expr: // a path is a `FieldPath` literal by now, and `into` a literal
	case Lambda:
		// It copies what it captures, which is a read like any other from here.
		if walk.captures != nil do walk_expr(walk, v.body, true)
	case Ident:
		if walk.captures != nil do append(walk.captures, e)
		if res, ok := e.res.(Res_Local); ok && keeps {
			if b := res.binding; b.read_walk == walk.id do walk.consumed[b.read_index] = true
		}
	case String_Lit:
		// What's only the call of an interface's `toString` gives the value to that call, as any call of an interface's method does: see
		// `shown_by_call`. A type's own only reads it, as showing it would.
		if call, shown := shown_by_call(e, v); shown && call.res.(Res_Call).f.owner.kind == .Interface {
			walk_expr(walk, call, keeps)
			return
		}
		for part in v.parts do walk_expr(walk, part, false)
	case List_Lit:
		for item in v.items do walk_expr(walk, item, true)
	case Field_Expr:
		walk_expr(walk, v.base, is_held_read(e) && keeps)
	case Index_Expr:
		walk_expr(walk, v.base, false)
		walk_expr(walk, v.index, true)
	case Is_Expr:
		walk_expr(walk, v.value, false)
	case Call:
		switch res in e.res {
		case Res_Call:
			if walk.weak != nil && res.f.pkg == c.prelude && res.f.owner != nil &&
			   res.f.owner.name == "Weak" && res.f.name == "new" && len(res.slots) == 1 && res.slots[0] != nil {
				if local, ok := res.slots[0].res.(Res_Local); ok && !local.binding.boxed && !local.binding.no_move {
					walk.weak.move_bindings[local.binding] = true
				}
			}
			callee, _ := v.callee.v.(Field_Expr)
			offset := res.f.has_self ? 1 : 0
			lent :: proc(walk: ^Read_Walk, res: Res_Call, index: int) -> bool {
				return res.f.decl.is_extern || res.f == walk.f || lends_param(res, index)
			}
			if res.receiver != nil {
				optional := field_optional(callee) || chain_is_optional(res.receiver)
				walk_expr(walk, res.receiver, !optional && !lent(walk, res, 0))
			}
			for slot, i in res.slots do walk_expr(walk, slot, !lent(walk, res, i + offset))
		case Res_Variant_Call:
			for slot in res.slots do walk_expr(walk, slot, true)
		case Res_Value_Call:
			walk_expr(walk, v.callee, false)
			for slot in res.slots {
				if walk.weak != nil do lab_ir_callback_owner(walk.weak, slot)
				walk_expr(walk, slot, true)
			}
		case Res_Conversion:
			// `int(d)` and `float(d)` only read a `Decimal`: see `gen_conversion`.
			if len(v.args) > 0 do walk_expr(walk, v.args[0].value, !(is_decimal(v.args[0].value.type) && res.info.kind == .Prim && !is_decimal(res.info.self_type)))
		case Res_Local, Res_Const, Res_Fn, Res_Unit, Res_Record, Res_Lambda:
		}
	case Record_Lit:
		for field in v.fields do walk_expr(walk, field.value, true)
	case With_Expr:
		walk_expr(walk, v.base, true)
		for field in v.fields do walk_expr(walk, field.value, true)
	case Binary:
		#partial switch v.op {
		case .Eq, .Ne, .Lt, .Gt, .Le, .Ge:
			walk_expr(walk, v.left, false)
			walk_expr(walk, v.right, false)
		case .Coalesce:
			walk_expr(walk, v.left, false)
			walk_expr(walk, v.right, true)
		case:
			// `Decimal` arithmetic only reads its sides: see `gen_binary`.
			keeps := !is_decimal(e.type)
			walk_expr(walk, v.left, keeps)
			walk_expr(walk, v.right, keeps)
		}
	case Unary:
		walk_expr(walk, v.value, !is_decimal(e.type))
	case Try_Expr:
		walk_expr(walk, v.value, true)
	case If_Expr:
		for clause in if_clauses(v) do walk_expr(walk, clause.value, clause.pattern == nil)
		walk_expr(walk, v.cond, v.let_name == "")
		walk_block(walk, v.then)
		walk_expr(walk, v.otherwise, true)
	case Match_Type: // never generated: see comptime.odin
	case Match_Expr:
		walk_expr(walk, v.subject, false)
		for arm in v.arms {
			walk_expr(walk, arm.guard, true)
			walk_expr(walk, arm.body, true)
		}
	case Block_Expr:
		walk_block(walk, v.block)
	case Range_Expr:
		walk_expr(walk, v.from, true)
		walk_expr(walk, v.to, true)
	}
}

// Whether `borrow` can name this without making anything, and no closure can replace what it starts from.
is_place :: proc(e: ^Expr) -> bool {
	#partial switch v in e.v {
	case Ident:
		res, is_local := e.res.(Res_Local)
		return is_local && !res.binding.boxed
	case Field_Expr:
		return borrows_in_place(e) && is_place(v.base)
	case Index_Expr:
		return is_place(v.base) && is_simple(v.index)
	}
	return false
}

// Whether a function only works out its result from what it's given, with numbers and other functions like it: it calls nothing else, so
// nothing it runs can change a `MutList` or a `var` field that a caller lends it something from. As `lineTotal(total, prices[i], qtys[i])`.
changes_nothing :: proc(f: ^Fn_Info) -> bool {
	if f.decl.body == nil || f.decl.is_extern do return false
	if known, ok := g.changes_nothing_of[f]; ok do return known
	g.changes_nothing_of[f] = false // while it's worked out, as for recursion
	answer := block_only_reads(f.decl.body)
	g.changes_nothing_of[f] = answer
	return answer
}

@(private = "file")
block_only_reads :: proc(b: ^Block) -> bool {
	for s in b.stmts {
		#partial switch v in s.v {
		case Let_Stmt:
			if v.otherwise != nil || !only_reads(v.value) do return false
		case Return_Stmt:
			if v.is_skip || v.is_provide || !only_reads(v.value) do return false
		case Expr_Stmt:
			if !only_reads(v.expr) do return false
		case:
			return false
		}
	}
	return true
}

// For `changes_nothing`: numbers, reads and calls of functions like it. A literal of a ruled type, or arithmetic on one, runs its rule, and a
// type of a program's own can have its own `==` and `<`, so those have to be built in.
@(private = "file")
only_reads :: proc(e: ^Expr) -> bool {
	if e == nil do return true
	prim :: proc(t: ^Type) -> bool {
		t := prune(t)
		return t != nil && t.kind == .Prim
	}
	#partial switch v in e.v {
	case Int_Lit, Char_Lit, Float_Lit, Bool_Lit:
		return prim(e.type)
	case String_Lit:
		return len(v.parts) == 0
	case Ident:
		#partial switch _ in e.res {
		case Res_Local, Res_Const:
			return true
		}
	case Field_Expr:
		if field_optional(v) do return false
		#partial switch _ in e.res {
		case Res_Fn, Res_Unit, Res_Const:
			return false
		}
		return only_reads(v.base)
	case Binary:
		return prim(v.left.type) && prim(v.right.type) && v.op != .Coalesce && only_reads(v.left) && only_reads(v.right)
	case Unary:
		return prim(v.value.type) && only_reads(v.value)
	case Call:
		for arg in v.args do if !only_reads(arg.value) do return false
		#partial switch res in e.res {
		case Res_Conversion:
			return res.info.kind == .Prim
		case Res_Call:
			for slot in res.slots do if !only_reads(slot) do return false
			return only_reads(res.receiver) && changes_nothing(res.f)
		}
	case If_Expr:
		if len(if_clauses(v)) > 0 || v.let_name != "" do return false
		return only_reads(v.cond) && block_only_reads(v.then) && only_reads(v.otherwise)
	case Block_Expr:
		return block_only_reads(v.block)
	}
	return false
}

// Whether reading this runs nothing that could change anything else.
is_simple :: proc(e: ^Expr) -> bool {
	#partial switch v in e.v {
	case Int_Lit, Char_Lit, Float_Lit, Bool_Lit:
		return true
	case String_Lit:
		return len(v.parts) == 0
	case Ident:
		_, is_local := e.res.(Res_Local)
		return is_local
	case Field_Expr:
		return borrows_in_place(e) && is_simple(v.base)
	case Index_Expr:
		return is_simple(v.base) && is_simple(v.index)
	case Binary:
		#partial switch v.op {
		case .Eq, .Ne, .Lt, .Gt, .Le, .Ge, .And, .Or, .Coalesce:
			return false // `==` and `<` can be a program's own
		}
		return is_simple(v.left) && is_simple(v.right)
	case Unary:
		return is_simple(v.value)
	}
	return false
}

// Whether what this names stays what it is as long as the local it starts from is held: nothing can replace a field that isn't `var`, and a `List` isn't
// changed in place while something still holds it.
stays_put :: proc(e: ^Expr) -> bool {
	#partial switch v in e.v {
	case Ident:
		return true
	case Field_Expr:
		return !field_can_change(v.base.type, v.name) && stays_put(v.base)
	case Index_Expr:
		t := prune(v.base.type)
		return t != nil && t.kind == .Named && t.info.is_prelude && t.info.name == "List" && stays_put(v.base)
	}
	return false
}

field_can_change :: proc(t: ^Type, name: string) -> bool {
	t := prune(t)
	if t == nil || (t.kind != .Named && t.kind != .Variant) do return true
	for f in t.info.fields {
		if f.name == name do return f.is_var
	}
	for variant in t.info.variants {
		for f in variant.fields {
			if f.name == name && f.is_var do return true
		}
	}
	return false
}

// Whether reading this can come out differently once what's beside it has run: it starts at a `var`, or it has an index, which panics at the point it's read.
@(private = "file")
order_matters :: proc(e: ^Expr) -> bool {
	#partial switch v in e.v {
	case Ident:
		res, is_local := e.res.(Res_Local)
		return is_local && res.binding.is_var
	case Field_Expr:
		return order_matters(v.base)
	}
	return true
}

// Whether a call can pass this argument without making a reference for it: it's held by something that goes on holding it through the call, and it can't
// come to mean something else first. By position, with self first.
//
// Who holds it: the local at the start of the chain. That's why `analyze_expr` counts it as read at the call, so nothing before then moves it away.
lends_in_place :: proc(v: Call, res: Res_Call, index: int) -> bool {
	f := res.f
	offset := f.has_self ? 1 : 0
	if index < offset && res.receiver == nil do return false
	if index >= offset && index - offset >= len(res.slots) do return false
	arg := index < offset ? res.receiver : res.slots[index - offset]
	if arg == nil || !lends_param(res, index) do return false
	callee, _ := v.callee.v.(Field_Expr)
	if res.receiver != nil && (field_optional(callee) || chain_is_optional(res.receiver)) do return false
	if !is_place(arg) do return false
	// While the function runs. One that runs no Sloppy can't change a thing, and otherwise it has to be something that can't change.
	steady := stays_put(arg)
	if !steady {
		if _, leaf := builtin_lends(f); !leaf && !changes_nothing(f) do return false
	}
	if steady && !order_matters(arg) do return true
	// While what's beside it is worked out, since what's lent is read after that.
	if res.receiver != nil && index >= offset && !is_simple(res.receiver) do return false
	for slot, i in res.slots {
		if slot != nil && i + offset != index && !is_simple(slot) do return false
	}
	return true
}

// Whether a call only lends what it passes in this place. A call of a bound's method on a `T` is decided once for every instance, before
// it's known whose method it'll be, and lends everything, as a method usually only reads what it's given. Then an instance costs what
// calling that method directly would, and one whose method keeps something pays for its own reference, in `lend_owned`.
@(private = "file")
lends_param :: proc(res: Res_Call, index: int) -> bool {
	if is_bound_call(res) do return true
	// `debug` with no limit given is `as_it_was`'s, which isn't lent anything.
	if is_debug(res.f) && !gives_past(res.slots, 1) do return false
	return param_borrowed(res.f, index)
}

// A call of a method of what a `T` is bound by, on a `T`.
is_bound_call :: proc(res: Res_Call) -> bool {
	return res.f.owner != nil && res.f.owner.kind == .Interface && res.receiver != nil && res.receiver.type != nil && prune(res.receiver.type).kind == .Param
}
