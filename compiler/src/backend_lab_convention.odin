package sloppy

import "core:strings"

// Functions that C can call and that call C, as IR. Struct values travel as C passes them on
// x86-64 Linux: up to 16 bytes as one or two words in registers, if there are
// enough left for all of it, and otherwise in memory. Only whole values are
// passed on, so nothing here looks inside one but to count what it holds.
//
// On AArch64 (AAPCS64) one of up to 16 bytes goes in integer registers, whatever its words hold, but for a lone double or float, which
// goes in a float one. One with only one register left for its two words goes all on the stack, and C then passes nothing more in
// integer registers: a word that's nothing fills that last one first, and the rest go where C has them. One of more than 16 bytes
// is copied, and the copy's address passed. A result of more than 16 bytes is written where x8 says, an Sret parameter.

Lab_Con_Value :: struct {
	ct:    ^C_Type,
	words: [2]int, // what it holds, as i64 values
	count: int,
	room:  int, // where it is instead, if it's over 16 bytes; -1 for nowhere
}

Lab_Con :: struct {
	using b: Lab_Mem_Builder,
	ret:     ^C_Type,
	into:    int, // where the caller wants a large result, or -1
	params:  []Lab_Con_Value,
	variadic: string, // the C function this calls that takes `...`, after the first `named` words it's passed
	named:    int,
	place:    int, // 1 + the value that says where a check fails, the caller's place, which lab_con_location gives; or 0
}

// Which of a value's words holds something other than a float, or false if its C isn't known.
lab_con_classes :: proc(g: ^Gen, ct: ^C_Type, at: int, whole: ^[2]bool) -> bool {
	layout := lab_mem_layout(g, ct) or_return
	u, is_union := g.lab_mem_unions[ct]
	if !is_union || ct.heap {
		if ct.name == "double" || ct.name == "float" do return true
		for byte := at; byte < at + layout.size; byte += 8 do whole[byte/8] = true
		return true
	}
	whole[at/8] = true // the tag
	for arm in u.arms {
		offsets := make([]int, len(arm), context.temp_allocator)
		_, _ = lab_mem_fields(g, arm, 0, offsets) or_return
		for slot, i in arm do lab_con_classes(g, slot.ct, at + layout.payload + offsets[i], whole) or_return
	}
	return true
}

// How a value's words go, given the registers that are left.
lab_con_kinds :: proc(g: ^Gen, ct: ^C_Type, ints, floats: ^int, out: ^[dynamic]Lab_Kind) -> (count: int, ok: bool) {
	layout := lab_mem_layout(g, ct) or_return
	count = (layout.size + 7) / 8
	if count == 0 do return 0, false
	if lab_arm() {
		if count > 2 {
			append(out, .Obj)
			ints^ = max(ints^ - 1, 0)
			return count, true
		}
		whole: [2]bool
		lab_con_classes(g, ct, 0, &whole) or_return
		if count == 1 && !whole[0] {
			floats^ = max(floats^ - 1, 0)
			append(out, .F64)
			return count, true
		}
		if ints^ == 1 && count == 2 {
			append(out, .I64) // nothing, in x7: see lab_con_pad
			ints^ = 0
		}
		ints^ = max(ints^ - count, 0)
		for _ in 0 ..< count do append(out, .I64)
		return count, true
	}
	if count <= 2 {
		whole: [2]bool
		lab_con_classes(g, ct, 0, &whole) or_return
		want := 0
		for i in 0 ..< count do if whole[i] do want += 1
		if want <= ints^ && count - want <= floats^ {
			ints^ -= want
			floats^ -= count - want
			for i in 0 ..< count do append(out, whole[i] ? .I64 : .F64)
			return count, true
		}
	}
	for _ in 0 ..< count do append(out, .Stack)
	return count, true
}

// The kind of a C function's result, or with `memory` an address it's given first.
lab_con_result :: proc(g: ^Gen, ct: ^C_Type) -> (kind: Lab_Kind, memory, ok: bool) {
	layout := lab_mem_layout(g, ct) or_return
	if layout.size > 16 do return .Void, true, true
	whole: [2]bool
	lab_con_classes(g, ct, 0, &whole) or_return
	if layout.size == 0 do return .Void, false, false
	if layout.size <= 8 do return whole[0] ? .I64 : .F64, false, true
	if lab_arm() do return .Optional, false, whole[0] || whole[1]
	if !whole[0] do return .Void, false, false // two floats: nothing has that yet
	return whole[1] ? .Optional : .Pair_F64, false, true
}

// How many words that are nothing lab_con_kinds put before a value's own, given how many words it has and how many it put: on AArch64,
// one before two words that go on the stack, as the last integer register is C's to leave alone.
lab_con_pad :: proc(count, put: int) -> int {
	return lab_arm() ? put - (count > 2 ? 1 : count) : 0
}

// A function with a C signature. Its values are ready in `params`.
lab_con_begin :: proc(c: ^Lab_Con, g: ^Gen, name: string, params: []^C_Type, ret: ^C_Type) -> bool {
	c.g, c.ok, c.ret, c.into = g, true, ret, -1
	c.fn.name = name
	kind, memory := Lab_Kind.Void, false // nothing is C's void
	if ret != nil do kind, memory = lab_con_result(g, ret) or_return
	ints, floats := lab_c_registers()
	c.fn.result = kind
	if memory {
		c.fn.result = .I64
		append(&c.fn.params, lab_arm() ? .Sret : .Obj)
		if !lab_arm() do ints -= 1
	}
	counts := make([]int, len(params), context.temp_allocator)
	pads := make([]int, len(params), context.temp_allocator)
	for ct, i in params {
		before := len(c.fn.params)
		counts[i] = lab_con_kinds(g, ct, &ints, &floats, &c.fn.params) or_return
		pads[i] = lab_con_pad(counts[i], len(c.fn.params) - before)
	}
	if len(c.fn.params) > LAB_MAX_PARAMS do return false
	for p, i in c.fn.params {
		id := lab_mem_op(&c.b, .Arg, p == .Obj || p == .Sret ? Lab_Kind.Obj : .I64, i)
		assert(id == i)
	}
	at := 0
	if memory do c.into, at = 0, 1
	c.params = make([]Lab_Con_Value, len(params))
	for ct, i in params {
		v := Lab_Con_Value{ct = ct, count = counts[i], room = -1}
		at += pads[i]
		if lab_arm() && v.count > 2 {
			// Where C copied it.
			v.room = at
			at += 1
			c.params[i] = v
			continue
		}
		if v.count <= 2 {
			for j in 0 ..< v.count do v.words[j] = at + j
		} else {
			v.room = lab_mem_op(&c.b, .Room, .Obj, value = i64(8*v.count))
			for j in 0 ..< v.count do lab_mem_op(&c.b, .Write, .Void, v.room, at + j, i64(8*j), 8)
		}
		at += v.count
		c.params[i] = v
	}
	return true
}

// Where a value is in memory, putting it there if it isn't.
lab_con_room :: proc(c: ^Lab_Con, v: Lab_Con_Value) -> int {
	if v.room >= 0 do return v.room
	room := lab_mem_op(&c.b, .Room, .Obj, value = i64(8*v.count))
	for j in 0 ..< v.count do lab_mem_op(&c.b, .Write, .Void, room, v.words[j], i64(8*j), 8)
	return room
}

// Calls a C function with C values.
lab_con_call :: proc(c: ^Lab_Con, symbol: string, args: []Lab_Con_Value, ret: ^C_Type, through := -1) -> (out: Lab_Con_Value, ok: bool) {
	kind, memory := Lab_Kind.Void, false // nothing is C's void
	out = {ct = ret, room = -1}
	if ret != nil {
		kind, memory = lab_con_result(c.g, ret) or_return
		layout := lab_mem_layout(c.g, ret) or_return
		out.count = (layout.size + 7) / 8
	}
	kinds := make([dynamic]Lab_Kind)
	ids := make([dynamic]int)
	ints, floats := lab_c_registers()
	if memory {
		out.room = lab_mem_op(&c.b, .Room, .Obj, value = i64(8*out.count))
		append(&kinds, lab_arm() ? .Sret : .Obj)
		append(&ids, out.room)
		if !lab_arm() do ints -= 1
	}
	for v in args {
		before := len(kinds)
		count := lab_con_kinds(c.g, v.ct, &ints, &floats, &kinds) or_return
		assert(count == v.count)
		if lab_con_pad(count, len(kinds) - before) > 0 do append(&ids, lab_mem_const(&c.b, 0))
		if lab_arm() && count > 2 {
			// A copy, which C can change.
			copy := lab_mem_op(&c.b, .Room, .Obj, value = i64(8*count))
			for j in 0 ..< count {
				word := v.room < 0 ? v.words[j] : lab_mem_op(&c.b, .Read, .I64, v.room, value = i64(8*j), width = 8)
				lab_mem_op(&c.b, .Write, .Void, copy, word, i64(8*j), 8)
			}
			append(&ids, copy)
			continue
		}
		for j in 0 ..< count do append(&ids, v.room < 0 ? v.words[j] : lab_mem_op(&c.b, .Read, .I64, v.room, value = i64(8*j), width = 8))
	}
	if len(ids) > LAB_MAX_PARAMS do return out, false
	for id, j in ids do if kinds[j] == .I64 && c.fn.code[id].kind == .Obj do kinds[j] = .Obj // one that's read through here
	append(&c.fn.calls, Lab_Call{symbol = symbol, result = memory ? .I64 : kind, params = kinds[:], args = ids[:]})
	gives := kind == .Void && !memory ? Lab_Kind.Void : .I64
	id := through < 0 ? lab_mem_op(&c.b, .Call, gives, len(c.fn.calls) - 1) : lab_mem_op(&c.b, .Call_Ptr, gives, through, len(c.fn.calls) - 1)
	if memory do return out, true
	out.words[0] = id
	if out.count == 2 do out.words[1] = lab_mem_op(&c.b, .Payload, .I64, id)
	return out, true
}

// Adds an owner to what a value holds, or takes one away.
lab_con_count :: proc(c: ^Lab_Con, v: Lab_Con_Value, keep: bool) {
	if !v.ct.rc do return
	if v.ct.heap {
		symbol := keep ? "lab_retain" : v.ct.drop != "" ? v.ct.drop : "lab_release"
		lab_con_words(c, symbol, {v.words[0]}) // an object or a word, as it was read
		return
	}
	c.action = keep ? .Keep : .Drop
	lab_mem_slot(&c.b, lab_con_room(c, v), 0, {ct = v.ct, counted = true}, "")
}

lab_con_return :: proc(c: ^Lab_Con, v: Lab_Con_Value) {
	if c.into >= 0 {
		for j in 0 ..< v.count {
			word := v.room < 0 ? v.words[j] : lab_mem_op(&c.b, .Read, .I64, v.room, value = i64(8*j), width = 8)
			lab_mem_op(&c.b, .Write, .Void, c.into, word, i64(8*j), 8)
		}
		lab_mem_op(&c.b, .Return, a = c.into)
	} else if v.count == 2 {
		lab_mem_op(&c.b, .Pair, .Void, v.words[0], v.words[1])
	} else {
		lab_mem_op(&c.b, .Return, a = v.words[0])
	}
}

lab_con_end :: proc(c: ^Lab_Con) -> ^Lab_Function {
	if !c.ok do return nil
	c.fn.records = c.texts[:]
	return new_clone(c.fn)
}

// What calls through a pointer or a table expects: everything owned. See emit_owned_entry.
lab_con_owned :: proc(g: ^Gen, inst: ^Instance, ret: ^C_Type, params: []^C_Type) -> ^Lab_Function {
	if !lab_con_wanted(g) do return nil
	c: Lab_Con
	if !lab_con_begin(&c, g, inst.name, params, ret) do return nil
	out, ok := lab_con_call(&c, inst.lent_name, c.params, ret)
	if !ok do return nil
	for v, i in c.params do if param_borrowed(inst.f, i) do lab_con_count(&c, v, false)
	lab_con_return(&c, out)
	return lab_con_end(&c)
}

// Whether the C could be left out, if there turns out to be enough of it.
lab_con_wanted :: proc(g: ^Gen) -> bool {
	if g.ir_only != nil do return true
	return g.lab_split_size > 0 && !g.no_text && g.lab_ref_runtime != .Inline && lab_forward_native_supported()
}

// Their counts and drops need the shared helpers, which a tiny program goes without.
lab_con_commit :: proc(g: ^Gen) {
	if g.lab_ref_runtime != .Shared do for &cut in g.cuts do lab_con_forget(&cut)
}

// What other bodies call through an alias in C is called by its own name once it's IR.
lab_con_callers :: proc(g: ^Gen) {
	wrapped := make(map[string]bool, context.temp_allocator)
	for f in g.lab_forwards.wrappers do wrapped[f.target] = true
	for _, target in g.lab_forwards.targets {
		cut := &g.cuts[target.cut]
		if g.lab_ref_runtime != .Shared {
			// It's C after all, and nothing in C has to name it.
			if cut.lab_entry == nil && (wrapped[cut.only_function] || target.cut in g.lab_forwards.aliases) do cut.only_function = ""
			continue
		}
		if cut.memory == nil do continue
		if wrapped[cut.only_function] do cut.kept = true
		if target.cut not_in g.lab_forwards.aliases do continue
		cut.kept = true
		g.lab_renamed[aprintf("lab_call_%s", cut.only_function)] = cut.only_function
		delete_key(&g.lab_forwards.aliases, target.cut)
	}
}

// Back to its C alone.
lab_con_forget :: proc(cut: ^Cut) {
	if cut.memory != nil && cut.kept do cut.only_function, cut.kept = "", false
	cut.memory = nil
}

// The live ones, with each call to what's only an alias in C under its own name.
lab_con_resolve :: proc(functions: []Lab_Function, direct: map[string]string) {
	if len(direct) == 0 do return
	for f in functions do for &call in f.calls do if to, ok := direct[call.symbol]; ok do call.symbol = to
}

// How IR has a value of this type, where that isn't how C does.
Lab_Con_Rep :: enum {
	Unknown,
	Word,     // the same, with nothing above a narrow one
	Nullable, // an option of a reference, as null or the reference
	Pair,     // another option: whether it's there, and the word
	Held,     // in a counted box
	Boxed,    // an option of an interface, as null or a box with what it holds
}

lab_con_rep :: proc(g: ^Gen, t: ^Type, ct: ^C_Type, held: bool) -> Lab_Con_Rep {
	layout, ok := lab_mem_layout(g, ct)
	if !ok do return .Unknown
	if held do return ct.held != "" && !ct.heap && (!ct.rc || ct.held_drop != "") ? .Held : .Unknown
	if lab_interface_option(t) || lab_wrapped_interface(t) {
		u := g.lab_mem_unions[ct] or_else {}
		if u.tag != 1 || len(u.arms) != 2 || len(u.arms[0]) != 1 || len(u.arms[1]) != 0 do return .Unknown
		inner := u.arms[0][0].ct
		return inner.held != "" && inner.rc && inner.held_drop != "" ? .Boxed : .Unknown
	}
	if lab_interface(t) do return .Unknown // a lone one is in a box
	if lab_ref_option(t) || lab_wrapped_option(t) != nil || lab_option_type(t) {
		u := g.lab_mem_unions[ct] or_else {}
		if u.tag != 1 || len(u.arms) != 2 || len(u.arms[0]) != 1 || len(u.arms[1]) != 0 do return .Unknown
		payload := u.arms[0][0].ct
		if _, known := lab_con_mask(payload); !known do return .Unknown
		if !lab_ref_option(t) && lab_wrapped_option(t) == nil do return payload.name == "double" || payload.name == "float" ? .Unknown : .Pair
		return layout.size == 16 ? .Nullable : .Unknown
	}
	_, known := lab_con_mask(ct)
	return known ? .Word : .Unknown
}

// What's defined of a plain value in a register, or false if it isn't one. It's less than zero for how many bytes one with a sign has.
lab_con_mask :: proc(ct: ^C_Type) -> (mask: i64, ok: bool) {
	if ct.heap || strings.has_suffix(ct.name, "*") do return 0, true
	switch ct.name {
	case "bool", "uint8_t", "SlUnit": return 0xff, true
	case "uint16_t": return 0xffff, true
	case "uint32_t", "float": return 0xffff_ffff, true
	case "int64_t", "uint64_t", "double": return 0, true
	case "int8_t": return -1, true
	case "int16_t": return -2, true
	case "int32_t": return -4, true
	}
	return 0, false
}

lab_con_narrow :: proc(c: ^Lab_Con, ct: ^C_Type, word: int) -> int {
	mask, _ := lab_con_mask(ct)
	if mask < 0 do return lab_mem_op(&c.b, .Extend, .I64, word, value = 1, width = int(-mask))
	return mask == 0 ? word : lab_mem_op(&c.b, .And, .I64, word, lab_mem_const(&c.b, mask))
}

// One of two words, which are both made already.
lab_con_pick :: proc(c: ^Lab_Con, cond, yes, no: int) -> int {
	slot := lab_mem_op(&c.b, .Slot, .Slot, no)
	other := lab_mem_op(&c.b, .Unless, .Void, cond)
	lab_mem_op(&c.b, .Store, .Void, slot, yes)
	lab_mem_land(&c.b, other)
	return lab_mem_op(&c.b, .Load, .I64, slot)
}

lab_con_is :: proc(c: ^Lab_Con, word: int, #any_int value: i64) -> int {return lab_mem_op(&c.b, .Eq, .Bool, word, lab_mem_const(&c.b, value))}

// A C option from its tag and payload.
lab_con_option :: proc(c: ^Lab_Con, ct: ^C_Type, tag, value: int) -> Lab_Con_Value {
	layout, _ := lab_mem_layout(c.g, ct)
	v := Lab_Con_Value{ct = ct, count = (layout.size + 7) / 8, room = -1}
	if layout.size == 16 {
		v.words = {tag, value}
		return v
	}
	room := lab_mem_op(&c.b, .Room, .Obj, value = 8)
	lab_mem_op(&c.b, .Write, .Void, room, lab_mem_const(&c.b, 0), 0, 8)
	lab_mem_op(&c.b, .Write, .Void, room, tag, 0, 1)
	payload, _ := lab_mem_layout(c.g, c.g.lab_mem_unions[ct].arms[0][0].ct)
	lab_mem_op(&c.b, .Write, .Void, room, value, i64(layout.payload), payload.size)
	v.words[0] = lab_mem_op(&c.b, .Read, .I64, room, width = 8)
	return v
}

// A C value's words as IR has them. A box is new, and holds it without counting it.
lab_con_to_ir :: proc(c: ^Lab_Con, v: Lab_Con_Value, rep: Lab_Con_Rep, out: ^[dynamic]int) {
	switch rep {
	case .Unknown: unreachable()
	case .Boxed:
		layout, _ := lab_mem_layout(c.g, v.ct)
		inner := c.g.lab_mem_unions[v.ct].arms[0][0].ct
		from := lab_con_room(c, v)
		kept := lab_mem_op(&c.b, .Room, .Obj, value = 8)
		lab_mem_op(&c.b, .Write, .Void, kept, lab_mem_const(&c.b, 0), 0, 8)
		none := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(c, lab_mem_op(&c.b, .Read, .I64, from, width = 1), 0))
		words := make([dynamic]int, context.temp_allocator)
		lab_con_to_ir(c, lab_con_load(c, from, layout.payload, inner), .Held, &words)
		lab_mem_op(&c.b, .Write, .Void, kept, words[0], 0, 8)
		lab_mem_land(&c.b, none)
		append(out, lab_mem_op(&c.b, .Read, .Obj, kept, width = 8))
	case .Word: append(out, lab_con_narrow(c, v.ct, v.words[0]))
	case .Nullable, .Pair:
		some := lab_con_is(c, lab_mem_op(&c.b, .And, .I64, v.words[0], lab_mem_const(&c.b, 0xff)), 0)
		value := v.words[1]
		if v.count == 1 {
			layout, _ := lab_mem_layout(c.g, v.ct)
			payload, _ := lab_mem_layout(c.g, c.g.lab_mem_unions[v.ct].arms[0][0].ct)
			value = lab_con_narrow(c, c.g.lab_mem_unions[v.ct].arms[0][0].ct, lab_mem_op(&c.b, .Read, .I64, lab_con_room(c, v), value = i64(layout.payload), width = payload.size))
		}
		none := lab_mem_const(&c.b, 0)
		if rep == .Pair do append(out, lab_con_pick(c, some, lab_mem_const(&c.b, 1), none))
		append(out, lab_con_pick(c, some, value, none))
	case .Held:
		size := lab_mem_const(&c.b, 16 + 8*v.count)
		drop := lab_entry_symbol(&c.b, v.ct.rc ? v.ct.held_drop : "")
		box := lab_entry_call(&c.b, "sl_alloc", {size, drop}, .Obj)
		for j in 0 ..< v.count {
			word := v.room < 0 ? v.words[j] : lab_mem_op(&c.b, .Read, .I64, v.room, value = i64(8*j), width = 8)
			lab_mem_op(&c.b, .Write, .Void, box, word, i64(16 + 8*j), 8)
		}
		append(out, box)
	}
}

// A C value from IR's words, which are parameters of this function. What's in a box is still the box's.
lab_con_from_ir :: proc(c: ^Lab_Con, ct: ^C_Type, rep: Lab_Con_Rep, at: int) -> Lab_Con_Value {
	layout, _ := lab_mem_layout(c.g, ct)
	v := Lab_Con_Value{ct = ct, count = (layout.size + 7) / 8, room = -1}
	switch rep {
	case .Unknown: unreachable()
	case .Boxed: return lab_con_unboxed(c, ct, at)
	case .Word: v.words[0] = lab_con_narrow(c, ct, at)
	case .Nullable:
		none := lab_con_is(c, at, 0)
		v.words = {lab_con_pick(c, none, lab_mem_const(&c.b, 1), lab_mem_const(&c.b, 0)), at}
	case .Pair:
		none := lab_con_is(c, lab_mem_op(&c.b, .And, .I64, at, lab_mem_const(&c.b, 0xff)), 0)
		return lab_con_option(c, ct, lab_con_pick(c, none, lab_mem_const(&c.b, 1), lab_mem_const(&c.b, 0)), at + 1)
	case .Held:
		inside := lab_mem_op(&c.b, .Offset, .Obj, at, lab_mem_const(&c.b, 1), 16)
		if v.count > 2 do v.room = inside
		else do for j in 0 ..< v.count do v.words[j] = lab_mem_op(&c.b, .Read, .I64, inside, value = i64(8*j), width = 8)
	}
	return v
}

// The option that a box which can be null is for. What's in it is still the box's.
lab_con_unboxed :: proc(c: ^Lab_Con, ct: ^C_Type, box: int) -> Lab_Con_Value {
	v := lab_con_zeros(c, ct)
	if !c.ok do return v
	layout, _ := lab_mem_layout(c.g, ct)
	none := lab_con_null(c, box)
	lab_mem_op(&c.b, .Write, .Void, v.room, none, 0, 1)
	empty := lab_mem_op(&c.b, .When, .Void, none)
	lab_con_store(c, v.room, layout.payload, lab_con_load(c, box, 16, c.g.lab_mem_unions[ct].arms[0][0].ct))
	lab_mem_land(&c.b, empty)
	return v
}

// Lets go of a box, if there is one.
lab_con_unbox :: proc(c: ^Lab_Con, box: int) {
	none := lab_mem_op(&c.b, .When, .Void, lab_con_null(c, box))
	lab_mem_call(&c.b, "lab_release", box)
	lab_mem_land(&c.b, none)
}

// One that C gets to keep, from a body that still has its box, except that an option's box is C's as well.
lab_con_from_ir_owned :: proc(c: ^Lab_Con, ct: ^C_Type, rep: Lab_Con_Rep, at: int) -> Lab_Con_Value {
	v := lab_con_from_ir(c, ct, rep, at)
	if rep == .Held || rep == .Boxed do lab_con_count(c, v, true)
	if rep == .Boxed do lab_con_unbox(c, at)
	return v
}

// The kind IR's caller gives for each word.
lab_con_ir_kinds :: proc(rep: Lab_Con_Rep, out: ^[dynamic]Lab_Kind) {
	if rep == .Pair do append(out, .I64)
	append(out, rep == .Held || rep == .Boxed ? .Obj : .I64)
}

// The same words, counting a pair's presence as the bool it is, as a check that both sides agree.
lab_con_agrees :: proc(reps: []Lab_Con_Rep, kinds: []Lab_Kind) -> bool {
	at := 0
	for rep in reps {
		if at >= len(kinds) do return false
		switch rep {
		case .Unknown: return false
		case .Boxed: if kinds[at] != .Obj do return false
		case .Word: if kinds[at] == .Optional do return false
		case .Nullable, .Held: if kinds[at] != .Obj && kinds[at] != .Str do return false
		case .Pair:
			if kinds[at] != .Bool || at+1 >= len(kinds) || kinds[at+1] != .I64 do return false
			at += 1
		}
		at += 1
	}
	return at == len(kinds)
}

lab_con_result_rep :: proc(g: ^Gen, t: ^Type, ct: ^C_Type, kind: Lab_Kind) -> Lab_Con_Rep {
	rep := lab_con_rep(g, t, ct, lab_interface(t))
	#partial switch rep {
	case .Held:     return kind == .Obj ? .Held : .Unknown
	case .Boxed:    return kind == .Obj ? .Boxed : .Unknown
	case .Word:     return kind == .Optional || kind == .Void ? .Unknown : .Word
	case .Nullable: return kind == .Obj || kind == .Str ? .Nullable : .Unknown
	case .Pair:     return kind == .Optional ? .Pair : .Unknown
	}
	if kind != .Obj || lab_interface_option(t) || lab_wrapped_interface(t) do return .Unknown
	return lab_con_rep(g, t, ct, true)
}

// How wide a union's tag is, or 0 if it isn't one.
@(private = "file")
lab_mem_tag_width :: proc(g: ^Gen, ct: ^C_Type) -> int {return g.lab_mem_unions[ct].tag}

// What C calls for a lowered body. See lab_lower, which writes the same in C.
lab_con_entry :: proc(g: ^Gen, inst: ^Instance, name: string, fn: ^Lab_Function) -> ^Lab_Function {
	if !lab_con_wanted(g) || fn == nil do return nil
	cts := make([]^C_Type, len(inst.params), context.temp_allocator)
	reps := make([]Lab_Con_Rep, len(inst.params), context.temp_allocator)
	for t, i in inst.params {
		cts[i] = lab_box_ctype(t)
		reps[i] = lab_con_rep(g, t, cts[i], !lab_number_type(t) && !lab_float_word(t) && lab_entry_box(inst, i))
	}
	// `isSome` is only told whether there's one, and `ok` only looks at what it's lent, so its box is in this frame.
	tag_self, lent := lab_option_tag_self(inst), lab_result_receiver(inst)
	if tag_self do reps[0] = .Word
	else if lent do reps[0] = lab_con_rep(g, inst.params[0], cts[0], true)
	ret := lab_box_ctype(inst.ret)
	back := lab_con_result_rep(g, inst.ret, ret, fn.result)
	if back == .Unknown || !lab_con_agrees(reps, fn.params[:]) do return nil
	if tag_self && (lab_mem_tag_width(g, cts[0]) == 0 || fn.params[0] != .Bool) do return nil
	c: Lab_Con
	if !lab_con_begin(&c, g, name, cts, ret) do return nil
	args := make([dynamic]int)
	kinds := make([dynamic]Lab_Kind)
	boxes := make([dynamic]int, context.temp_allocator)
	lent_boxes := make([dynamic]int, context.temp_allocator)
	for v, i in c.params {
		if i == 0 && tag_self {
			tag := lab_mem_op(&c.b, .Read, .I64, lab_con_room(&c, v), width = lab_mem_tag_width(g, cts[0]))
			append(&args, lab_con_is(&c, tag, 0))
			append(&kinds, .Bool)
			continue
		}
		if i == 0 && lent {
			room := lab_mem_op(&c.b, .Room, .Obj, value = i64(16 + 8*v.count))
			lab_mem_op(&c.b, .Write, .Void, room, lab_mem_const(&c.b, 2<<32 | 1), 0, 8) // one owner, and never counted
			lab_mem_op(&c.b, .Write, .Void, room, lab_mem_const(&c.b, 0), 8, 8)
			for j in 0 ..< v.count do lab_mem_op(&c.b, .Write, .Void, room, v.room < 0 ? v.words[j] : lab_mem_op(&c.b, .Read, .I64, v.room, value = i64(8*j), width = 8), i64(16 + 8*j), 8)
			append(&args, room)
			append(&kinds, .Obj)
			continue
		}
		lent_box := reps[i] == .Boxed && param_borrowed(inst.f, i) // another is the body's to let go of
		if reps[i] == .Held && param_borrowed(inst.f, i) || lent_box do lab_con_count(&c, v, true)
		lab_con_to_ir(&c, v, reps[i], &args)
		lab_con_ir_kinds(reps[i], &kinds)
		if reps[i] == .Held do append(&boxes, args[len(args)-1])
		if lent_box do append(&lent_boxes, args[len(args)-1])
	}
	if len(args) > LAB_MAX_PARAMS do return nil
	if g.ir_only != nil && about_caller(inst.f) do lab_con_set_where(&c, lab_ir_indirect_site(inst.f))
	out, ok := lab_con_ir_call(&c, fn.name, kinds[:], args[:], ret, back)
	if !ok do return nil
	for box in boxes do lab_mem_call(&c.b, "lab_release", box)
	for box in lent_boxes do lab_con_unbox(&c, box)
	lab_con_return(&c, out)
	return lab_con_end(&c)
}

// Unlike a written call, a function value, table slot or nested display
// has no caller site. Use the checked declaration, as the stock entry does.
lab_ir_indirect_site :: proc(f: ^Fn_Info) -> string {
	if !about_caller(f) do return ""
	at := f.decl.pos
	return aprintf("%s:%d", path_at(f.pkg.file, at.offset), at.line)
}

// Calls a lowered body and has what it returns as C does, owned.
lab_con_ir_call :: proc(c: ^Lab_Con, symbol: string, kinds: []Lab_Kind, args: []int, ret: ^C_Type, rep: Lab_Con_Rep) -> (v: Lab_Con_Value, ok: bool) {
	layout := lab_mem_layout(c.g, ret) or_return
	v = {ct = ret, count = (layout.size + 7) / 8, room = -1}
	object := rep == .Held || rep == .Boxed
	result := rep == .Pair ? Lab_Kind.Optional : object ? Lab_Kind.Obj : Lab_Kind.I64
	append(&c.fn.calls, Lab_Call{symbol = symbol, result = result, params = kinds, args = args})
	r := lab_mem_op(&c.b, .Call, object ? .Obj : .I64, len(c.fn.calls) - 1)
	switch rep {
	case .Unknown: return
	case .Boxed:
		v = lab_con_unboxed(c, ret, r)
		if !c.ok do return v, false
		lab_con_count(c, v, true)
		lab_con_unbox(c, r)
	case .Word: v.words[0] = lab_con_narrow(c, ret, r)
	case .Nullable:
		none := lab_con_is(c, r, 0)
		v.words = {lab_con_pick(c, none, lab_mem_const(&c.b, 1), lab_mem_const(&c.b, 0)), r}
	case .Pair: v = lab_con_option(c, ret, r, lab_mem_op(&c.b, .Payload, .I64, r))
	case .Held:
		// Nothing, after a panic that's being passed on, is all zeros.
		room := lab_mem_op(&c.b, .Room, .Obj, value = i64(8*v.count))
		zero := lab_mem_const(&c.b, 0)
		for j in 0 ..< v.count do lab_mem_op(&c.b, .Write, .Void, room, zero, i64(8*j), 8)
		nothing := lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Eq, .Bool, r, lab_mem_op(&c.b, .Const, .Obj)))
		for j in 0 ..< v.count do lab_mem_op(&c.b, .Write, .Void, room, lab_mem_op(&c.b, .Read, .I64, r, value = i64(16 + 8*j), width = 8), i64(8*j), 8)
		copied := v
		copied.room = room
		lab_con_count(c, copied, true)
		lab_mem_call(&c.b, "lab_release", r)
		lab_mem_land(&c.b, nothing)
		if v.count > 2 do v.room = room
		else do for j in 0 ..< v.count do v.words[j] = lab_mem_op(&c.b, .Read, .I64, room, value = i64(8*j), width = 8)
	}
	return v, c.ok
}

// Returns a C value to a lowered body.
lab_con_give_ir :: proc(c: ^Lab_Con, v: Lab_Con_Value, back: Lab_Con_Rep) {
	words := make([dynamic]int, context.temp_allocator)
	if back == .Pair && v.count == 2 {
		// The tag says it already, as IR wants it.
		tag := lab_mem_op(&c.b, .And, .I64, v.words[0], lab_mem_const(&c.b, 0xff))
		append(&words, tag, lab_con_pick(c, lab_con_is(c, tag, 0), v.words[1], lab_mem_const(&c.b, 0)))
	} else {
		lab_con_to_ir(c, v, back, &words)
		if back == .Pair do words[0] = lab_con_pick(c, lab_con_is(c, words[0], 0), lab_mem_const(&c.b, 1), lab_mem_const(&c.b, 0))
	}
	if back == .Pair do lab_mem_op(&c.b, .Pair, .Void, words[0], words[1])
	else do lab_mem_op(&c.b, .Return, a = words[0])
}

// What a lowered body calls for a function in C. See lab_option_adapter.
lab_con_callee :: proc(g: ^Gen, call: ^Lab_Call, inst: ^Instance, at := "") -> ^Lab_Function {
	if !lab_con_wanted(g) || g.lab_ref_runtime != .Shared do return nil
	c := Lab_Con{g = g, into = -1}
	c.ok = true
	c.fn.name = call.symbol
	reps := make([]Lab_Con_Rep, len(inst.params), context.temp_allocator)
	for t, i in inst.params do reps[i] = lab_con_rep(g, t, lab_box_ctype(t), !lab_float_word(t) && !lab_f32_type(t) && lab_box_param(inst, i))
	ret := lab_box_ctype(inst.ret)
	back := call.deferred ? Lab_Con_Rep.Word : lab_con_result_rep(g, inst.ret, ret, call.result)
	if back == .Unknown || !lab_con_agrees(reps, call.params) do return nil
	if call.deferred {
		// What it gives isn't looked at, so it has to be nothing.
		if inst.ret.kind != .Void || call.result != .Void do return nil
		for rep in reps do if rep == .Held || rep == .Boxed do return nil
	}
	c.fn.result = back == .Pair ? .Optional : .I64
	for rep in reps do lab_con_ir_kinds(rep, &c.fn.params)
	for kind, i in c.fn.params do lab_mem_op(&c.b, .Arg, kind, i)
	if at != "" do lab_con_set_where(&c, at)
	was, message: int
	if call.deferred && g.tasks {
		append(&c.fn.calls, Lab_Call{symbol = "sl_defer_begin", result = .Optional})
		was = lab_mem_op(&c.b, .Call, .I64, len(c.fn.calls) - 1)
		message = lab_mem_op(&c.b, .Payload, .I64, was)
	}
	args := make([]Lab_Con_Value, len(reps), context.temp_allocator)
	word := 0
	for rep, i in reps {
		from := param_borrowed(inst.f, i) ? lab_con_from_ir : lab_con_from_ir_owned
		args[i] = from(&c, lab_box_ctype(inst.params[i]), rep, word)
		word += rep == .Pair ? 2 : 1
	}
	v, ok := lab_con_call(&c, inst.lent_name != "" ? inst.lent_name : inst.name, args, ret)
	if !ok do return nil
	if call.deferred {
		if g.tasks do lab_con_words(&c, "sl_defer_end", {was, message})
		lab_con_zero(&c)
		return lab_con_end(&c)
	}
	lab_con_give_ir(&c, v, back)
	return lab_con_end(&c)
}

lab_con_pointer := C_Type{name = "SlClosure *", heap = true}

// What a closure enters for a lowered body: its captures, where they are in it, and then the
// arguments, which are the body's from here. See lab_lower_lambda.
lab_con_lambda :: proc(g: ^Gen, name: string, fn: ^Lab_Function, t: ^Type, captures: []^Binding, cts: []^C_Type, names: map[^Binding]string, types: []^Type, caller := "") -> ^Lab_Function {
	if !lab_con_wanted(g) || fn == nil do return nil
	params := make([]^C_Type, len(t.params)+1, context.temp_allocator)
	params[0] = &lab_con_pointer
	reps := make([]Lab_Con_Rep, len(captures) + len(t.params), context.temp_allocator)
	offsets := make([]int, len(captures), context.temp_allocator)
	at := 24 // after the SlClosure itself
	for b, i in captures {
		ct := cts[i]
		// A folded one has a local in C, which is the constant when no call gives it, and so is what was captured.
		if g.ir_only == nil && b.boxed && names[b] != tprintf("env->sl_c%d->v", i) do return nil
		layout, ok := lab_mem_layout(g, ct)
		if !ok do return nil
		rest := layout.size % 8
		if rest != 0 && rest != 1 && rest != 2 && rest != 4 do return nil
		at = lab_mem_round(at, layout.align)
		offsets[i] = at
		at += layout.size
		if b.boxed do reps[i] = .Word
		else do reps[i] = lab_con_rep(g, types[i], ct, lab_callback_boxed(types[i]))
	}
	for p, i in t.params {
		params[i+1] = lab_box_ctype(p)
		reps[len(captures)+i] = lab_con_rep(g, p, params[i+1], lab_callback_boxed(p))
	}
	ret := lab_box_ctype(t.ret)
	back := lab_con_result_rep(g, t.ret, ret, fn.result)
	// Strict callback arguments transfer a nullable interface box. A
	// capture instead belongs to the environment, not to this invocation.
	for rep, i in reps do if rep == .Boxed && (g.ir_only == nil || i < len(captures)) do return nil
	if back == .Unknown || back == .Boxed || !lab_con_agrees(reps, fn.params[:]) do return nil
	c: Lab_Con
	if !lab_con_begin(&c, g, name, params, ret) do return nil
	self := c.params[0].words[0]
	c.fn.params[self], c.fn.code[self].kind = .Obj, .Obj
	args := make([dynamic]int)
	kinds := make([dynamic]Lab_Kind)
	boxes := make([dynamic]int, context.temp_allocator)
	for rep, i in reps {
		v: Lab_Con_Value
		if i >= len(captures) do v = c.params[i-len(captures)+1]
		else {
			layout, _ := lab_mem_layout(g, cts[i])
			v = {ct = captures[i].boxed ? &lab_con_pointer : cts[i], count = (layout.size + 7) / 8, room = -1}
			if v.count > 2 do v = lab_con_load(&c, self, offsets[i], cts[i])
			else do for j in 0 ..< v.count do v.words[j] = lab_mem_op(&c.b, .Read, .I64, self, value = i64(offsets[i] + 8*j), width = min(8, layout.size - 8*j))
		}
		// What's captured is still the environment's, and an argument is the box's from here.
		if rep == .Held && i < len(captures) do lab_con_count(&c, v, true)
		lab_con_to_ir(&c, v, rep, &args)
		lab_con_ir_kinds(rep, &kinds)
		// Strict entries settle argument ownership below, including boxes.
		if rep == .Held && (g.ir_only == nil || i < len(captures)) do append(&boxes, args[len(args)-1])
	}
	if len(args) > LAB_MAX_PARAMS do return nil
	if caller != "" do lab_con_set_where(&c, caller)
	out, ok := lab_con_ir_call(&c, fn.name, kinds[:], args[:], ret, back)
	if !ok do return nil
	// A named function used as a closure can borrow an argument the
	// caller handed over. Captures always remain the environment's.
	if g.ir_only != nil {
		at := len(args) - lab_arity(t.params)
		for _, i in t.params {
			rep := reps[len(captures)+i]
			if (params[i+1].rc || rep == .Held) && !fn.takes[at] {
				if rep == .Boxed do lab_con_unbox(&c, args[at])
				else do lab_con_words(&c, "lab_release", {args[at]})
			}
			at += rep == .Pair ? 2 : 1
		}
	}
	for box in boxes do lab_mem_call(&c.b, "lab_release", box)
	lab_con_return(&c, out)
	return lab_con_end(&c)
}
