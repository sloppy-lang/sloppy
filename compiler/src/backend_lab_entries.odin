package sloppy

// The small functions between generated code and the runtime, or between two
// conventions, as IR. Each used to be a few bytes of x86-64 of its own. What
// still is: an entry that passes on arguments nobody counted (see lab_entry_left).

@(rodata)
LAB_WORDS := [LAB_MAX_PARAMS]string{0 ..< LAB_MAX_PARAMS = "i64"}

lab_entry_begin :: proc(name: string, params: int, result := "i64") -> Lab_Mem_Builder {
	b := Lab_Mem_Builder{ok = true}
	b.fn.name, b.fn.result = name, result
	for i in 0 ..< params {
		append(&b.fn.params, "i64")
		lab_mem_op(&b, "arg", "i64", i)
	}
	return b
}

lab_entry_symbol :: proc(b: ^Lab_Mem_Builder, name: string) -> int {
	if name == "" do return lab_mem_const(b, 0)
	append(&b.texts, name)
	return lab_mem_op(b, "symbol", "i64", len(b.texts) - 1)
}

lab_entry_call_kinds :: proc(b: ^Lab_Mem_Builder, symbol: string, params: []string, args: []int, result := "i64") -> int {
	assert(len(params) == len(args))
	copied := make([]int, len(args))
	copy(copied, args)
	append(&b.fn.calls, Lab_Call{symbol = symbol, result = result, params = params, args = copied})
	return lab_mem_op(b, "call", result, len(b.fn.calls) - 1)
}

lab_entry_call :: proc(b: ^Lab_Mem_Builder, symbol: string, args: []int, result := "i64") -> int {
	return lab_entry_call_kinds(b, symbol, LAB_WORDS[:len(args)], args, result)
}

lab_entry_end :: proc(b: ^Lab_Mem_Builder, result: int) -> Lab_Function {
	lab_mem_op(b, "return", a = result)
	b.fn.records = b.texts[:]
	return b.fn
}

// Passes its own arguments on, with more after them.
lab_entry_pass :: proc(name, target: string, params: int, more: ..int) -> Lab_Function {
	b := lab_entry_begin(name, params)
	args := make([dynamic]int, context.temp_allocator)
	for i in 0 ..< params do append(&args, i)
	for value in more do append(&args, lab_mem_const(&b, value))
	return lab_entry_end(&b, lab_entry_call(&b, target, args[:]))
}

// A maker as IR, or false for one whose arguments aren't known to be whole words.
lab_maker_entry :: proc(m: Lab_Maker, name: string) -> (fn: Lab_Function, ok: bool) {
	switch m.kind {
	case .WireForward: return
	case .StaticBool:
		b := lab_entry_begin(name, 0)
		return lab_entry_end(&b, lab_mem_const(&b, m.count)), true
	case .StaticAddress:
		b := lab_entry_begin(name, 0)
		return lab_entry_end(&b, lab_entry_symbol(&b, m.entry)), true
	case .ListDrop: return lab_entry_pass(name, m.entry, 1), true
	case .ListNew, .ListCopy:
		b := lab_entry_begin(name, 1)
		size := lab_mem_const(&b, m.item_size)
		drop := lab_entry_symbol(&b, m.drop)
		if m.kind == .ListNew do return lab_entry_end(&b, lab_entry_call(&b, m.entry, {0, size, drop})), true
		retains := lab_mem_const(&b, m.retains ? 1 : 0)
		return lab_entry_end(&b, lab_entry_call(&b, m.entry, {0, size, drop, retains})), true
	case .ListPush:
		if m.entry == "fn_0_list_push_f32" || m.entry == "fn_0_list_push_f64" do return // in xmm0
		return lab_entry_pass(name, m.entry, 2), true
	case .List, .ListBuiltin:
		b := lab_entry_begin(name, m.count)
		args := make([dynamic]int, context.temp_allocator)
		for i in 0 ..< m.count do append(&args, i)
		if m.kind == .List || m.drop != "" do append(&args, lab_entry_symbol(&b, m.drop))
		return lab_entry_end(&b, lab_entry_call(&b, m.entry, args[:])), true
	case .Held, .Empty:
		b := lab_entry_begin(name, m.kind == .Held ? 1 : 0)
		value := m.kind == .Held ? 0 : lab_mem_const(&b, 0)
		drop := lab_entry_symbol(&b, m.drop)
		return lab_entry_end(&b, lab_entry_call(&b, m.entry, {value, drop, lab_mem_const(&b, m.count)})), true
	case .Variant:
		if m.entry != "" {
			b := lab_entry_begin(name, 1)
			drop := lab_entry_symbol(&b, m.drop)
			size := lab_mem_const(&b, m.size)
			return lab_entry_end(&b, lab_entry_call(&b, m.entry, {0, drop, size, lab_mem_const(&b, m.tag)})), true
		}
	case .Closure, .Record, .Ok, .Err:
	}
	// An object, then what it starts with, if anything, and its arguments. sl_alloc clears the rest.
	b := lab_entry_begin(name, m.count)
	prefix := m.kind == .Record ? 0 : 1
	size := m.size != 0 ? m.size : 16 + 8*(prefix + m.count)
	bytes := lab_mem_const(&b, size)
	object := lab_entry_call(&b, "sl_alloc", {bytes, lab_entry_symbol(&b, m.drop)}, "obj")
	write :: proc(b: ^Lab_Mem_Builder, object, at, value, width: int) {
		lab_mem_op(b, "write", "", object, value, i64(at), width)
	}
	first := -1
	#partial switch m.kind {
	case .Closure: first = lab_entry_symbol(&b, m.entry)
	case .Err:     first = lab_mem_const(&b, 1)
	case .Variant: first = lab_mem_const(&b, m.tag)
	}
	if first >= 0 do write(&b, object, 16, first, 8)
	for i in 0 ..< m.count {
		at := m.size != 0 ? int(m.offsets[i]) : 16 + 8*(prefix + i)
		if m.options & (1 << uint(i)) != 0 {
			// A nullable word becomes a tag, which is 1 for none, and the word itself.
			none := lab_mem_op(&b, "eq", "bool", i, lab_mem_const(&b, 0))
			write(&b, object, at, none, 1)
			at += 8
		}
		write(&b, object, abs(at), i, at < 0 ? 1 : 8)
	}
	return lab_entry_end(&b, object), true
}

// Releases or shares each field in turn: see Lab_Walk.
lab_walk_entry :: proc(w: Lab_Walk) -> Lab_Function {
	b := Lab_Mem_Builder{ok = true, action = w.release ? .Drop : .Share}
	b.fn.name = w.name
	append(&b.fn.params, "obj")
	object := lab_mem_op(&b, "arg", "obj", 0)
	tagged := w.tagged
	for word in 0 ..< 64 {
		if w.mask & (1 << uint(word)) == 0 do continue
		if len(tagged) == 0 || tagged[0].word != word {
			lab_mem_child(&b, object, 8*word, "")
			continue
		}
		at := lab_mem_op(&b, "offset", "obj", object, lab_mem_const(&b, 1), i64(8*word))
		args := make([]int, 2)
		args[0], args[1] = at, lab_mem_const(&b, tagged[0].plan)
		append(&b.fn.calls, Lab_Call{symbol = w.release ? "fn_0_drop_tagged" : "fn_0_share_tagged", params = LAB_AT_PLAN[:], args = args})
		lab_mem_op(&b, "call", "", len(b.fn.calls) - 1)
		tagged = tagged[1:]
	}
	lab_mem_op(&b, "return")
	return b.fn
}

@(rodata)
LAB_AT_PLAN := [?]string{"obj", "i64"}

// A union of a byte tag and a word comes in two registers, as C passes it.
// Only the tag's own byte of the first is defined.
lab_count_entry :: proc(e: Lab_Count_Entry) -> Lab_Function {
	b := lab_entry_begin(e.name, 2, "")
	tag := lab_mem_op(&b, "and", "i64", 0, lab_mem_const(&b, 0xff))
	other: int
	if e.tags == 3 do other = lab_mem_op(&b, "when", "", lab_mem_op(&b, "ge", "bool", tag, lab_mem_const(&b, 2)))
	else do other = lab_mem_op(&b, "unless", "", lab_mem_op(&b, "eq", "bool", tag, lab_mem_const(&b, e.tags - 1)))
	lab_entry_call(&b, e.retain ? "lab_retain" : "lab_release", {1}, "")
	lab_mem_land(&b, other)
	return lab_entry_end(&b, 0)
}

// A C entry into a lowered body whose C result is a byte or a nullable
// pointer option. Its own parameters are the body's, and it forwards them.
Lab_Adapted_Entry :: struct {
	name, target: string,
	params:       []string,
	option:       bool, // nullable reference to a two-word C Option
}

lab_adapted_entry_of :: proc(a: Lab_Adapted_Entry) -> Lab_Function {
	b := Lab_Mem_Builder{ok = true}
	b.fn.name, b.fn.result = a.name, a.option ? "optional" : "i64"
	args := make([dynamic]int, context.temp_allocator)
	for kind, i in a.params {
		append(&b.fn.params, kind)
		append(&args, lab_mem_op(&b, "arg", kind, i))
	}
	result := lab_entry_call_kinds(&b, a.target, a.params, args[:], a.option ? "obj" : "i64")
	if a.option {
		// The body returns the nullable pointer as a word; the C result is
		// its presence tag and payload.
		room := lab_mem_op(&b, "room", "obj", value = 8)
		lab_mem_op(&b, "write", "", room, result, 0, 8)
		word := lab_mem_op(&b, "read", "i64", room, width = 8)
		none := lab_mem_op(&b, "when", "", lab_mem_op(&b, "eq", "bool", word, lab_mem_const(&b, 0)))
		lab_mem_op(&b, "some", "", word)
		lab_mem_land(&b, none)
		lab_mem_op(&b, "none")
		return b.fn
	}
	// SlUnit is a byte in the caller, a word in the lowered body.
	result = lab_mem_op(&b, "and", "i64", result, lab_mem_const(&b, 0xff))
	return lab_entry_end(&b, result)
}

// Calls a lowered body from a closure's convention: what it captured, then its arguments.
lab_callback_entry_of :: proc(cb: Lab_Callback_Entry) -> Lab_Function {
	b := Lab_Mem_Builder{ok = true}
	b.fn.name, b.fn.result = cb.name, cb.option ? "optional" : "i64"
	append(&b.fn.params, "obj")
	self := lab_mem_op(&b, "arg", "obj", 0)
	args := make([dynamic]int, context.temp_allocator)
	for i in 0 ..< cb.args {
		append(&b.fn.params, "i64")
		lab_mem_op(&b, "arg", "i64", i+1)
	}
	for i in 0 ..< cb.count {
		at := cb.offsets[i]
		append(&args, lab_mem_op(&b, "read", "i64", self, value = i64(abs(at)), width = at < 0 ? 1 : 8))
	}
	for i in 0 ..< cb.args do append(&args, i+1)
	result := lab_entry_call(&b, cb.target, args[:])
	if cb.option {
		none := lab_mem_op(&b, "when", "", lab_mem_op(&b, "eq", "bool", result, lab_mem_const(&b, 0)))
		lab_mem_op(&b, "some", "", result)
		lab_mem_land(&b, none)
		lab_mem_op(&b, "none")
		return b.fn
	}
	// The body returns a whole word, and C's type is narrower.
	if cb.unit do result = lab_mem_op(&b, "and", "i64", result, lab_mem_const(&b, 0xff))
	else if cb.u32 do result = lab_mem_op(&b, "and", "i64", result, lab_mem_const(&b, 0xffff_ffff))
	return lab_entry_end(&b, result)
}

// Adds everything that's known well enough, and returns the makers that aren't.
lab_entries :: proc(out: ^[dynamic]Lab_Function, makers: []Lab_Maker, walks: []Lab_Walk, updates: []Lab_Update, counts: []Lab_Count_Entry,
                    stores: []Lab_Store_Entry, indices: []string) -> (left: []Lab_Maker) {
	rest := make([dynamic]Lab_Maker)
	for m in makers {
		fn, ok := lab_maker_entry(m, m.symbol)
		if !ok {
			append(&rest, m)
			continue
		}
		append(out, fn)
		if m.alias != "" {
			again, _ := lab_maker_entry(m, m.alias)
			append(out, again)
		}
	}
	for w in walks do append(out, lab_walk_entry(w))
	for u in updates {
		// The base and what's replaced, then which fields and the drop.
		b := lab_entry_begin(u.symbol, u.count + 1)
		args := make([dynamic]int, context.temp_allocator)
		for i in 0 ..= u.count do append(&args, i)
		append(&args, lab_mem_op(&b, "const", "i64", value = transmute(i64)u.plan))
		append(&args, lab_entry_symbol(&b, u.drop))
		helper := aprintf("fn_0_%s%d", u.guarded ? "guarded" : "with", u.count)
		append(out, lab_entry_end(&b, lab_entry_call(&b, helper, args[:])))
	}
	for e in counts do append(out, lab_count_entry(e))
	for s in stores {
		b := lab_entry_begin(s.symbol, 3)
		offset := lab_mem_const(&b, s.offset)
		append(&b.texts, s.location)
		at := lab_mem_op(&b, "text", "i64", len(b.texts) - 1)
		append(out, lab_entry_end(&b, lab_entry_call(&b, s.subtract ? "lab_store_sub" : "lab_store_add", {0, 1, 2, offset, at})))
	}
	for name in indices {
		b := lab_entry_begin(name, 3)
		places := lab_entry_symbol(&b, "fn_0_lab_places")
		append(out, lab_entry_end(&b, lab_entry_call(&b, "fn_0_list_index", {0, 1, 2, places})))
	}
	return rest[:]
}

