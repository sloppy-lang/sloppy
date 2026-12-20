#+build linux
package sloppy

import "core:mem"
import "core:strings"

// The tree backend_lab_cc.odin makes, as IR for whichever backend writes the rest: see lab.h for what each operation does. A value is a
// word, extended to 64 bits as its type says; a float is its bits, and a struct is its address. A local whose address nothing takes is in
// a slot, and any other has room in the frame. What isn't code, texts and data, goes in an object of its own.

CC_Reloc :: struct {
	at: int,
	kind: enum u8 {Name, Text, Data, Constant}, // the last three are in this object
	name: string,
	add: int,
	weak: bool,
}
CC_Object :: struct {
	tag: string, // tells what's only in this object from the same in others
	fns: [dynamic]Lab_ABI_Fn,
	ro: [dynamic]u8,
	data: [3]CC_Data, // the second is constant once its addresses are in, and each thread has the third
	starts: [dynamic]string, // functions to run before `main`
	symbols: [dynamic]CC_Symbol,
	strings_at: map[string]int,
	inlined: [dynamic]^CC_Sym, // compiled for the unit being read
}
CC_Data :: struct {
	bytes: [dynamic]u8,
	relocs: [dynamic]CC_Reloc,
}
CC_Symbol :: struct {
	name: string,
	at, size: int,
	data: int, // 0 is texts, and then which of the data
}

CC_Code :: struct {
	c: ^CC,
	code: [dynamic]Lab_ABI_Inst,
	labels: [dynamic]int,
	jumps: [dynamic][2]int,
	names: map[string]int,
	locals: [dynamic]^CC_Sym,
	addressed: map[^CC_Sym]bool,
	sret: int, // where a big result goes
	breaks, continues: [dynamic]int,
}

// --- instructions ---

cc_op :: proc(g: ^CC_Code, op: Lab_ABI_Opcode, a := 0, b := 0, value := i64(0), width := 0, kind := Lab_ABI_Kind.I64) -> int {
	id := len(g.code)
	if id >= 32000 {
		cc_fail(g.c, "a function this long")
		return 0
	}
	ins := Lab_ABI_Inst{op = op, kind = kind, a = u16(a), b = u16(b), value = value}
	ins.few[0] = u16(width)
	append(&g.code, ins)
	return id
}
cc_do :: proc(g: ^CC_Code, op: Lab_ABI_Opcode, a := 0, b := 0, value := i64(0), width := 0) {cc_op(g, op, a, b, value, width, .Void)}
cc_word :: proc(g: ^CC_Code, v: i64) -> int {return cc_op(g, .Const, value = v)}

cc_label :: proc(g: ^CC_Code) -> int {
	append(&g.labels, -1)
	return len(g.labels) - 1
}
cc_here :: proc(g: ^CC_Code, l: int) {g.labels[l] = len(g.code)}
cc_jump :: proc(g: ^CC_Code, l: int, op := Lab_ABI_Opcode.Jump, a := 0) {
	append(&g.jumps, [2]int{len(g.code), l})
	cc_do(g, op, a)
}

// What's in a word after work in 64 bits, or from a call, as a value of its type.
cc_extend :: proc(g: ^CC_Code, t: ^CC_Type, v: int) -> int {
	#partial switch t.kind {
	case .Bool, .U8: return cc_op(g, .Extend, v, width = 1)
	case .I8: return cc_op(g, .Extend, v, value = 1, width = 1)
	case .U16: return cc_op(g, .Extend, v, width = 2)
	case .I16: return cc_op(g, .Extend, v, value = 1, width = 2)
	case .I32: return cc_op(g, .Extend, v, value = 1, width = 4)
	case .U32, .F32: return cc_op(g, .Extend, v, width = 4)
	}
	return v
}

// Whether a value of it is a word.
cc_is_word :: proc(t: ^CC_Type) -> bool {return cc_is_int(t) || cc_is_float(t) || t.kind == .Ptr}

cc_load :: proc(g: ^CC_Code, t: ^CC_Type, base, at: int) -> int {
	if !cc_is_word(t) {
		cc_fail(g.c, "a load")
		return 0
	}
	id := cc_op(g, .Read, base, value = i64(at), width = t.size)
	if id < len(g.code) {
		if t.kind == .I8 || t.kind == .I16 || t.kind == .I32 do g.code[id].few[1] = 1
		if t.atomic do g.code[id].few[2] = 1
	}
	return id
}
cc_store :: proc(g: ^CC_Code, t: ^CC_Type, base, at, v: int) {
	if !cc_is_word(t) || t.atomic do cc_fail(g.c, "a store")
	else do cc_do(g, .Write, base, v, i64(at), t.size)
}

cc_slot :: proc(g: ^CC_Code) -> int {return cc_op(g, .Slot, cc_word(g, 0), kind = .Slot)}

// --- addresses ---

// A name for something in this object, which no other has.
cc_own_name :: proc(c: ^CC, which, at: int) -> string {
	name := strings.concatenate({which == 0 ? "lab_text" : which == 1 ? "lab_data" : which == 2 ? "lab_held" : "lab_thread", c.obj.tag, "_", cc_place('p', at)[1:]})
	append(&c.obj.symbols, CC_Symbol{name, at, 0, which})
	return name
}
cc_inline_name :: proc(c: ^CC, s: ^CC_Sym) -> string {return strings.concatenate({s.name, ".in", c.obj.tag})}

cc_symbol :: proc(g: ^CC_Code, s: ^CC_Sym) -> int {
	id := cc_op(g, .Symbol, value = s.thread ? 2 : s.weak ? 1 : 0)
	name := s.link
	if s.kind == .Func && s.body != nil do name = cc_inline_name(g.c, s)
	else if s.held != 0 do name = cc_own_name(g.c, s.held, s.code)
	if id < len(g.code) do g.code[id].text[0] = strings.clone_to_cstring(name)
	return id
}

cc_text :: proc(g: ^CC_Code, text: string) -> int {
	if strings.index_byte(text, 0) >= 0 {
		id := cc_op(g, .Symbol)
		if g.c.bad == "" do g.code[id].text[0] = strings.clone_to_cstring(cc_own_name(g.c, 0, cc_text_at(g.c, text)))
		return id
	}
	id := cc_op(g, .Text)
	if g.c.bad == "" do g.code[id].text[0] = strings.clone_to_cstring(text)
	return id
}
cc_text_at :: proc(c: ^CC, text: string) -> int {
	at, known := c.obj.strings_at[text]
	if !known {
		at = len(c.obj.ro)
		append(&c.obj.ro, ..transmute([]u8)text)
		append(&c.obj.ro, 0)
		c.obj.strings_at[text] = at
	}
	return at
}

cc_bound :: proc(g: ^CC_Code, s: ^CC_Sym) -> int {
	if s.off == 0 do cc_fail(g.c, "a local from somewhere else")
	return s.off - 1
}

// Where something is: an address, and how far after it.
cc_place_at :: proc(g: ^CC_Code, n: ^CC_Node) -> (base, at: int) {
	if g.c.bad != "" do return
	#partial switch n.op {
	case .Var:
		if n.sym.local {
			if n.sym.where_ != .Room do cc_fail(g.c, "the address of a word")
			return cc_bound(g, n.sym), 0
		}
		return cc_symbol(g, n.sym), 0
	case .Deref: return cc_value_of(g, n.a), 0
	case .Member:
		base, at = cc_place_at(g, n.a)
		return base, at + int(n.value)
	case .Str: return cc_text(g, n.text), 0
	}
	if cc_is_big(n.type) || n.op == .Init do return cc_value_of(g, n), 0 // a struct's value is an address
	cc_fail(g.c, "an address of this")
	return
}
cc_address :: proc(g: ^CC_Code, n: ^CC_Node) -> int {
	base, at := cc_place_at(g, n)
	return at == 0 ? base : cc_op(g, .At, base, value = i64(at))
}

cc_call_named :: proc(g: ^CC_Code, name: string, args: ..int) -> int {
	sig := new(Lab_ABI_Sig)
	sig.name, sig.result, sig.count = strings.clone_to_cstring(name), .I64, u8(len(args))
	id := cc_op(g, .Call)
	if g.c.bad != "" do return 0
	for a, i in args do sig.params[i], g.code[id].few[i] = .I64, u16(a)
	g.code[id].callee = sig
	return id
}

cc_copy :: proc(g: ^CC_Code, to, to_at, from, from_at, size: int) {
	if size > 256 {
		cc_call_named(g, "memcpy", to_at == 0 ? to : cc_op(g, .At, to, value = i64(to_at)), from_at == 0 ? from : cc_op(g, .At, from, value = i64(from_at)), cc_word(g, i64(size)))
		return
	}
	at := 0
	for step in ([4]int{8, 4, 2, 1}) do for size - at >= step {
		cc_do(g, .Write, to, cc_op(g, .Read, from, value = i64(from_at + at), width = step), i64(to_at + at), step)
		at += step
	}
}

// A struct's words, as they're passed. It can end short of one.
cc_words :: proc(g: ^CC_Code, from, size: int) -> []int {
	out := make([]int, (size+7)/8)
	for &v, i in out {
		at, left, shift := i*8, min(size - i*8, 8), 0
		v = -1
		for step in ([4]int{8, 4, 2, 1}) do if left >= step {
			part := cc_op(g, .Read, from, value = i64(at), width = step)
			if v < 0 do v = part
			else do v = cc_op(g, .Or, v, cc_op(g, .Shl, part, cc_word(g, i64(shift))))
			at, left, shift = at+step, left-step, shift+8*step
		}
	}
	return out
}

// --- values ---

CC_FLOAT_OPS := #partial [CC_Op]i64{.Add = 0, .Sub = 1, .Mul = 2, .Div = 3, .Lt = 4, .Le = 5, .Eq = 6, .Ne = 7}

cc_compare :: proc(g: ^CC_Code, n: ^CC_Node) -> int {
	a := cc_value_of(g, n.a)
	b := cc_value_of(g, n.b)
	if cc_is_float(n.a.type) do return cc_op(g, .Float, a, b, CC_FLOAT_OPS[n.op], n.a.type.size)
	below := cc_is_unsigned(n.a.type)
	op: Lab_ABI_Opcode
	#partial switch n.op {
	case .Eq: op = .Eq
	case .Ne: op = .Ne
	case .Lt: op = below ? .Ult : .Lt
	case: op = below ? .Ule : .Le
	}
	return cc_op(g, op, a, b)
}

cc_branch :: proc(g: ^CC_Code, n: ^CC_Node, want: bool, to: int) {
	if g.c.bad != "" do return
	#partial switch n.op {
	case .Eq, .Ne, .Lt, .Le:
		cc_jump(g, to, want ? .When : .Unless, cc_compare(g, n))
		return
	case .Not:
		cc_branch(g, n.a, !want, to)
		return
	case .And_Also, .Or_Else:
		// Either all of them decide it, or the first that differs does.
		if (n.op == .And_Also) == want {
			past := cc_label(g)
			cc_branch(g, n.a, !want, past)
			cc_branch(g, n.b, want, to)
			cc_here(g, past)
		} else {
			cc_branch(g, n.a, want, to)
			cc_branch(g, n.b, want, to)
		}
		return
	case .Cast:
		if cc_is_int(n.type) && n.type.size >= n.a.type.size && (cc_is_int(n.a.type) || n.a.type.kind == .Ptr) {
			cc_branch(g, n.a, want, to)
			return
		}
	case .Int:
		if (n.value != 0) == want do cc_jump(g, to)
		return
	}
	cc_jump(g, to, want ? .When : .Unless, cc_truth(g, n.type, cc_value_of(g, n)))
}

// A float isn't zero, which a NaN isn't either. Any other word is as true as it is.
cc_truth :: proc(g: ^CC_Code, t: ^CC_Type, v: int) -> int {
	if !cc_is_float(t) do return v
	return cc_op(g, .Float, v, cc_word(g, 0), CC_FLOAT_OPS[.Ne], t.size)
}

cc_convert :: proc(g: ^CC_Code, from, to: ^CC_Type, v: int) -> int {
	if to.kind == .Void do return v
	change :: proc(g: ^CC_Code, v, how, from, to: int) -> int {
		id := cc_op(g, .Convert, v, value = i64(how), width = from)
		if id < len(g.code) do g.code[id].few[1] = u16(to)
		return id
	}
	if cc_is_float(from) {
		switch {
		case to.kind == .Bool: return cc_truth(g, from, v)
		case cc_is_float(to): return to.kind == from.kind ? v : change(g, v, 2, from.size, to.size)
		case to.kind == .U64:
			// As much over 2^63 goes in apart.
			x := from.kind == .F32 ? change(g, v, 2, 4, 8) : v
			limit := cc_word(g, 0x43e0000000000000)
			out, big, done := cc_slot(g), cc_label(g), cc_label(g)
			cc_jump(g, big, .Unless, cc_op(g, .Float, x, limit, CC_FLOAT_OPS[.Lt], 8))
			cc_do(g, .Store, out, change(g, x, 1, 8, 8))
			cc_jump(g, done)
			cc_here(g, big)
			less := change(g, cc_op(g, .Float, x, limit, CC_FLOAT_OPS[.Sub], 8), 1, 8, 8)
			cc_do(g, .Store, out, cc_op(g, .Xor, less, cc_word(g, min(i64))))
			cc_here(g, done)
			return cc_op(g, .Load, out)
		}
		// To 32 bits where clang does, as what doesn't fit comes out otherwise.
		return cc_extend(g, to, change(g, v, 1, from.size, to.size == 8 || to.kind == .U32 ? 8 : 4))
	}
	if cc_is_float(to) {
		if from.kind != .U64 do return change(g, v, 0, 8, to.size)
		out, big, done := cc_slot(g), cc_label(g), cc_label(g)
		cc_jump(g, big, .When, cc_op(g, .Lt, v, cc_word(g, 0)))
		cc_do(g, .Store, out, change(g, v, 0, 8, to.size))
		cc_jump(g, done)
		cc_here(g, big)
		one := cc_word(g, 1)
		half := cc_op(g, .Or, cc_op(g, .Shr, v, one), cc_op(g, .And, v, one)) // rounded to odd
		less := change(g, half, 0, 8, to.size)
		cc_do(g, .Store, out, cc_op(g, .Float, less, less, CC_FLOAT_OPS[.Add], to.size))
		cc_here(g, done)
		return cc_op(g, .Load, out)
	}
	if to.kind == .Bool do return from.kind == .Bool ? v : cc_op(g, .Ne, v, cc_word(g, 0))
	if to.size < 8 && !(to.size > from.size && cc_is_unsigned(from)) do return cc_extend(g, to, v)
	return v
}

cc_arithmetic :: proc(g: ^CC_Code, n: ^CC_Node) -> int {
	#partial switch n.op {
	case .Eq, .Ne, .Lt, .Le: return cc_compare(g, n)
	}
	t := n.type
	a := cc_value_of(g, n.a)
	if cc_is_float(n.a.type) {
		#partial switch n.op {
		case .Add, .Sub, .Mul, .Div: return cc_op(g, .Float, a, cc_value_of(g, n.b), CC_FLOAT_OPS[n.op], t.size)
		}
		cc_fail(g.c, "an operator")
		return 0
	}
	if (n.op == .Add || n.op == .Sub) && n.b.op == .Int && n.b.value > -1 << 31 && n.b.value < 1 << 31 {
		return cc_extend(g, t, cc_op(g, .At, a, value = n.op == .Add ? n.b.value : -n.b.value))
	}
	b := cc_value_of(g, n.b)
	below := cc_is_unsigned(t)
	#partial switch n.op {
	case .Add: return cc_extend(g, t, cc_op(g, .Offset, a, b, 1))
	case .Sub: return cc_extend(g, t, cc_op(g, .Offset, a, b, -1))
	case .Mul: return cc_extend(g, t, cc_op(g, .Wmul, a, b))
	case .Div: return cc_extend(g, t, cc_op(g, below ? .Udiv : .Div, a, b))
	case .Shl: return cc_extend(g, t, cc_op(g, .Shl, a, b))
	// These leave a word extended as they found it.
	case .Mod: return cc_op(g, below ? .Urem : .Rem, a, b)
	case .And: return cc_op(g, .And, a, b)
	case .Or: return cc_op(g, .Or, a, b)
	case .Xor: return cc_op(g, .Xor, a, b)
	case .Shr: return cc_op(g, below ? .Shr : .Sar, a, b)
	}
	cc_fail(g.c, "an operator")
	return 0
}

// The sum, difference or product through the pointer, and whether it didn't fit.
cc_overflow :: proc(g: ^CC_Code, n: ^CC_Node) -> int {
	t := n.c.type.base
	a := cc_value_of(g, n.a)
	b := cc_value_of(g, n.b)
	p := cc_value_of(g, n.c)
	all: int
	#partial switch n.op {
	case .Add_Fails: all = cc_op(g, .Offset, a, b, 1)
	case .Sub_Fails: all = cc_op(g, .Offset, a, b, -1)
	case: all = cc_op(g, .Wmul, a, b)
	}
	cc_store(g, t, p, 0, all)
	// 64 bits hold any of the narrower ones in full.
	if t.size < 8 do return cc_op(g, .Ne, cc_extend(g, t, all), all)
	if cc_is_unsigned(t) {
		#partial switch n.op {
		case .Add_Fails: return cc_op(g, .Ult, all, a)
		case .Sub_Fails: return cc_op(g, .Ult, a, b)
		}
		out, done := cc_slot(g), cc_label(g)
		cc_jump(g, done, .Unless, a)
		cc_do(g, .Store, out, cc_op(g, .Ne, cc_op(g, .Udiv, all, a), b))
		cc_here(g, done)
		return cc_op(g, .Load, out)
	}
	out, fails, done := cc_slot(g), cc_label(g), cc_label(g)
	append(&g.jumps, [2]int{len(g.code), fails})
	cc_op(g, n.op == .Add_Fails ? .Add : n.op == .Sub_Fails ? .Sub : .Mul, a, b)
	cc_jump(g, done)
	cc_here(g, fails)
	cc_do(g, .Store, out, cc_word(g, 1))
	cc_here(g, done)
	return cc_op(g, .Load, out)
}

cc_value_of :: proc(g: ^CC_Code, n: ^CC_Node) -> int {
	if g.c.bad != "" do return 0
	switch n.op {
	case .Int: return cc_word(g, n.value)
	case .Float: return cc_word(g, n.type.kind == .F32 ? i64(transmute(u32)f32(n.float)) : transmute(i64)n.float)
	case .Var, .Member, .Deref:
		if n.type.kind == .Array || n.type.kind == .Func || cc_is_big(n.type) do return cc_address(g, n)
		if n.op == .Var && n.sym.local && n.sym.where_ != .Room {
			id := cc_bound(g, n.sym)
			return n.sym.where_ == .Value ? id : cc_op(g, .Load, id)
		}
		base, at := cc_place_at(g, n)
		return cc_load(g, n.type, base, at)
	case .Str: return cc_address(g, n)
	case .Addr: return cc_address(g, n.a)
	case .Neg:
		v := cc_value_of(g, n.a)
		if cc_is_float(n.type) do return cc_op(g, .Xor, v, cc_word(g, n.type.kind == .F64 ? min(i64) : 1 << 31))
		return cc_extend(g, n.type, cc_op(g, .Offset, cc_word(g, 0), v, -1))
	case .Inv: return cc_extend(g, n.type, cc_op(g, .Xor, cc_value_of(g, n.a), cc_word(g, -1)))
	case .Not: return cc_op(g, .Eq, cc_truth(g, n.a.type, cc_value_of(g, n.a)), cc_word(g, 0))
	case .Cast: return cc_convert(g, n.a.type, n.type, cc_value_of(g, n.a))
	case .Add, .Sub, .Mul, .Div, .Mod, .And, .Or, .Xor, .Shl, .Shr, .Eq, .Ne, .Lt, .Le: return cc_arithmetic(g, n)
	case .And_Also, .Or_Else:
		out, no := cc_slot(g), cc_label(g)
		cc_branch(g, n, false, no)
		cc_do(g, .Store, out, cc_word(g, 1))
		cc_here(g, no)
		return cc_op(g, .Load, out)
	case .Cond:
		none := n.type.kind == .Void
		out := none ? 0 : cc_slot(g)
		no, done := cc_label(g), cc_label(g)
		cc_branch(g, n.a, false, no)
		b := cc_value_of(g, n.b)
		if !none do cc_do(g, .Store, out, b)
		cc_jump(g, done)
		cc_here(g, no)
		other := cc_value_of(g, n.c)
		if !none do cc_do(g, .Store, out, other)
		cc_here(g, done)
		return none ? 0 : cc_op(g, .Load, out)
	case .Comma:
		cc_value_of(g, n.a)
		return cc_value_of(g, n.b)
	case .Assign:
		v := cc_value_of(g, n.b)
		cc_put_in(g, n.a, v)
		return v
	case .Update, .Post:
		if n.b != nil do cc_value_of(g, n.b)
		// The place is worked out once, and the old value kept.
		slot := n.a.op == .Var && n.a.sym.local && n.a.sym.where_ == .Slot
		base, at, old: int
		if slot do old = cc_value_of(g, n.a)
		else {
			base, at = cc_place_at(g, n.a)
			old = cc_load(g, n.type, base, at)
		}
		n.c.sym.where_, n.c.sym.off = .Value, old + 1
		v := cc_value_of(g, n.d)
		if slot do cc_do(g, .Store, cc_bound(g, n.a.sym), v)
		else do cc_store(g, n.type, base, at, v)
		return n.op == .Post ? old : v
	case .Call: return cc_call_of(g, n)
	case .Statements: return cc_run(g, n.a)
	case .Clear:
		cc_zero(g, n.a)
		return 0
	case .Init:
		for x in n.list do cc_value_of(g, x)
		if cc_is_big(n.type) || n.type.kind == .Array do return cc_address(g, n.a)
		return cc_value_of(g, n.a)
	case .Add_Fails, .Sub_Fails, .Mul_Fails: return cc_overflow(g, n)
	case .Finite:
		exponent := cc_op(g, .And, cc_op(g, .Shr, cc_value_of(g, n.a), cc_word(g, 52)), cc_word(g, 0x7ff))
		return cc_op(g, .Ne, exponent, cc_word(g, 0x7ff))
	case .Swap, .Swap_Add:
		p := cc_value_of(g, n.a)
		v := cc_value_of(g, n.b)
		return cc_extend(g, n.type, cc_op(g, .Swap, p, v, n.op == .Swap_Add ? 1 : 0, n.type.size))
	case .Cas:
		t := n.a.type.base
		p := cc_value_of(g, n.a)
		at := cc_value_of(g, n.b)
		v := cc_value_of(g, n.c)
		expected := cc_op(g, .Read, at, width = t.size)
		was := cc_op(g, .Cas, p, v, width = t.size)
		if g.c.bad != "" do return 0
		g.code[was].few[1] = u16(expected)
		same, done := cc_op(g, .Eq, was, expected), cc_label(g)
		cc_jump(g, done, .When, same)
		cc_do(g, .Write, at, was, 0, t.size)
		cc_here(g, done)
		return same
	case .Trap:
		cc_do(g, .Trap)
		return 0
	case .Block, .Expr, .If, .While, .Do, .For, .Switch, .Case, .Default, .Break, .Continue, .Return, .Goto, .Label: return cc_run(g, n)
	}
	return 0
}

// A value, or the struct it's the address of, in a place, whose address is worked out after it as clang does.
cc_put_in :: proc(g: ^CC_Code, to: ^CC_Node, v: int) {
	if to.op == .Var && to.sym.local && to.sym.where_ == .Slot {
		cc_do(g, .Store, cc_bound(g, to.sym), v)
		return
	}
	base, at := cc_place_at(g, to)
	if cc_is_big(to.type) do cc_copy(g, base, at, v, 0, to.type.size)
	else do cc_store(g, to.type, base, at, v)
}

cc_zero :: proc(g: ^CC_Code, v: ^CC_Node) {
	size := cc_size(g.c, v.type)
	zero := cc_word(g, 0)
	if v.op == .Var && v.sym.local && v.sym.where_ == .Slot {
		cc_do(g, .Store, cc_bound(g, v.sym), zero)
		return
	}
	base, at := cc_place_at(g, v)
	if size > 256 {
		cc_call_named(g, "memset", at == 0 ? base : cc_op(g, .At, base, value = i64(at)), zero, cc_word(g, i64(size)))
		return
	}
	done := 0
	for step in ([4]int{8, 4, 2, 1}) do for size - done >= step {
		cc_do(g, .Write, base, zero, i64(at + done), step)
		done += step
	}
}

// --- calls ---

// Which registers each eight bytes go in, or memory.
cc_class :: proc(t: ^CC_Type) -> (sse: [2]bool, words: int, memory: bool) {
	if cc_is_float(t) do return {true, false}, 1, false
	if !cc_is_big(t) do return {}, 1, false
	if t.size > 16 do return {}, 0, true
	if t.size == 0 do return {}, 0, false
	sse = {true, true}
	cc_class_of(t, 0, &sse)
	return sse, (t.size+7)/8, false
}
cc_class_of :: proc(t: ^CC_Type, at: int, sse: ^[2]bool) {
	#partial switch t.kind {
	case .Struct, .Union: for f in t.fields do cc_class_of(f.type, at + f.offset, sse)
	case .Array: for i in 0 ..< t.count do cc_class_of(t.base, at + i*t.base.size, sse)
	case .F32, .F64:
	case: sse[min(at/8, 1)] = false
	}
}

cc_result_kind :: proc(t: ^CC_Type) -> Lab_ABI_Kind {
	if t.kind == .Void || cc_is_big(t) && t.size == 0 do return .Void
	sse, words, memory := cc_class(t)
	switch {
	case memory: return .I64 // the address it was given
	case words == 1: return sse[0] ? .F64 : .I64
	case sse[0]: return sse[1] ? .F64_F64 : .F64_I64
	}
	return sse[1] ? .Pair_F64 : .Optional
}

// How a signature says the words of each argument in turn travel.
CC_Passing :: struct {ints, floats: int}
cc_pass :: proc(c: ^CC, p: ^CC_Passing, t: ^CC_Type, kinds: ^[dynamic]Lab_ABI_Kind) -> (words: int) {
	sse, n, memory := cc_class(t)
	want := CC_Passing{}
	for w in 0 ..< n do if sse[w] do want.floats += 1
	else do want.ints += 1
	if memory || p.ints + want.ints > 6 || p.floats + want.floats > 8 {
		if t.align > 8 do cc_fail(c, "an argument's alignment")
		words = (max(t.size, 8)+7)/8
		for _ in 0 ..< words do append(kinds, Lab_ABI_Kind.Stack)
		return
	}
	for w in 0 ..< n do append(kinds, sse[w] ? Lab_ABI_Kind.F64 : .I64)
	p.ints += want.ints
	p.floats += want.floats
	return n
}

cc_call_of :: proc(g: ^CC_Code, n: ^CC_Node) -> int {
	c := g.c
	args := make([dynamic]int)
	kinds := make([dynamic]Lab_ABI_Kind)
	passing: CC_Passing
	result := 0
	_, result_words, result_memory := cc_class(n.type)
	big := n.type.kind != .Void && cc_is_big(n.type)
	if big {
		result = cc_op(g, .Room, value = i64((max(n.type.size, 8)+7) &~ 7), kind = .Obj)
		if result_memory {
			append(&args, result)
			append(&kinds, Lab_ABI_Kind.I64)
			passing.ints = 1
		}
	}
	callee := n.sym == nil ? cc_value_of(g, n.a) : 0
	if n.sym != nil && n.sym.weak do callee = cc_symbol(g, n.sym)
	t := n.a.type
	if t.kind == .Ptr do t = t.base
	// How many of the signature's parameters come before a variadic one's `...`: those of the parameters it names.
	named := len(kinds)
	for a, i in n.list {
		v := cc_value_of(g, a)
		words := cc_pass(c, &passing, a.type, &kinds)
		if i < len(t.params) do named = len(kinds)
		if cc_is_big(a.type) do append(&args, ..cc_words(g, v, a.type.size))
		else do append(&args, v)
		if c.bad != "" do return 0
		if len(args) != len(kinds) {
			_ = words
			cc_fail(c, "an empty struct")
			return 0
		}
	}
	if len(args) > LAB_MAX_PARAMS {
		cc_fail(c, "this many arguments")
		return 0
	}
	sig := new(Lab_ABI_Sig)
	sig.result, sig.count = cc_result_kind(n.type), u8(len(args))
	copy(sig.params[:], kinds[:])
	through := n.sym == nil || n.sym.weak
	if !through do sig.name = strings.clone_to_cstring(n.sym.body != nil ? cc_inline_name(c, n.sym) : n.sym.link)
	id := cc_op(g, through ? .Call_Ptr : .Call, callee, value = t.variadic || t.unspecified ? 1 + i64(named) : 0, kind = sig.result == .Void ? .Void : .I64)
	if c.bad != "" do return 0
	call := &g.code[id]
	call.callee = sig
	if len(args) > len(call.few) do call.args = make([^]u16, len(args))
	for a, i in args {
		if len(args) > len(call.few) do call.args[i] = u16(a)
		else do call.few[i] = u16(a)
	}
	second := result_words == 2 ? cc_op(g, .Payload, id) : 0
	if n.type.kind == .Void do return 0
	if !big do return cc_extend(g, n.type, id)
	if !result_memory && result_words > 0 {
		cc_do(g, .Write, result, id, 0, 8)
		if result_words == 2 do cc_do(g, .Write, result, second, 8, 8)
	}
	return result
}

// --- statements ---

// Gives the value of a block's last expression, for a block that's one.
cc_run :: proc(g: ^CC_Code, n: ^CC_Node) -> (value: int) {
	if g.c.bad != "" || n == nil do return
	#partial switch n.op {
	case .Block: for x in n.list do value = cc_run(g, x)
	case .Expr: return cc_value_of(g, n.a)
	case .If:
		no := cc_label(g)
		cc_branch(g, n.a, false, no)
		cc_run(g, n.b)
		if n.c != nil {
			done := cc_label(g)
			cc_jump(g, done)
			cc_here(g, no)
			cc_run(g, n.c)
			cc_here(g, done)
		} else do cc_here(g, no)
		return 0
	case .While, .Do, .For:
		top, next, done := cc_label(g), cc_label(g), cc_label(g)
		if n.op == .For do cc_run(g, n.d)
		append(&g.breaks, done)
		append(&g.continues, next)
		cc_here(g, top)
		cc_do(g, .Loop)
		if n.op != .Do && n.a != nil do cc_branch(g, n.a, false, done)
		cc_run(g, n.b)
		cc_here(g, next)
		if n.op == .For && n.c != nil do cc_value_of(g, n.c)
		if n.op == .Do do cc_branch(g, n.a, false, done)
		cc_jump(g, top)
		cc_here(g, done)
		pop(&g.breaks)
		pop(&g.continues)
	case .Switch:
		v := cc_value_of(g, n.a)
		done := cc_label(g)
		other := done
		for x in n.list {
			x.label = cc_label(g)
			if x.op == .Default do other = x.label
			else do cc_jump(g, x.label, .When, cc_op(g, .Eq, v, cc_word(g, x.value)))
		}
		cc_jump(g, other)
		append(&g.breaks, done)
		cc_run(g, n.b)
		pop(&g.breaks)
		cc_here(g, done)
	case .Case, .Default: cc_here(g, n.label)
	case .Break, .Continue:
		stack := n.op == .Break ? g.breaks[:] : g.continues[:]
		if len(stack) == 0 do cc_fail(g.c, "a break")
		else do cc_jump(g, stack[len(stack)-1])
	case .Goto, .Label:
		l, known := g.names[n.text]
		if !known {
			l = cc_label(g)
			g.names[n.text] = l
		}
		if n.op == .Goto do cc_jump(g, l)
		else do cc_here(g, l)
	case .Return:
		v := n.a == nil ? 0 : cc_value_of(g, n.a)
		cc_return(g, v, n.a != nil)
	case: return cc_value_of(g, n)
	}
	return
}

cc_return :: proc(g: ^CC_Code, v: int, given: bool) {
	t := g.c.ret
	kind := cc_result_kind(t)
	_, words, memory := cc_class(t)
	switch {
	case kind == .Void: cc_do(g, .Return)
	case !given: // what a function that gives something and ends without it returns
		zero := cc_word(g, 0)
		if words == 2 do cc_do(g, .Pair, zero, zero)
		else do cc_do(g, .Return, memory ? g.sret : zero)
	case !cc_is_big(t): cc_do(g, .Return, v)
	case memory:
		cc_copy(g, g.sret, 0, v, 0, t.size)
		cc_do(g, .Return, g.sret)
	case:
		parts := cc_words(g, v, t.size)
		if g.c.bad != "" do return
		if words == 2 do cc_do(g, .Pair, parts[0], parts[1])
		else do cc_do(g, .Return, parts[0])
	}
}

// --- functions ---

// An inline function something calls is compiled first, into the same object.
cc_need :: proc(c: ^CC, s: ^CC_Sym) {
	if s.body == nil || c.bad != "" || s.state == .Done do return
	if s.state != .None {
		cc_fail(c, strings.concatenate({"the inline ", s.name}))
		return
	}
	s.state = .Busy
	cc_function(c, s, s.body, false)
	if c.bad != "" do s.state = .Refused
	else {
		s.state = .Done
		append(&c.obj.inlined, s)
	}
}

// Every local in a tree, and which of them something takes the address of.
cc_find_locals :: proc(g: ^CC_Code, n: ^CC_Node) {
	if n == nil do return
	#partial switch n.op {
	case .Var:
		if n.sym.local && n.sym.where_ == .None {
			n.sym.where_ = .Slot
			append(&g.locals, n.sym)
		}
		return
	case .Addr, .Member:
		at := n.a
		for at.op == .Member do at = at.a
		if at.op == .Var && at.sym.local do g.addressed[at.sym] = true
	case .Update, .Post: n.c.sym.where_ = .Value
	}
	cc_find_locals(g, n.a)
	cc_find_locals(g, n.b)
	cc_find_locals(g, n.c)
	cc_find_locals(g, n.d)
	for x in n.list do cc_find_locals(g, x)
}

cc_function :: proc(c: ^CC, s: ^CC_Sym, body: []CC_Token, global: bool) {
	toks, at, scopes, switches, ret := c.toks, c.i, c.scopes, c.switches, c.ret
	defer {
		c.toks, c.scopes, c.switches, c.ret = toks, scopes, switches, ret
		c.i = c.bad == "" ? at : len(toks)
	}
	c.toks, c.i, c.scopes, c.switches, c.ret = body, 0, nil, nil, s.type.base
	if s.type.variadic {
		cc_fail(c, "a variadic function")
		return
	}
	if s.saves && global {
		cc_fail(c, "a function that keeps its caller's registers")
		return
	}
	append(&c.scopes, make(map[string]^CC_Sym))
	for p in s.params do if p.name != "" do c.scopes[0][p.name] = p
	if cc_is_big(c.ret) do _ = cc_size(c, c.ret)
	for p in s.params {
		_ = cc_size(c, p.type)
		p.where_, p.off = .None, 0
	}
	block := cc_block(c)
	if c.bad != "" do return

	g := CC_Code{c = c}
	for p in s.params {
		p.where_ = .Slot
		append(&g.locals, p)
	}
	cc_find_locals(&g, block)
	sig := Lab_ABI_Sig{name = strings.clone_to_cstring(global ? s.link : cc_inline_name(c, s)), result = cc_result_kind(c.ret)}
	kinds := make([dynamic]Lab_ABI_Kind)
	passing: CC_Passing
	_, _, memory := cc_class(c.ret)
	if c.ret.kind != .Void && memory {
		append(&kinds, Lab_ABI_Kind.I64)
		passing.ints = 1
	}
	starts := make([]int, len(s.params))
	for p, i in s.params {
		starts[i] = len(kinds)
		cc_pass(c, &passing, p.type, &kinds)
	}
	if len(kinds) > LAB_MAX_PARAMS do cc_fail(c, "this many parameters")
	if c.bad != "" do return
	sig.count = u8(len(kinds))
	copy(sig.params[:], kinds[:])
	for k, i in kinds {
		id := cc_op(&g, .Arg, i, kind = .I64)
		_, _ = k, id
	}
	// Each local has its place from the start, whichever way the code goes.
	zero := cc_word(&g, 0)
	for local, i in g.locals {
		is_param := i < len(s.params)
		size := cc_size(c, local.type)
		if c.bad != "" do return
		if cc_is_word(local.type) && !g.addressed[local] {
			first := zero
			if is_param do first = cc_extend(&g, local.type, starts[i])
			local.where_, local.off = .Slot, cc_op(&g, .Slot, first, kind = .Slot) + 1
			continue
		}
		align := max(local.type.align, 1)
		room := (max(size, 8)+7) &~ 7
		if room > 1 << 19 do cc_fail(c, "a local this big")
		id := cc_op(&g, .Room, value = i64(align > 8 ? room + align : room), kind = .Obj)
		if align > 8 do id = cc_op(&g, .And, cc_op(&g, .At, id, value = i64(align - 1)), cc_word(&g, i64(-align)))
		local.where_, local.off = .Room, id + 1
		if is_param {
			if cc_is_word(local.type) do cc_store(&g, local.type, id, 0, starts[i])
			else do for w in 0 ..< (size+7)/8 do cc_do(&g, .Write, id, starts[i] + w, i64(8*w), 8)
		}
	}
	cc_run(&g, block)
	cc_return(&g, 0, false)
	for j in g.jumps {
		if g.labels[j[1]] < 0 do cc_fail(c, "a label nothing sets")
		else if j[0] < len(g.code) do g.code[j[0]].target = u16(g.labels[j[1]])
	}
	if c.bad != "" do return
	for &ins in g.code do if ins.callee != nil && ins.args == nil do ins.args = raw_data(ins.few[:])
	append(&c.obj.fns, Lab_ABI_Fn{sig = sig, code = g.code[:]})
}

// Data with the values it starts with, at the name that was just read.
cc_data :: proc(c: ^CC, s: ^CC_Sym, constant, global: bool) {
	v := cc_node(.Var, s.type)
	v.sym = s
	n := cc_node(.Init, s.type, v)
	if cc_take(c, "=") do cc_initial(c, v, n)
	if c.bad != "" do return
	size := cc_size(c, s.type)
	if size > 64 * 1024 do cc_fail(c, "a lot of data")
	if c.bad != "" do return
	which := s.thread ? 2 : constant ? 1 : 0
	d := &c.obj.data[which]
	align := size >= 16 ? 16 : max(s.type.align, 1)
	for len(d.bytes) % align != 0 do append(&d.bytes, 0)
	start := len(d.bytes)
	resize(&d.bytes, start + size)
	mem.zero_slice(d.bytes[start:])
	for x in n.list {
		if x.op == .Clear do continue
		if x.op != .Assign || x.a.type.kind == .Struct || x.a.type.kind == .Union {
			cc_fail(c, "data from something else")
			return
		}
		to, at, text := cc_static_place(x.a)
		if to != s || text != "" {
			cc_fail(c, "data's place")
			return
		}
		at += start
		if cc_is_float(x.a.type) {
			f, ok := cc_float_value(x.b)
			if !ok {
				cc_fail(c, "a float that's worked out")
				return
			}
			if x.a.type.kind == .F32 {
				small := f32(f)
				copy(d.bytes[at:], mem.ptr_to_bytes(&small))
			} else do copy(d.bytes[at:], mem.ptr_to_bytes(&f))
			continue
		}
		i, known := cc_value(x.b)
		if x.b.op == .Int do i, known = x.b.value, true // of a pointer too
		if known {
			copy(d.bytes[at:at + x.a.type.size], mem.ptr_to_bytes(&i))
			continue
		}
		base, add, said := cc_static_address(x.b)
		if x.a.type.size != 8 || base == nil && said == "" || base != nil && (base.local || base.thread) {
			cc_fail(c, "data that's worked out")
			return
		}
		switch {
		case base == nil: append(&d.relocs, CC_Reloc{at, .Text, "", cc_text_at(c, said[:len(said)-1]) + add, false})
		case base.held != 0: append(&d.relocs, CC_Reloc{at, base.held == 1 ? .Data : .Constant, "", base.code + add, false})
		case base.kind == .Func && base.body != nil: append(&d.relocs, CC_Reloc{at, .Name, cc_inline_name(c, base), add, false})
		case: append(&d.relocs, CC_Reloc{at, .Name, base.link, add, base.weak})
		}
	}
	if global do append(&c.obj.symbols, CC_Symbol{s.link, start, size, which+1})
	else do s.held, s.code = which+1, start
}

// A header's constant data, into this object.
cc_need_data :: proc(c: ^CC, s: ^CC_Sym) {
	if c.bad != "" || s.state == .Done do return
	toks, at, scopes, switches := c.toks, c.i, c.scopes, c.switches
	c.toks, c.i, c.scopes, c.switches = s.body, 0, nil, nil
	cc_data(c, s, true, false)
	c.toks, c.scopes, c.switches = toks, scopes, switches
	c.i = c.bad == "" ? at : len(toks)
	if c.bad != "" do return
	s.state = .Done
	append(&c.obj.inlined, s)
}

cc_float_value :: proc(n: ^CC_Node) -> (f: f64, ok: bool) {
	if cc_is_int(n.type) {
		i := cc_value(n) or_return
		return cc_is_unsigned(n.type) ? f64(u64(i)) : f64(i), true
	}
	#partial switch n.op {
	case .Float: f = n.float
	case .Neg: f = -(cc_float_value(n.a) or_return)
	case .Cast: f = cc_float_value(n.a) or_return
	case: return
	}
	return n.type.kind == .F32 ? f64(f32(f)) : f, true
}

// What's at a place, or an address, that's known before the program runs: in something, or in a text, which then has a byte more.
cc_static_place :: proc(n: ^CC_Node) -> (s: ^CC_Sym, at: int, text: string) {
	#partial switch n.op {
	case .Var: return n.sym, 0, ""
	case .Str: return nil, 0, strings.concatenate({n.text, "\x00"})
	case .Member:
		s, at, text = cc_static_place(n.a)
		at += int(n.value)
	case .Deref: return cc_static_address(n.a)
	}
	return
}
cc_static_address :: proc(n: ^CC_Node) -> (s: ^CC_Sym, at: int, text: string) {
	#partial switch n.op {
	case .Addr: return cc_static_place(n.a)
	case .Cast: if n.type.size == 8 && n.a.type.size == 8 do return cc_static_address(n.a)
	case .Add, .Sub:
		if by, ok := cc_value(n.b); ok {
			s, at, text = cc_static_address(n.a)
			at += n.op == .Add ? int(by) : -int(by)
		}
	}
	return
}

cc_alias :: proc(c: ^CC, name, target: string) {
	#reverse for fn in c.obj.fns do if string(fn.sig.name) == target {
		// No backend is asked for a second name, so it's there twice.
		same := fn
		same.sig.name = strings.clone_to_cstring(name)
		append(&c.obj.fns, same)
		return
	}
	#reverse for s in c.obj.symbols do if s.name == target {
		append(&c.obj.symbols, CC_Symbol{name, s.at, s.size, s.data})
		return
	}
	cc_fail(c, "an alias of something elsewhere")
}

// A unit of the program's C, or why not.
cc_unit :: proc(c: ^CC, text: string) -> string {
	o := &c.obj
	starts := len(o.starts)
	mark := [8]int{len(o.fns), len(o.symbols), len(o.data[0].bytes), len(o.data[0].relocs), len(o.data[1].bytes), len(o.data[1].relocs), len(o.data[2].bytes), len(o.data[2].relocs)}
	clear(&o.inlined)
	clear(&c.active)
	c.bad, c.scopes, c.switches = "", nil, nil
	c.toks, c.i = nil, 0
	toks := cc_tokens(c, text)
	if c.bad == "" {
		c.toks, c.i = toks, 0
		for c.i < len(c.toks) && c.bad == "" do cc_external(c, true)
	}
	if c.bad != "" {
		resize(&o.starts, starts)
		resize(&o.fns, mark[0])
		resize(&o.symbols, mark[1])
		for &d, i in o.data {
			resize(&d.bytes, mark[2 + i*2])
			resize(&d.relocs, mark[3 + i*2])
		}
		for s in o.inlined do s.state = .None
	}
	for name in c.unit_names do delete_key(&c.syms, name)
	clear(&c.unit_names)
	return c.bad
}

// --- the object ---

// The texts and data, or nothing if there are none.
cc_object :: proc(o: ^CC_Object) -> []u8 {
	RODATA :: 1
	DATA :: 2
	RELRO :: 3
	SYMTAB :: 4
	STRTAB :: 5
	INIT :: 9
	THREAD :: 11
	if len(o.symbols) == 0 && len(o.starts) == 0 do return nil
	names := make([dynamic]u8, 1)
	symbols := make([dynamic]Lab_ELF_Symbol, 1)
	for section in ([4]u16le{RODATA, DATA, RELRO, THREAD}) do append(&symbols, Lab_ELF_Symbol{info = 3, section = section})
	externals: map[string]u32le
	for s in o.symbols {
		if s.name in externals do continue
		externals[s.name] = u32le(len(symbols))
		append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, s.name), info = s.data == 3 ? 0x16 : 0x11, other = 2, section = s.data == 3 ? THREAD : u16le(RODATA + s.data), value = u64le(s.at), size = u64le(s.size)})
	}
	// A word's address: R_X86_64_64, or R_AARCH64_ABS64 for an AArch64 target, as a build's constants are written for it too.
	ABS64 := u32le(lab_arm() ? 257 : 1)
	in_data: [3][dynamic]Lab_ELF_Rela
	for d, i in o.data do for r in d.relocs {
		rela := Lab_ELF_Rela{offset = u64le(r.at), kind = ABS64, addend = i64le(r.add)}
		switch r.kind {
		case .Text: rela.symbol = RODATA
		case .Data: rela.symbol = DATA
		case .Constant: rela.symbol = RELRO
		case .Name:
			rela.symbol = lab_elf_external(&symbols, &names, &externals, r.name)
			if at := &symbols[rela.symbol]; at.section == 0 && r.weak do at.info = 0x20
		}
		append(&in_data[i], rela)
	}
	starts: [dynamic]Lab_ELF_Rela
	for name, i in o.starts do append(&starts, Lab_ELF_Rela{u64le(i*8), ABS64, lab_elf_external(&symbols, &names, &externals, name), 0})
	sections := [?]Lab_ELF_Section{
		{},
		{name = lab_elf_string(&names, ".rodata"), kind = 1, flags = 2, alignment = 8},
		{name = lab_elf_string(&names, ".data"), kind = 1, flags = 3, alignment = 16},
		{name = lab_elf_string(&names, ".data.rel.ro"), kind = 1, flags = 3, alignment = 16},
		{name = lab_elf_string(&names, ".symtab"), kind = 2, link = STRTAB, info = 5, alignment = 8, entsize = 24},
		{name = lab_elf_string(&names, ".strtab"), kind = 3, alignment = 1},
		{name = lab_elf_string(&names, ".rela.data"), kind = 4, flags = 64, link = SYMTAB, info = DATA, alignment = 8, entsize = 24},
		{name = lab_elf_string(&names, ".rela.data.rel.ro"), kind = 4, flags = 64, link = SYMTAB, info = RELRO, alignment = 8, entsize = 24},
		{name = lab_elf_string(&names, ".note.GNU-stack"), kind = 1, alignment = 1},
		{name = lab_elf_string(&names, ".init_array"), kind = 14, flags = 3, alignment = 8, entsize = 8},
		{name = lab_elf_string(&names, ".rela.init_array"), kind = 4, flags = 64, link = SYMTAB, info = INIT, alignment = 8, entsize = 24},
		{name = lab_elf_string(&names, ".tdata"), kind = 1, flags = 0x403, alignment = 16},
		{name = lab_elf_string(&names, ".rela.tdata"), kind = 4, flags = 64, link = SYMTAB, info = THREAD, alignment = 8, entsize = 24},
	}
	contents := [len(sections)][]u8{nil, o.ro[:], o.data[0].bytes[:], o.data[1].bytes[:], mem.slice_to_bytes(symbols[:]), names[:], mem.slice_to_bytes(in_data[0][:]), mem.slice_to_bytes(in_data[1][:]), nil, make([]u8, len(starts)*8), mem.slice_to_bytes(starts[:]), o.data[2].bytes[:], mem.slice_to_bytes(in_data[2][:])}
	return lab_elf_object(sections[:], contents[:], STRTAB)
}
