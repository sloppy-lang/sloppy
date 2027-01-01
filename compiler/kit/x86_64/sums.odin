package x86_64

import "../../opt"

// Read-only loops over unsigned bytes, as in binary.adler32. The only
// changes can be the index, a wrapping sum, and a sum of prefixes or of
// weighted bytes. Match the two blocks after layout has put the body
// just before the test. Keep both for short inputs and the last 0..7 bytes.
byte_sums :: proc(w: ^Writer, b, turn: Block_Id) -> (scalar: int) {
	head, body := &w.blocks[b], &w.blocks[turn]
	if len(head.code.items) != 2 || len(head.params.items) > 8 || len(body.code.items) > 16 ||
	   opt.end_of(w.f, b).op != .Branch || head.out[0].to != turn ||
	   opt.end_of(w.f, turn).op != .Jump || body.out[0].to != b ||
	   len(body.params.items) != 0 || len(opt.preds_of(&w.shape, turn)) != 1 {
		return
	}
	test := &w.insts[head.code.items[0]]
	if test.op != .Lt || opt.end_of(w.f, b).a != head.code.items[0] do return
	i := test.a
	stays :: proc(w: ^Writer, id: Id, b, turn: Block_Id) -> bool {
		if w.insts[id].block != b do return w.insts[id].block != turn
		for param, k in w.blocks[b].params.items do if param == id do return w.blocks[turn].out[0].args[k] == id
		return false
	}
	if w.insts[i].op != .Phi || w.insts[i].block != b || !stays(w, test.b, b, turn) do return

	// Exactly one byte per turn, at base + i + displacement. The base
	// may itself be read from an invariant address, once the test passes.
	byte, ptr: Id
	for id in body.code.items {
		a := &w.insts[id]
		if a.op == .Jump || a.op == .Add || a.op == .Mul || a.op == .Extend do continue
		if a.op != .Load || a.flags != {} || !fits32(a.imm) do return
		if a.width == 1 && byte == NONE do byte = id
		else if a.width == 8 && ptr == NONE && stays(w, a.a, b, turn) do ptr = id
		else do return
	}
	if byte == NONE do return
	load := &w.insts[byte]
	addr := &w.insts[load.a]
	if addr.op != .Add || (addr.a != i && addr.b != i) do return
	base := addr.a == i ? addr.b : addr.a
	if ptr != NONE ? ptr != base : !stays(w, base, b, turn) do return

	// Account for every argument on the backedge. A sum of bytes can
	// wrap at 32 or 64 bits. The second sum and the weight wrap at 32.
	low :: proc(w: ^Writer, id: Id) -> Id {
		a := &w.insts[id]
		return a.op == .Extend && a.width == 4 && a.flags == {} ? a.a : id
	}
	sum, sums, weight, term, next_sum: Id
	step: i64
	wide := false
	for was, k in head.params.items {
		now := body.out[0].args[k]
		if was == now {
			if was == i do return
			continue
		}
		value := low(w, now)
		add := &w.insts[value]
		if add.op != .Add || (add.a != was && add.b != was) do return
		extra := add.a == was ? add.b : add.a
		if was == i {
			if value != now || w.insts[extra].op != .Const || w.insts[extra].imm != 1 do return
		} else if extra == byte && sum == NONE {
			sum, next_sum, wide = was, now, value == now
		} else if value == now {
			return
		} else if weight == NONE && w.insts[extra].op == .Const {
			weight, step = was, w.insts[extra].imm
		} else if sums == NONE {
			sums, term = was, extra
		} else {
			return
		}
	}
	if weight != NONE {
		if sums == NONE do return
		mul := &w.insts[low(w, term)]
		if mul.op != .Mul || !((mul.a == weight && mul.b == byte) || (mul.b == weight && mul.a == byte)) do return
	} else if sum == NONE || (sums != NONE && term != next_sum) do return

	// Keep all live values in their assigned homes. Block parameters
	// have integer or stack homes; check the other live values before
	// borrowing xmm0..4 in addition to the usual scratch registers.
	for p := w.scan.blocks[b].live; p != 0; p = w.scan.live[p].next {
		if vector_reg(w.values[w.scan.live[p].id].home) do return
	}
	for id in ([5]Id{i, test.b, sum, sums, weight}) do if id != NONE && !integer(w.values[id].home) do return
	from := ptr != NONE ? w.insts[ptr].a : base
	if w.opts.check {
		entering(w, b)
		for id in ([6]Id{from, i, test.b, sum, sums, weight}) do if id != NONE do use(w, id, true)
	}
	at, end, a := w.values[i].home, w.values[test.b].home, w.values[sum].home
	total, scale := w.values[sums].home, w.values[weight].home

	// Only incoming jumps run this part. The scalar backedge falls
	// through to its test as before. Compare signed before rounding
	// the unsigned distance down, even when the subtraction overflows.
	o := w.o
	scalar = len(w.labels)
	append(&w.labels, 0)
	w.labels[b] = len(o.text)
	move(o, end, AX)
	ins(o, 0x2b, AX, direct(at))
	jump(w, scalar, LESS_EQUAL)
	group(o, 4, direct(AX), -8)
	jump(w, scalar, EQUAL)

	packed :: proc(o: ^Object, op, to, src: u32) {
		emit_byte(o, 0x66)
		ins(o, 0x0f00 | op, to, direct(src), false)
	}
	ZERO, SUM, BEFORE, DOT, WEIGHTS :: XMM0, XMM1, XMM0+2, XMM0+3, XMM0+4
	packed(o, 0xef, ZERO, ZERO)
	packed(o, 0xef, SUM, SUM)
	if sums != NONE {
		if weight != NONE {
			ins(o, 0x69, R11, direct(AX), false)
			put(&o.text, i32(step))
			ins(o, 0x03, scale, direct(R11), false)
		} else {
			move(o, AX, R11)
			ins(o, 0x0faf, R11, direct(a), false)
			ins(o, 0x03, total, direct(R11), false)
		}
		packed(o, 0xef, BEFORE, BEFORE)
		packed(o, 0xef, DOT, DOT)
		immediate(o, R11, 0x0102030405060708)
		move(o, R11, WEIGHTS)
		packed(o, 0x60, WEIGHTS, ZERO) // punpcklbw: 8, 7, ..., 1
	}
	get(w, from, R11)
	if ptr != NONE do ins(o, 0x8b, R11, indirect(R11, i32(w.insts[ptr].imm)))
	loop := len(w.labels)
	append(&w.labels, len(o.text))
	emit_byte(o, 0xf3)
	ins(o, 0x0f7e, XMM14, indirect(R11, i32(load.imm), at), false) // movq
	if sums != NONE {
		packed(o, 0xd4, BEFORE, SUM)
		move(o, XMM14, XMM15)
		packed(o, 0x60, XMM15, ZERO)
		packed(o, 0xf5, XMM15, WEIGHTS) // pmaddwd
		packed(o, 0xfe, DOT, XMM15) // paddd
	}
	packed(o, 0xf6, XMM14, ZERO) // psadbw
	packed(o, 0xd4, SUM, XMM14) // paddq
	group(o, 0, direct(at), 8)
	group(o, 5, direct(AX), 8)
	jump(w, loop, UNEQUAL)

	move(o, SUM, AX)
	if sum != NONE do ins(o, 0x03, a, direct(AX), wide)
	if sums != NONE {
		// Each byte contributes to every remaining prefix, its own
		// included. D = 8*before + dot. With a weight changing by step
		// per byte, add final_weight*sum - step*D, all modulo 2^32.
		if weight != NONE {
			ins(o, 0x0faf, AX, direct(scale), false)
			ins(o, 0x03, total, direct(AX), false)
		}
		for swap in ([2]u32{0x4e, 0xb1}) {
			packed(o, 0x70, XMM14, DOT) // pshufd
			emit_byte(o, swap)
			packed(o, 0xfe, DOT, XMM14)
		}
		move(o, DOT, R11)
		move(o, BEFORE, AX)
		ins(o, 0x8d, R11, indirect(R11, 0, AX, 3), false)
		if weight != NONE && step != -1 {
			ins(o, 0x69, R11, direct(R11), false)
			put(&o.text, i32(-u32(step)))
		}
		ins(o, 0x03, total, direct(R11), false)
	}
	jump(w, scalar)
	return
}
