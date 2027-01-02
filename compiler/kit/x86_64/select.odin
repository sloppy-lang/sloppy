package x86_64

import "base:intrinsics"
import "../../opt"
import "../codegen"

Id :: opt.Id
Block_Id :: opt.Block_Id
NONE :: opt.NONE
NOWHERE :: opt.NOWHERE
Mask :: codegen.Mask
bit :: codegen.bit

// AX, R11, XMM14 and XMM15 are scratch. Reserve R10 as well where a
// third operand can need a register.
SAVED :: Mask(1<<BX | 1<<R12 | 1<<R13 | 1<<R14 | 1<<R15)
GENERAL :: SAVED | 1<<CX | 1<<DX | 1<<SI | 1<<DI | 1<<R8 | 1<<R9 | 1<<R10
FLOATING :: Mask((1<<XMM14) - (1<<XMM0))
CALLER_SAVED :: (GENERAL | FLOATING) &~ SAVED

Options :: struct {
	layout, check: bool,
	registers: Mask,
}

Value :: struct {
	uses, home: u32,
	at: i32, // a Room's offset, a Mul's displacement or a Load's or Store's index in addresses
	second: Id, // the other result of the same machine instruction
	folded: bool,
	use_flags: bool, // already set by a decrement or a comparison
	mask: u8, // compare just these bits in the low byte
	cc: u8, // condition used to materialize a Bool with setcc
}

Address :: struct {
	base, index: Id,
	shift: u32,
	disp: i64,
	change: i8, // update a count in memory
	pairs: u8, // adjacent pairs of words to clear
}

// A selected instruction borrows its operands, even a long list of call
// arguments, from the function (see inputs). A branch can take a test's
// inputs and give its arithmetic result. A call can have two results, and
// a wrapping operation can give just its zero-extended low four bytes.
Step :: struct {
	id, first, second: Id,
	lost: Mask,
	call: u32, // its number in the scan
}

Code :: struct {
	begin, end: int,
	fall: ^opt.Edge, // the edge falling through here, if it takes arguments
	moves: u32, // label just before the moves on that edge
}

Make :: struct {value: Id, to: u32}

// A worker keeps the buffers across functions. Each part has its own
// object, and each function its own shape, register set and frame.
Scratch :: struct {
	values: [dynamic]Value,
	addresses: [dynamic]Address,
	steps: [dynamic]Step,
	code: [dynamic]Code,
	order, target: [dynamic]Block_Id,
	placed: [dynamic]bool,
	around: [dynamic]bool, // by loop: whether there are others in it
	labels: [dynamic]int,
	jumps: [dynamic]Jump,
	params: [dynamic]Id,
	scan: codegen.Scan,
	moves: codegen.Moves,
	after: [dynamic]Make,
	state, before_edge: [dynamic]Id,
}

Writer :: struct {
	using scratch: ^Scratch,
	f: ^opt.Function,
	insts: []opt.Inst,
	blocks: []opt.Block,
	shape: opt.Shape,
	o: ^Object,
	opts: Options,
	start: int,
	arguments_on_stack, frame: u32,
	registers, saved: Mask,
	calls, framed: bool,
	problem: opt.Problem,
}

checked :: proc(op: opt.Op) -> bool { return op == .Add_Over || op == .Sub_Over || op == .Mul_Over }
word_test :: proc(op: opt.Op) -> bool { return op >= .Eq && op <= .Ule }
lea_product :: proc(n: i64) -> bool { return n == 3 || n == 5 || n == 9 }

select_steps :: proc(w: ^Writer) {
	f := w.f
	codegen.fit(&w.values, len(w.insts))
	for &v in w.values do v = {home = ABSENT, cc = 0xff}
	for b in f.order.items {
		block := &w.blocks[b]
		for id in block.code.items {
			i := &w.insts[id]
			if i.op == .Second {
				w.values[i.a].second = id
				w.values[id].folded = true
				continue
			}
			if i.op == .Call || i.op == .Call_Ptr {
				w.calls = true
				w.arguments_on_stack = max(w.arguments_on_stack, places(opt.get_call(f, i).sig).words)
			}
			for ids in opt.takes(f, i) do for v in ids do if v != NONE do w.values[v].uses += 1
		}
		for edge in block.out do for v in edge.args do w.values[v].uses += 1
	}
	// The last test can be part of the branch if nothing else needs it.
	for b in f.order.items {
		block := &w.blocks[b]
		code := block.code.items
		end := opt.end_of(f, b)
		if end.op != .Branch || len(code) < 2 || end.a != code[len(code)-2] || w.values[end.a].uses != 1 do continue
		test := &w.insts[end.a]
		if !word_test(test.op) && !checked(test.op) do continue
		w.values[end.a].folded = true
		if checked(test.op) do checked_result(w, end.a, block.out[1].to)
		// A signed loop test and the unsigned bounds check on the way
		// in can ask one comparison two questions. With one way in and
		// no arguments there's only a jump between the two branches.
		if test.op == .Ult && len(code) == 2 && len(block.params.items) == 0 && len(opt.preds_of(&w.shape, b)) == 1 {
			from := opt.end_of(f, w.shape.above[b])
			if from.op == .Branch && w.values[from.a].folded {
				was := &w.insts[from.a]
				if was.op == .Lt && was.a == test.a && was.b == test.b && w.insts[was.a].op != .Const do w.values[end.a].use_flags = true
			}
		}
	}
	clear(&w.addresses)
	for b in f.order.items {
		before, previous := NONE, NONE
		code := w.blocks[b].code.items
		for at := 0; at < len(code); at += 1 {
			id := code[at]
			i := &w.insts[id]
			if i.op == .Select && takes_flags(w, i, previous) do w.values[previous].folded = true
			else if i.op == .Select || i.op == .Cas do w.registers &~= bit(R10)
			if i.op == .Load || i.op == .Store {
				w.values[id].at = i32(len(w.addresses))
				a := match_address(w, i)
				if a.index != NONE || !fits32(a.disp) do w.registers &~= bit(R10)
				if i.op == .Store {
					a.change = match_count(w, i, before, previous, code[at+1])
					a.pairs = clear_pairs(w, i, at)
					for _ in 1 ..< 2*int(a.pairs) {
						at += 1
						w.values[code[at]].folded = true
					}
				}
				append(&w.addresses, a)
			}
			// (x + c) * 3 is x + 2*x + 3*c, all in one lea. Both sums wrap.
			if i.op == .Mul && !w.values[id].folded && i.a == previous && w.insts[previous].op == .Add &&
			   !w.values[previous].folded && w.values[previous].uses == 1 {
				by, constant := opt.constant_of(f, i.b)
				c, known := opt.constant_of(f, w.insts[previous].b)
				if constant && lea_product(by) && known && c*by != 0 && fits32(c*by) {
					w.values[id].at = i32(c*by)
					w.values[previous].folded = true
				}
			}
			if i.op == .Eq || i.op == .Ne do match_mask(w, id, before, previous)
			if (word_test(i.op) || checked(i.op)) && w.insts[previous].op == .Load && takes_load(w, id, previous) do w.values[previous].folded = true
			before, previous = previous, id
		}
	}
	codegen.fit(&w.code, len(w.blocks))
	clear(&w.steps)
	for b in f.order.items {
		w.code[b] = {begin = len(w.steps)}
		for id in w.blocks[b].code.items {
			if w.values[id].folded do continue
			// Only combine a zero extension with the step just made.
			// A checked sum can be made on the way into this block.
			i := &w.insts[id]
			if i.op == .Extend && i.width == 4 && .Signed not_in i.flags && w.values[i.a].uses == 1 &&
			   len(w.steps) > w.code[b].begin && w.steps[len(w.steps)-1].id == i.a {
				from := &w.insts[i.a]
				if from.op >= .Add && from.op <= .Xor && from.kind == .Word {
					w.steps[len(w.steps)-1].first = id
					continue
				}
			}
			op := operation(w, id)
			second := w.values[op].second
			append(&w.steps, Step{id, w.values[id].uses != 0 ? id : NONE, w.values[second].uses != 0 ? second : NONE, clobbers(w, &w.insts[op]), 0})
		}
		w.code[b].end = len(w.steps)
		increment_last(w, b)
	}
}

// A range loop often increments its index first, then reads at the old
// index. If only the backedge needs the sum, do it last so both indices
// can have the same register.
increment_last :: proc(w: ^Writer, b: Block_Id) {
	back := &w.blocks[b].out[0]
	code := &w.code[b]
	if opt.end_of(w.f, b).op != .Jump || w.shape.place[back.to] >= w.shape.place[b] || code.end <= code.begin+2 do return
	steps := w.steps[code.begin:code.end-1]
	first := steps[0]
	i := &w.insts[first.id]
	if i.op != .Add || w.insts[i.a].op != .Phi || w.insts[i.a].block != back.to || w.insts[i.b].op != .Const || w.values[first.id].uses != 1 do return
	for id, k in back.args {
		if id == first.id && w.blocks[back.to].params.items[k] == i.a {
			copy(steps, steps[1:])
			steps[len(steps)-1] = first
			return
		}
	}
}

// Reference counts and allocation counters. Match three adjacent
// operations with exactly the same width and address. The low bytes of
// the wrapping sum don't depend on how the load was extended.
match_count :: proc(w: ^Writer, store: ^opt.Inst, before, previous, next: Id) -> i8 {
	if store.width < 4 || store.b != previous || w.values[previous].uses != 1 || w.values[previous].folded do return 0
	sum, load := &w.insts[previous], &w.insts[before]
	if sum.op != .Add || sum.a != before do return 0
	n, known := opt.constant_of(w.f, sum.b)
	if !known || (n != 1 && n != -1) do return 0
	if load.op != .Load || .Atomic in load.flags || load.a != store.a || load.imm != store.imm || load.width != store.width do return 0
	if w.values[before].uses != 1 {
		// A release can branch on the last reference if nothing
		// intervenes between dec and the test.
		test := &w.insts[next]
		if w.values[before].uses != 2 || n != -1 || (test.op != .Eq && test.op != .Ne) || test.a != before do return 0
		if one, ok := opt.constant_of(w.f, test.b); !ok || one != 1 do return 0
		w.values[next].use_flags = true
	}
	w.values[before].folded, w.values[previous].folded = true, true
	return i8(n)
}

// A new object often has a run of zero words. Leave gaps and an odd
// last word to ordinary stores.
clear_pairs :: proc(w: ^Writer, i: ^opt.Inst, at: int) -> u8 {
	if i.width != 8 || i.imm < 0 || i.imm > i64(max(i32))-512 do return 0
	if n, ok := opt.constant_of(w.f, i.b); !ok || n != 0 do return 0
	code := w.blocks[i.block].code.items
	words := 1
	for words < 64 && words < len(code)-at {
		next := &w.insts[code[at+words]]
		if next.op != .Store || next.width != 8 || next.a != i.a || next.b != i.b || next.imm != i.imm+i64(words)*8 do break
		words += 1
	}
	return u8(words/2)
}

// Object flags and the tags of optionals and results are often tested
// in the low byte alone.
match_mask :: proc(w: ^Writer, id, before, previous: Id) {
	test, part := &w.insts[id], &w.insts[previous]
	if test.a != previous || w.values[previous].uses != 1 do return
	if n, ok := opt.constant_of(w.f, test.b); !ok || n != 0 do return
	if part.op == .Extend && part.width == 1 {
		w.values[id].mask = 255
	} else {
		if part.op != .And do return
		n, ok := opt.constant_of(w.f, part.b)
		if !ok || n < 1 || n > 255 do return
		w.values[id].mask = u8(n)
	}
	w.values[previous].folded = true
	if part.a == before && w.insts[before].op == .Load && .Atomic not_in w.insts[before].flags && w.values[before].uses == 1 do w.values[before].folded = true
}

// A load immediately before its only use. The check and the result it
// gives count as one use. Never widen a read, even for a short literal.
takes_load :: proc(w: ^Writer, id, value: Id) -> bool {
	i, load := &w.insts[id], &w.insts[value]
	other := value == i.a ? i.b : value == i.b ? i.a : NONE
	if other == NONE || other == value || .Atomic in load.flags || w.values[value].uses != 1+u32(w.values[id].second != NONE) do return false
	if checked(i.op) do return load.width == 8 && i.width == 8 && (i.op != .Sub_Over || value == i.b) && w.insts[other].op != .Const
	if load.width == 8 do return true
	// A narrow comparison needs exactly the extension the load would give.
	n, ok := opt.constant_of(w.f, other)
	if (i.op != .Eq && i.op != .Ne) || !ok do return false
	bits := 8*load.width
	if .Signed not_in load.flags do return u64(n) < u64(1)<<bits
	high := i64(1) << (bits-1)
	return -high <= n && n < high
}

// A Select right after the comparison that only it needs. Its two values
// are moved between them, which has to leave the flags alone.
takes_flags :: proc(w: ^Writer, i: ^opt.Inst, previous: Id) -> bool {
	if i.a != previous || w.values[previous].uses != 1 || w.values[previous].folded || !word_test(w.insts[previous].op) do return false
	return .Thread not_in w.insts[i.b].flags && .Thread not_in w.insts[i.c].flags
}

can_take :: proc(w: ^Writer, i: ^opt.Inst, v: Id) -> bool {
	return w.insts[v].block == i.block && w.values[v].uses == 1 && !w.values[v].folded
}

// At most two sums and a scale. Only take apart single-use addresses
// in the same block. Displacements wrap as the original additions did.
match_address :: proc(w: ^Writer, i: ^opt.Inst) -> Address {
	a := Address{base = i.a, disp = i.imm}
	for _ in 0 ..< 2 {
		if !can_take(w, i, a.base) do break
		sum := &w.insts[a.base]
		if sum.op != .Add && sum.op != .Sub do break
		if n, ok := opt.constant_of(w.f, sum.b); ok {
			by := a.disp + (sum.op == .Add ? n : -n)
			if !fits32(by) do break
			a.disp = by
		} else {
			if sum.op == .Sub || a.index != NONE || !fits32(a.disp) do break
			a.index = sum.b
		}
		w.values[a.base].folded = true
		a.base = sum.a
	}
	if a.index != NONE && can_take(w, i, a.index) {
		scale := &w.insts[a.index]
		if n, ok := opt.constant_of(w.f, scale.b); ok {
			if scale.op == .Shl && n >= 0 && n <= 3 do a.shift = u32(n)
			else if scale.op == .Mul && (n == 1 || n == 2 || n == 4 || n == 8) do a.shift = intrinsics.count_trailing_zeros(u32(n))
			else do return a
			w.values[a.index].folded = true
			a.index = scale.a
		}
	}
	return a
}

// The sum, difference or product on the success edge can take the
// result of the operation that set the overflow flag.
checked_result :: proc(w: ^Writer, id: Id, fits: Block_Id) {
	if len(opt.preds_of(&w.shape, fits)) != 1 do return
	check := &w.insts[id]
	want: opt.Op = check.op == .Add_Over ? .Add : check.op == .Sub_Over ? .Sub : .Mul
	for v in w.blocks[fits].code.items {
		i := &w.insts[v]
		if i.op != want || i.kind != .Word do continue
		if (i.a == check.a && i.b == check.b) || (want != .Sub && i.a == check.b && i.b == check.a) {
			w.values[id].second = v
			w.values[v].folded = true
			return
		}
	}
}

operation :: proc(w: ^Writer, id: Id) -> Id {
	i := &w.insts[id]
	return i.op == .Branch && w.values[i.a].folded ? i.a : id
}

clobbers :: proc(w: ^Writer, i: ^opt.Inst) -> Mask {
	#partial switch i.op {
	case .Call, .Call_Ptr: return CALLER_SAVED
	case .Div, .Rem, .Udiv, .Urem: return bit(DX)
	case .Shl, .Shr, .Sar: return w.insts[i.b].op == .Const ? 0 : bit(CX)
	case .Mul_Over: return .Signed in i.flags ? 0 : bit(DX)
	}
	return 0
}
