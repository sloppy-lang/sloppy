package sloppy

import "core:strings"

// The names of what values are, and what's asked about an interface's table, as IR.

// Puts the name of the type `v` is in the slot `out`, as value_named does. With `failed`, as failed_named does, which leaves it for what's said as text.
lab_con_named :: proc(c: ^Lab_Con, out: int, t: ^Type, v: Lab_Con_Value, failed := false) {
	t := canon(t)
	if !c.ok do return
	choose :: proc(c: ^Lab_Con, tag, i: int) -> int {return lab_mem_op(&c.b, .Unless, .Void, lab_con_is(c, tag, i))}
	if t.kind == .Set {
		u, known := c.g.lab_mem_unions[v.ct]
		layout, ok := lab_mem_layout(c.g, v.ct)
		members := type_members(t)
		if !known || !ok || len(u.arms) != len(members) {
			c.ok = false
			return
		}
		room := lab_con_room(c, v)
		tag := lab_mem_op(&c.b, .Read, .I64, room, width = u.tag)
		for m, i in members {
			if len(u.arms[i]) != 1 do c.ok = false
			if !c.ok do return
			other := choose(c, tag, i)
			lab_con_named(c, out, m, lab_con_load(c, room, layout.payload, u.arms[i][0].ct), failed)
			lab_mem_land(&c.b, other)
		}
		return
	}
	if failed && lab_says_text(t) do return
	say :: proc(c: ^Lab_Con, out: int, text: string) {
		if c.g.ir_only != nil {
			// Strict literal symbols hold a pointer to the immortal string.
			id := lab_data_id(c.g, strings.clone(text))
			ptr := start_static(c, c.g.lab_data[id].symbol)
			lab_mem_op(&c.b, .Store, .Void, out, lab_mem_op(&c.b, .Read, .I64, ptr, width = 8))
		} else do lab_mem_op(&c.b, .Store, .Void, out, lab_entry_symbol(&c.b, lab_literal_name(text)))
	}
	by_value := (t.kind == .Named || t.kind == .Variant) && is_by_value_union(t.info)
	switch {
	case (t.kind == .Named || t.kind == .Variant) && t.info != option_info && (by_value || t.info.kind == .Union):
		tag: int
		if by_value {
			u, known := c.g.lab_mem_unions[v.ct]
			if !known do c.ok = false
			if !c.ok do return
			tag = lab_mem_op(&c.b, .Read, .I64, lab_con_room(c, v), width = u.tag)
		} else {
			shape, ok := lab_con_shape_of(c.g, v.ct)
			if !ok || shape.kind != .Union {
				c.ok = false
				return
			}
			tag = lab_mem_op(&c.b, .Read, .I64, lab_mem_op(&c.b, .Read, .Obj, lab_con_room(c, v), width = 8), value = i64(shape.header), width = 4)
		}
		whole := named_type(t.info, t.args)
		for variant, i in t.info.variants {
			other := choose(c, tag, i)
			say(c, out, strings.concatenate({lab_described(whole), ".", variant.name}))
			lab_mem_land(&c.b, other)
		}
	case lab_holds_any(t):
		if v.count != 2 || v.room >= 0 {
			c.ok = false
			return
		}
		named: string
		if c.g.ir_only != nil {
			if it := lab_ir_interface(c.g, v.ct); !it.named && lab_ir_may_write() do it.named = true
			named = aprintf("lab_held_name_%d", v.ct.id)
		} else {
			named = strings.clone(lab_held_name(t))
			lab_con_words(c, strings.concatenate({named, "_made"}), {})
		}
		lab_mem_op(&c.b, .Store, .Void, out, lab_con_words(c, named, {v.words[0], v.words[1]}, .I64))
	case: say(c, out, lab_described(t))
	}
}

// held_name's function, with a case for each table. Without any it can't be called.
lab_con_held_name :: proc(g: ^Gen, name: string, cases: []Lab_Con_Held) -> ^Lab_Function {
	if !lab_con_wanted(g) do return nil
	c: Lab_Con
	if !lab_con_begin(&c, g, strings.clone(name), {&lab_con_pointer, &lab_con_pointer}, lab_box_ctype(t_string)) do return nil
	self, vt := c.params[0].words[0], c.params[1].words[0]
	c.fn.params[self], c.fn.code[self].kind = .Obj, .Obj
	out := lab_mem_op(&c.b, .Slot, .Slot, lab_mem_const(&c.b, 0))
	for it in cases {
		other := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Eq, .Bool, vt, lab_entry_symbol(&c.b, it.table)))
		ct := lab_box_ctype(canon(it.type))
		v := ct.heap ? Lab_Con_Value{ct = ct, count = 1, room = -1, words = {self, 0}} : lab_con_load(&c, self, 16, ct)
		lab_con_named(&c, out, it.type, v)
		if !c.ok do return nil
		lab_mem_op(&c.b, .Return, a = lab_mem_op(&c.b, .Load, .I64, out))
		lab_mem_land(&c.b, other)
	}
	lab_entry_call(&c.b, "abort", {}, .Void)
	lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
	return lab_con_end(&c)
}

// held_as's function: the other interface's table for each table whose type says both.
lab_con_held_as :: proc(g: ^Gen, name: string, cases: [][2]string) -> ^Lab_Function {
	if !lab_con_wanted(g) do return nil
	c: Lab_Con
	if !lab_con_begin(&c, g, strings.clone(name), {&lab_con_pointer}, &lab_con_pointer) do return nil
	for it in cases {
		other := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Eq, .Bool, c.params[0].words[0], lab_entry_symbol(&c.b, it[0])))
		lab_mem_op(&c.b, .Return, a = lab_entry_symbol(&c.b, it[1]))
		lab_mem_land(&c.b, other)
	}
	lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
	return lab_con_end(&c)
}

// What's asked before a call on an interface nothing was made a value of.
lab_con_unmade :: proc(g: ^Gen, name, why: string) -> ^Lab_Function {
	if !lab_con_wanted(g) do return nil
	c: Lab_Con
	if !lab_con_begin(&c, g, name, {}, nil) do return nil
	lab_con_panic(&c, `""`, strings.clone(why))
	lab_mem_op(&c.b, .Return)
	return c.ok ? lab_con_end(&c) : nil
}
