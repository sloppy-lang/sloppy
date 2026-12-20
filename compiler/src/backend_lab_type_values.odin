package sloppy

// What a type's values need, as IR made from its layout: counting a by-value one's
// owners, comparing two, and making one type's value another's. See
// backend_lab_convention.odin for how they're passed.

// A value in memory, read as it's passed. It stays where it is if it's over 16 bytes.
lab_con_load :: proc(c: ^Lab_Con, base, at: int, ct: ^C_Type) -> Lab_Con_Value {
	layout, ok := lab_mem_layout(c.g, ct)
	if !ok || layout.size == 0 {
		c.ok = false
		return {ct = ct, room = -1}
	}
	v := Lab_Con_Value{ct = ct, count = (layout.size + 7) / 8, room = -1}
	if v.count > 2 {
		v.room = at == 0 ? base : lab_mem_op(&c.b, .Offset, .Obj, base, lab_mem_const(&c.b, 1), i64(at))
		return v
	}
	for j in 0 ..< v.count do v.words[j] = lab_con_word(c, base, at + 8*j, min(8, layout.size - 8*j))
	return v
}

// A value lab_con_load left where it was read from, copied to room of its own, so writing over that place doesn't change it: an exchange
// reads the old item, puts the new one where it was, and then gives the old one back.
lab_con_copy :: proc(c: ^Lab_Con, v: Lab_Con_Value) -> Lab_Con_Value {
	if v.room < 0 do return v
	layout, ok := lab_mem_layout(c.g, v.ct)
	if !ok {
		c.ok = false
		return v
	}
	out := v
	out.room = lab_mem_op(&c.b, .Room, .Obj, value = i64(8*v.count))
	// The room is whole words, so each is written whole; only what's there is read.
	for at := 0; at < layout.size; at += 8 {
		lab_mem_op(&c.b, .Write, .Void, out.room, lab_con_word(c, v.room, at, min(8, layout.size - at)), i64(at), 8)
	}
	return out
}

// The bytes left for one of these, that are still there after `done` of them. There's no reading 3, 5, 6 or 7 at once.
@(private = "file")
lab_con_piece :: proc(size, done: int) -> int {
	for width in ([4]int{8, 4, 2, 1}) do if size - done >= width do return width
	return 0
}

// Up to 8 bytes as a word, with nothing read from past them.
@(private = "file")
lab_con_word :: proc(c: ^Lab_Con, base, at, size: int) -> int {
	width := lab_con_piece(size, 0)
	word := lab_mem_op(&c.b, .Read, .I64, base, value = i64(at), width = width)
	for done := width; done < size; done += width {
		width = lab_con_piece(size, done)
		part := lab_mem_op(&c.b, .Read, .I64, base, value = i64(at + done), width = width)
		word = lab_mem_op(&c.b, .Or, .I64, word, lab_mem_op(&c.b, .Shl, .I64, part, lab_mem_const(&c.b, 8*done)))
	}
	return word
}

lab_con_store :: proc(c: ^Lab_Con, base, at: int, v: Lab_Con_Value) {
	layout, ok := lab_mem_layout(c.g, v.ct)
	if !ok {
		c.ok = false
		return
	}
	for j in 0 ..< v.count {
		size := min(8, layout.size - 8*j)
		word := v.room < 0 ? v.words[j] : lab_con_word(c, v.room, 8*j, size)
		for done, width := 0, 0; done < size; done += width {
			width = lab_con_piece(size, done)
			part := done == 0 ? word : lab_mem_op(&c.b, .Shr, .I64, word, lab_mem_const(&c.b, 8*done))
			lab_mem_op(&c.b, .Write, .Void, base, part, i64(at + 8*j + done), width)
		}
	}
}

// Room for a whole value, all zeros.
lab_con_zeros :: proc(c: ^Lab_Con, ct: ^C_Type) -> Lab_Con_Value {
	layout, ok := lab_mem_layout(c.g, ct)
	if !ok || layout.size == 0 {
		c.ok = false
		return {ct = ct, room = -1}
	}
	v := Lab_Con_Value{ct = ct, count = (layout.size + 7) / 8}
	v.room = lab_mem_op(&c.b, .Room, .Obj, value = i64(8*v.count))
	zero := lab_mem_const(&c.b, 0)
	for j in 0 ..< v.count do lab_mem_op(&c.b, .Write, .Void, v.room, zero, i64(8*j), 8)
	return v
}

// What's in the room, as it's passed.
lab_con_settle :: proc(c: ^Lab_Con, v: Lab_Con_Value) -> Lab_Con_Value {
	if v.count > 2 do return v
	out := v
	out.room = -1
	for j in 0 ..< v.count do out.words[j] = lab_mem_op(&c.b, .Read, .I64, v.room, value = i64(8*j), width = 8)
	return out
}

// ret_N and rel_N.
lab_con_counting :: proc(g: ^Gen, name: string, ct: ^C_Type, keep: bool) -> ^Lab_Function {
	if !lab_con_wanted(g) do return nil
	c: Lab_Con
	if !lab_con_begin(&c, g, name, {ct}, nil) do return nil
	lab_con_count(&c, c.params[0], keep)
	lab_mem_op(&c.b, .Return)
	return lab_con_end(&c)
}

// A checked injection may wrap an integer in its named type. Matching
// slot sizes alone cannot establish that two payloads are interchangeable.
lab_con_same_value :: proc(g: ^Gen, a, b: ^C_Type) -> bool {
	if a == b do return true
	if g.ir_only == nil || a == nil || b == nil || a.name == "" || a.name != b.name do return false
	return lab_nominal_int(a.type) && lab_nominal_int_base(a.type) == b.type ||
	       lab_nominal_int(b.type) && lab_nominal_int_base(b.type) == a.type
}

Lab_Con_Arm :: struct {
	from, to: int, // which arm of each
	convert:  string, // the function that makes the one the other, if it isn't the same in memory
}

// Between by-value unions of the same kind, or into a set from one of its members.
lab_con_convert :: proc(g: ^Gen, name: string, from, to: ^C_Type, arms: []Lab_Con_Arm, member: bool) -> ^Lab_Function {
	if !lab_con_wanted(g) do return nil
	into, known := g.lab_mem_unions[to]
	source, union_known := g.lab_mem_unions[from]
	if !known || !member && !union_known do return nil
	c: Lab_Con
	if !lab_con_begin(&c, g, name, {from}, to) do return nil
	out := lab_con_zeros(&c, to)
	if !c.ok do return nil
	to_layout, _ := lab_mem_layout(g, to)
	from_layout, _ := lab_mem_layout(g, from)
	move :: proc(c: ^Lab_Con, v: Lab_Con_Value, room, at: int, ct: ^C_Type, convert: string) {
		v := v
		if convert != "" {
			made, ok := lab_con_call(c, convert, {v}, ct)
			c.ok &&= ok
			v = made
		} else if !lab_con_same_value(c.g, v.ct, ct) do c.ok = false
		if c.ok do lab_con_store(c, room, at, v)
	}
	if member {
		lab_mem_op(&c.b, .Write, .Void, out.room, lab_mem_const(&c.b, arms[0].to), 0, into.tag)
		move(&c, c.params[0], out.room, to_layout.payload, into.arms[arms[0].to][0].ct, arms[0].convert)
	} else {
		room := lab_con_room(&c, c.params[0])
		tag := lab_mem_op(&c.b, .Read, .I64, room, width = source.tag)
		done := make([dynamic]int, context.temp_allocator)
		for arm in arms {
			slots := source.arms[arm.from]
			other := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, tag, arm.from))
			lab_mem_op(&c.b, .Write, .Void, out.room, lab_mem_const(&c.b, arm.to), 0, into.tag)
			if len(slots) == 1 && len(into.arms[arm.to]) == 1 {
				v := lab_con_load(&c, room, from_layout.payload, slots[0].ct)
				if !c.ok do return nil
				move(&c, v, out.room, to_layout.payload, into.arms[arm.to][0].ct, arm.convert)
				if !c.ok do return nil
			} else if len(slots) != 0 || len(into.arms[arm.to]) != 0 do return nil
			append(&done, lab_mem_op(&c.b, .Jump))
			lab_mem_land(&c.b, other)
		}
		for jump in done do lab_mem_land(&c.b, jump)
	}
	if !c.ok do return nil
	lab_con_return(&c, lab_con_settle(&c, out))
	return lab_con_end(&c)
}

// What's converted is never there, so neither is what it's made into.
lab_con_empty :: proc(g: ^Gen, name: string, from, to: ^C_Type) -> ^Lab_Function {
	c: Lab_Con
	if !lab_con_wanted(g) || !lab_con_begin(&c, g, name, {from}, to) do return nil
	out := lab_con_zeros(&c, to)
	if !c.ok do return nil
	lab_con_return(&c, lab_con_settle(&c, out))
	return lab_con_end(&c)
}

// A value as an interface's: the object, or a box it's put in, and the table of its methods.
lab_con_as_interface :: proc(g: ^Gen, name: string, from, to: ^C_Type, table: string) -> ^Lab_Function {
	if !lab_con_wanted(g) do return nil
	c: Lab_Con
	if !lab_con_begin(&c, g, name, {from}, to) do return nil
	v := c.params[0]
	self := v.words[0]
	if !from.heap {
		if from.held == "" || from.rc && from.held_drop == "" do return nil
		box := make([dynamic]int, context.temp_allocator)
		lab_con_to_ir(&c, v, .Held, &box)
		self = box[0]
	}
	lab_mem_op(&c.b, .Pair, .Void, self, lab_entry_symbol(&c.b, table))
	return lab_con_end(&c)
}

// Adds a branch to `no` unless two words are the same.
lab_con_same :: proc(c: ^Lab_Con, a, b: int, no: ^[dynamic]int) {
	append(no, lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Eq, .Bool, a, b)))
}

// The same for two values of a type, whose eq_N is there for what isn't a plain word.
lab_con_equal_at :: proc(c: ^Lab_Con, a, b, at: int, ct: ^C_Type, boolean: ^C_Type, no: ^[dynamic]int) {
	x, y := lab_con_load(c, a, at, ct), lab_con_load(c, b, at, ct)
	if c.ok do lab_con_equal(c, x, y, boolean, no)
}

lab_con_equal :: proc(c: ^Lab_Con, x, y: Lab_Con_Value, boolean: ^C_Type, no: ^[dynamic]int) {
	switch x.ct.name {
	case "bool", "uint8_t", "int8_t", "uint16_t", "int16_t", "uint32_t", "int32_t", "uint64_t", "int64_t":
		a, b := x.words[0], y.words[0]
		layout, _ := lab_mem_layout(c.g, x.ct)
		if layout.size < 8 {
			mask := lab_mem_const(&c.b, 1 << uint(8*layout.size) - 1)
			a, b = lab_mem_op(&c.b, .And, .I64, a, mask), lab_mem_op(&c.b, .And, .I64, b, mask)
		}
		lab_con_same(c, a, b, no)
		return
	}
	text := x.ct.type != nil && (is_string_ct(x.ct) || c.g.ir_only != nil && (lab_bytes(x.ct.type) || lab_string_wrapper(x.ct.type)))
	r, ok := lab_con_call(c, text ? "sl_string_eq" : aprintf("eq_%d", x.ct.id), {x, y}, boolean)
	c.ok &&= ok
	append(no, lab_mem_op(&c.b, .When, .Void, lab_con_is(c, lab_mem_op(&c.b, .And, .I64, r.words[0], lab_mem_const(&c.b, 0xff)), 0)))
}

// eq_N. Every type it compares has its own already.
lab_con_equality :: proc(g: ^Gen, ct, boolean: ^C_Type, shape: Lab_Mem_Shape, identity: bool) -> ^Lab_Function {
	if !lab_con_wanted(g) do return nil
	c: Lab_Con
	if !lab_con_begin(&c, g, aprintf("eq_%d", ct.id), {ct, ct}, boolean) do return nil
	no := make([dynamic]int, context.temp_allocator)
	x, y := c.params[0], c.params[1]
	yes := make([dynamic]int, context.temp_allocator)
	text := ct.type != nil && (is_string_ct(ct) || g.ir_only != nil && (lab_bytes(ct.type) || lab_string_wrapper(ct.type)))
	u, by_value := g.lab_mem_unions[ct]
	switch {
	case identity || text: // one word, or the first of an interface's
		if text do lab_con_equal(&c, x, y, boolean, &no)
		else do lab_con_same(&c, x.words[0], y.words[0], &no)
	case g.ir_only != nil && lab_nominal_int(ct.type): lab_con_equal(&c, x, y, boolean, &no)
	case g.ir_only != nil && ct.name == "SlDecimal":
		cmp := lab_con_words(&c, "sl_ir_dec_cmp", {lab_con_room(&c, x), lab_con_room(&c, y)}, .I64)
		lab_con_same(&c, cmp, lab_mem_const(&c.b, 0), &no)
	case ct.type != nil && (ct.type.kind == .Prim || g.ir_only != nil && (lab_float_word(ct.type) && ct.name == "double" || lab_f32_type(ct.type) && ct.name == "float")):
		if ct.name == "SlDecimal" do return nil // whose functions are only in a header, for C to write in
		if ct.name == "double" || ct.name == "float" {
			append(&no, lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Float, .Bool, x.words[0], y.words[0], LAB_FLOAT_EQ, ct.name == "float" ? 4 : 8)))
		} else do lab_con_equal(&c, x, y, boolean, &no)
	case by_value && !ct.heap:
		layout, _ := lab_mem_layout(g, ct)
		lab_con_equal_arms(&c, lab_con_room(&c, x), lab_con_room(&c, y), 0, layout.payload, u.tag, u.arms, boolean, &no)
	case ct.type != nil && ct.type.kind == .Void: // always
	case ct.heap && shape.kind != .Unknown:
		for id in ([2]int{x.words[0], y.words[0]}) do c.fn.params[id], c.fn.code[id].kind = .Obj, .Obj
		a, b := x.words[0], y.words[0]
		if shape.kind != .Items && shape.kind != .Table do append(&yes, lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Eq, .Bool, a, b)))
		#partial switch shape.kind {
		case .Fields:
			offsets := make([]int, len(shape.slots), context.temp_allocator)
			if _, _, ok := lab_mem_fields(g, shape.slots, shape.header, offsets); !ok do return nil
			for slot, i in shape.slots {
				lab_con_equal_at(&c, a, b, offsets[i], slot.ct, boolean, &no)
				if !c.ok do return nil
			}
		case .Union:
			align := 1
			for arm in shape.arms {
				_, arm_align, ok := lab_mem_fields(g, arm, 0, nil)
				if !ok do return nil
				align = max(align, arm_align)
			}
			lab_con_equal_arms(&c, a, b, shape.header, lab_mem_round(shape.header + 4, align), 4, shape.arms, boolean, &no)
		case .Items:
			item := shape.slots[0].ct
			layout, ok := lab_mem_layout(g, item)
			if !ok || layout.size == 0 do return nil
			count := lab_mem_op(&c.b, .Read, .I64, a, value = i64(shape.header), width = 8)
			lab_con_same(&c, count, lab_mem_op(&c.b, .Read, .I64, b, value = i64(shape.header), width = 8), &no)
			as := lab_mem_op(&c.b, .Read, .Obj, a, value = i64(shape.header + 16), width = 8)
			bs := lab_mem_op(&c.b, .Read, .Obj, b, value = i64(shape.header + 16), width = 8)
			zero, one := lab_mem_const(&c.b, 0), lab_mem_const(&c.b, 1)
			index := lab_mem_op(&c.b, .Slot, .Slot, zero)
			head := lab_mem_op(&c.b, .Loop)
			i := lab_mem_op(&c.b, .Load, .I64, index)
			append(&yes, lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Ge, .Bool, i, count)))
			stride := i64(lab_mem_round(layout.size, layout.align))
			lab_con_equal_at(&c, lab_mem_op(&c.b, .Offset, .Obj, as, i, stride), lab_mem_op(&c.b, .Offset, .Obj, bs, i, stride), 0, item, boolean, &no)
			lab_mem_op(&c.b, .Store, .Void, index, lab_mem_op(&c.b, .Offset, .I64, i, one, 1))
			back := lab_mem_op(&c.b, .Jump)
			c.fn.code[back].target = head
		case .Table:
			// Every entry of one has its key and its value in the other, which has as many.
			t, known := lab_con_table_of(g, ct, shape.slots[0].ct, shape.slots[1].ct)
			if !known do return nil
			lab_con_same(&c, lab_mem_op(&c.b, .Read, .I64, a, value = t.at, width = 8), lab_mem_op(&c.b, .Read, .I64, b, value = t.at, width = 8), &no)
			walk := lab_con_walk(&c, t, a)
			k := lab_con_load(&c, walk.entry, 0, t.key)
			if !c.ok do return nil
			at, found := lab_con_find_key(&c, b, ct, k, t)
			if !found do return nil
			append(&no, lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Lt, .Bool, at, lab_mem_const(&c.b, 0))))
			if t.value.type.kind != .Void {
				lab_con_equal(&c, lab_con_load(&c, walk.entry, t.value_at, t.value), lab_con_load(&c, lab_con_table_entry(&c, t, b, at), t.value_at, t.value), boolean, &no)
			}
			lab_con_walked(&c, walk)
		}
	case: return nil
	}
	if !c.ok do return nil
	for at in yes do lab_mem_land(&c.b, at)
	// Nothing falls through to here after a list's loop, but for its end.
	lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 1))
	if len(no) != 0 {
		for at in no do lab_mem_land(&c.b, at)
		lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
	}
	return lab_con_end(&c)
}

lab_con_equal_arms :: proc(c: ^Lab_Con, a, b, tag_at, payload, tag_size: int, arms: [][]Lab_Mem_Slot, boolean: ^C_Type, no: ^[dynamic]int) {
	tag := lab_mem_op(&c.b, .Read, .I64, a, value = i64(tag_at), width = tag_size)
	lab_con_same(c, tag, lab_mem_op(&c.b, .Read, .I64, b, value = i64(tag_at), width = tag_size), no)
	done := make([dynamic]int, context.temp_allocator)
	for arm, i in arms {
		if len(arm) == 0 do continue
		offsets := make([]int, len(arm), context.temp_allocator)
		if _, _, ok := lab_mem_fields(c.g, arm, 0, offsets); !ok {
			c.ok = false
			return
		}
		other := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(c, tag, i))
		for slot, j in arm {
			lab_con_equal_at(c, a, b, payload + offsets[j], slot.ct, boolean, no)
			if !c.ok do return
		}
		append(&done, lab_mem_op(&c.b, .Jump))
		lab_mem_land(&c.b, other)
	}
	for jump in done do lab_mem_land(&c.b, jump)
}

// What an interface's table has for a method: it's given the object, or the box a value that
// isn't one is in, and gives the method what it takes as its own.
Lab_Default :: struct {ct: ^C_Type, value: Lab_Const}

lab_con_thunk :: proc(g: ^Gen, name, method: string, self: ^C_Type, params: []^C_Type, gives, ret: ^C_Type, convert: string, rest: []Lab_Default = nil) -> ^Lab_Function {
	if !lab_con_wanted(g) do return nil
	all := make([]^C_Type, len(params)+1, context.temp_allocator)
	all[0] = &lab_con_pointer
	copy(all[1:], params)
	c: Lab_Con
	if !lab_con_begin(&c, g, name, all, ret) do return nil
	args := make([]Lab_Con_Value, len(all) + len(rest), context.temp_allocator)
	copy(args, c.params)
	args[0].ct = self
	for d, i in rest {
		if _, whole := lab_con_mask(d.ct); !whole || d.value.kind != .Word || d.ct.name == "double" || d.ct.name == "float" do return nil
		args[len(all)+i] = {ct = d.ct, count = 1, room = -1, words = {lab_mem_const(&c.b, d.value.word), 0}}
	}
	if !self.heap {
		if self.held == "" do return nil
		box := c.params[0].words[0]
		c.fn.params[box], c.fn.code[box].kind = .Obj, .Obj
		args[0] = lab_con_load(&c, box, 16, self)
		if !c.ok do return nil
		if args[0].room >= 0 {
			// The box can go before the method is called.
			held := lab_con_zeros(&c, self)
			lab_con_store(&c, held.room, 0, args[0])
			args[0] = held
		}
		lab_con_count(&c, args[0], true)
		lab_mem_call(&c.b, "lab_release", box)
	}
	out, ok := lab_con_call(&c, method, args, gives)
	if !ok do return nil
	if convert != "" {
		out, ok = lab_con_call(&c, convert, {out}, ret)
		if !ok do return nil
	} else if gives != ret {
		// Two names for the same C, or not something to take apart here.
		return nil
	}
	lab_con_return(&c, out)
	return lab_con_end(&c)
}

Lab_Con_Case :: struct {table, thunk: string}

// Calls the thunk of whichever table a value has.
lab_con_dispatch :: proc(g: ^Gen, name: string, cases: []Lab_Con_Case, params: []^C_Type, ret: ^C_Type) -> ^Lab_Function {
	if !lab_con_wanted(g) do return nil
	all := make([]^C_Type, len(params)+2, context.temp_allocator)
	all[0], all[1] = &lab_con_pointer, &lab_con_pointer
	copy(all[2:], params)
	c: Lab_Con
	if !lab_con_begin(&c, g, name, all, ret) do return nil
	args := make([]Lab_Con_Value, len(params)+1, context.temp_allocator)
	args[0] = c.params[0]
	copy(args[1:], c.params[2:])
	for it in cases {
		other := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Eq, .Bool, c.params[1].words[0], lab_entry_symbol(&c.b, it.table)))
		out, ok := lab_con_call(&c, it.thunk, args, ret)
		if !ok do return nil
		lab_con_return(&c, out)
		lab_mem_land(&c.b, other)
	}
	lab_entry_call(&c.b, "abort", {}, .Void)
	lab_con_return(&c, lab_con_settle(&c, lab_con_zeros(&c, ret)))
	return lab_con_end(&c)
}

// What a lowered body calls for a method of an interface's value. See lab_dispatch_bridge.
lab_con_method :: proc(g: ^Gen, call: ^Lab_Call, site: Lab_Dispatch) -> ^Lab_Function {
	if !lab_con_wanted(g) || g.lab_ref_runtime != .Shared || call.deferred || site.ask.target != nil do return nil
	c := Lab_Con{g = g, into = -1}
	c.ok = true
	c.fn.name = call.symbol
	if len(call.params) == 0 {
		c.fn.result = .I64
		lab_entry_call(&c.b, aprintf("%s_made", site.name), {}, .Void)
		lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
		return lab_con_end(&c)
	}
	reps := make([]Lab_Con_Rep, len(site.params), context.temp_allocator)
	for t, i in site.params {
		reps[i] = lab_con_rep(g, t, lab_box_ctype(t), !lab_float_word(t) && !lab_f32_type(t) && lab_aggregate_arg(t))
	}
	ret := lab_box_ctype(site.ret)
	back := lab_con_result_rep(g, site.ret, ret, call.result)
	if back == .Unknown || len(call.params) == 0 || call.params[0] != .Obj || !lab_con_agrees(reps, call.params[1:]) do return nil
	append(&c.fn.params, .Obj)
	for rep in reps do lab_con_ir_kinds(rep, &c.fn.params)
	c.fn.result = back == .Pair ? .Optional : .I64
	for kind, i in c.fn.params do lab_mem_op(&c.b, .Arg, kind, i)
	args := make([dynamic]Lab_Con_Value, context.temp_allocator)
	self := Lab_Con_Value{ct = &lab_con_pointer, count = 1, room = -1}
	table := self
	self.words[0] = lab_mem_op(&c.b, .Read, .I64, 0, value = 16, width = 8)
	table.words[0] = lab_mem_op(&c.b, .Read, .I64, 0, value = 24, width = 8)
	append(&args, self)
	if site.name != "" do append(&args, table)
	lab_entry_call(&c.b, "lab_retain", {self.words[0]}, .Void)
	at := 1
	for rep, i in reps {
		v := lab_con_from_ir_owned(&c, lab_box_ctype(site.params[i]), rep, at)
		at += rep == .Pair ? 2 : 1
		append(&args, v)
	}
	through := -1
	if site.name == "" {
		methods := lab_mem_op(&c.b, .Read, .Obj, 0, value = 24, width = 8)
		through = lab_mem_op(&c.b, .Read, .Obj, methods, value = i64(8*site.slot), width = 8)
	}
	v, ok := lab_con_call(&c, site.name, args[:], ret, through)
	if !ok do return nil
	lab_con_give_ir(&c, v, back)
	return lab_con_end(&c)
}

lab_con_nothing :: proc(g: ^Gen, name: string) -> ^Lab_Function {
	if !lab_con_wanted(g) do return nil
	b := Lab_Mem_Builder{ok = true}
	b.fn.name = name
	lab_mem_op(&b, .Return)
	return new_clone(b.fn)
}
