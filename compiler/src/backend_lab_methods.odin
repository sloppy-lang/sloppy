package sloppy

import "core:strings"

// The built-in methods, as IR made from the layouts of what they work on. Each does what `builtin_body` writes in C for it. One that needs
// something that isn't known here gives nothing, and stays in C.

// Where a list has its length. What it has room for is after it, and then where its items are.
@(private = "file")
lab_con_length_at :: proc(g: ^Gen, ct: ^C_Type) -> (at: i64, ok: bool) {
	layout := g.lab_list_layouts[lab_layout_id(ct.id)] or_return
	return layout.room ? 24 : 16, true // one that can be on a cycle has a place on the collector's list first
}

lab_con_builtin :: proc(g: ^Gen, inst: ^Instance, key: string, ret: ^C_Type, choice := Builtin_Choice{}, at := "") -> ^Lab_Function {
	if !lab_con_wanted(g) do return nil
	params := make([]^C_Type, len(inst.params), context.temp_allocator)
	for p, i in inst.params do params[i] = lab_box_ctype(p)
	c: Lab_Con
	if !lab_con_begin(&c, g, inst.lent_name != "" ? inst.lent_name : inst.name, params, ret) do return nil
	if at != "" do lab_con_set_where(&c, at)
	// What's an object is read through, and passed on as a word.
	self := -1
	if len(params) > 0 && params[0].heap {
		self = c.params[0].words[0]
		c.fn.params[self], c.fn.code[self].kind = .Obj, .Obj
	}
	if inst.f.owner != nil && inst.f.owner.kind == .Interface {
		// What the table holds for the type that's there.
		v := len(c.params) > 0 ? c.params[0] : {}
		if !inst.f.decl.is_generated || v.count != 2 || v.room >= 0 do return nil
		index := 0
		for name, i in sorted_methods(inst.f.owner) do if name == inst.f.name do index = i
		table := v.words[1]
		c.fn.params[table], c.fn.code[table].kind = .Obj, .Obj
		args := make([]Lab_Con_Value, len(c.params), context.temp_allocator)
		copy(args, c.params)
		args[0] = {ct = &lab_con_pointer, count = 1, room = -1, words = {v.words[0], 0}}
		out, ok := lab_con_call(&c, "", args, ret, lab_mem_op(&c.b, .Read, .Obj, table, value = i64(8*index), width = 8))
		if !ok do return nil
		lab_con_return(&c, out)
		return lab_con_end(&c)
	}
	if choice.arms != nil do return lab_con_arms(&c, choice, ret)
	length_at: i64
	if len(params) > 0 && (key == "List.get" || strings.has_prefix(key, "MutList.")) {
		ok: bool
		if length_at, ok = lab_con_length_at(g, params[0]); !ok || self < 0 do return nil
	}
	switch key {
	case "Decimal.$read":
		if g.ir_only == nil || !lab_decimal_builtin(inst.f) do return nil
		_, payload := lab_con_arm(&c, ret, 0)
		out := lab_con_zeros(&c, ret)
		addr := lab_mem_op(&c.b, .Offset, .Obj, out.room, lab_mem_const(&c.b, payload), 1)
		why := lab_con_words(&c, "sl_ir_dec_read", {addr, self, c.params[1].words[0]}, .I64)
		if !param_borrowed(inst.f, 0) do lab_con_let_go(&c, self)
		fine := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, why, 0))
		lab_mem_op(&c.b, .Write, .Void, out.room, lab_mem_const(&c.b, 1), 0, 1)
		lab_mem_op(&c.b, .Write, .Void, addr, why, 0, 8)
		lab_mem_land(&c.b, fine)
		lab_con_return(&c, out)
	case "Decimal.fromFloat":
		// As stock's: None for NaN and the infinities, otherwise the shortest decimal that converts back.
		if g.ir_only == nil || !lab_decimal_builtin(inst.f) || len(c.params) != 1 do return nil
		_, payload := lab_con_arm(&c, ret, 0)
		out := lab_con_zeros(&c, ret)
		addr := lab_mem_op(&c.b, .Offset, .Obj, out.room, lab_mem_const(&c.b, payload), 1)
		some := lab_con_words(&c, "sl_ir_dec_from_float", {addr, c.params[0].words[0], lab_con_where(&c)}, .I64)
		// Past the None tag when there's one.
		found := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, some, 1))
		lab_mem_op(&c.b, .Write, .Void, out.room, lab_mem_const(&c.b, 1), 0, 1)
		lab_mem_land(&c.b, found)
		lab_con_return(&c, out)
	case ".$as":
		// The same words, by another name.
		from, from_ok := lab_mem_layout(g, params[0])
		to, to_ok := lab_mem_layout(g, ret)
		if !from_ok || !to_ok || from.size != to.size || params[0] != ret && !(strings.has_suffix(params[0].name, "*") && strings.has_suffix(ret.name, "*")) do return nil
		v := c.params[0]
		v.ct = ret
		lab_con_return(&c, v)
	case ".$isShared":
		if self < 0 do return nil
		flags := lab_mem_op(&c.b, .Read, .I64, self, value = 4, width = 2) // SlObj.flags
		lab_con_let_go(&c, self)
		lab_con_answer(&c, lab_mem_op(&c.b, .And, .I64, flags, lab_mem_const(&c.b, 1))) // SL_SHARED
	case "Option.expect":
		arm, payload := lab_con_arm(&c, params[0], 0)
		if !c.ok || arm != ret do return nil
		room := lab_con_room(&c, c.params[0])
		at := lab_con_where(&c)
		none := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, lab_mem_op(&c.b, .Read, .I64, room, width = g.lab_mem_unions[params[0]].tag), 0))
		lab_con_let_go(&c, c.params[1].words[0])
		lab_con_return(&c, lab_con_load(&c, room, payload, ret))
		lab_mem_land(&c.b, none)
		lab_entry_call(&c.b, g.tasks ? "sl_panic_string_soft" : "sl_panic_string", {at, c.params[1].words[0]}, .Void)
		lab_con_return(&c, lab_con_settle(&c, lab_con_zeros(&c, ret)))
	case "List.get", "MutList.get", "MutList.pop":
		item, payload := lab_con_arm(&c, ret, 0)
		if !c.ok || self < 0 do return nil
		out := lab_con_none(&c, ret)
		length := lab_mem_op(&c.b, .Read, .I64, self, value = length_at, width = 8)
		outside: [2]int
		index: int
		if key == "MutList.pop" {
			outside[0] = lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, lab_mem_const(&c.b, 0), length))
			index = lab_mem_op(&c.b, .Offset, .I64, length, lab_mem_const(&c.b, -1), 1)
			lab_mem_op(&c.b, .Write, .Void, self, index, length_at, 8)
		} else {
			index = c.params[1].words[0]
			outside = lab_con_outside(&c, index, length)
		}
		v := lab_con_load(&c, lab_con_item(&c, self, length_at, index, item), 0, item)
		lab_mem_op(&c.b, .Write, .Void, out.room, lab_mem_const(&c.b, 0), 0, g.lab_mem_unions[ret].tag)
		lab_con_store(&c, out.room, payload, v)
		if key != "MutList.pop" do lab_con_count(&c, v, true)
		for at in outside do if at != 0 do lab_mem_land(&c.b, at)
		lab_con_return(&c, lab_con_settle(&c, out))
	case "MutList.set", "MutList.remove":
		removes := key == "MutList.remove"
		item := removes ? ret : params[2]
		if self < 0 do return nil
		old := lab_con_zeros(&c, item)
		length := lab_mem_op(&c.b, .Read, .I64, self, value = length_at, width = 8)
		index := c.params[1].words[0]
		outside := lab_con_outside(&c, index, length)
		place := lab_con_item(&c, self, length_at, index, item)
		lab_con_store(&c, old.room, 0, lab_con_load(&c, place, 0, item))
		if !c.ok do return nil
		if removes {
			left := lab_mem_op(&c.b, .Offset, .I64, length, lab_mem_const(&c.b, -1), 1)
			lab_mem_op(&c.b, .Write, .Void, self, left, length_at, 8)
			layout, _ := lab_mem_layout(g, item)
			stride := i64(lab_mem_round(layout.size, layout.align))
			after := lab_mem_op(&c.b, .Offset, .I64, lab_mem_const(&c.b, 0), lab_mem_op(&c.b, .Offset, .I64, left, index, -1), stride)
			lab_con_words(&c, "memmove", {place, lab_mem_op(&c.b, .Offset, .Obj, place, lab_mem_const(&c.b, 1), stride), after})
			lab_con_return(&c, lab_con_settle(&c, old))
		} else {
			lab_con_store(&c, place, 0, c.params[2])
			lab_con_count(&c, lab_con_settle(&c, old), false)
			lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
		}
		for at in outside do lab_mem_land(&c.b, at)
		lab_entry_call(&c.b, "sl_index_unfit", {lab_con_where(&c), index, length}, .Void)
		lab_con_never_back(&c)
		if removes {
			lab_con_return(&c, lab_con_settle(&c, lab_con_zeros(&c, item)))
		} else {
			lab_con_count(&c, c.params[2], false)
			lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
		}
	case "MutList.clear":
		if self < 0 do return nil
		item := lab_box_ctype(inst.params[0].args[0])
		head := lab_mem_op(&c.b, .Loop)
		length := lab_mem_op(&c.b, .Read, .I64, self, value = length_at, width = 8)
		done := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, lab_mem_const(&c.b, 0), length))
		last := lab_mem_op(&c.b, .Offset, .I64, length, lab_mem_const(&c.b, -1), 1)
		lab_mem_op(&c.b, .Write, .Void, self, last, length_at, 8)
		c.action = .Drop
		lab_mem_slot(&c.b, lab_con_item(&c, self, length_at, last, item), 0, {ct = item, counted = item.rc}, "")
		back := lab_mem_op(&c.b, .Jump)
		c.fn.code[back].target = head
		lab_mem_land(&c.b, done)
		lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
	case "Channel.bounded":
		layout, ok := lab_mem_layout(g, lab_box_ctype(inst.ret.args[0]))
		if !ok || ret.drop_fn == "" do return nil
		lab_mem_op(&c.b, .Return, a = lab_entry_call(&c.b, "sl_chan_new", {c.params[0].words[0], lab_mem_const(&c.b, layout.size), lab_entry_symbol(&c.b, ret.drop_fn)}))
	case "Channel.$send", "Channel.$sendIfOpen", "Channel.$trySend":
		if self < 0 do return nil
		sent := lab_con_truth(&c, key == "Channel.$trySend" ? "sl_chan_try_send" : "sl_chan_send", {self, lab_con_room(&c, c.params[1])})
		fine := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, sent, 0))
		lab_con_count(&c, c.params[1], false)
		lab_mem_land(&c.b, fine)
		lab_con_let_go(&c, self)
		lab_mem_op(&c.b, .Return, a = key == "Channel.$send" ? lab_mem_const(&c.b, 0) : sent)
	case "Channel.recv", "Channel.$recvWithin":
		_, payload := lab_con_arm(&c, ret, 0)
		if !c.ok || self < 0 do return nil
		out := lab_con_none(&c, ret)
		place := lab_mem_op(&c.b, .Offset, .Obj, out.room, lab_mem_const(&c.b, 1), i64(payload))
		got := key == "Channel.recv" ? lab_con_truth(&c, "sl_chan_recv", {self, place}) : lab_con_truth(&c, "sl_chan_recv_within", {self, place, c.params[1].words[0]})
		nothing := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, got, 0))
		lab_mem_op(&c.b, .Write, .Void, out.room, lab_mem_const(&c.b, 0), 0, g.lab_mem_unions[ret].tag)
		lab_mem_land(&c.b, nothing)
		lab_con_let_go(&c, self)
		lab_con_return(&c, lab_con_settle(&c, out))
	case "Channel.$isClosed":
		if self < 0 do return nil
		closed := lab_con_truth(&c, "sl_chan_is_closed", {self})
		lab_con_let_go(&c, self)
		lab_mem_op(&c.b, .Return, a = closed)
	case "Channel.close":
		if self < 0 do return nil
		lab_con_words(&c, "sl_chan_close", {self})
		lab_con_let_go(&c, self)
		lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
	case "List.empty", "MutList.empty":
		if made := lab_con_new_list(&c, ret, -1); c.ok do lab_mem_op(&c.b, .Return, a = made)
	case "Map.empty", "MutMap.empty", "Set.empty", "MutSet.empty":
		lab_mem_op(&c.b, .Return, a = lab_con_words(&c, aprintf("table_new_%d", ret.id), {}, .Obj))
	case "MutList.push", "List.add":
		if self < 0 do return nil
		shared := -1
		if key == "List.add" {
			shared = lab_mem_op(&c.b, .Unless, .Void, lab_con_unique(&c, self))
		}
		if lab_con_push(&c, self, params[0], c.params[1]); !c.ok do return nil
		lab_mem_op(&c.b, .Return, a = key == "List.add" ? self : lab_mem_const(&c.b, 0))
		if shared >= 0 {
			lab_mem_land(&c.b, shared)
			copied := lab_con_copy_list(&c, self, params[0])
			lab_con_let_go(&c, self)
			if lab_con_push(&c, copied, params[0], c.params[1]); !c.ok do return nil
			lab_mem_op(&c.b, .Return, a = copied)
		}
	case "MutList.insert":
		item := params[2]
		length := lab_mem_op(&c.b, .Read, .I64, self, value = length_at, width = 8)
		index := c.params[1].words[0]
		outside: [2]int
		outside[0] = lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Lt, .Bool, index, lab_mem_const(&c.b, 0)))
		outside[1] = lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Lt, .Bool, length, index))
		lab_con_push(&c, self, params[0], c.params[2])
		place := lab_con_item(&c, self, length_at, index, item)
		if !c.ok do return nil
		stride := lab_con_stride(&c, item)
		after := lab_mem_op(&c.b, .Offset, .I64, lab_mem_const(&c.b, 0), lab_mem_op(&c.b, .Offset, .I64, length, index, -1), stride)
		lab_con_words(&c, "memmove", {lab_mem_op(&c.b, .Offset, .Obj, place, lab_mem_const(&c.b, 1), stride), place, after})
		lab_con_store(&c, place, 0, c.params[2])
		lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
		for at in outside do lab_mem_land(&c.b, at)
		lab_entry_call(&c.b, "sl_index_unfit", {lab_con_where(&c), index, length}, .Void)
		lab_con_never_back(&c)
		lab_con_count(&c, c.params[2], false)
		lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
	case "MutList.freeze", "MutMap.freeze", "MutSet.freeze":
		if self < 0 do return nil
		// If nothing else can see it, it's the immutable one from here on, since they're the same in memory.
		shared := lab_mem_op(&c.b, .Unless, .Void, lab_con_unique(&c, self))
		lab_mem_op(&c.b, .Return, a = self)
		lab_mem_land(&c.b, shared)
		copied: int
		if key == "MutList.freeze" {
			copied = lab_con_copy_list(&c, self, params[0])
			if !c.ok do return nil
			lab_mem_op(&c.b, .Write, .Void, copied, lab_mem_op(&c.b, .Read, .I64, self, value = 8, width = 8), 8, 8)
		} else do copied = lab_con_words(&c, aprintf("table_copy_%d", params[0].id), {self}, .Obj)
		lab_con_let_go(&c, self)
		lab_mem_op(&c.b, .Return, a = copied)
	case "List.toMut":
		if self < 0 do return nil
		copied := lab_con_copy_list(&c, self, params[0])
		if !c.ok do return nil
		if ret.root {
			if ret.drop_fn == "" do return nil
			lab_mem_op(&c.b, .Write, .Void, copied, lab_entry_symbol(&c.b, ret.drop_fn), 8, 8)
			lab_con_words(&c, "sl_cycle_root", {copied}, .Obj)
		}
		lab_con_let_go(&c, self)
		lab_mem_op(&c.b, .Return, a = copied)
	case "Map.get", "MutMap.get", "Map.has", "MutMap.has", "Set.has", "MutSet.has":
		at, t, ok := lab_con_find(&c, self, inst)
		if !ok do return nil
		none := lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Lt, .Bool, at, lab_mem_const(&c.b, 0)))
		if f := inst.f.name; f == "has" {
			lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 1))
			lab_mem_land(&c.b, none)
			lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
			break
		}
		item, payload := lab_con_arm(&c, ret, 0)
		if !c.ok || item != t.value do return nil
		out := lab_con_zeros(&c, ret)
		v := lab_con_load(&c, lab_con_table_entry(&c, t, self, at), t.value_at, item)
		lab_con_store(&c, out.room, payload, v)
		lab_con_count(&c, v, true)
		lab_con_return(&c, lab_con_settle(&c, out))
		lab_mem_land(&c.b, none)
		lab_con_return(&c, lab_con_settle(&c, lab_con_none(&c, ret)))
	case "Map.put", "MutMap.put", "Set.add", "MutSet.add":
		t, ok := lab_con_table(&c, inst)
		if !ok || self < 0 do return nil
		v := Lab_Con_Value{ct = t.value, count = 1, room = -1}
		if len(c.params) > 2 do v = c.params[2]
		else do v.words[0] = lab_mem_const(&c.b, 0)
		put :: proc(c: ^Lab_Con, table: int, v: Lab_Con_Value) {
			into := c.params[0]
			into.words[0] = table
			_, ok := lab_con_call(c, aprintf("table_put_%d", into.ct.id), {into, c.params[1], v}, nil)
			c.ok &&= ok
		}
		if inst.f.owner.name == "MutMap" || inst.f.owner.name == "MutSet" {
			put(&c, self, v)
			lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
			break
		}
		shared := lab_mem_op(&c.b, .Unless, .Void, lab_con_unique(&c, self))
		put(&c, self, v)
		lab_mem_op(&c.b, .Return, a = self)
		lab_mem_land(&c.b, shared)
		copied := lab_con_words(&c, aprintf("table_copy_%d", params[0].id), {self}, .Obj)
		lab_con_let_go(&c, self)
		put(&c, copied, v)
		lab_mem_op(&c.b, .Return, a = copied)
	case "MutMap.remove", "MutSet.remove":
		at, t, ok := lab_con_find(&c, self, inst)
		if !ok do return nil
		none := lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Lt, .Bool, at, lab_mem_const(&c.b, 0)))
		entry := lab_con_table_entry(&c, t, self, at)
		if key == "MutSet.remove" {
			lab_con_count(&c, lab_con_load(&c, entry, 0, t.key), false)
			lab_con_words(&c, aprintf("table_take_%d", params[0].id), {self, at})
			lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 1))
			lab_mem_land(&c.b, none)
			lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
			break
		}
		item, payload := lab_con_arm(&c, ret, 0)
		if !c.ok || item != t.value do return nil
		out := lab_con_zeros(&c, ret)
		lab_con_store(&c, out.room, payload, lab_con_load(&c, entry, t.value_at, item))
		lab_con_count(&c, lab_con_load(&c, entry, 0, t.key), false)
		lab_con_words(&c, aprintf("table_take_%d", params[0].id), {self, at})
		lab_con_return(&c, lab_con_settle(&c, out))
		lab_mem_land(&c.b, none)
		lab_con_return(&c, lab_con_settle(&c, lab_con_none(&c, ret)))
	case "Map.remove", "Set.remove":
		if self < 0 do return nil
		shared := lab_mem_op(&c.b, .Unless, .Void, lab_con_unique(&c, self))
		for on in ([2]int{self, -1}) {
			on := on
			if on < 0 {
				lab_mem_land(&c.b, shared)
				on = lab_con_words(&c, aprintf("table_copy_%d", params[0].id), {self}, .Obj)
				lab_con_let_go(&c, self)
			}
			at, t, ok := lab_con_find(&c, on, inst)
			if !ok do return nil
			lab_con_count(&c, c.params[1], false)
			none := lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Lt, .Bool, at, lab_mem_const(&c.b, 0)))
			entry := lab_con_table_entry(&c, t, on, at)
			lab_con_count(&c, lab_con_load(&c, entry, 0, t.key), false)
			if key == "Map.remove" do lab_con_count(&c, lab_con_load(&c, entry, t.value_at, t.value), false)
			lab_con_words(&c, aprintf("table_take_%d", params[0].id), {on, at})
			lab_mem_land(&c.b, none)
			lab_mem_op(&c.b, .Return, a = on)
		}
	case "Map.keys", "MutMap.keys", "Map.values", "MutMap.values", "Set.toList", "MutSet.toList", "Map.entries", "MutMap.entries":
		t, ok := lab_con_table(&c, inst)
		if !ok || self < 0 do return nil
		out := lab_con_new_list(&c, ret, lab_mem_op(&c.b, .Read, .I64, self, value = t.at, width = 8))
		if !c.ok do return nil
		walk := lab_con_walk(&c, t, self)
		if inst.f.name == "entries" {
			entry := lab_box_ctype(inst.ret.args[0])
			k, _ := lab_mem_layout(g, t.key)
			v, _ := lab_mem_layout(g, t.value)
			if !entry.heap || entry.root || entry.drop_fn == "" do return nil
			value_at := lab_mem_round(16 + k.size, v.align)
			size := lab_mem_round(value_at + v.size, 8)
			made := lab_con_words(&c, "sl_alloc", {lab_mem_const(&c.b, size), lab_entry_symbol(&c.b, entry.drop_fn)}, .Obj)
			for part in ([2]struct {from, to: int, ct: ^C_Type}{{0, 16, t.key}, {t.value_at, value_at, t.value}}) {
				held := lab_con_load(&c, walk.entry, part.from, part.ct)
				if !c.ok do return nil
				lab_con_store(&c, made, part.to, held)
				lab_con_count(&c, held, true)
			}
			lab_con_push(&c, out, ret, {ct = entry, count = 1, room = -1, words = {made, 0}})
		} else {
			item := inst.f.name == "values" ? t.value : t.key
			held := lab_con_load(&c, walk.entry, item == t.value && inst.f.name == "values" ? t.value_at : 0, item)
			if !c.ok do return nil
			lab_con_count(&c, held, true)
			lab_con_push(&c, out, ret, held)
		}
		lab_con_walked(&c, walk)
		lab_mem_op(&c.b, .Return, a = out)
	case: if !lab_con_runs(&c, inst, key, ret, self) do return nil
	}
	return lab_con_end(&c)
}

// What's known of a map or a set in memory. It starts with how many it has, then how many entries are used, the room for them, the entries, the
// index's size, and the index.
Lab_Con_Table :: struct {
	at:            i64, // where that is
	key, value:    ^C_Type,
	value_at:      int, // in an entry, whose key is first
	hash_at, size: int,
}

@(private = "file")
lab_con_table :: proc(c: ^Lab_Con, inst: ^Instance) -> (t: Lab_Con_Table, ok: bool) {
	if len(inst.params) == 0 do return
	self := lab_box_ctype(inst.params[0]).type
	return lab_con_table_of(c.g, lab_box_ctype(inst.params[0]), lab_box_ctype(self.args[0]), lab_box_ctype(len(self.args) > 1 ? self.args[1] : t_void))
}

lab_con_table_of :: proc(g: ^Gen, self, key, value: ^C_Type) -> (t: Lab_Con_Table, ok: bool) {
	room := g.lab_table_rooms[lab_layout_id(self.id)] or_return
	t.at = room ? 24 : 16
	t.key, t.value = key, value
	k := lab_mem_layout(g, t.key) or_return
	v := lab_mem_layout(g, t.value) or_return
	if k.size == 0 || v.size == 0 || k.align > 8 || v.align > 8 do return
	t.value_at = lab_mem_round(k.size, v.align)
	t.hash_at = lab_mem_round(t.value_at + v.size, 8)
	t.size = t.hash_at + 8
	return t, true
}

lab_con_table_entry :: proc(c: ^Lab_Con, t: Lab_Con_Table, table, at: int) -> int {
	return lab_mem_op(&c.b, .Offset, .Obj, lab_mem_op(&c.b, .Read, .Obj, table, value = t.at + 24, width = 8), at, i64(t.size))
}

// table_find_N: which entry has the method's key, or less than 0.
@(private = "file")
lab_con_find :: proc(c: ^Lab_Con, table: int, inst: ^Instance) -> (found: int, t: Lab_Con_Table, ok: bool) {
	if table < 0 || len(c.params) < 2 do return
	t = lab_con_table(c, inst) or_return
	if c.params[1].ct != t.key do return
	found, ok = lab_con_find_key(c, table, c.params[0].ct, c.params[1], t)
	return found, t, ok
}

lab_con_find_key :: proc(c: ^Lab_Con, table: int, table_ct: ^C_Type, k: Lab_Con_Value, t: Lab_Con_Table) -> (found: int, ok: bool) {
	// Which of its two hashes a map places its keys by is seen from what's in an empty place.
	made := lab_con_call(c, aprintf("hash_%d", t.key.id), {k}, lab_box_ctype(t_int)) or_return
	hash := lab_mem_op(&c.b, .And, .I64, made.words[0], lab_mem_const(&c.b, max(i64)))
	mask := lab_mem_op(&c.b, .Offset, .I64, lab_mem_op(&c.b, .Read, .I64, table, value = t.at + 32, width = 8), lab_mem_const(&c.b, -1), 1)
	index := lab_mem_op(&c.b, .Read, .Obj, table, value = t.at + 40, width = 8)
	at := lab_mem_op(&c.b, .Slot, .Slot, lab_mem_op(&c.b, .And, .I64, hash, mask))
	out := lab_mem_op(&c.b, .Slot, .Slot, lab_mem_const(&c.b, -1))
	head := lab_mem_op(&c.b, .Loop)
	place := lab_mem_op(&c.b, .Load, .I64, at)
	e := lab_mem_op(&c.b, .Read, .I64, lab_mem_op(&c.b, .Offset, .Obj, index, place, 4), width = 4)
	empty := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, e, lab_mem_const(&c.b, 1 << 31)))
	entry := lab_con_table_entry(c, t, table, e)
	no := make([dynamic]int, context.temp_allocator)
	lab_con_same(c, lab_mem_op(&c.b, .Read, .I64, entry, value = i64(t.hash_at), width = 8), hash, &no)
	lab_con_equal(c, lab_con_load(c, entry, 0, t.key), k, lab_box_ctype(t_bool), &no)
	if !c.ok do return
	lab_mem_op(&c.b, .Store, .Void, out, e)
	done := lab_mem_op(&c.b, .Jump)
	for jump in no do lab_mem_land(&c.b, jump)
	next := lab_mem_op(&c.b, .And, .I64, lab_mem_op(&c.b, .Offset, .I64, place, lab_mem_const(&c.b, 1), 1), mask)
	lab_mem_op(&c.b, .Store, .Void, at, next)
	back := lab_mem_op(&c.b, .Jump)
	c.fn.code[back].target = head
	lab_mem_land(&c.b, empty)
	nowhere := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, e, 0xffff_ffff))
	where_it_is := Lab_Con_Value{ct = table_ct, count = 1, room = -1, words = {index, 0}}
	missed := lab_con_call(c, aprintf("table_miss_%d", table_ct.id), {where_it_is, k}, lab_box_ctype(t_int)) or_return
	lab_mem_op(&c.b, .Store, .Void, out, missed.words[0])
	lab_mem_land(&c.b, nowhere)
	lab_mem_land(&c.b, done)
	return lab_mem_op(&c.b, .Load, .I64, out), true
}

// A walk over a table's entries, past what's been removed.
Lab_Con_Walk :: struct {entry, at, i, head, done, dead: int}

lab_con_walk :: proc(c: ^Lab_Con, t: Lab_Con_Table, table: int) -> (w: Lab_Con_Walk) {
	w.at = lab_mem_op(&c.b, .Slot, .Slot, lab_mem_const(&c.b, 0))
	w.head = lab_mem_op(&c.b, .Loop)
	w.i = lab_mem_op(&c.b, .Load, .I64, w.at)
	used := lab_mem_op(&c.b, .Read, .I64, table, value = t.at + 8, width = 8)
	w.done = lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, w.i, used))
	w.entry = lab_con_table_entry(c, t, table, w.i)
	// The top bit says it's dead.
	w.dead = lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Lt, .Bool, lab_mem_op(&c.b, .Read, .I64, w.entry, value = i64(t.hash_at), width = 8), lab_mem_const(&c.b, 0)))
	return
}

lab_con_walked :: proc(c: ^Lab_Con, w: Lab_Con_Walk) {
	lab_mem_land(&c.b, w.dead)
	lab_mem_op(&c.b, .Store, .Void, w.at, lab_mem_op(&c.b, .Offset, .I64, w.i, lab_mem_const(&c.b, 1), 1))
	back := lab_mem_op(&c.b, .Jump)
	c.fn.code[back].target = w.head
	lab_mem_land(&c.b, w.done)
}

// sl_is_unique: one owner, and no flags. As in C, the count is read only when there are no flags: another thread may be changing a
// shared object's count, atomically, and one read of both would race with it (ThreadSanitizer saw that in tests/run/parallel_shared).
lab_con_unique :: proc(c: ^Lab_Con, object: int) -> int {
	owners := lab_mem_op(&c.b, .Slot, .Slot, lab_mem_const(&c.b, 0))
	flags := lab_mem_op(&c.b, .Read, .I64, object, value = 4, width = 2) // SlObj.flags
	flagged := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(c, flags, 0))
	lab_mem_op(&c.b, .Store, .Void, owners, lab_mem_op(&c.b, .Read, .I64, object, width = 4)) // SlObj.rc
	lab_mem_land(&c.b, flagged)
	return lab_con_is(c, lab_mem_op(&c.b, .Load, .I64, owners), 1)
}

@(private = "file")
lab_con_stride :: proc(c: ^Lab_Con, item: ^C_Type) -> i64 {
	layout, ok := lab_mem_layout(c.g, item)
	if !ok || layout.size == 0 || layout.align > 8 do c.ok = false
	return c.ok ? i64(lab_mem_round(layout.size, layout.align)) : 1
}

// list_new_N, with room for some, or for as many as an empty one starts with if that's less than 0.
lab_con_new_list :: proc(c: ^Lab_Con, list: ^C_Type, room: int) -> int {
	INSIDE :: 192 // SL_LIST_INSIDE
	START :: 4
	layout, known := c.g.lab_list_layouts[lab_layout_id(list.id)]
	if !known || list.drop_fn == "" {
		c.ok = false
		return 0
	}
	at := i64(layout.room ? 24 : 16)
	stride := lab_con_stride(c, layout.item)
	if !c.ok do return 0
	cap, bytes: int
	inside := room < 0 && START*stride <= INSIDE
	if room < 0 {
		cap, bytes = lab_mem_const(&c.b, START), lab_mem_const(&c.b, START*stride)
	} else {
		cap = lab_con_pick(c, lab_mem_op(&c.b, .Lt, .Bool, lab_mem_const(&c.b, 0), room), room, lab_mem_const(&c.b, START))
		bytes = lab_mem_op(&c.b, .Offset, .I64, lab_mem_const(&c.b, 0), cap, stride)
	}
	more := bytes
	if !inside do more = lab_con_pick(c, lab_mem_op(&c.b, .Lt, .Bool, lab_mem_const(&c.b, INSIDE), bytes), lab_mem_const(&c.b, 0), bytes)
	made := lab_con_words(c, "sl_alloc_more", {lab_mem_const(&c.b, at + 24), more, lab_entry_symbol(&c.b, list.drop_fn)}, .Obj)
	if list.root do lab_con_words(c, "sl_cycle_root", {made}, .Obj)
	lab_mem_op(&c.b, .Write, .Void, made, cap, at + 8, 8)
	lab_mem_op(&c.b, .Write, .Void, made, lab_mem_op(&c.b, .Offset, .Obj, made, lab_mem_const(&c.b, 1), at + 24), at + 16, 8)
	if inside do return made
	fits := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, lab_mem_const(&c.b, INSIDE), bytes))
	apart := lab_con_words(c, "sl_buf_alloc", {bytes}, .I64)
	lab_mem_op(&c.b, .Write, .Void, made, apart, at + 16, 8)
	fine := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(c, apart, 0))
	lab_con_words(c, "abort", {})
	lab_mem_land(&c.b, fine)
	lab_mem_land(&c.b, fits)
	return made
}

// list_push_N
lab_con_push :: proc(c: ^Lab_Con, list: int, ct: ^C_Type, v: Lab_Con_Value) {
	at, known := lab_con_length_at(c.g, ct)
	stride := lab_con_stride(c, v.ct)
	if !known || !c.ok {
		c.ok = false
		return
	}
	length := lab_mem_op(&c.b, .Read, .I64, list, value = at, width = 8)
	room := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Eq, .Bool, length, lab_mem_op(&c.b, .Read, .I64, list, value = at + 8, width = 8)))
	one := lab_mem_const(&c.b, 1)
	grown := lab_con_words(c, "sl_list_grow", {
		lab_mem_op(&c.b, .Read, .I64, list, value = at + 16, width = 8),
		lab_mem_op(&c.b, .Offset, .Obj, list, one, at + 8), lab_mem_op(&c.b, .Offset, .Obj, list, one, at + 24),
		lab_mem_const(&c.b, stride),
	}, .I64)
	lab_mem_op(&c.b, .Write, .Void, list, grown, at + 16, 8)
	lab_mem_land(&c.b, room)
	lab_con_store(c, lab_con_item(c, list, at, length, v.ct), 0, v)
	lab_mem_op(&c.b, .Write, .Void, list, lab_mem_op(&c.b, .Offset, .I64, length, lab_mem_const(&c.b, 1), 1), at, 8)
}

// list_copy_N, with room for one more
@(private = "file")
lab_con_copy_list :: proc(c: ^Lab_Con, from: int, ct: ^C_Type) -> int {
	layout, known := c.g.lab_list_layouts[lab_layout_id(ct.id)]
	if !known {
		c.ok = false
		return 0
	}
	at := i64(layout.room ? 24 : 16)
	length := lab_mem_op(&c.b, .Read, .I64, from, value = at, width = 8)
	out := lab_con_new_list(c, ct, lab_mem_op(&c.b, .Offset, .I64, length, lab_mem_const(&c.b, 1), 1))
	if !c.ok do return 0
	lab_mem_op(&c.b, .Write, .Void, out, length, at, 8)
	items := lab_mem_op(&c.b, .Read, .Obj, out, value = at + 16, width = 8)
	bytes := lab_mem_op(&c.b, .Offset, .I64, lab_mem_const(&c.b, 0), length, lab_con_stride(c, layout.item))
	lab_con_words(c, "memcpy", {items, lab_mem_op(&c.b, .Read, .I64, from, value = at + 16, width = 8), bytes})
	if !layout.item.rc do return out
	i := lab_mem_op(&c.b, .Slot, .Slot, lab_mem_const(&c.b, 0))
	head := lab_mem_op(&c.b, .Loop)
	now := lab_mem_op(&c.b, .Load, .I64, i)
	done := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, now, length))
	lab_con_count(c, lab_con_load(c, lab_con_item(c, out, at, now, layout.item), 0, layout.item), true)
	lab_mem_op(&c.b, .Store, .Void, i, lab_mem_op(&c.b, .Offset, .I64, now, lab_mem_const(&c.b, 1), 1))
	back := lab_mem_op(&c.b, .Jump)
	c.fn.code[back].target = head
	lab_mem_land(&c.b, done)
	return out
}

// list_new_N, list_push_N and list_copy_N themselves, for what still calls them.
lab_con_list_helper :: proc(g: ^Gen, ct, item: ^C_Type, kind: Lab_Helper_Kind) -> ^Lab_Function {
	if !lab_con_wanted(g) do return nil
	c: Lab_Con
	switch kind {
	case .ListNew:
		if !lab_con_begin(&c, g, aprintf("list_new_%d", ct.id), {lab_box_ctype(t_int)}, ct) do return nil
		made := lab_con_new_list(&c, ct, c.params[0].words[0])
		if !c.ok do return nil
		lab_mem_op(&c.b, .Return, a = made)
	case .ListPush:
		if !lab_con_begin(&c, g, aprintf("list_push_%d", ct.id), {ct, item}, nil) do return nil
		list := c.params[0].words[0]
		c.fn.params[list], c.fn.code[list].kind = .Obj, .Obj
		lab_con_push(&c, list, ct, c.params[1])
		if !c.ok do return nil
		lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
	case .ListCopy:
		if !lab_con_begin(&c, g, aprintf("list_copy_%d", ct.id), {ct}, ct) do return nil
		from := c.params[0].words[0]
		c.fn.params[from], c.fn.code[from].kind = .Obj, .Obj
		made := lab_con_copy_list(&c, from, ct)
		if !c.ok do return nil
		lab_mem_op(&c.b, .Return, a = made)
	}
	return lab_con_end(&c)
}

// What an arm of a by-value union with one part holds, and where.
@(private = "file")
lab_con_arm :: proc(c: ^Lab_Con, ct: ^C_Type, arm: int) -> (item: ^C_Type, at: int) {
	u, known := c.g.lab_mem_unions[ct]
	layout, ok := lab_mem_layout(c.g, ct)
	if !known || !ok || ct.heap || arm >= len(u.arms) || len(u.arms[arm]) != 1 {
		c.ok = false
		return nil, 0
	}
	return u.arms[arm][0].ct, layout.payload
}

// An `Option` that's `None`, in room of its own.
@(private = "file")
lab_con_none :: proc(c: ^Lab_Con, ct: ^C_Type) -> Lab_Con_Value {
	v := lab_con_zeros(c, ct)
	if c.ok do lab_mem_op(&c.b, .Write, .Void, v.room, lab_mem_const(&c.b, 1), 0, c.g.lab_mem_unions[ct].tag)
	return v
}

// Branches taken where an index isn't one of a list's.
lab_con_outside :: proc(c: ^Lab_Con, index, length: int) -> [2]int {
	below := lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Lt, .Bool, index, lab_mem_const(&c.b, 0)))
	return {below, lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Ge, .Bool, index, length))}
}

lab_con_item :: proc(c: ^Lab_Con, list: int, length_at: i64, index: int, item: ^C_Type) -> int {
	layout, ok := lab_mem_layout(c.g, item)
	if !ok || layout.size == 0 {
		c.ok = false
		return 0
	}
	items := lab_mem_op(&c.b, .Read, .Obj, list, value = length_at + 16, width = 8)
	return lab_mem_op(&c.b, .Offset, .Obj, items, index, i64(lab_mem_round(layout.size, layout.align)))
}

// `sl_where`, which each thread has its own of.
lab_con_where :: proc(c: ^Lab_Con) -> int {
	append(&c.texts, "sl_where")
	return lab_mem_op(&c.b, .Read, .I64, lab_mem_op(&c.b, .Symbol, .Obj, len(c.texts) - 1, value = 2), width = 8)
}

@(private = "file")
lab_con_let_go :: proc(c: ^Lab_Con, object: int) {lab_con_words(c, "lab_release", {object})}

// Calls something of the runtime's with words and addresses.
lab_con_words :: proc(c: ^Lab_Con, symbol: string, args: []int, result := Lab_Kind.Void) -> int {
	kinds, ids := make([]Lab_Kind, len(args)), make([]int, len(args))
	for id, i in args do kinds[i], ids[i] = c.fn.code[id].kind, id
	append(&c.fn.calls, Lab_Call{symbol = symbol, result = result, params = kinds, args = ids})
	return lab_mem_op(&c.b, .Call, result, len(c.fn.calls) - 1)
}

// The same for one that gives C's `bool`, of which only the low byte says anything.
@(private = "file")
lab_con_truth :: proc(c: ^Lab_Con, symbol: string, args: []int) -> int {
	return lab_mem_op(&c.b, .And, .I64, lab_con_words(c, symbol, args, .I64), lab_mem_const(&c.b, 0xff))
}

@(private = "file")
lab_con_answer :: proc(c: ^Lab_Con, word: int) {lab_mem_op(&c.b, .Return, a = word)}

// A closure that does nothing: all there is to its C is finding what it holds.
lab_con_idle :: proc(g: ^Gen, name, body: string, params: []^Type, ret: ^C_Type) -> ^Lab_Function {
	if !lab_con_wanted(g) || ret.name != "SlUnit" do return nil
	rest := body
	if strings.has_prefix(rest, "Env_") {
		end := strings.index(rest, " *)self;\n")
		if end < 0 || strings.index_byte(rest[:end], '\n') >= 0 do return nil
		rest = rest[end+len(" *)self;\n"):]
	}
	if rest != "{\n}\nreturn 0;\n" && rest != "return 0;\n" do return nil
	cts := make([]^C_Type, len(params)+1, context.temp_allocator)
	cts[0] = &lab_con_pointer
	for p, i in params do cts[i+1] = lab_box_ctype(p)
	c: Lab_Con
	if !lab_con_begin(&c, g, name, cts, ret) do return nil
	lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
	return lab_con_end(&c)
}
