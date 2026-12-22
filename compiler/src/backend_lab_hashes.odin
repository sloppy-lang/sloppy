package sloppy

// The hash of a type and its order, as IR. `need_hash` and `cmp_fn` write the same in C.

import "core:slice"
import "core:strings"

@(private = "file")
call :: proc(c: ^Lab_Con, symbol: string, args: ..int) -> int {return lab_con_words(c, symbol, args, .I64)}

// All of a register, where only what the type has is defined.
@(private = "file")
whole :: proc(c: ^Lab_Con, v: Lab_Con_Value) -> int {
	layout, ok := lab_mem_layout(c.g, v.ct)
	switch layout.size {
	case 8: return v.words[0]
	case 1, 2, 4: return lab_mem_op(&c.b, .Extend, .I64, v.words[0], value = strings.has_prefix(v.ct.name, "int") ? 1 : 0, width = layout.size)
	}
	c.ok = false
	return v.words[0]
}

// hash_N or khash_N of a part, put together with what's there.
@(private = "file")
add :: proc(c: ^Lab_Con, into: int, v: Lab_Con_Value, prefix: string) -> int {
	if !c.ok do return 0
	r, ok := lab_con_call(c, aprintf("%s_%d", prefix, v.ct.id), {v}, lab_box_ctype(t_int))
	c.ok &&= ok
	return ok ? call(c, "sl_hash_combine", into, r.words[0]) : 0
}

// The parts of a record, or of one arm. An object with a NaN in it is keyed by where it is.
@(private = "file")
parts :: proc(c: ^Lab_Con, base, start, into: int, slots: []Lab_Mem_Slot, prefix: string, object: int) -> int {
	offsets := make([]int, len(slots), context.temp_allocator)
	if _, _, ok := lab_mem_fields(c.g, slots, start, offsets); !ok {
		c.ok = false
		return 0
	}
	if object >= 0 {
		no := make([dynamic]int, context.temp_allocator)
		for slot, i in slots {
			if !holds_nan(slot.ct.type) do continue
			lab_con_equal_at(c, base, base, offsets[i], slot.ct, lab_box_ctype(t_bool), &no)
			if !c.ok do return 0
		}
		if len(no) != 0 {
			fine := lab_mem_op(&c.b, .Jump)
			for at in no do lab_mem_land(&c.b, at)
			lab_mem_op(&c.b, .Return, a = call(c, "sl_map_hash_int", object))
			lab_mem_land(&c.b, fine)
		}
	}
	h := into
	for slot, i in slots {
		h = add(c, h, lab_con_load(c, base, offsets[i], slot.ct), prefix)
		if !c.ok do return 0
	}
	return h
}

lab_con_hashing :: proc(g: ^Gen, ct: ^C_Type, shape: Lab_Mem_Shape, identity, keyed: bool) -> ^Lab_Function {
	if !lab_con_wanted(g) || ct.type == nil do return nil
	c: Lab_Con
	prefix := keyed ? "khash" : "hash"
	if !lab_con_begin(&c, g, aprintf("%s_%d", prefix, ct.id), {ct}, lab_box_ctype(t_int)) do return nil
	x := c.params[0]
	number := keyed ? "sl_map_hash_int" : "sl_hash_int"
	u, by_value := g.lab_mem_unions[ct]
	out := 0
	object :: proc(c: ^Lab_Con, id: int) -> int {
		c.fn.params[id], c.fn.code[id].kind = .Obj, .Obj
		return id
	}
	switch {
	case identity: // by where it is, or where an interface's is, and never keyed
		out = call(&c, "sl_hash_int", x.words[0])
	case is_string_ct(ct) || g.ir_only != nil && (lab_bytes(ct.type) || lab_string_wrapper(ct.type)):
		if keyed {
			self := object(&c, x.words[0])
			bytes := lab_mem_op(&c.b, .Read, .I64, self, value = 24, width = 8)
			out = call(&c, "sl_map_hash_bytes", bytes, lab_mem_op(&c.b, .Read, .I64, self, value = 16, width = 8))
		} else do out = call(&c, "sl_string_hash", x.words[0])
	case ct.name == "double" || ct.name == "float":
		d := ct.name == "float" ? lab_con_change(&c, x.words[0], 2, 4, 8) : x.words[0]
		zero := lab_mem_const(&c.b, 0) // -0.0 too
		out = call(&c, number, lab_con_pick(&c, lab_mem_op(&c.b, .Float, .Bool, d, zero, LAB_FLOAT_EQ, 8), zero, d))
	case ct.name == "SlDecimal":
		if g.ir_only == nil do return nil
		out = lab_con_words(&c, keyed ? "sl_ir_dec_map_hash" : "sl_ir_dec_hash", {lab_con_room(&c, x)}, .I64)
	case ct.type.kind == .Prim || g.ir_only != nil && lab_nominal_int(ct.type):
		out = call(&c, number, whole(&c, x))
	case by_value && !ct.heap, ct.heap && shape.kind == .Union:
		base, tag_at, payload, tag_size, arms := 0, 0, 0, 4, shape.arms
		if ct.heap {
			base, tag_at = object(&c, x.words[0]), shape.header
			align := 1
			for arm in arms {
				_, arm_align, ok := lab_mem_fields(g, arm, 0, nil)
				if !ok do return nil
				align = max(align, arm_align)
			}
			payload = lab_mem_round(tag_at + 4, align)
		} else {
			layout, _ := lab_mem_layout(g, ct)
			base, payload, tag_size, arms = lab_con_room(&c, x), layout.payload, u.tag, u.arms
		}
		tag := lab_mem_op(&c.b, .Read, .I64, base, value = i64(tag_at), width = tag_size)
		set := ct.type.kind == .Set // which has no hash of its tag
		start := set ? tag : call(&c, "sl_hash_int", tag)
		for arm, i in arms {
			if len(arm) == 0 do continue
			other := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, tag, i))
			made := parts(&c, base, payload, start, arm, prefix, keyed && ct.heap ? base : -1)
			if !c.ok do return nil
			lab_mem_op(&c.b, .Return, a = made)
			lab_mem_land(&c.b, other)
		}
		out = set ? lab_mem_const(&c.b, 0) : start
	case ct.heap && shape.kind == .Fields:
		self := object(&c, x.words[0])
		out = parts(&c, self, shape.header, lab_mem_const(&c.b, 17), shape.slots, prefix, keyed ? self : -1)
	case ct.heap && shape.kind == .Items:
		self, item, at := object(&c, x.words[0]), shape.slots[0].ct, i64(shape.header)
		count := lab_mem_op(&c.b, .Read, .I64, self, value = at, width = 8)
		h := lab_mem_op(&c.b, .Slot, .Slot, call(&c, "sl_hash_int", count))
		index := lab_mem_op(&c.b, .Slot, .Slot, lab_mem_const(&c.b, 0))
		head := lab_mem_op(&c.b, .Loop)
		i := lab_mem_op(&c.b, .Load, .I64, index)
		done := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, i, count))
		place := lab_con_item(&c, self, at, i, item)
		if !c.ok do return nil
		lab_mem_op(&c.b, .Store, .Void, h, add(&c, lab_mem_op(&c.b, .Load, .I64, h), lab_con_load(&c, place, 0, item), prefix))
		if !c.ok do return nil
		lab_mem_op(&c.b, .Store, .Void, index, lab_mem_op(&c.b, .Offset, .I64, i, lab_mem_const(&c.b, 1), 1))
		back := lab_mem_op(&c.b, .Jump)
		c.fn.code[back].target = head
		lab_mem_land(&c.b, done)
		out = lab_mem_op(&c.b, .Load, .I64, h)
	case ct.heap && shape.kind == .Table:
		t, known := lab_con_table_of(g, ct, shape.slots[0].ct, shape.slots[1].ct)
		if !known do return nil
		self := object(&c, x.words[0])
		h := lab_mem_op(&c.b, .Slot, .Slot, call(&c, "sl_hash_int", lab_mem_op(&c.b, .Read, .I64, self, value = t.at, width = 8)))
		walk := lab_con_walk(&c, t, self)
		k := lab_con_load(&c, walk.entry, 0, t.key)
		if !c.ok do return nil
		made, ok := lab_con_call(&c, aprintf("%s_%d", prefix, t.key.id), {k}, lab_box_ctype(t_int))
		if !ok do return nil
		e := made.words[0]
		if t.value.type.kind != .Void do e = add(&c, e, lab_con_load(&c, walk.entry, t.value_at, t.value), prefix)
		if !c.ok do return nil
		lab_mem_op(&c.b, .Store, .Void, h, lab_mem_op(&c.b, .Offset, .I64, lab_mem_op(&c.b, .Load, .I64, h), call(&c, "sl_hash_int", e), 1))
		lab_con_walked(&c, walk)
		out = lab_mem_op(&c.b, .Load, .I64, h)
	case ct.type.kind == .Void:
		out = lab_mem_const(&c.b, 0)
	case: return nil
	}
	if !c.ok do return nil
	lab_mem_op(&c.b, .Return, a = out)
	return lab_con_end(&c)
}

// cmp_N, the order of two numbers or texts. C's int is the low half of what it gives.
lab_con_ordering :: proc(g: ^Gen, ct: ^C_Type) -> ^Lab_Function {
	if !lab_con_wanted(g) do return nil
	c: Lab_Con
	if !lab_con_begin(&c, g, aprintf("cmp_%d", ct.id), {ct, ct}, lab_box_ctype(t_int)) do return nil
	x, y := c.params[0], c.params[1]
	out := 0
	less, more, same := lab_mem_const(&c.b, -1), lab_mem_const(&c.b, 1), lab_mem_const(&c.b, 0)
	switch {
	case ct.name == "SlDecimal":
		if g.ir_only == nil do return nil
		out = lab_con_words(&c, "sl_ir_dec_cmp", {lab_con_room(&c, x), lab_con_room(&c, y)}, .I64)
	case is_string_ct(ct):
		r, ok := lab_con_call(&c, "sl_string_cmp", {x, y}, lab_box_ctype(t_int))
		if !ok do return nil
		out = r.words[0]
	case ct.name == "double" || ct.name == "float":
		a, b, size := x.words[0], y.words[0], ct.name == "float" ? 4 : 8
		float :: proc(c: ^Lab_Con, a, b: int, how: i64, size: int) -> int {return lab_mem_op(&c.b, .Float, .Bool, a, b, how, size)}
		// A NaN is after everything else, and the same as another.
		number := lab_con_pick(&c, float(&c, b, b, LAB_FLOAT_EQ, size), same, less)
		other := lab_con_pick(&c, float(&c, b, b, LAB_FLOAT_EQ, size), more, same)
		out = lab_con_pick(&c, float(&c, a, a, LAB_FLOAT_EQ, size), number, other)
		out = lab_con_pick(&c, float(&c, b, a, LAB_FLOAT_LT, size), more, out)
		out = lab_con_pick(&c, float(&c, a, b, LAB_FLOAT_LT, size), less, out)
	case:
		a, b := whole(&c, x), whole(&c, y)
		under := strings.has_prefix(ct.name, "uint") ? Lab_Opcode.Ult : .Lt
		out = lab_con_pick(&c, lab_mem_op(&c.b, under, .Bool, b, a), more, same)
		out = lab_con_pick(&c, lab_mem_op(&c.b, under, .Bool, a, b), less, out)
	}
	if !c.ok do return nil
	lab_mem_op(&c.b, .Return, a = out)
	return lab_con_end(&c)
}

// cmp_vN, of a tuple by its parts in order, each with the function in `with`.
lab_con_order_parts :: proc(g: ^Gen, name: string, ct: ^C_Type, slots: []Lab_Mem_Slot, with: []string) -> ^Lab_Function {
	if !lab_con_wanted(g) || !ct.heap do return nil
	c: Lab_Con
	if !lab_con_begin(&c, g, name, {ct, ct}, lab_box_ctype(t_int)) do return nil
	offsets := make([]int, len(slots), context.temp_allocator)
	if _, _, ok := lab_mem_fields(g, slots, ct.root ? 24 : 16, offsets); !ok do return nil
	a, b := c.params[0].words[0], c.params[1].words[0]
	for id in ([2]int{a, b}) do c.fn.params[id], c.fn.code[id].kind = .Obj, .Obj
	for slot, i in slots {
		x, y := lab_con_load(&c, a, offsets[i], slot.ct), lab_con_load(&c, b, offsets[i], slot.ct)
		if !c.ok do return nil
		r, ok := lab_con_call(&c, with[i], {x, y}, lab_box_ctype(t_int))
		if !ok do return nil
		word := lab_mem_op(&c.b, .Extend, .I64, r.words[0], value = 1, width = 4)
		same := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, word, 0))
		lab_mem_op(&c.b, .Return, a = word)
		lab_mem_land(&c.b, same)
	}
	lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
	return lab_con_end(&c)
}

// cmp_vN, of a type with a `compare` of its own, which takes both.
lab_con_order_method :: proc(g: ^Gen, name: string, ct: ^C_Type, method: string, body: ^Fn_Info = nil) -> ^Lab_Function {
	if !lab_con_wanted(g) do return nil
	c: Lab_Con
	if !lab_con_begin(&c, g, name, {ct, ct}, lab_box_ctype(t_int)) do return nil
	less, more, same := lab_mem_const(&c.b, -1), lab_mem_const(&c.b, 1), lab_mem_const(&c.b, 0)
	if g.tasks {
		fine := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, lab_con_unwinding(&c), 0))
		lab_mem_op(&c.b, .Return, a = same)
		lab_mem_land(&c.b, fine)
	}
	r: Lab_Con_Value
	ok := true
	if g.ir_only != nil && !ct.heap {
		// A number goes to its method as a whole word, a float's bits too, not as C passes one, and a decimal in a box of its own.
		kind, rep := Lab_Kind.I64, Lab_Con_Rep.Word
		if ct.name == "SlDecimal" do kind, rep = .Obj, .Held
		words := make([dynamic]int)
		for v in c.params do lab_con_to_ir(&c, v, rep, &words)
		append(&c.fn.calls, Lab_Call{symbol = method, result = .I64, params = slice.clone([]Lab_Kind{kind, kind}), args = words[:]})
		r.words[0] = lab_mem_op(&c.b, .Call, .I64, len(c.fn.calls) - 1)
		if rep == .Held do for word in words do lab_con_words(&c, "lab_release", {word})
	} else {
		for v, i in c.params do if body == nil || !param_borrowed(body, i) do lab_con_count(&c, v, true)
		r, ok = lab_con_call(&c, method, c.params, lab_box_ctype(t_int))
	}
	if !ok || !c.ok do return nil
	out := lab_con_pick(&c, lab_mem_op(&c.b, .Lt, .Bool, same, r.words[0]), more, same)
	lab_mem_op(&c.b, .Return, a = lab_con_pick(&c, lab_mem_op(&c.b, .Lt, .Bool, r.words[0], same), less, out))
	return lab_con_end(&c)
}
