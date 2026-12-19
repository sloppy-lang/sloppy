package sloppy

import "core:strings"

// Values as text, as IR. Each does what the C does that show_call and emit_show write for the same type.

LAB_BUILDER_SIZE :: 144
@(private = "file")
SHOWING_AT :: 24

// Discover methods while lowering the caller: they may be the only use of a
// body or read a global needed by this initializer. Nested values always
// prefer debug, even when the outer value is interpolated.
lab_ir_show :: proc(g: ^Gen, t: ^Type, seen: ^map[^Type]bool, inside := false) -> bool {
	t := lab_canon(t)
	if t.kind == .Named && t.info.kind == .Distinct do t = shown_as(t, inside)
	if t.kind == .Prim do return t.prim != .Decimal || lab_ir_require(g, t)
	if t.kind == .Void || t.kind == .Never || t.info == error_info do return true
	if t.kind == .Fn do return lab_ir_require(g, t)
	if t.kind == .Variant do t = lab_ir_layout(g, t).type
	if t.kind != .Named && t.kind != .Set do return false
	if !lab_ir_require(g, t) do return false
	if seen[t] do return true
	seen[t] = true
	// It finds what's to show while lowering: a helper built off the main thread never does that.
	if !lab_ir_may_write() do return false
	if lab_interface(t) {
		if !inside || !shows_what_it_holds(t) do return false
		it := lab_ir_interface(g, lab_ir_layout(g, t))
		it.debug = true
		for table in it.tables do if !lab_ir_show(g, table.from, seen, true) do return false
		return true
	}
	if t.kind == .Set {
		g.ir_only.shows[lab_ir_helper_id(t)] = t
		for item in type_members(t) do if !lab_ir_show(g, item, seen, true) do return false
		return true
	}
	if f := show_method(t, inside); f != nil {
		// show_method has checked any tighter bounds on the receiver's
		// parameters. Only genuinely new method parameters lack arguments.
		if f.owner != t.info || len(t.args) != len(t.info.params) || len(f.params) != 0 || len(own_tparams(f)) != 0 do return false
		if lab_ir_prelude(f) do ready_body(f)
		else {
			if f.pkg.lib != nil || f.decl.is_generated do ready_body(f)
			if f.pkg == c.prelude || !lab_ordinary_body(f, concrete = f.check_moves || f.decl.is_generated || about_caller(f)) do return false
		}
		g.ir_only.show_methods[{t, f}] = lab_ir_instance(f, own_params(f), t.args)
		return true
	}
	if t.info == bytes_info do return false
	if lab_nominal_int(t) || lab_string_wrapper(t) || lab_decimal_type(t) || lab_float_word(t) || lab_f32_type(t) do return true
	g.ir_only.shows[lab_ir_helper_id(t)] = t
	if hides_its_insides(t) || lab_channel(t) do return true
	if is_list(t.info) || is_table(t.info) || is_by_value_union(t.info) {
		for item in t.args do if !lab_ir_show(g, item, seen, true) do return false
		return true
	}
	for field in t.info.fields do if !lab_ir_show(g, subst(field.type, t.info.params, t.args), seen, true) do return false
	for arm in t.info.variants {
		for field in arm.fields do if !lab_ir_show(g, subst(field.type, t.info.params, t.args), seen, true) do return false
		for item in arm.payload do if !lab_ir_show(g, subst(item, t.info.params, t.args), seen, true) do return false
	}
	return true
}

// Adds what's written to the builder at `b`, a word.
lab_con_say :: proc(c: ^Lab_Con, b: int, text: string) {
	append(&c.texts, strings.clone(text))
	lab_con_words(c, "sl_b_text", {b, lab_mem_op(&c.b, .Text, .I64, len(c.texts) - 1)})
}

@(private = "file")
pointer_to :: proc(word: int) -> Lab_Con_Value {return {ct = &lab_con_pointer, count = 1, room = -1, words = {word, 0}}}

@(private = "file")
run :: proc(c: ^Lab_Con, symbol: string, args: []Lab_Con_Value, ret: ^C_Type = nil, through := -1) -> Lab_Con_Value {
	out, ok := lab_con_call(c, symbol, args, ret, through)
	c.ok &&= ok
	return out
}

// Shows a value, which is only lent. `plain` is how it's put into a string: a string or a character as it is.
lab_con_show :: proc(c: ^Lab_Con, b: int, t: ^Type, v: Lab_Con_Value, inside := true, plain := false) {
	t := shown_as(t, inside)
	if !c.ok do return
	if inside && shows_what_it_holds(t) {
		if v.count != 2 || v.room >= 0 {
			c.ok = false
			return
		}
		name := c.g.ir_only != nil ? aprintf("lab_held_show_%d", lab_box_ctype(t).id) : held_show(t, false)
		if c.g.ir_only == nil do lab_con_words(c, aprintf("%s_made", name), {})
		lab_con_words(c, strings.clone(name), {b, v.words[0], v.words[1], lab_mem_const(&c.b, plain ? 1 : 0)})
		return
	}
	ct := lab_box_ctype(t)
	if v.ct != ct {
		c.ok = false
		return
	}
	f := show_method(t, inside)
	if c.g.ir_only != nil && f == nil {
		switch {
		case t.kind == .Void || t.kind == .Never: lab_con_say(c, b, "()")
		case t.kind == .Fn: lab_con_say(c, b, "<fn>")
		case types_equal(t, t_string), lab_string_wrapper(t): run(c, plain ? "sl_b_string" : "sl_b_quoted", {pointer_to(b), v})
		case plain && lab_char_type(t): run(c, "sl_b_char", {pointer_to(b), v})
		case lab_decimal_type(t): lab_con_words(c, "sl_ir_dec_show", {b, lab_con_room(c, v)})
		case t.kind == .Prim: lab_con_show_prim(c, b, prim_shown(ct, t), v)
		case lab_float_word(t): lab_con_show_prim(c, b, prim_shown(ct, t_float), v)
		case lab_f32_type(t): lab_con_show_prim(c, b, prim_shown(ct, lab_wrapper_leaf(t)), v)
		case lab_nominal_int(t) && t.info.kind != .Prim:
			base := lab_nominal_int_base(t)
			lab_con_show_prim(c, b, base != nil ? prim_shown(ct, base) : "sl_b_int", v)
		case lab_ir_helper_id(t) in c.g.ir_only.shows: run(c, aprintf("show_%d", lab_ir_helper_id(t)), {pointer_to(b), v})
		case: c.ok = false
		}
		return
	}
	if f == nil {
		if plain && is_string_ct(ct) do run(c, "sl_b_string", {pointer_to(b), v})
		else if plain && t.kind == .Prim && t.prim == .Char do run(c, "sl_b_char", {pointer_to(b), v})
		else if hides_its_insides(t) do lab_con_say(c, b, t.info.name)
		else do run(c, strings.clone(need_show(ct, t)), {pointer_to(b), v})
		return
	}
	busy := -1
	if c.g.tasks {
		append(&c.texts, "sl_unwinding")
		unwinding := lab_mem_op(&c.b, .Read, .I64, lab_mem_op(&c.b, .Symbol, .Obj, len(c.texts) - 1, value = 2), width = 1)
		busy = lab_mem_op(&c.b, .Unless, .Void, lab_con_is(c, unwinding, 0))
	}
	if c.g.ir_only == nil || !param_borrowed(f, 0) do lab_con_count(c, v, true)
	text := lab_box_ctype(t_string)
	shown: Lab_Con_Value
	if c.g.ir_only != nil {
		inst := c.g.ir_only.show_methods[{t, f}]
		if inst == nil {
			c.ok = false
			return
		}
		name := ct.heap ? aprintf("lab_%s", inst.name) : aprintf("lab_show_entry_%s", inst.name)
		if ct.heap && about_caller(inst.f) do lab_con_set_where(c, lab_ir_indirect_site(inst.f))
		shown = run(c, name, {v}, text)
	} else if f.owner.kind == .Interface {
		index := 0
		for name, i in sorted_methods(f.owner) do if name == f.name do index = i
		if v.count != 2 || v.room >= 0 {
			c.ok = false
			return
		}
		// The table is a word here, and it's read through.
		table := lab_con_room(c, v)
		methods := lab_mem_op(&c.b, .Read, .Obj, table, value = 8, width = 8)
		shown = run(c, "", {pointer_to(v.words[0])}, text, lab_mem_op(&c.b, .Read, .Obj, methods, value = i64(8*index), width = 8))
	} else {
		if len(f.params) != 0 {
			c.ok = false
			return
		}
		shown = run(c, instance(f, own_params(f), t.args).name, {v}, text)
	}
	none := -1
	if c.g.tasks do none = lab_mem_op(&c.b, .When, .Void, lab_con_is(c, shown.words[0], 0))
	run(c, "sl_b_string", {pointer_to(b), shown})
	lab_con_words(c, "lab_release", {shown.words[0]})
	if c.g.tasks {
		lab_mem_land(&c.b, none)
		lab_mem_land(&c.b, busy)
	}
}

// Stops at a value that's already being shown, further out, and otherwise puts it with those that are. Returns what was, to put back.
lab_con_showing :: proc(c: ^Lab_Con, b, self: int, k := -1) -> int {
	c.fn.params[b], c.fn.code[b].kind = .Obj, .Obj
	first := lab_mem_op(&c.b, .Read, .I64, b, value = SHOWING_AT, width = 8)
	at := lab_mem_op(&c.b, .Slot, .Slot, first)
	// Each is where it is and then the next one out, on the stack of who's showing it.
	head := lab_mem_op(&c.b, .Loop)
	now := lab_mem_op(&c.b, .Load, .I64, at)
	out := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, now, 0))
	from_null := lab_mem_op(&c.b, .Offset, .Obj, lab_mem_op(&c.b, .Const, .Obj), now, 1)
	other := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Eq, .Bool, lab_mem_op(&c.b, .Read, .Obj, from_null, width = 8), self))
	if k >= 0 do lab_con_cut_say(c, b, k, "<cycle>")
	else do lab_con_say(c, b, "<cycle>")
	lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
	lab_mem_land(&c.b, other)
	lab_mem_op(&c.b, .Store, .Void, at, lab_mem_op(&c.b, .Read, .I64, from_null, value = 8, width = 8))
	back := lab_mem_op(&c.b, .Jump)
	c.fn.code[back].target = head
	lab_mem_land(&c.b, out)
	here := lab_mem_op(&c.b, .Room, .Obj, value = 16)
	lab_mem_op(&c.b, .Write, .Void, here, self, 0, 8)
	lab_mem_op(&c.b, .Write, .Void, here, first, 8, 8)
	lab_mem_op(&c.b, .Write, .Void, b, here, SHOWING_AT, 8)
	return first
}

lab_con_shown_again :: proc(c: ^Lab_Con, b, outer: int) {lab_mem_op(&c.b, .Write, .Void, b, outer, SHOWING_AT, 8)}

// The show and cut helpers receive the item's C type. The builder takes
// a full 64-bit integer, so promote from the defined bytes of the argument.
lab_con_show_prim :: proc(c: ^Lab_Con, b: int, prim: string, v: Lab_Con_Value) {
	if prim == "sl_b_int" || prim == "sl_b_uint" {
		lab_con_words(c, prim, {b, lab_con_narrow(c, v.ct, v.words[0])})
	} else do run(c, prim, {pointer_to(b), v})
}

// show_N.
lab_con_show_fn :: proc(g: ^Gen, ct: ^C_Type, t: ^Type, id: int, prim: string) -> ^Lab_Function {
	if !lab_con_wanted(g) do return nil
	c: Lab_Con
	if !lab_con_begin(&c, g, aprintf("show_%d", id), {&lab_con_pointer, ct}, nil) do return nil
	b, v := c.params[0].words[0], c.params[1]
	self := -1
	if ct.heap {
		self = v.words[0]
		c.fn.params[self], c.fn.code[self].kind = .Obj, .Obj
	}
	showing, inner := t.kind == .Named && t.info.is_mutable && t.info.kind != .Interface && !is_by_value_union(t.info), -1
	if showing {
		if self < 0 do return nil
		inner = lab_con_showing(&c, b, self)
	}
	#partial switch t.kind {
	case .Void, .Never, .Poison, .Var: lab_con_say(&c, b, "()")
	case .Fn: lab_con_say(&c, b, "<fn>")
	case .Prim: 
		if prim == "sl_b_dec" do return nil // it's in a header, and only there
		lab_con_show_prim(&c, b, prim, v)
	case .Set:
		u, known := g.lab_mem_unions[ct]
		layout, ok := lab_mem_layout(g, ct)
		members := type_members(t)
		if !known || !ok || len(u.arms) != len(members) do return nil
		room := lab_con_room(&c, v)
		arms(&c, lab_mem_op(&c.b, .Read, .I64, room, width = u.tag), len(members), {room, layout.payload, b, u.arms, t, members}, proc(c: ^Lab_Con, i: int, d: Arms) {
			if len(d.slots[i]) != 1 {
				c.ok = false
				return
			}
			lab_con_show(c, d.b, d.members[i], lab_con_load(c, d.base, d.at, d.slots[i][0].ct))
		})
	case .Named:
		switch {
		case g.ir_only != nil && (hides_its_insides(t) || lab_channel(t)):
			lab_con_say(&c, b, t.info.name)
		case is_by_value_union(t.info), t.info.kind == .Union:
			base, at, tag: int
			slots: [][]Lab_Mem_Slot
			if is_by_value_union(t.info) {
				u, known := g.lab_mem_unions[ct]
				layout, ok := lab_mem_layout(g, ct)
				if !known || !ok do return nil
				base, at, slots = lab_con_room(&c, v), layout.payload, u.arms
				tag = lab_mem_op(&c.b, .Read, .I64, base, width = u.tag)
			} else {
				shape, ok := lab_con_shape_of(g, ct)
				if !ok || shape.kind != .Union || self < 0 do return nil
				if at, ok = lab_con_arms_at(g, shape); !ok do return nil
				base, slots = self, shape.arms
				tag = lab_mem_op(&c.b, .Read, .I64, base, value = i64(shape.header), width = 4)
			}
			if len(slots) != len(t.info.variants) do return nil
			arms(&c, tag, len(slots), {base, at, b, slots, t, nil}, show_variant)
		case is_list(t.info):
			list, ok := g.lab_list_layouts[lab_layout_id(ct.id)]
			if !ok || self < 0 || list.item != lab_box_ctype(t.args[0]) do return nil
			lab_con_say(&c, b, "[")
			at := lab_mem_op(&c.b, .Slot, .Slot, lab_mem_const(&c.b, 0))
			head := lab_mem_op(&c.b, .Loop)
			i := lab_mem_op(&c.b, .Load, .I64, at)
			done := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, i, lab_mem_op(&c.b, .Read, .I64, self, value = list.room ? 24 : 16, width = 8)))
			between(&c, b, i)
			item := lab_con_load(&c, lab_con_item(&c, self, list.room ? 24 : 16, i, list.item), 0, list.item)
			if !c.ok do return nil
			lab_con_show(&c, b, t.args[0], item)
			lab_mem_op(&c.b, .Store, .Void, at, lab_mem_op(&c.b, .Offset, .I64, i, lab_mem_const(&c.b, 1), 1))
			back := lab_mem_op(&c.b, .Jump)
			c.fn.code[back].target = head
			lab_mem_land(&c.b, done)
			lab_con_say(&c, b, "]")
		case is_table(t.info):
			table, ok := lab_con_table_of(g, ct, lab_box_ctype(t.args[0]), lab_box_ctype(len(t.args) > 1 ? t.args[1] : t_void))
			if !ok || self < 0 do return nil
			lab_con_say(&c, b, "{")
			count := lab_mem_op(&c.b, .Slot, .Slot, lab_mem_const(&c.b, 0))
			walk := lab_con_walk(&c, table, self)
			between(&c, b, lab_mem_op(&c.b, .Load, .I64, count))
			lab_mem_op(&c.b, .Store, .Void, count, lab_mem_const(&c.b, 1))
			lab_con_show(&c, b, t.args[0], lab_con_load(&c, walk.entry, 0, table.key))
			if len(t.args) > 1 {
				lab_con_say(&c, b, ": ")
				lab_con_show(&c, b, t.args[1], lab_con_load(&c, walk.entry, table.value_at, table.value))
			}
			if !c.ok do return nil
			lab_con_walked(&c, walk)
			lab_con_say(&c, b, "}")
		case t.info.kind == .Interface: lab_con_say(&c, b, aprintf("<%s>", t.info.name))
		case:
			tuple, row, rest := t.info.is_tuple, is_query_row(t.info), is_c_whole(t)
			// What a struct keeps of C's is shown as it's declared: `Status { .. }`.
			if self < 0 || rest && g.ir_only == nil do return nil
			if tuple do lab_con_say(&c, b, "(")
			else {
				if !row do lab_con_say(&c, b, t.info.name)
				if len(t.info.fields) > 0 || rest do lab_con_say(&c, b, row ? "{ " : " { ")
			}
			for f, i in t.info.fields {
				if i > 0 do lab_con_say(&c, b, ", ")
				if !tuple do lab_con_say(&c, b, aprintf("%s: ", f.name))
				at, held, ok := lab_con_part(g, t, i)
				if !ok do return nil
				lab_con_show(&c, b, subst(f.type, t.info.params, t.args), lab_con_load(&c, self, at, held))
				if !c.ok do return nil
			}
			if rest do lab_con_say(&c, b, len(t.info.fields) > 0 ? ", .." : "..")
			if tuple do lab_con_say(&c, b, ")")
			else if len(t.info.fields) > 0 || rest do lab_con_say(&c, b, " }")
		}
	case: return nil
	}
	if !c.ok do return nil
	if inner >= 0 do lab_con_shown_again(&c, b, inner)
	lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
	return lab_con_end(&c)
}

@(private = "file")
between :: proc(c: ^Lab_Con, b, i: int) {
	first := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, i, 0))
	lab_con_say(c, b, ", ")
	lab_mem_land(&c.b, first)
}

@(private = "file")
Arms :: struct {
	base, at, b: int,
	slots:       [][]Lab_Mem_Slot,
	type:        ^Type,
	members:     []^Type,
}

@(private = "file")
arms :: proc(c: ^Lab_Con, tag, n: int, d: Arms, each: proc(c: ^Lab_Con, i: int, d: Arms)) {
	ends := make([dynamic]int, context.temp_allocator)
	for i in 0 ..< n {
		other := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(c, tag, i))
		each(c, i, d)
		if !c.ok do return
		append(&ends, lab_mem_op(&c.b, .Jump))
		lab_mem_land(&c.b, other)
	}
	for jump in ends do lab_mem_land(&c.b, jump)
}

@(private = "file")
show_variant :: proc(c: ^Lab_Con, i: int, d: Arms) {
	variant := d.type.info.variants[i]
	named := len(variant.fields) > 0
	slots := d.slots[i]
	if len(slots) != len(variant.fields) + len(variant.payload) {
		c.ok = false
		return
	}
	offsets := make([]int, len(slots), context.temp_allocator)
	if _, _, ok := lab_mem_fields(c.g, slots, 0, offsets); !ok {
		c.ok = false
		return
	}
	lab_con_say(c, d.b, variant.name)
	shown := 0
	for slot, j in slots {
		raw := j < len(variant.fields) ? variant.fields[j].type : variant.payload[j - len(variant.fields)]
		t := subst(raw, d.type.info.params, d.type.args)
		if prune(t).kind == .Void do continue // `Ok()`, as it's written
		lab_con_say(c, d.b, shown > 0 ? ", " : named ? " { " : "(")
		if named do lab_con_say(c, d.b, aprintf("%s: ", variant.fields[shown].name))
		lab_con_show(c, d.b, t, lab_con_load(c, d.base, d.at + offsets[j], slot.ct))
		if !c.ok do return
		shown += 1
	}
	if len(slots) > 0 && shown == 0 do lab_con_say(c, d.b, "()")
	if shown > 0 do lab_con_say(c, d.b, named ? " }" : ")")
}

// A value that a body puts in a string. See lab_format_bridge.
lab_con_format :: proc(g: ^Gen, call: ^Lab_Call, t: ^Type) -> ^Lab_Function {
	c: Lab_Con
	if t == nil || !lab_con_adapter(&c, g, call) || call.result != .Str && call.result != .Obj do return nil
	ct := lab_box_ctype(t)
	held := len(call.params) == 1 && call.params[0] == .Obj && !ct.heap && !lab_nullable(t)
	rep := lab_con_rep(g, t, ct, held)
	if rep == .Boxed && (g.ir_only == nil || !lab_interface_option(t)) || !lab_con_agrees({rep}, call.params) do return nil
	if rep != .Held && rep != .Boxed do for i in 0 ..< len(c.fn.params) do c.fn.params[i], c.fn.code[i].kind = .I64, .I64
	v := lab_con_from_ir(&c, ct, rep, 0)
	b := lab_mem_op(&c.b, .Room, .Obj, value = LAB_BUILDER_SIZE)
	lab_con_words(&c, "sl_b_init", {b})
	// From here on only its address matters.
	place := lab_mem_op(&c.b, .Room, .Obj, value = 8)
	lab_mem_op(&c.b, .Write, .Void, place, b, 0, 8)
	lab_con_show(&c, lab_mem_op(&c.b, .Read, .I64, place, width = 8), t, v, inside = g.ir_only != nil && lab_interface(t), plain = true)
	lab_mem_op(&c.b, .Return, a = lab_con_words(&c, "sl_b_finish", {b}, .I64))
	return lab_con_end(&c)
}
