package sloppy

import "core:slice"
import "core:strings"

// Functions made from how a type is laid out, as IR and never as C first.
// They read and write memory at offsets worked out here, so they keep the
// ownership rules themselves: nothing in them is an owned value that the
// verifier could follow. What's checked is that they're well formed (see
// lab_verify_memory) and, in a test, that clang agrees about each offset.

// A place in an object or a by-value union.
Lab_Mem_Slot :: struct {
	ct:    ^C_Type,
	type:  ^Type,
	name:  string, // C, from its struct, for checking the offset
	label: string, // what a report of a cycle calls it
	counted: bool, // whether a drop or a share goes there
	visit: enum u8 {None, Value, Object}, // whether a trace goes there: to what it holds as its type says, or just to the object
}

// A by-value union: a tag, then what each arm holds. An Option's or a
// Result's tag is a byte, and a set's is an int32_t.
Lab_Mem_Union :: struct {
	tag:  int,
	arms: [][]Lab_Mem_Slot,
}

Lab_Mem_Layout :: struct {
	size, align: int,
	payload: int, // where a union's arms start
}

Lab_Mem_Shape :: struct {
	kind:   enum u8 {Unknown, Fields, Union, Items, Table, Ring},
	header: int, // bytes before the first field, with a root's place
	root:   bool, // on the collector's list while it's alive
	counts: bool, // a table that counts its changes, which comes before its last field
	slots:  []Lab_Mem_Slot, // Fields: all of them in order. Items: the item. Table: the key and the value
	arms:   [][]Lab_Mem_Slot,
}

// A function that can be made from a shape, and its C in case it can't.
Lab_Mem_Pending :: struct {
	name, struct_name: string,
	shape: Lab_Mem_Shape,
	span:  [2]int,
}

lab_mem_round :: proc(at, align: int) -> int {return (at + align-1) &~ (align-1)}

// Only types whose C is written here, or is one of C's own of a fixed size.
// Anything else isn't known, and what holds it stays in C.
lab_mem_layout :: proc(g: ^Gen, ct: ^C_Type) -> (layout: Lab_Mem_Layout, ok: bool) {
	if ct.heap || strings.has_suffix(ct.name, "*") do return {8, 8, 0}, true
	switch ct.name {
	case "bool", "uint8_t", "int8_t", "SlUnit": return {1, 1, 0}, true
	case "uint16_t", "int16_t": return {2, 2, 0}, true
	case "uint32_t", "int32_t", "float": return {4, 4, 0}, true
	case "uint64_t", "int64_t", "double": return {8, 8, 0}, true
	case "SlDecimal": return {16, 8, 0}, true
	}
	if ct.type != nil && ct.type.kind == .Named && ct.type.info.kind == .Interface do return {16, 8, 0}, true
	u := g.lab_mem_unions[ct] or_return
	if known, found := g.lab_mem_layouts[ct]; found do return known, true
	size := 0
	align := 1
	for arm in u.arms {
		arm_size, arm_align := lab_mem_fields(g, arm, 0, nil) or_return
		size, align = max(size, arm_size), max(align, arm_align)
	}
	layout.align = max(align, u.tag)
	layout.payload = lab_mem_round(u.tag, align)
	layout.size = size == 0 ? u.tag : lab_mem_round(layout.payload + size, layout.align)
	g.lab_mem_layouts[ct] = layout
	return layout, true
}

// Places fields as C does, from `start`. The size is rounded up to the alignment.
lab_mem_fields :: proc(g: ^Gen, slots: []Lab_Mem_Slot, start: int, offsets: []int) -> (size, align: int, ok: bool) {
	at := start
	align = 1
	for slot, i in slots {
		layout := lab_mem_layout(g, slot.ct) or_return
		at = lab_mem_round(at, layout.align)
		if offsets != nil do offsets[i] = at
		at += layout.size
		align = max(align, layout.align)
	}
	return lab_mem_round(at, align), align, true
}

Lab_Mem_Action :: enum {
	Trace, // tells the cycle collector what's there
	Share, // marks it as going to another thread
	Drop,  // lets go of it
	Keep,  // adds an owner
}

Lab_Mem_Builder :: struct {
	g:  ^Gen,
	fn: Lab_Function,
	action: Lab_Mem_Action,
	texts: [dynamic]string,
	ok: bool,
}

lab_mem_op :: proc(b: ^Lab_Mem_Builder, op: string, kind := "", a := 0, c := 0, value: i64 = 0, width := 0) -> int {
	append(&b.fn.code, Lab_Op{op = op, kind = kind, a = a, b = c, value = value, line = width})
	return len(b.fn.code) - 1
}

// The IR word is 64 bits even where the compiler's own indices are 32.
lab_mem_const :: proc(b: ^Lab_Mem_Builder, #any_int value: i64) -> int {return lab_mem_op(b, "const", "i64", value = value)}

// A branch's target is filled in by lab_mem_land.
lab_mem_land :: proc(b: ^Lab_Mem_Builder, branch: int) {b.fn.code[branch].target = len(b.fn.code)}

lab_mem_text :: proc(b: ^Lab_Mem_Builder, text: string) -> int {
	append(&b.texts, text)
	return lab_mem_op(b, "text", "obj", len(b.texts) - 1)
}

// Whether the action has anything to do for a value of this type.
lab_mem_wants :: proc(b: ^Lab_Mem_Builder, slot: Lab_Mem_Slot) -> bool {
	return b.action == .Trace ? slot.visit != .None : slot.counted
}

lab_mem_call :: proc(b: ^Lab_Mem_Builder, symbol: string, arg: int) {
	args := make([]int, 1)
	args[0] = arg
	append(&b.fn.calls, Lab_Call{symbol = symbol, params = LAB_MEM_VISIT[:1], args = args})
	lab_mem_op(b, "call", "", len(b.fn.calls) - 1)
}

// SL_DEC_SCALE_BITS, all set in the high word of a Decimal that's a pointer to its heap form.
LAB_DEC_HEAP :: i64(0x3fff) << 49

// Does the action to the object whose pointer is at `at`.
lab_mem_child :: proc(b: ^Lab_Mem_Builder, base, at: int, label: string) {
	child := lab_mem_op(b, "read", "obj", base, value = i64(at), width = 8)
	switch b.action {
	case .Share: lab_mem_call(b, "sl_share_add", child)
	case .Drop:  lab_mem_call(b, "lab_release", child)
	case .Keep:  lab_mem_call(b, "lab_retain", child)
	case .Trace:
		text := lab_mem_text(b, label)
		args := make([]int, 2)
		args[0], args[1] = child, text
		append(&b.fn.calls, Lab_Call{params = LAB_MEM_VISIT[:], args = args})
		lab_mem_op(b, "call_ptr", "", 1, len(b.fn.calls) - 1)
	}
}

@(rodata)
LAB_MEM_VISIT := [?]string{"obj", "obj"}

lab_mem_slot :: proc(b: ^Lab_Mem_Builder, base, at: int, slot: Lab_Mem_Slot, label: string) {
	if !b.ok || !lab_mem_wants(b, slot) do return
	if b.action == .Drop && slot.ct.drop != "" {
		lab_mem_call(b, slot.ct.drop, lab_mem_op(b, "read", "obj", base, value = i64(at), width = 8))
		return
	}
	if slot.ct.name == "SlDecimal" {
		high := lab_mem_op(b, "read", "i64", base, value = i64(at + 8), width = 8)
		mask := lab_mem_op(b, "const", "i64", value = LAB_DEC_HEAP)
		other := lab_mem_op(b, "unless", "", lab_mem_op(b, "eq", "bool", lab_mem_op(b, "and", "i64", high, mask), mask))
		lab_mem_child(b, base, at, label)
		lab_mem_land(b, other)
		return
	}
	if slot.ct.heap || b.action == .Trace && slot.visit == .Object || slot.ct.type != nil && slot.ct.type.kind == .Named && slot.ct.type.info.kind == .Interface {
		lab_mem_child(b, base, at, label) // an interface's object is its first word
		return
	}
	u, union_ok := b.g.lab_mem_unions[slot.ct]
	layout, layout_ok := lab_mem_layout(b.g, slot.ct)
	if !union_ok || !layout_ok {
		b.ok = false
		return
	}
	// What an arm's part is called is the whole union's name.
	lab_mem_arms(b, base, at, at + layout.payload, u.tag, u.arms, label, true)
}

lab_mem_arms :: proc(b: ^Lab_Mem_Builder, base, tag_at, payload, tag_size: int, arms: [][]Lab_Mem_Slot, label: string, inner: bool) {
	tag := -1
	out := make([dynamic]int, context.temp_allocator)
	for arm, i in arms {
		wanted := false
		for slot in arm do wanted ||= lab_mem_wants(b, slot)
		if !wanted do continue
		if tag < 0 do tag = lab_mem_op(b, "read", "i64", base, value = i64(tag_at), width = tag_size)
		is := lab_mem_op(b, "eq", "bool", tag, lab_mem_const(b, i))
		other := lab_mem_op(b, "unless", "", is)
		offsets := make([]int, len(arm), context.temp_allocator)
		if _, _, ok := lab_mem_fields(b.g, arm, 0, offsets); !ok {
			b.ok = false
			return
		}
		for slot, j in arm do lab_mem_slot(b, base, payload + offsets[j], slot, inner ? label : slot.label)
		append(&out, lab_mem_op(b, "jump"))
		lab_mem_land(b, other)
	}
	for jump in out do lab_mem_land(b, jump)
}

// The whole function for an object of this shape, or nothing if part of it isn't known.
lab_mem_function :: proc(g: ^Gen, name: string, action: Lab_Mem_Action, shape: Lab_Mem_Shape) -> (fn: Lab_Function, ok: bool) {
	b := Lab_Mem_Builder{g = g, action = action, ok = true}
	b.fn.name = name
	append(&b.fn.params, "obj")
	if action == .Trace do append(&b.fn.params, "obj")
	object := lab_mem_op(&b, "arg", "obj", 0)
	if action == .Trace do lab_mem_op(&b, "arg", "obj", 1) // what visits
	if action != .Trace && shape.root do lab_mem_call(&b, "sl_cycle_forget", object)
	switch shape.kind {
	case .Unknown: return
	case .Fields:
		offsets := make([]int, len(shape.slots), context.temp_allocator)
		_, _ = lab_mem_fields(g, shape.slots, shape.header, offsets) or_return
		for slot, i in shape.slots do lab_mem_slot(&b, object, offsets[i], slot, slot.label)
	case .Union:
		align := 1
		for arm in shape.arms {
			_, arm_align := lab_mem_fields(g, arm, 0, nil) or_return
			align = max(align, arm_align)
		}
		lab_mem_arms(&b, object, shape.header, lab_mem_round(shape.header + 4, align), 4, shape.arms, "", false)
	case .Ring:
		if action == .Trace do return
		size, align := lab_mem_fields(g, shape.slots, 0, nil) or_return
		if size == 0 || align > 8 do return
		if action == .Drop {
			// Until there's none left, when it frees what they were in.
			room := lab_mem_op(&b, "room", "obj", value = i64(lab_mem_round(size, 8)))
			head := lab_mem_op(&b, "loop")
			append(&b.fn.calls, Lab_Call{symbol = "sl_chan_pop", result = "i64", params = LAB_MEM_VISIT[:], args = slice.clone([]int{object, room})})
			got := lab_mem_op(&b, "and", "i64", lab_mem_op(&b, "call", "i64", len(b.fn.calls) - 1), lab_mem_const(&b, 0xff))
			none := lab_mem_op(&b, "when", "", lab_mem_op(&b, "eq", "bool", got, lab_mem_const(&b, 0)))
			lab_mem_slot(&b, room, 0, shape.slots[0], "")
			back := lab_mem_op(&b, "jump")
			b.fn.code[back].target = head
			lab_mem_land(&b, none)
			break
		}
		// SlChan: its items, the room for them, how many there are, and where the first is.
		items := lab_mem_op(&b, "read", "obj", object, value = 16, width = 8)
		room := lab_mem_op(&b, "read", "i64", object, value = 24, width = 8)
		count := lab_mem_op(&b, "read", "i64", object, value = 32, width = 8)
		first := lab_mem_op(&b, "read", "i64", object, value = 40, width = 8)
		next := lab_mem_op(&b, "slot", "slot", lab_mem_const(&b, 0))
		head := lab_mem_op(&b, "loop")
		i := lab_mem_op(&b, "load", "i64", next)
		done := lab_mem_op(&b, "unless", "", lab_mem_op(&b, "lt", "bool", i, count))
		at := lab_mem_op(&b, "offset", "i64", first, i, 1)
		// Both are less than the room there is, so it's past the end once at most.
		place := lab_mem_op(&b, "slot", "slot", at)
		within := lab_mem_op(&b, "when", "", lab_mem_op(&b, "lt", "bool", at, room))
		lab_mem_op(&b, "store", "", place, lab_mem_op(&b, "offset", "i64", at, room, -1))
		lab_mem_land(&b, within)
		lab_mem_slot(&b, lab_mem_op(&b, "offset", "obj", items, lab_mem_op(&b, "load", "i64", place), i64(lab_mem_round(size, align))), 0, shape.slots[0], "")
		lab_mem_op(&b, "store", "", next, lab_mem_op(&b, "offset", "i64", i, lab_mem_const(&b, 1), 1))
		back := lab_mem_op(&b, "jump")
		b.fn.code[back].target = head
		lab_mem_land(&b, done)
	case .Items, .Table:
		table := shape.kind == .Table
		offsets: [2]int
		size, align := lab_mem_fields(g, shape.slots, 0, offsets[:len(shape.slots)]) or_return
		hash := lab_mem_round(size, 8)
		if table do size = hash + 8
		else do size = lab_mem_round(size, align)
		// f_length, cap, items; or f_length, used, cap, entries.
		wanted := false
		for slot in shape.slots do wanted ||= lab_mem_wants(&b, slot)
		if wanted do lab_mem_loop(&b, object, shape, offsets, size, hash)
		if action != .Drop do break
		// What they're kept in, after everything is let go of.
		free :: proc(b: ^Lab_Mem_Builder, object, at: int) {
			lab_mem_call(b, "sl_buf_free", lab_mem_op(b, "read", "obj", object, value = i64(at), width = 8))
		}
		if !table {
			// A short list's items come right after the list itself.
			held := lab_mem_op(&b, "read", "obj", object, value = i64(shape.header + 16), width = 8)
			inside := lab_mem_op(&b, "offset", "obj", object, lab_mem_const(&b, 1), i64(shape.header + 24))
			same := lab_mem_op(&b, "when", "", lab_mem_op(&b, "eq", "bool", held, inside))
			lab_mem_call(&b, "sl_buf_free", held)
			lab_mem_land(&b, same)
			break
		}
		free(&b, object, shape.header + 24) // entries
		// A keyed map's index has 16 bytes before it.
		index := lab_mem_op(&b, "read", "obj", object, value = i64(shape.header + 40), width = 8)
		keyed := lab_mem_op(&b, "read", "i64", object, value = i64(shape.header + (shape.counts ? 64 : 56)), width = 1)
		zero := lab_mem_const(&b, 0)
		plain := lab_mem_op(&b, "when", "", lab_mem_op(&b, "eq", "bool", keyed, zero))
		lab_mem_call(&b, "sl_buf_free", lab_mem_op(&b, "offset", "obj", index, lab_mem_const(&b, -1), 16))
		over := lab_mem_op(&b, "jump")
		lab_mem_land(&b, plain)
		lab_mem_call(&b, "sl_buf_free", index)
		lab_mem_land(&b, over)
		free(&b, object, shape.header + 48) // fill
	}
	lab_mem_op(&b, "return")
	b.fn.records = b.texts[:]
	return b.fn, b.ok
}

// Each item of a list, or each key and value of a table that's still there.
lab_mem_loop :: proc(b: ^Lab_Mem_Builder, object: int, shape: Lab_Mem_Shape, offsets: [2]int, size, hash: int) {
	table := shape.kind == .Table
	count := lab_mem_op(b, "read", "i64", object, value = i64(shape.header + (table ? 8 : 0)), width = 8)
	items := lab_mem_op(b, "read", "obj", object, value = i64(shape.header + (table ? 24 : 16)), width = 8)
	zero, one := lab_mem_const(b, 0), lab_mem_const(b, 1)
	index := lab_mem_op(b, "slot", "slot", zero)
	head := lab_mem_op(b, "loop")
	i := lab_mem_op(b, "load", "i64", index)
	done := lab_mem_op(b, "when", "", lab_mem_op(b, "ge", "bool", i, count))
	item := lab_mem_op(b, "offset", "obj", items, i, i64(size))
	hole := -1
	if table {
		bits := lab_mem_op(b, "read", "i64", item, value = i64(hash), width = 8)
		hole = lab_mem_op(b, "when", "", lab_mem_op(b, "lt", "bool", bits, zero)) // SL_ENTRY_DEAD is the top bit
	}
	for slot, j in shape.slots do lab_mem_slot(b, item, offsets[j], slot, slot.label)
	if hole >= 0 do lab_mem_land(b, hole)
	lab_mem_op(b, "store", "", index, lab_mem_op(b, "offset", "i64", i, one, 1))
	back := lab_mem_op(b, "jump")
	b.fn.code[back].target = head
	lab_mem_land(b, done)
}

// Every operand is a value made on all ways to here, and of the kind that's wanted.
lab_verify_memory :: proc(f: ^Lab_Function) -> string {
	n := len(f.code)
	if n == 0 || n + len(f.params) > LAB_VERIFY_LIMIT do return "bad frame size"
	if f.result != "" && f.result != "i64" && f.result != "f64" && f.result != "optional" && f.result != "pair_f64" || len(f.params) > LAB_MAX_PARAMS do return "bad memory signature"
	words := lab_live_words(n)
	live := make([]u64, words * (n+1), context.temp_allocator)
	known := make([]bool, n+1, context.temp_allocator)
	known[0] = true
	row :: proc(live: []u64, words, i: int) -> []u64 {return live[words*i:][:words]}
	has :: proc(live: []u64, id: int) -> bool {return live[id/64] & (1 << uint(id%64)) != 0}
	edge :: proc(live: []u64, known: []bool, words, from, to: int, made: bool) -> string {
		if to <= 0 || to >= len(known)-1 do return "bad branch target"
		src, dst := row(live, words, from), row(live, words, to)
		if to <= from {
			// What the loop's head was checked with has to still hold.
			for word, i in dst do if word &~ src[i] != 0 do return "a value is lost in a loop"
			return ""
		}
		for word, i in src {
			word := word
			if made && i == from/64 do word |= 1 << uint(from%64)
			dst[i] = known[to] ? dst[i] & word : word
		}
		known[to] = true
		return ""
	}
	for &op, pc in f.code {
		if !known[pc] do return "unreachable instruction"
		at := row(live, words, pc)
		want :: proc(f: ^Lab_Function, at: []u64, id: int, kind: string) -> bool {
			return id >= 0 && id < len(f.code) && has(at, id) && f.code[id].kind == kind
		}
		ok := true
		kind := ""
		falls := true
		switch {
		case: ok = false
		case op.op == "arg": ok, kind = op.a == pc && op.a < len(f.params) && (f.params[op.a] == op.kind || op.kind == "i64" && (f.params[op.a] == "f64" || f.params[op.a] == "stack")), op.kind
		case op.op == "const": ok, kind = op.kind == "i64" || op.kind == "obj" && op.value == 0, op.kind // only null is an address
		case op.op == "text": ok, kind = op.a >= 0 && op.a < len(f.records) && strings.index_byte(f.records[op.a], 0) < 0, op.kind
			ok = ok && (kind == "obj" || kind == "i64")
		case op.op == "symbol":
			// Of one that each thread has its own of, the value is 2, and what it gives is read through.
			ok, kind = op.a >= 0 && op.a < len(f.records) && lab_verify_name(f.records[op.a], "") && (op.kind == "i64" && op.value == 0 || op.kind == "obj" && (op.value == 0 || op.value == 2)), op.kind
		case op.op == "write":
			ok = want(f, at, op.a, "obj") && op.value >= 0 && op.value <= 1 << 30
			ok = ok && (want(f, at, op.b, "i64") && (op.line == 1 || op.line == 2 || op.line == 4 || op.line == 8) || want(f, at, op.b, "bool") && op.line == 1 || want(f, at, op.b, "obj") && op.line == 8)
		case op.op == "slot": ok, kind = want(f, at, op.a, "i64"), "slot"
		case op.op == "load": ok, kind = want(f, at, op.a, "slot"), "i64"
		case op.op == "store": ok = want(f, at, op.a, "slot") && want(f, at, op.b, "i64")
		case op.op == "read":
			ok = want(f, at, op.a, "obj") && op.value >= 0 && op.value <= 1 << 30
			ok = ok && (op.kind == "obj" && op.line == 8 || op.kind == "i64" && (op.line == 1 || op.line == 2 || op.line == 4 || op.line == 8))
			kind = op.kind
		case op.op == "offset":
			ok = (op.kind == "obj" || op.kind == "i64") && want(f, at, op.a, op.kind) && want(f, at, op.b, "i64") && (op.value > 0 && op.value <= 1 << 30 || op.value == -1 && op.kind == "i64") // -1 takes one from the other
			kind = op.kind
		case op.op == "eq" && want(f, at, op.a, "obj") && want(f, at, op.b, "obj"): kind = "bool"
		case op.op == "and" || op.op == "or" || op.op == "xor" || op.op == "shl" || op.op == "shr" || op.op == "sar" || op.op == "wmul": ok, kind = want(f, at, op.a, "i64") && want(f, at, op.b, "i64"), "i64"
		case op.op == "call":
			ok = op.a >= 0 && op.a < len(f.calls)
			if ok {
				call := &f.calls[op.a]
				ok = lab_verify_name(call.symbol, "") && len(call.args) == len(call.params) && len(call.args) <= LAB_MAX_PARAMS
				kind = call.result
				if kind == "optional" || kind == "pair_f64" {
					kind = "i64"
					ok = ok && pc+1 < n && f.code[pc+1].op == "payload"
				} else if kind == "f64" do kind = "i64"
				ok = ok && (kind == "" || kind == "i64" || kind == "obj")
				if ok do for id, i in call.args {
					p := call.params[i]
					ok = ok && want(f, at, id, p == "f64" || p == "stack" ? "i64" : p)
				}
			}
		case op.op == "eq" || op.op == "ge" || op.op == "lt" || op.op == "ult": ok, kind = want(f, at, op.a, "i64") && want(f, at, op.b, "i64"), "bool"
		case op.op == "extend": ok, kind = want(f, at, op.a, "i64") && (op.line == 1 || op.line == 2 || op.line == 4) && (op.value == 0 || op.value == 1), "i64"
		case op.op == "float":
			ok = want(f, at, op.a, "i64") && want(f, at, op.b, "i64") && (op.line == 4 || op.line == 8) && op.value >= 0 && op.value <= 7
			kind = op.value < 4 ? "i64" : "bool"
		case op.op == "convert":
			ok, kind = want(f, at, op.a, "i64") && (op.line == 4 || op.line == 8) && (op.b == 4 || op.b == 8) && op.value >= 0 && op.value <= 2, "i64"
		case op.op == "loop", op.op == "trap":
		case op.op == "when" || op.op == "unless":
			ok = want(f, at, op.a, "bool")
			if err := edge(live, known, words, pc, op.target, false); err != "" do return err
		case op.op == "jump":
			falls = false
			if err := edge(live, known, words, pc, op.target, false); err != "" do return err
		case op.op == "call_ptr":
			ok = want(f, at, op.a, "obj") && op.b >= 0 && op.b < len(f.calls)
			if ok {
				call := &f.calls[op.b]
				ok = len(call.args) == len(call.params) && len(call.args) <= LAB_MAX_PARAMS
				kind = call.result
				if kind == "optional" || kind == "pair_f64" {
					kind = "i64"
					ok = ok && pc+1 < n && f.code[pc+1].op == "payload"
				} else if kind == "f64" do kind = "i64"
				ok = ok && (kind == "" || kind == "i64" || kind == "obj")
				if ok do for id, i in call.args {
					p := call.params[i]
					ok = ok && want(f, at, id, p == "f64" || p == "stack" ? "i64" : p)
				}
			}
		case op.op == "return":
			falls = false
			// An object's address is a word like any other to who's called it.
			ok = f.result == "" || f.result == "f64" && want(f, at, op.a, "i64") || f.result == "i64" && (want(f, at, op.a, "i64") || want(f, at, op.a, "obj"))
		case op.op == "payload":
			// Both words are there right after the call.
			ok, kind = op.a == pc-1 && pc > 0 && (f.code[pc-1].op == "call" || f.code[pc-1].op == "call_ptr"), "i64"
			if ok {
				result := f.calls[f.code[pc-1].op == "call" ? f.code[pc-1].a : f.code[pc-1].b].result
				ok = result == "optional" || result == "pair_f64"
			}
		case op.op == "room": ok, kind = op.value > 0 && op.value <= 1 << 20 && op.value % 8 == 0, "obj"
		case op.op == "pair": falls, ok = false, (f.result == "optional" || f.result == "pair_f64") && (want(f, at, op.a, "i64") || want(f, at, op.a, "obj")) && want(f, at, op.b, "i64")
		case op.op == "some": falls, ok = false, f.result == "optional" && want(f, at, op.a, "i64")
		case op.op == "none": falls, ok = false, f.result == "optional"
		}
		if !ok || op.kind != kind do return aprintf("%s: bad %s at %d%s", f.name, op.op, pc, op.op == "call" && op.a >= 0 && op.a < len(f.calls) ? tprintf(" of `%s` %v %v", f.calls[op.a].symbol, f.calls[op.a].params, f.calls[op.a].args) : "")
		if !falls do continue
		if pc+1 >= n do return "falls off the end"
		if err := edge(live, known, words, pc, pc+1, kind != ""); err != "" do return err
	}
	return ""
}

// C that fails to compile if one of the offsets or sizes used here isn't
// what C has. It goes after the program's types: see SLOPPY_LAB_LAYOUTS.
lab_mem_claims :: proc(g: ^Gen) -> string {
	b := strings.builder_make()
	strings.write_string(&b, "_Static_assert(SL_ENTRY_DEAD == (uint64_t)1 << 63, \"a hole\");\n" +
		"#ifdef SL_DEC_SCALE_BITS\n_Static_assert(SL_DEC_SCALE_BITS == (uint64_t)0x3fff << 49 && __builtin_offsetof(SlDecimal, lo) == 0 && __builtin_offsetof(SlDecimal, hi) == 8, \"a Decimal\");\n#endif\n")
	claim :: proc(b: ^strings.Builder, type, field: string, at: int) {
		sbprintf(b, "_Static_assert(__builtin_offsetof(%s, %s) == %d, \"%s.%s\");\n", type, field, at, type, field)
	}
	fields :: proc(g: ^Gen, b: ^strings.Builder, type: string, slots: []Lab_Mem_Slot, start: int, base := 0) {
		offsets := make([]int, len(slots), context.temp_allocator)
		_, _, ok := lab_mem_fields(g, slots, start, offsets)
		if ok do for slot, i in slots do claim(b, type, slot.name, base + offsets[i])
	}
	for ct, u in g.lab_mem_unions {
		layout := lab_mem_layout(g, ct) or_continue
		sbprintf(&b, "_Static_assert(sizeof(%s) == %d && _Alignof(%s) == %d && sizeof(((%s *)0)->tag) == %d, \"%s\");\n", ct.name, layout.size, ct.name, layout.align, ct.name, u.tag, ct.name)
		claim(&b, ct.name, "tag", 0)
		for arm in u.arms do fields(g, &b, ct.name, arm, 0, layout.payload)
	}
	all := [?][]Lab_Mem_Pending{g.lab_mem_traces[:], g.lab_mem_drops[:]}
	for list in all do for t in list {
		s := t.shape
		switch s.kind {
		case .Unknown:
		case .Ring:
			claim(&b, t.struct_name, "items", 16)
			claim(&b, t.struct_name, "capacity", 24)
			claim(&b, t.struct_name, "count", 32)
			claim(&b, t.struct_name, "head", 40)
		case .Fields: fields(g, &b, t.struct_name, s.slots, s.header)
		case .Union:
			claim(&b, t.struct_name, "tag", s.header)
			align := 1
			for arm in s.arms {
				_, arm_align, ok := lab_mem_fields(g, arm, 0, nil)
				if ok do align = max(align, arm_align)
			}
			for arm in s.arms do fields(g, &b, t.struct_name, arm, 0, lab_mem_round(s.header + 4, align))
		case .Items, .Table:
			offsets: [2]int
			size, align, ok := lab_mem_fields(g, s.slots, 0, offsets[:len(s.slots)])
			if !ok do continue
			claim(&b, t.struct_name, "f_length", s.header)
			if s.kind == .Items {
				claim(&b, t.struct_name, "items", s.header + 16)
				sbprintf(&b, "_Static_assert(sizeof(%s) == %d, \"%s\");\n", t.struct_name, s.header + 24, t.struct_name)
				sbprintf(&b, "_Static_assert(sizeof(*((%s *)0)->items) == %d, \"%s item\");\n", t.struct_name, lab_mem_round(size, align), t.struct_name)
				continue
			}
			claim(&b, t.struct_name, "used", s.header + 8)
			claim(&b, t.struct_name, "index", s.header + 40)
			claim(&b, t.struct_name, "fill", s.header + 48)
			claim(&b, t.struct_name, "keyed", s.header + (s.counts ? 64 : 56))
			claim(&b, t.struct_name, "entries", s.header + 24)
			entry := tprintf("__typeof__(*((%s *)0)->entries)", t.struct_name)
			claim(&b, entry, "k", offsets[0])
			claim(&b, entry, "v", offsets[1])
			claim(&b, entry, "hash", lab_mem_round(size, 8))
			sbprintf(&b, "_Static_assert(sizeof(%s) == %d, \"%s entry\");\n", entry, lab_mem_round(size, 8) + 8, t.struct_name)
		}
	}
	return strings.to_string(b)
}

// Drops whose C can go. What's left in C still has to be split, as for lab_commit_drops,
// which has already taken those it has a stub for.
lab_commit_memory :: proc(g: ^Gen) {
	if len(g.lab_mem_drops) == 0 || g.lab_ref_runtime == .Inline || !lab_forward_native_supported() do return
	taken := make(map[string]bool, context.temp_allocator)
	for m in g.lab_makers do if m.kind == .ListDrop do taken[m.symbol] = true
	for w in g.lab_walks do if w.release do taken[w.name] = true
	left := strings.builder_len(g.funcs)
	for span in g.lab_forwards.omit do left -= span[1] - span[0]
	made := make([dynamic]Lab_Function, context.temp_allocator)
	spans := make([dynamic][2]int, context.temp_allocator)
	for d in g.lab_mem_drops {
		if taken[d.name] do continue
		fn := lab_mem_function(g, d.name, .Drop, d.shape) or_continue
		append(&made, fn)
		append(&spans, d.span)
		left -= d.span[1] - d.span[0]
	}
	if len(made) == 0 || left / g.lab_split_size < 2 do return
	g.lab_ref_runtime = .Shared
	append(&g.lab_memory, ..made[:])
	append(&g.lab_forwards.omit, ..spans[:])
	slice.sort_by(g.lab_forwards.omit[:], proc(a, b: [2]int) -> bool {return a[0] < b[0]})
}
