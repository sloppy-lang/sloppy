package sloppy

import "core:strings"

// `debug` with limits, as IR. Each does what the C does that cut_call and emit_cut write for the same type, where `k` is the limits' address.

@(private = "file")
word :: proc(at: int) -> Lab_Con_Value {return {ct = &lab_con_pointer, count = 1, room = -1, words = {at, 0}}}

@(private = "file")
text :: proc(c: ^Lab_Con, s: string) -> int {
	append(&c.texts, strings.clone(s))
	return lab_mem_op(&c.b, .Text, .I64, len(c.texts) - 1)
}

lab_con_cut_say :: proc(c: ^Lab_Con, b, k: int, s: string) {lab_con_words(c, "sl_out_cut_text", {b, k, text(c, s)})}

@(private = "file")
over :: proc(c: ^Lab_Con, b, k: int) {lab_con_words(c, "sl_out_cut_over", {b, k})}

@(private = "file")
run :: proc(c: ^Lab_Con, symbol: string, args: []Lab_Con_Value) {
	_, ok := lab_con_call(c, symbol, args, nil)
	c.ok &&= ok
}

// Shows a value, which is only lent. `top` is for the one `debug` was given, which shows a string or a character as itself.
@(private = "file")
show :: proc(c: ^Lab_Con, b, k: int, t: ^Type, v: Lab_Con_Value, top := false) {
	t := shown_as(t, true)
	if !c.ok do return
	if shows_what_it_holds(t) {
		if v.count != 2 || v.room >= 0 {
			c.ok = false
			return
		}
		name := c.g.ir_only != nil ? aprintf("lab_held_cut_%d", lab_box_ctype(t).id) : held_show(t, true)
		if c.g.ir_only == nil do lab_con_words(c, aprintf("%s_made", name), {})
		lab_con_words(c, strings.clone(name), {b, k, v.words[0], v.words[1], lab_mem_const(&c.b, top ? 1 : 0)})
		return
	}
	ct := lab_box_ctype(t)
	if v.ct != ct {
		c.ok = false
		return
	}
	switch {
	case show_method(t, true) != nil:
		full := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(c, lab_con_words(c, "sl_out_cut_full", {k}, .I64), 0))
		lab_con_show(c, b, t, v)
		over(c, b, k)
		lab_mem_land(&c.b, full)
	case c.g.ir_only != nil && (is_string_ct(ct) || lab_string_wrapper(t) || t.info == error_info):
		run(c, top ? "sl_out_cut_string" : "sl_out_cut_quoted", {word(b), word(k), v})
	case top && is_string_ct(ct): run(c, "sl_out_cut_string", {word(b), word(k), v})
	case top && t.kind == .Prim && t.prim == .Char:
		run(c, "sl_b_char", {word(b), v})
		over(c, b, k)
	case hides_its_insides(t): lab_con_cut_say(c, b, k, t.info.name)
	case c.g.ir_only != nil:
		// Discover recursive formatters by layout, without need_cut's C walk.
		p := c.g.ir_only
		if !p.cut_needed[ct] && lab_ir_may_write() {
			p.cut_needed[ct] = true
			append(&p.cuts, ct)
		}
		run(c, aprintf("lab_cut_%d", ct.id), {word(b), word(k), v})
	case: run(c, strings.clone(need_cut(t)), {word(b), word(k), v})
	}
}

@(private = "file")
Inside :: struct {
	b, k, skip: int,
	ends:       [dynamic]int, // where nothing more is shown
	close:      string,
}

// What's between `open` and `close`, which is nothing past `depth`.
@(private = "file")
open :: proc(c: ^Lab_Con, b, k: int, open, close: string) -> Inside {
	opened := lab_con_words(c, "sl_out_cut_open", {b, k, text(c, open), text(c, close)}, .I64)
	return {b = b, k = k, skip = lab_mem_op(&c.b, .When, .Void, lab_con_is(c, opened, 0)), ends = make([dynamic]int, context.temp_allocator), close = close}
}

@(private = "file")
next :: proc(c: ^Lab_Con, in_it: ^Inside, at, before: int) {
	shown := lab_con_words(c, "sl_out_cut_next", {in_it.b, in_it.k, at, before}, .I64)
	append(&in_it.ends, lab_mem_op(&c.b, .When, .Void, lab_con_is(c, shown, 0)))
}

@(private = "file")
close :: proc(c: ^Lab_Con, in_it: ^Inside) {
	for jump in in_it.ends do lab_mem_land(&c.b, jump)
	lab_con_words(c, "sl_out_cut_close", {in_it.b, in_it.k, text(c, in_it.close)})
	lab_mem_land(&c.b, in_it.skip)
}

// What's before an item of a list or a map: nothing before the first.
@(private = "file")
comma :: proc(c: ^Lab_Con, i: int) -> int {
	first := lab_con_is(c, i, 0)
	none := text(c, "")
	return lab_con_pick(c, first, none, text(c, ", "))
}

// cut_N. See emit_cut.
lab_con_cut_fn :: proc(g: ^Gen, t: ^Type, name, prim: string) -> ^Lab_Function {
	if !lab_con_wanted(g) do return nil
	ct := lab_box_ctype(t)
	c: Lab_Con
	if !lab_con_begin(&c, g, strings.clone(name), {&lab_con_pointer, &lab_con_pointer, ct}, nil) do return nil
	b, k, v := c.params[0].words[0], c.params[1].words[0], c.params[2]
	self := -1
	if ct.heap {
		self = v.words[0]
		c.fn.params[self], c.fn.code[self].kind = .Obj, .Obj
	}
	// A type of one number, which a strict build lays out as its own and C as the number's, mutable or not: written as `show` writes it.
	if g.ir_only != nil && t.kind == .Named && !ct.heap && (lab_float_word(t) || lab_f32_type(t) || lab_nominal_int(t) && t.info.kind != .Prim) {
		leaf := lab_float_word(t) ? t_float : lab_f32_type(t) ? lab_wrapper_leaf(t) : lab_nominal_int_base(t)
		lab_con_show_prim(&c, b, leaf != nil ? prim_shown(ct, leaf) : "sl_b_int", v)
		over(&c, b, k)
		if !c.ok do return nil
		lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
		return lab_con_end(&c)
	}
	showing, outer := t.kind == .Named && t.info.is_mutable && t.info.kind != .Interface && !is_by_value_union(t.info), -1
	if showing {
		if self < 0 do return nil
		outer = lab_con_showing(&c, b, self, k)
	}
	#partial switch t.kind {
	case .Void, .Never, .Poison, .Var: lab_con_cut_say(&c, b, k, "()")
	case .Fn: lab_con_cut_say(&c, b, k, "<fn>")
	case .Prim:
		if prim == "sl_b_dec" {
			// It's in a header, and only there. A strict build's runtime has it as a function, which takes the decimal's address.
			if g.ir_only == nil do return nil
			lab_con_words(&c, "sl_ir_dec_show", {b, lab_con_room(&c, v)})
			over(&c, b, k)
		} else if is_string_ct(ct) {
			run(&c, "sl_out_cut_quoted", {word(b), word(k), v})
		} else {
			lab_con_show_prim(&c, b, prim, v)
			over(&c, b, k)
		}
	case .Set:
		u, known := g.lab_mem_unions[ct]
		layout, ok := lab_mem_layout(g, ct)
		members := type_members(t)
		if !known || !ok || len(u.arms) != len(members) do return nil
		room := lab_con_room(&c, v)
		arms(&c, lab_mem_op(&c.b, .Read, .I64, room, width = u.tag), len(members), {room, layout.payload, b, k, u.arms, t, members}, proc(c: ^Lab_Con, i: int, d: Arms) {
			if len(d.slots[i]) != 1 {
				c.ok = false
				return
			}
			show(c, d.b, d.k, d.members[i], lab_con_load(c, d.base, d.at, d.slots[i][0].ct))
		})
	case .Named:
		switch {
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
			arms(&c, tag, len(slots), {base, at, b, k, slots, t, nil}, variant)
		case is_list(t.info):
			list, ok := g.lab_list_layouts[lab_layout_id(ct.id)]
			if !ok || self < 0 || list.item != lab_box_ctype(t.args[0]) do return nil
			in_it := open(&c, b, k, "[", "]")
			at := lab_mem_op(&c.b, .Slot, .Slot, lab_mem_const(&c.b, 0))
			head := lab_mem_op(&c.b, .Loop)
			i := lab_mem_op(&c.b, .Load, .I64, at)
			done := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, i, lab_mem_op(&c.b, .Read, .I64, self, value = list.room ? 24 : 16, width = 8)))
			next(&c, &in_it, i, comma(&c, i))
			show(&c, b, k, t.args[0], lab_con_load(&c, lab_con_item(&c, self, list.room ? 24 : 16, i, list.item), 0, list.item))
			if !c.ok do return nil
			lab_mem_op(&c.b, .Store, .Void, at, lab_mem_op(&c.b, .Offset, .I64, i, lab_mem_const(&c.b, 1), 1))
			back := lab_mem_op(&c.b, .Jump)
			c.fn.code[back].target = head
			lab_mem_land(&c.b, done)
			close(&c, &in_it)
		case is_table(t.info):
			table, ok := lab_con_table_of(g, ct, lab_box_ctype(t.args[0]), lab_box_ctype(len(t.args) > 1 ? t.args[1] : t_void))
			if !ok || self < 0 do return nil
			in_it := open(&c, b, k, "{", "}")
			count := lab_mem_op(&c.b, .Slot, .Slot, lab_mem_const(&c.b, 0))
			walk := lab_con_walk(&c, table, self)
			n := lab_mem_op(&c.b, .Load, .I64, count)
			next(&c, &in_it, n, comma(&c, n))
			lab_mem_op(&c.b, .Store, .Void, count, lab_mem_op(&c.b, .Offset, .I64, n, lab_mem_const(&c.b, 1), 1))
			show(&c, b, k, t.args[0], lab_con_load(&c, walk.entry, 0, table.key))
			if len(t.args) > 1 {
				lab_con_cut_say(&c, b, k, ": ")
				full := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, lab_con_words(&c, "sl_out_cut_full", {k}, .I64), 0))
				show(&c, b, k, t.args[1], lab_con_load(&c, walk.entry, table.value_at, table.value))
				lab_mem_land(&c.b, full)
			}
			if !c.ok do return nil
			lab_con_walked(&c, walk)
			close(&c, &in_it)
		case t.info.kind == .Interface: lab_con_cut_say(&c, b, k, aprintf("<%s>", t.info.name))
		case:
			tuple, row, rest := t.info.is_tuple, is_query_row(t.info), is_c_whole(t)
			if self < 0 do return nil
			if len(t.info.fields) == 0 && !rest && !tuple {
				if !row do lab_con_cut_say(&c, b, k, t.info.name)
				break
			}
			in_it := open(&c, b, k, tuple ? "(" : row ? "{ " : aprintf("%s {{ ", t.info.name), tuple ? ")" : " }")
			for f, i in t.info.fields {
				comma := i > 0 ? ", " : ""
				next(&c, &in_it, lab_mem_const(&c.b, i), text(&c, tuple ? comma : tprintf("%s%s: ", comma, f.name)))
				at, held, ok := lab_con_part(g, t, i)
				if !ok do return nil
				show(&c, b, k, subst(f.type, t.info.params, t.args), lab_con_load(&c, self, at, held))
				if !c.ok do return nil
			}
			if rest do next(&c, &in_it, lab_mem_const(&c.b, len(t.info.fields)), text(&c, len(t.info.fields) > 0 ? ", .." : ".."))
			close(&c, &in_it)
		}
	case: return nil
	}
	if !c.ok do return nil
	if outer >= 0 do lab_con_shown_again(&c, b, outer)
	lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
	return lab_con_end(&c)
}

// Writes a value of `t` that's somewhere in memory, which is how cut.c calls for the value `debug` was given, and a record's table for a field.
lab_con_cut_at :: proc(g: ^Gen, t: ^Type, name: string, top: bool) -> ^Lab_Function {
	if !lab_con_wanted(g) do return nil
	// A union's case, as `Told.Missing`, is held as its union is, and shown as it is.
	t := t
	if p := prune(t); p != nil && p.kind == .Variant && lab_union(p) do t = named_type(p.info, p.args)
	c: Lab_Con
	if !lab_con_begin(&c, g, strings.clone(name), {&lab_con_pointer, &lab_con_pointer, &lab_con_pointer}, nil) do return nil
	at := c.params[2].words[0]
	c.fn.params[at], c.fn.code[at].kind = .Obj, .Obj
	v := lab_con_load(&c, at, 0, lab_box_ctype(t))
	show(&c, c.params[0].words[0], c.params[1].words[0], t, v, top)
	lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
	// The one `debug` gives the runtime (sl_out_cut_debug), which C calls with three addresses.
	if top do c.fn.c_form, c.fn.c_addresses = true, true
	return lab_con_end(&c)
}

// `debug` given limits. See debug_cut_body.
lab_con_cut_debug :: proc(c: ^Lab_Con, inst: ^Instance) -> (out: int, ok: bool) {
	if len(c.params) != 5 do return 0, false
	args: [6]int
	args[0] = lab_entry_symbol(&c.b, aprintf("%s_writes", inst.name))
	// Only its address matters from here.
	args[1] = lab_con_room(c, c.params[0])
	for v, i in c.params[1:] {
		if v.count != 2 || v.room >= 0 do return 0, false
		some := lab_con_is(c, lab_mem_op(&c.b, .And, .I64, v.words[0], lab_mem_const(&c.b, 0xff)), 0)
		args[i+2] = lab_con_pick(c, some, v.words[1], lab_mem_const(&c.b, max(i64)))
	}
	out = lab_con_words(c, "sl_out_cut_debug", args[:], .I64)
	if !param_borrowed(inst.f, 0) do lab_con_count(c, c.params[0], false)
	return out, c.ok
}

Lab_Con_Held :: struct {
	table: string,
	type:  ^Type,
}

// Shows what a value of an interface holds, by whichever table it has. See held_show.
lab_con_held_show :: proc(g: ^Gen, name: string, cases: []Lab_Con_Held, limits: bool) -> ^Lab_Function {
	if !lab_con_wanted(g) do return nil
	truth := lab_box_ctype(t_bool)
	params := limits ? []^C_Type{&lab_con_pointer, &lab_con_pointer, &lab_con_pointer, &lab_con_pointer, truth} : []^C_Type{&lab_con_pointer, &lab_con_pointer, &lab_con_pointer, truth}
	c: Lab_Con
	if !lab_con_begin(&c, g, strings.clone(name), params, nil) do return nil
	n := len(params)
	b, k, self, vt := c.params[0].words[0], c.params[1].words[0], c.params[n-3].words[0], c.params[n-2].words[0]
	c.fn.params[self], c.fn.code[self].kind = .Obj, .Obj
	top := lab_mem_op(&c.b, .And, .I64, c.params[n-1].words[0], lab_mem_const(&c.b, 0xff))
	for it in cases {
		other := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Eq, .Bool, vt, lab_entry_symbol(&c.b, it.table)))
		t := canon(it.type)
		ct := lab_box_ctype(t)
		v := ct.heap ? Lab_Con_Value{ct = ct, count = 1, room = -1, words = {self, 0}} : lab_con_load(&c, self, 16, ct)
		one :: proc(c: ^Lab_Con, b, k: int, t: ^Type, v: Lab_Con_Value, top, limits: bool) {
			if limits do show(c, b, k, t, v, top)
			else do lab_con_show(c, b, t, v, inside = true, plain = top)
		}
		shown := shown_as(t, true)
		// Only these are shown as themselves when they're all there is.
		if show_method(shown, true) == nil && (is_string_ct(lab_box_ctype(shown)) || shown.kind == .Prim && shown.prim == .Char) {
			inside := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, top, 0))
			one(&c, b, k, t, v, true, limits)
			lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
			lab_mem_land(&c.b, inside)
		}
		one(&c, b, k, t, v, false, limits)
		if !c.ok do return nil
		lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
		lab_mem_land(&c.b, other)
	}
	lab_entry_call(&c.b, "abort", {}, .Void)
	lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
	return lab_con_end(&c)
}

@(private = "file")
Arms :: struct {
	base, at, b, k: int,
	slots:          [][]Lab_Mem_Slot,
	type:           ^Type,
	members:        []^Type,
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
variant :: proc(c: ^Lab_Con, i: int, d: Arms) {
	variant := d.type.info.variants[i]
	named := len(variant.fields) > 0
	slots := d.slots[i]
	offsets := make([]int, len(slots), context.temp_allocator)
	_, _, ok := lab_mem_fields(c.g, slots, 0, offsets)
	if !ok || len(slots) != len(variant.fields) + len(variant.payload) {
		c.ok = false
		return
	}
	in_it: Inside
	shown := 0
	for slot, j in slots {
		raw := j < len(variant.fields) ? variant.fields[j].type : variant.payload[j - len(variant.fields)]
		t := subst(raw, d.type.info.params, d.type.args)
		// `Ok()`, as it's written. A union whose payload is `never` has its layout, and so its cut, which then may be the one for `void`:
		// a `Result<never>`'s `Ok` is never made, so it's written as the other's.
		if k := prune(t).kind; k == .Void || k == .Never do continue
		if shown == 0 do in_it = open(c, d.b, d.k, aprintf("%s%s", variant.name, named ? " { " : "("), named ? " }" : ")")
		comma := shown > 0 ? ", " : ""
		next(c, &in_it, lab_mem_const(&c.b, shown), text(c, named ? tprintf("%s%s: ", comma, variant.fields[shown].name) : comma))
		show(c, d.b, d.k, t, lab_con_load(c, d.base, d.at + offsets[j], slot.ct))
		if !c.ok do return
		shown += 1
	}
	if shown > 0 do close(c, &in_it)
	else do lab_con_cut_say(c, d.b, d.k, len(slots) > 0 ? aprintf("%s()", variant.name) : variant.name)
}
