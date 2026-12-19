package sloppy

import "core:strconv"
import "core:strings"

// More of what bodies call, as IR: closures they make, calls that run as they end, and questions of what an interface's value is.

// clone_N: a record or a union that's changed before anyone else sees it.
lab_con_clone :: proc(g: ^Gen, ct: ^C_Type) -> ^Lab_Function {
	shape, known := lab_con_shape_of(g, ct)
	if !known || !lab_con_wanted(g) do return nil
	c: Lab_Con
	if !lab_con_begin(&c, g, aprintf("clone_%d", ct.id), {ct}, ct) do return nil
	self := c.params[0].words[0]
	c.fn.params[self], c.fn.code[self].kind = .Obj, .Obj
	made := lab_con_object(&c, ct, shape)
	if !c.ok do return nil
	// Past the header, as another thread can be changing the count of what's shared.
	size := int(c.fn.code[c.fn.calls[0].args[0]].value)
	for at := shape.header; at < size; at += 8 {
		lab_mem_op(&c.b, .Write, .Void, made, lab_mem_op(&c.b, .Read, .I64, self, value = i64(at), width = 8), i64(at), 8)
	}
	c.action = .Keep
	if shape.kind == .Union {
		at, ok := lab_con_arms_at(g, shape)
		if !ok do return nil
		lab_mem_arms(&c.b, made, shape.header, at, 4, shape.arms, "", false)
	} else {
		offsets := make([]int, len(shape.slots), context.temp_allocator)
		if _, _, ok := lab_mem_fields(g, shape.slots, shape.header, offsets); !ok do return nil
		for slot, i in shape.slots do lab_mem_slot(&c.b, made, offsets[i], slot, "")
	}
	lab_mem_op(&c.b, .Return, a = made)
	return lab_con_end(&c)
}

// A closure with what it captures. See lab_closure_bridge.
lab_con_closure :: proc(g: ^Gen, call: ^Lab_Call, closure: Lab_Closure) -> ^Lab_Function {
	n := closure.options != nil ? len(closure.options) : len(call.params)
	if closure.signature != nil || closure.entry == "" || closure.drop == "" || n > len(closure.slots) do return nil
	c: Lab_Con
	if !lab_con_adapter(&c, g, call) do return nil
	offsets := make([]int, n, context.temp_allocator)
	at := 24
	for i in 0 ..< n {
		size, align := int(closure.slots[i]), int(closure.slots[i])
		if t := closure.options != nil ? closure.options[i] : nil; t != nil {
			layout, ok := lab_mem_layout(g, lab_box_ctype(t))
			if !ok do return nil
			size, align = layout.size, layout.align
		} else if size != 8 && size != 1 && size != 2 && size != 4 || size != 1 && call.params[i] == .Bool do return nil
		at = lab_mem_round(at, align)
		offsets[i] = at
		at += size
	}
	made := lab_con_words(&c, "sl_alloc", {lab_mem_const(&c.b, lab_mem_round(at, 8)), lab_entry_symbol(&c.b, closure.drop == "NULL" ? "" : closure.drop)}, .Obj)
	lab_mem_op(&c.b, .Write, .Void, made, lab_entry_symbol(&c.b, closure.entry), 16, 8)
	bit := n
	for i in 0 ..< n {
		t := closure.options != nil ? closure.options[i] : nil
		if t == nil {
			lab_mem_op(&c.b, .Write, .Void, made, i, i64(offsets[i]), int(closure.slots[i]))
			continue
		}
		if rep, _ := lab_con_kept_rep(g, t); rep == .Pair {
			lab_con_put(&c, made, offsets[i], t, i, bit)
			bit += 1
		} else do lab_con_put(&c, made, offsets[i], t, i)
		if !c.ok do return nil
	}
	lab_mem_op(&c.b, .Return, a = made)
	return lab_con_end(&c)
}

// What a body leaves to its end, which a panic that's being passed on doesn't stop.
lab_con_deferred :: proc(g: ^Gen, call: ^Lab_Call, symbol: string) -> ^Lab_Function {
	if !lab_con_wanted(g) || g.lab_ref_runtime != .Shared || len(call.params) > 6 || call.result != .Void do return nil
	c := Lab_Con{g = g, into = -1}
	c.ok = true
	c.fn.name = call.symbol
	args := make([]int, len(call.params), context.temp_allocator)
	for p, i in call.params {
		kind: Lab_Kind
		#partial switch p {
		case .Obj, .Str: kind = .Obj
		case .Bool, .I64: kind = .I64
		case: return nil
		}
		append(&c.fn.params, kind)
		args[i] = lab_mem_op(&c.b, .Arg, kind, i)
	}
	// A byte, and the panic's message.
	was, message: int
	if g.tasks {
		append(&c.fn.calls, Lab_Call{symbol = "sl_defer_begin", result = .Optional})
		was = lab_mem_op(&c.b, .Call, .I64, len(c.fn.calls) - 1)
		message = lab_mem_op(&c.b, .Payload, .I64, was)
	}
	lab_con_words(&c, symbol, args)
	if g.tasks do lab_con_words(&c, "sl_defer_end", {was, message})
	lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
	return lab_con_end(&c)
}

// Whether an interface's value is one of another's too. See lab_dispatch_bridge.
lab_con_ask :: proc(g: ^Gen, call: ^Lab_Call, site: Lab_Dispatch) -> ^Lab_Function {
	from, to := lab_result_box(site.iface), lab_result_box(site.ask.target)
	c: Lab_Con
	if len(call.params) != 1 || call.params[0] != .Obj || call.result != .Obj || !lab_con_adapter(&c, g, call) do return nil
	r := lab_con_zeros(&c, to)
	if !c.ok || r.count != 2 do return nil
	for part in site.ask.cases {
		t, at, other := site.iface, 16, -1
		if part.member >= 0 {
			u, known := g.lab_mem_unions[from]
			layout, ok := lab_mem_layout(g, from)
			members := lab_result_members(site.iface)
			if !known || !ok || part.member >= len(members) do return nil
			t = members[part.member]
			at += layout.payload
			other = lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, lab_mem_op(&c.b, .Read, .I64, 0, value = 16, width = u.tag), part.member))
		}
		ct := lab_box_ctype(t)
		v := lab_con_load(&c, 0, at, ct)
		if !c.ok do return nil
		if part.lookup {
			if v.count != 2 do return nil
			table := part.name == "" ? v.words[1] : lab_con_words(&c, part.name, {v.words[1]}, .I64)
			none := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, table, 0))
			lab_mem_op(&c.b, .Write, .Void, r.room, v.words[0], 0, 8)
			lab_mem_op(&c.b, .Write, .Void, r.room, table, 8, 8)
			lab_entry_call(&c.b, "lab_retain", {v.words[0]}, .Void)
			lab_mem_land(&c.b, none)
		} else {
			if !ct.heap do lab_con_count(&c, v, true)
			// With no name it's that interface already.
			out, ok := v, ct == to
			if part.name != "" do out, ok = lab_con_call(&c, part.name, {v}, to)
			if !ok do return nil
			lab_con_store(&c, r.room, 0, out)
			if ct.heap do lab_con_count(&c, out, true)
		}
		if other >= 0 do lab_mem_land(&c.b, other)
	}
	out := lab_con_settle(&c, r)
	some := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, out.words[1], 0))
	lab_con_zero(&c)
	lab_mem_land(&c.b, some)
	box := make([dynamic]int, context.temp_allocator)
	lab_con_to_ir(&c, out, .Held, &box)
	lab_mem_op(&c.b, .Return, a = box[0])
	return lab_con_end(&c)
}

// One byte of some, or a panic that says which it was.
lab_con_byte_at :: proc(g: ^Gen, call: ^Lab_Call, at: string) -> ^Lab_Function {
	c: Lab_Con
	if len(call.params) != 2 || !lab_con_adapter(&c, g, call) || c.fn.params[0] != .Obj do return nil
	length := lab_mem_op(&c.b, .Read, .I64, 0, value = 16, width = 8)
	outside := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Ult, .Bool, 1, length))
	bytes := lab_mem_op(&c.b, .Read, .Obj, 0, value = 24, width = 8)
	lab_mem_op(&c.b, .Return, a = lab_mem_op(&c.b, .Read, .I64, lab_mem_op(&c.b, .Offset, .Obj, bytes, 1, 1), width = 1))
	lab_mem_land(&c.b, outside)
	lab_con_words(&c, "sl_bytes_index_unfit", {lab_con_location(&c, at), 1, length})
	// Without tasks no soft panic hook is ever set, so the failed check never returns. Saying so lets a loop that reads bytes keep no call
	// on any path that goes round again, so the length and the data can be read once before it.
	if !g.tasks do lab_mem_op(&c.b, .Trap)
	lab_con_zero(&c)
	return lab_con_end(&c)
}

// After the call that says a check failed, where stock's C has `__builtin_unreachable()`: without tasks no soft panic hook is ever set, so the
// call never returns. In a release build saying so lets a loop that checks keep no call on any path that goes round again, so what the check
// reads can be read once before the loop, and the loop can be vectorized. A debug build is left as it was.
lab_con_never_back :: proc(b: ^Lab_Mem_Builder) {
	if !b.g.tasks && ir_only_release do lab_mem_op(b, .Trap)
}

// A float worked out from others that were written out, as C has it: `((double)1.0) / ((double)3.0)`.
lab_float_worth :: proc(text: string) -> (value: f64, ok: bool) {
	Reader :: struct {text: string, at: int, bad: bool}
	skip :: proc(r: ^Reader) {for r.at < len(r.text) && r.text[r.at] == ' ' do r.at += 1}
	take :: proc(r: ^Reader, what: string) -> bool {
		skip(r)
		if !strings.has_prefix(r.text[r.at:], what) do return false
		r.at += len(what)
		return true
	}
	part :: proc(r: ^Reader) -> f64 {
		if take(r, "(double)") do return part(r)
		if take(r, "(") {
			v := sum(r)
			if !take(r, ")") do r.bad = true
			return v
		}
		if take(r, "-") {
			from := r.at
			v := part(r)
			// A whole zero has no sign in C.
			whole := from < len(r.text) && r.text[from] >= '0' && r.text[from] <= '9' && strings.index_any(r.text[from:r.at], ".eE") < 0
			return whole && v == 0 ? 0 : -v
		}
		skip(r)
		from := r.at
		for r.at < len(r.text) {
			ch := r.text[r.at]
			if ch >= '0' && ch <= '9' || ch == '.' || ch == 'e' || ch == 'E' || (ch == '-' || ch == '+') && r.at > from && (r.text[r.at-1] == 'e' || r.text[r.at-1] == 'E') do r.at += 1
			else do break
		}
		digits := r.text[from:r.at]
		v, fine := strconv.parse_f64(digits)
		if !fine || digits == "" || len(digits) > 1 && digits[0] == '0' && digits[1] != '.' && digits[1] != 'e' do r.bad = true
		return v
	}
	product :: proc(r: ^Reader) -> f64 {
		v := part(r)
		for !r.bad {
			if take(r, "*") do v *= part(r)
			else if take(r, "/") do v /= part(r)
			else do break
		}
		return v
	}
	sum :: proc(r: ^Reader) -> f64 {
		v := product(r)
		for !r.bad {
			if take(r, "+") do v += product(r)
			else if take(r, "-") do v -= product(r)
			else do break
		}
		return v
	}
	r := Reader{text = text}
	value = sum(&r)
	skip(&r)
	fine := !r.bad && r.at == len(text)
	if value == value do return value, fine
	// What C folds one to is positive, which the machine's own isn't.
	return transmute(f64)u64(0x7ff8000000000000), fine && strings.index_byte(text, '-') < 0
}
