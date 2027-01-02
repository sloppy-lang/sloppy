package x86_64

import "base:intrinsics"
import "core:fmt"
import "../../opt"

// A two-address operation can write its destination directly if it
// doesn't overwrite an input still to be read. Keep the flags for an
// overflow test, including through the extension of a 32-bit result.
arithmetic :: proc(w: ^Writer, id, value: Id, wide: bool) -> u32 {
	o, i := w.o, &w.insts[id]
	to := destination(w, value)
	a, b := i.a, i.b
	if checked(i.op) {
		if w.insts[a].op == .Load && w.values[a].folded do a, b = b, a
		if w.insts[b].op == .Load && w.values[b].folded {
			from := address(w, b)
			if to == from.base || to == from.index do to = AX
			get(w, a, to)
			ins(o, i.op == .Add_Over ? 0x03 : i.op == .Sub_Over ? 0x2b : 0x0faf, to, from)
			return to
		}
	}
	if (i.op == .Sub || i.op == .Sub_Over) && w.insts[a].op == .Const && w.insts[a].imm == 0 {
		get(w, b, to)
		ins(o, 0xf7, 3, direct(to), wide) // neg: same overflow and carry as 0 - b
		if !wide && .Signed in i.flags do ins(o, 0x63, to, direct(to))
		return to
	}
	if to == w.values[b].home && a != b {
		if opt.has(i.op, {.Commutes}) do a, b = b, a
		else do to = AX
	}
	n, known := opt.constant_of(w.f, b)
	imm := known && (!wide || fits32(n))
	if i.op == .Mul || i.op == .Mul_Over {
		if i.op == .Mul_Over && .Signed not_in i.flags {
			get(w, a, AX)
			ins(o, 0xf7, 4, source(w, b, R11), false) // mul; high word in edx
			return AX
		}
		at := w.values[id].at
		if i.op == .Mul && imm && lea_product(n) && (at != 0 || integer(w.values[a].home)) {
			from := reg_of(w, at != 0 ? w.insts[a].a : a, AX)
			ins(o, 0x8d, to, indirect(from, at, from, intrinsics.count_trailing_zeros(u32(n-1))), wide)
		} else if imm {
			small := n == i64(i8(n))
			ins(o, small ? 0x6b : 0x69, to, source(w, a, AX), wide)
			low(o, small ? 1 : 4, n)
		} else {
			get(w, a, to)
			ins(o, 0x0faf, to, source(w, b, R11), wide)
		}
	} else {
		if i.op == .Add && to != w.values[a].home && integer(w.values[a].home) {
			if imm {
				ins(o, 0x8d, to, indirect(w.values[a].home, i32(n)), wide)
				return to
			}
			if integer(w.values[b].home) {
				ins(o, 0x8d, to, indirect(w.values[a].home, 0, w.values[b].home), wide)
				return to
			}
		}
		get(w, a, to)
		which: u32 = i.op == .Add || i.op == .Add_Over ? 0 : i.op == .Or ? 1 : i.op == .And ? 4 : i.op == .Xor ? 6 : 5
		if imm do group(o, which, direct(to), i32(n), wide)
		else do ins(o, 0x03 + 8*which, to, source(w, b, R11), wide)
	}
	if !wide && .Signed in i.flags do ins(o, 0x63, to, direct(to))
	return to
}

shift :: proc(w: ^Writer, i: ^opt.Inst, dest: u32) -> u32 {
	to := dest
	which: u32 = i.op == .Shl ? 4 : i.op == .Shr ? 5 : 7
	if count, ok := opt.constant_of(w.f, i.b); ok {
		get(w, i.a, to)
		ins(w.o, count == 1 ? 0xd1 : 0xc1, which, direct(to))
		if count != 1 do emit_byte(w.o, count)
	} else {
		if to == CX || to == w.values[i.b].home do to = AX
		get(w, i.a, to)
		get(w, i.b, CX)
		ins(w.o, 0xd3, which, direct(to))
	}
	return to
}

// Signed division by a constant of 2 or more, without the machine's own. The
// quotient rounds toward zero, so a negative dividend takes a correction. A
// dividend of 32 bits is extended first and then needs nothing else.
divide_by :: proc(w: ^Writer, i: ^opt.Inst, d: i64) -> u32 {
	o := w.o
	bits := u32(63 - intrinsics.count_leading_zeros(d)) // the power of two at or below it
	rest := i.op == .Rem
	get(w, i.a, AX)
	if i.width == 4 do ins(o, 0x63, AX, direct(AX))
	if d & (d-1) == 0 {
		// Add d-1 to a negative one, which the sign's bits are.
		move(o, AX, DX)
		if bits > 1 do shift_by(o, 7, DX, 63)
		shift_by(o, 5, DX, 64-bits)
		ins(o, 0x03, AX, direct(DX))
		if !rest {
			shift_by(o, 7, AX, bits)
		} else {
			group(o, 4, direct(AX), i32(d-1))
			ins(o, 0x2b, AX, direct(DX))
		}
		return AX
	}
	// Multiply by 2^(64+bits)/d, rounded up, and keep what's above 2^(64+bits).
	// It's more than d/2^(bits+1) too much nowhere, which is below one part in
	// d of any dividend. As a signed number the factor is 2^64 too small, so
	// add the dividend once more.
	factor := u64((u128(1) << (64+bits))/u128(d) + 1)
	move(o, AX, R11)
	immediate(o, AX, i64(factor))
	ins(o, 0xf7, 5, direct(R11)) // imul: the high half is in rdx
	ins(o, 0x03, DX, direct(R11))
	shift_by(o, 7, DX, bits)
	move(o, R11, AX)
	shift_by(o, 5, AX, 63)
	ins(o, 0x03, AX, direct(DX))
	if !rest do return AX
	ins(o, 0x69, AX, direct(AX))
	put(&o.text, i32(d))
	ins(o, 0x2b, R11, direct(AX))
	return R11
}

shift_by :: proc(o: ^Object, which, reg, count: u32) {
	ins(o, 0xc1, which, direct(reg))
	emit_byte(o, count)
}

divide :: proc(w: ^Writer, i: ^opt.Inst) -> u32 {
	wide, signed := i.width == 8, i.op == .Div || i.op == .Rem
	// The remainder's mask or product has to fit in an instruction.
	if d, ok := opt.constant_of(w.f, i.b); ok && signed && d >= 2 && (i.width == 8 || d <= i64(max(i32))) && (i.op == .Div || d <= i64(max(i32))) {
		return divide_by(w, i, d)
	}
	get(w, i.a, AX)
	by := source(w, i.b, R11)
	if !by.memory && by.base == DX {
		move(w.o, DX, R11)
		by = direct(R11)
	}
	if signed {
		if wide do emit_byte(w.o, 0x48)
		emit_byte(w.o, 0x99) // cdq or cqo
	} else {
		append(&w.o.text, "\x31\xd2") // xor edx, edx
	}
	ins(w.o, 0xf7, signed ? 7 : 6, by, wide)
	reg := i.op == .Rem || i.op == .Urem ? DX : AX
	if !wide && signed do ins(w.o, 0x63, reg, direct(reg))
	return reg
}

address :: proc(w: ^Writer, id: Id) -> RM {
	a := &w.addresses[w.values[id].at]
	index := a.index != NONE ? reg_of(w, a.index, R10) : SP
	base := &w.insts[a.base]
	if base.op == .Room && fits32(a.disp) {
		offset := i64(w.values[a.base].at) + a.disp
		if fits32(offset) do return indirect(BP, i32(offset), index, a.shift)
	}
	// The runtime is linked into the executable. Its TLS can be
	// addressed directly, even a free list indexed by size. Keep the
	// initial-exec sequence for names a shared library might define.
	if base.op == .Symbol && .Thread in base.flags && a.disp >= 0 && fits32(a.disp) {
		name := string(opt.name_of(w.f, a.base))
		switch name {
		case "sl_unwinding", "sl_where", "sl_alloc_count.sloppy", "sl_free_lists.sloppy", "sl_free_counts.sloppy":
			tls := symbol(w.o, name)
			w.o.symbols[tls].info = 0x16
			return indirect(SP, i32(a.disp), index, a.shift, tls)
		}
	}
	reg := reg_of(w, a.base, R11)
	if fits32(a.disp) do return indirect(reg, i32(a.disp), index, a.shift)
	assert(a.index == NONE)
	immediate(w.o, R10, a.disp)
	return indirect(reg, 0, R10)
}

store :: proc(w: ^Writer, id: Id) {
	o, i := w.o, &w.insts[id]
	a := &w.addresses[w.values[id].at]
	if a.change != 0 {
		ins(o, 0xff, u32(a.change < 0), address(w, id), i.width == 8) // inc or dec
	} else if a.pairs != 0 {
		to := address(w, id)
		ins(o, 0x0f57, XMM15, direct(XMM15), false) // xorps
		for _ in 0 ..< a.pairs {
			ins(o, 0x0f11, XMM15, to, false) // movups
			to.disp += 16
		}
	} else if n, ok := opt.constant_of(w.f, i.b); ok && (i.width < 8 || fits32(n)) {
		store_immediate(o, address(w, id), i.width, n)
	} else {
		from := reg_of(w, i.b, AX)
		store_reg(o, address(w, id), from, i.width)
	}
}

atomic :: proc(w: ^Writer, i: ^opt.Inst) {
	cas, add := i.op == .Cas, i.op == .Swap_Add
	reg := cas ? R10 : AX
	get(w, i.a, R11)
	get(w, i.b, reg)
	if cas do get(w, i.c, AX)
	exchange(w.o, reg, i.width, cas, add)
	if i.width < 4 || cas && i.width == 4 do extend(w.o, AX, direct(AX), i.width, false)
}

float_in :: proc(w: ^Writer, id: Id, reg: u32) {
	home := w.values[id].home
	if home != ABSENT {
		move(w.o, home, reg)
	} else {
		remake(w, id, AX)
		move(w.o, AX, reg)
	}
}

floats :: proc(w: ^Writer, i: ^opt.Inst, home: u32) -> u32 {
	o := w.o
	prefix := i.width == 4 ? 0xf3 : 0xf2
	to := vector_reg(home) && home != w.values[i.b].home ? home : XMM14
	if i.op == .From_Int {
		word := source(w, i.a, AX)
		emit_byte(o, prefix)
		ins(o, 0x0f2a, to, word)
	} else {
		float_in(w, i.a, to)
		if i.op == .To_Int {
			r := integer(home) ? home : AX
			emit_byte(o, prefix)
			ins(o, 0x0f2c, r, direct(to), i.imm == 8)
			return r
		}
		if i.op == .To_Float {
			emit_byte(o, prefix)
			ins(o, 0x0f5a, to, direct(to), false)
		} else {
			other := w.values[i.b].home
			if other == ABSENT || integer(other) {
				float_in(w, i.b, XMM15)
				other = XMM15
			}
			emit_byte(o, prefix)
			if opt.has(i.op, {.Compares}) {
				// cmpss or cmpsd makes all ones or zero. Predicate 4
				// alone among these is true for unordered operands.
				predicates := [4]u8{1, 2, 0, 4}
				ins(o, 0x0fc2, to, operand(other), false)
				emit_byte(o, predicates[u8(i.op)-u8(opt.Op.Flt)])
				emit_byte(o, 0x66)
				ins(o, 0x0f7e, to, direct(AX), false)
				group(o, 4, direct(AX), 1, false)
				return AX
			}
			ops := [4]u32{0x0f58, 0x0f5c, 0x0f59, 0x0f5e}
			ins(o, ops[u8(i.op)-u8(opt.Op.Fadd)], to, operand(other), false)
		}
	}
	if (i.op == .To_Float ? i.imm : i64(i.width)) == 8 do return to
	// Only the low 32 bits of a single count. cvtsd2ss in particular
	// leaves the next 32 as they were.
	emit_byte(o, 0x66)
	ins(o, 0x0f7e, to, direct(AX), false)
	return AX
}

test_zero :: proc(w: ^Writer, id: Id, spare := AX) {
	rm := source(w, id, spare)
	if rm.memory do group(w.o, 7, rm, 0)
	else do ins(w.o, 0x85, rm.base, rm)
}

flags :: proc(w: ^Writer, id: Id) -> u32 {
	o, i := w.o, &w.insts[id]
	if checked(i.op) {
		number := w.values[id].second
		save(w, number, arithmetic(w, id, number, i.width == 8))
		return .Signed in i.flags ? OVERFLOW : CARRY
	}
	conditions := [6]u32{EQUAL, UNEQUAL, LESS, LESS_EQUAL, CARRY, BELOW_EQUAL}
	cc := conditions[u8(i.op)-u8(opt.Op.Eq)]
	if w.values[id].use_flags do return cc
	if mask := w.values[id].mask; mask != 0 {
		a := w.insts[i.a].a
		rm := w.insts[a].op == .Load && w.values[a].folded ? address(w, a) : source(w, a, AX)
		if !rm.memory && mask == 255 {
			ins(o, 0x84, rm.base, rm, false, true)
		} else {
			ins(o, 0xf6, 0, rm, false, true)
			emit_byte(o, mask)
		}
		return cc
	}
	left, right := i.a, i.b
	if w.insts[left].op == .Const {
		left, right = right, left
		if cc == LESS || cc == LESS_EQUAL do cc ~= 3 // < to >, <= to >=
		else if cc == CARRY || cc == BELOW_EQUAL do cc ~= 5
	}
	load := &w.insts[left]
	n, ok := opt.constant_of(w.f, right)
	if load.op == .Load && w.values[left].folded {
		if ok && (load.width < 8 || fits32(n)) {
			compare_immediate(o, address(w, left), load.width, n)
		} else {
			b := reg_of(w, right, AX)
			ins(o, 0x39, b, address(w, left))
		}
	} else if w.insts[right].op == .Load && w.values[right].folded {
		a := reg_of(w, left, AX)
		ins(o, 0x3b, a, address(w, right))
	} else if ok && fits32(n) {
		if n == 0 do test_zero(w, left)
		else do group(o, 7, source(w, left, AX), i32(n))
	} else if w.values[left].home >= LOCAL && w.values[left].home != ABSENT {
		ins(o, 0x39, reg_of(w, right, AX), operand(w.values[left].home))
	} else {
		a := reg_of(w, left, AX)
		ins(o, 0x3b, a, source(w, right, R11))
	}
	return cc
}

// As get, and the flags stay as they are: making a zero with xor sets them.
get_beside :: proc(w: ^Writer, id: Id, reg: u32) {
	if n, ok := opt.constant_of(w.f, id); ok && n == 0 {
		rex(w.o, false, 0, reg)
		emit_byte(w.o, 0xb8 + (reg & 7))
		put(&w.o.text, i32(0))
	} else {
		get(w, id, reg)
	}
}

emit :: proc(w: ^Writer, step: ^Step, next: Block_Id) {
	id := step.id
	o, i := w.o, &w.insts[id]
	to := destination(w, id)
	switch i.op {
	case .Call, .Call_Ptr:
		call(w, step)
		return
	case .Jump:
		go(w, &w.blocks[i.block].out[0], next)
		return
	case .Branch:
		code := w.blocks[i.block].code.items
		cc: u32
		if w.values[i.a].folded {
			cc = flags(w, i.a)
		} else if w.values[i.a].cc != 0xff && len(code) > 1 && code[len(code)-2] == i.a {
			// Even when the Bool is needed again, setcc, movzx and
			// spilling all leave its comparison flags intact.
			cc = u32(w.values[i.a].cc)
		} else {
			test_zero(w, i.a)
			cc = UNEQUAL
		}
		split(w, i, next, cc)
		return
	case .Trap:
		append(&o.text, "\x0f\x0b")
		return
	case .Return, .Return_Two:
		kind := w.f.sig.result
		if i.a != NONE do give(w, i.a, result(kind))
		if i.b != NONE do give(w, i.b, result(kind, true))
		move_all(w)
		if w.opts.check {
			if i.a != NONE do expect(w, i.a, result(kind))
			if i.b != NONE do expect(w, i.b, result(kind, true))
		}
		if w.framed do leave(o, w.start, w.saved, w.frame)
		else do emit_byte(o, 0xc3)
		return
	case .Add, .Sub, .Mul, .Or, .And, .Xor:
		save(w, step.first, arithmetic(w, id, step.first, step.first == id))
		return
	case .Shl, .Shr, .Sar: to = shift(w, i, to)
	case .Div, .Rem, .Udiv, .Urem: to = divide(w, i)
	case .Extend: extend(o, to, source(w, i.a, AX), i.width, .Signed in i.flags)
	case .Select:
		if w.values[i.a].folded {
			cc := flags(w, i.a)
			invert := to == w.values[i.b].home
			get_beside(w, invert ? i.b : i.c, to)
			other := invert ? i.c : i.b
			from := direct(R11)
			if remade(w, other) do get_beside(w, other, R11)
			else do from = source(w, other, R11)
			ins(o, 0x0f40 | (invert ? cc ~ 1 : cc), to, from)
			break
		}
		if to == w.values[i.a].home do to = AX
		invert := to == w.values[i.b].home
		get(w, invert ? i.b : i.c, to)
		other := source(w, invert ? i.c : i.b, R11)
		test_zero(w, i.a, R10)
		ins(o, invert ? 0x0f44 : 0x0f45, to, other) // cmove or cmovne
	case .Fadd, .Fsub, .Fmul, .Fdiv, .Flt, .Fle, .Feq, .Fne, .From_Int, .To_Int, .To_Float:
		to = floats(w, i, w.values[id].home)
	case .Load:
		// An aligned word load also implements a sequentially consistent load here.
		extend(o, to, address(w, id), i.width, .Signed in i.flags)
	case .Store:
		store(w, id)
		return
	case .Swap, .Swap_Add, .Cas:
		atomic(w, i)
		to = AX
	case .Eq, .Ne, .Lt, .Le, .Ult, .Ule, .Add_Over, .Sub_Over, .Mul_Over:
		cc := flags(w, id)
		w.values[id].cc = u8(cc)
		ins(o, 0x0f90 | cc, 0, direct(to), false, true)
		ins(o, 0x0fb6, to, direct(to), false, true)
	case .Nothing, .Copy, .Param, .Const, .Literal, .Symbol, .Text, .Room, .Phi, .Second, .Unwound:
		w.problem = fmt.aprintf("cannot write %s", opt.OP_INFOS[i.op].name)
		return
	}
	save(w, id, to)
}
