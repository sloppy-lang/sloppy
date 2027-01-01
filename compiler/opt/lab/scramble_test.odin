package lab

import opt ".."

// Makes a function into another that does the same, in shapes that `read` never gives and a pass can: a value that goes through blocks' parameters, around a
// loop or swapped with another, an edge that's split, two that go to one block, a condition that's used twice and far from where it's made, an offset of more
// than 32 bits. `write` has to say all of that as a module does, and a pass has to take it.
//
// It's a number of small steps, each of which leaves the function doing what it did, whatever its values are.
scramble :: proc(f: ^opt.Function, rnd: ^Random) {
	memory: opt.Arena // of one step
	defer opt.arena_clear(&memory)
	context.allocator = opt.arena_allocator(&memory)
	s := Scrambler{f = f, rnd = rnd}
	for left := 4 + below(rnd, u64(8 + len(f.order.items) * 2)); left > 0; left -= 1 {
		opt.arena_empty(&memory)
		s.shape = opt.shape(f)
		switch below(rnd, 12) {
		case 0: split(&s)
		case 1: go_both_ways(&s, one_from(rnd, f.order.items))
		case 2: turn(&s)
		case 3, 4: through(&s)
		case 5: hoist(&s)
		case 6: reorder(&s)
		case 7: shift(&s)
		case: disguise(&s)
		}
	}
	for b in f.order.items {
		block := opt.get_block(f, b)
		if one_in(rnd, 8) do block.cold = !block.cold // which only says how often it runs
	}
}

@(private = "file")
Scrambler :: struct {
	f:     ^opt.Function,
	rnd:   ^Random,
	shape: opt.Shape,
	to:    Spot, // where something new goes. It's after what was put there, so more comes after that
}

// Before the instruction that's at `at` in a block's code.
@(private = "file")
Spot :: struct {
	block: opt.Block_Id,
	at:    int,
}

@(private = "file")
one_from :: proc(rnd: ^Random, all: []$T) -> T {
	return all[below(rnd, u64(len(all)))]
}

@(private = "file")
insert :: proc(f: ^opt.Function, list: ^opt.List($T), at: int, item: T) {
	opt.push(f.arena, list, item)
	copy(list.items[at + 1:], list.items[at:])
	list.items[at] = item
}

@(private = "file")
put_inst :: proc(s: ^Scrambler, inst: opt.Inst) -> opt.Id {
	made := inst
	made.block = s.to.block
	id := opt.make_inst(s.f, made)
	insert(s.f, &opt.get_block(s.f, s.to.block).code, s.to.at, id)
	s.to.at += 1
	return id
}

@(private = "file")
put :: proc(s: ^Scrambler, op: opt.Op, kind: opt.Kind, a: opt.Id, b := opt.NONE, c := opt.NONE, width: u8 = 0, flags := opt.Flags{}, imm: i64 = 0) -> opt.Id {
	return put_inst(s, {op = op, kind = kind, a = a, b = b, c = c, width = width, flags = flags, imm = imm})
}

// One that commutes.
@(private = "file")
either :: proc(s: ^Scrambler, op: opt.Op, kind: opt.Kind, a, b: opt.Id) -> opt.Id {
	return one_in(s.rnd, 2) ? put(s, op, kind, a, b) : put(s, op, kind, b, a)
}

// The last one in a block that everything in it can be used at. An Unwound stays right before its Branch.
@(private = "file")
last_spot :: proc(f: ^opt.Function, b: opt.Block_Id) -> Spot {
	code := opt.get_block(f, b).code.items
	last := len(code) - 1
	if last > 0 && opt.get(f, code[last - 1]).op == .Unwound do last -= 1
	return {b, last}
}

@(private = "file")
edges_of :: proc(f: ^opt.Function, b: opt.Block_Id) -> []opt.Edge {
	return opt.get_block(f, b).out[:opt.out_count(f, b)]
}

// What takes a value: an instruction, or an edge of the block that it ends.
@(private = "file")
Use :: struct {
	block: opt.Block_Id,
	at:    int, // the instruction, in the block's code
	what:  Taken_As,
	which: int, // of the arguments, or of what the edge gives
}

@(private = "file")
Taken_As :: enum {A, B, C, Argument, First_Edge, Second_Edge} // by the instruction, its call, or the edges of the block that it ends

@(private = "file")
inst_of :: proc(s: ^Scrambler, use: Use) -> ^opt.Inst {
	return opt.get(s.f, opt.get_block(s.f, use.block).code.items[use.at])
}

@(private = "file")
taken :: proc(s: ^Scrambler, use: Use) -> ^opt.Id {
	inst := inst_of(s, use)
	switch use.what {
	case .A: return &inst.a
	case .B: return &inst.b
	case .C: return &inst.c
	case .Argument: return &opt.get_call(s.f, inst).args[use.which]
	case .First_Edge: return &opt.get_block(s.f, use.block).out[0].args[use.which]
	case .Second_Edge: return &opt.get_block(s.f, use.block).out[1].args[use.which]
	}
	unreachable()
}

@(private = "file")
spot_before :: proc(s: ^Scrambler, use: Use) -> Spot {
	return {use.block, min(use.at, last_spot(s.f, use.block).at)}
}

// All of them in the blocks that this one is over, but for those that have to stay: what's for a Second, an Unwound, and sl_unwinding where that's read or
// written. ir.odin says that what's written there starts unwinding, and a pass knows it by its name.
@(private = "file")
uses :: proc(s: ^Scrambler, under := opt.Block_Id(0)) -> []Use {
	f := s.f
	found := make([dynamic]Use)
	for b in f.order.items {
		if !opt.is_over(&s.shape, under, b) do continue
		code := opt.get_block(f, b).code.items
		for id, i in code {
			inst := opt.get(f, id)
			if inst.op == .Second do continue
			for given, k in ([]opt.Id{inst.a, inst.b, inst.c})[:opt.OP_INFOS[inst.op].takes] {
				if given != opt.NONE && opt.get(f, given).op != .Unwound && !opt.is_flag(f, given) do append(&found, Use{b, i, Taken_As(k), 0})
			}
			if inst.op != .Call && inst.op != .Call_Ptr do continue
			call := opt.get_call(f, inst)
			for given, k in call.args[:call.sig.count] do if given != opt.NONE do append(&found, Use{b, i, .Argument, k})
		}
		for edge, e in edges_of(f, b) do for _, k in edge.args do append(&found, Use{b, len(code) - 1, e == 0 ? .First_Edge : .Second_Edge, k})
	}
	return found[:]
}

// Some value that's there already, a Bool or a word, or a constant.
@(private = "file")
some :: proc(s: ^Scrambler, truth: bool) -> opt.Id {
	look :: proc(found: ^[dynamic]opt.Id, f: ^opt.Function, id: opt.Id, truth: bool) {
		inst := opt.get(f, id)
		if inst.kind != .None && (inst.kind == .Bool) == truth && inst.op != .Unwound do append(found, id)
	}
	f := s.f
	found := make([dynamic]opt.Id)
	for b in f.order.items {
		if !opt.is_over(&s.shape, b, s.to.block) do continue
		block := opt.get_block(f, b)
		for id in block.params.items do look(&found, f, id, truth)
		for id in block.code.items[:b == s.to.block ? s.to.at : len(block.code.items)] do look(&found, f, id, truth)
	}
	for id in f.floats do if id != opt.NONE do look(&found, f, id, truth)
	if len(found) > 0 && !one_in(s.rnd, 4) do return one_from(s.rnd, found[:])
	return truth ? opt.constant(f, i64(below(s.rnd, 2)), .Bool) : number(s)
}

// Two that are compared. Where nothing's made in the block yet, one is often what was made last in the block above.
@(private = "file")
compared :: proc(s: ^Scrambler) -> opt.Id {
	OPS :: [?]opt.Op{.Lt, .Lt, .Lt, .Le, .Eq, .Ne, .Ult, .Ule}
	a := opt.NONE
	if up := s.shape.above[s.to.block]; s.to.at == 0 && up != opt.NOWHERE && !one_in(s.rnd, 4) {
		for id in opt.get_block(s.f, up).code.items do if opt.get(s.f, id).kind == .Word do a = id
	}
	if a == opt.NONE do a = some(s, false)
	b := one_in(s.rnd, 2) ? number(s) : some(s, false)
	ops := OPS
	return put(s, one_from(s.rnd, ops[:]), .Bool, a, b)
}

@(private = "file")
number :: proc(s: ^Scrambler) -> opt.Id {
	numbers := [?]i64{0, 1, 2, 3, 8, 24, 255, 256, 65535, 1 << 31, (1 << 31) - 1, 1 << 32, 1 << 40, max(i64)}
	is := one_in(s.rnd, 4) ? i64(next_random(s.rnd)) : one_from(s.rnd, numbers[:])
	return opt.constant(s.f, one_in(s.rnd, 2) ? is : -is)
}

// Has something take the value it takes from somewhere else.
@(private = "file")
disguise :: proc(s: ^Scrambler) {
	all := uses(s)
	if len(all) == 0 do return
	use := one_from(s.rnd, all)
	// same_word can turn an address into a word. If the offset is an
	// address too, that would leave only the offset as a possible base.
	if use.what == .A {
		inst := inst_of(s, use)
		if opt.is_address_sum(inst) && opt.get(s.f, inst.b).kind == .Address do return
	}
	s.to = spot_before(s, use)
	from := s.to.at
	was, bytes := taken(s, use)^, bytes_read(s, use)
	now: opt.Id
	if opt.get(s.f, was).kind == .Bool do now = same_bool(s, was)
	else if bytes < 8 && one_in(s.rnd, 2) do now = same_low(s, was, bytes)
	else do now = same_word(s, was)
	use.at += s.to.at - from
	taken(s, use)^ = now
}

// How many low bytes of the value are all that's read of it.
@(private = "file")
bytes_read :: proc(s: ^Scrambler, use: Use) -> u8 {
	inst := inst_of(s, use)
	#partial switch inst.op {
	case .Extend: return inst.width
	case .Store, .Swap, .Swap_Add, .Cas: if use.what != .A do return inst.width
	}
	return 8
}

@(private = "file")
same_bool :: proc(s: ^Scrambler, was: opt.Id) -> opt.Id {
	f, rnd := s.f, s.rnd
	is := opt.get(f, was)^
	yes, no := opt.constant(f, 1, .Bool), opt.constant(f, 0, .Bool)
	switch below(rnd, 9) {
	case 0: return put(s, .Ne, .Bool, put(s, .Extend, .Word, was, width = 1), opt.constant(f, 0))
	case 1: return put(s, .Eq, .Bool, put(s, .Eq, .Bool, was, no), no)
	case 2: return one_in(rnd, 2) ? either(s, .Eq, .Bool, was, yes) : either(s, .Ne, .Bool, was, no)
	case 3: return put(s, .Ne, .Bool, put(s, .Select, .Word, was, opt.constant(f, 1), opt.constant(f, 0)), opt.constant(f, 0))
	case 4: return put(s, .Select, .Bool, was, yes, no)
	case 5: return chosen(s, was)
	case 6:
		other := opt.Op.Nothing
		#partial switch is.op {
		case .Lt: other = .Le
		case .Le: other = .Lt
		case .Ult: other = .Ule
		case .Ule: other = .Ult
		}
		if other != .Nothing do return put(s, .Eq, .Bool, put(s, other, .Bool, is.b, is.a), no)
	case 7: // by a byte in memory that's 0 or something else
		room := opt.make_room(f, 8)
		byte := put(s, .Shl, .Word, put(s, .Extend, .Word, was, width = 1), opt.constant(f, i64(below(rnd, 8))))
		at := i64(below(rnd, 8))
		put(s, .Store, .None, room, byte, width = 1, imm = at)
		return put(s, .Ne, .Bool, put(s, .Load, .Word, room, width = 1, imm = at), opt.constant(f, 0))
	}
	return again(s, was)
}

// The same operation once more, where one can be. If it makes a NaN, another time that can be another one.
@(private = "file")
again :: proc(s: ^Scrambler, was: opt.Id) -> opt.Id {
	is := opt.get(s.f, was)^
	#partial switch is.op {
	case .Fadd, .Fsub, .Fmul, .Fdiv, .To_Float: return chosen(s, was)
	}
	return opt.has(is.op, {.Pure}) && !opt.has(is.op, {.Floating}) ? put_inst(s, is) : chosen(s, was)
}

// It, by a Select that has it either way, or that never gives the other.
@(private = "file")
chosen :: proc(s: ^Scrambler, was: opt.Id) -> opt.Id {
	f := s.f
	kind := opt.get(f, was).kind
	if one_in(s.rnd, 2) do return put(s, .Select, kind, some(s, true), was, was)
	other, x := some(s, kind == .Bool), some(s, false)
	yes := one_in(s.rnd, 2) ? opt.constant(f, 1, .Bool) : put(s, .Eq, .Bool, x, x)
	return put(s, .Select, kind == .Bool || opt.get(f, other).kind == kind ? kind : .Word, yes, was, other)
}

// Whether it could be made by adding to where something is in the frame. LLVM's unoptimized code is wrong if a number of nearly 32 bits is added there as
// well, as LLVM adds where that is in the frame to it without looking. Nothing a program does goes that far from its frame.
@(private = "file")
in_frame :: proc(f: ^opt.Function, id: opt.Id, steps := 6) -> bool {
	inst := opt.get(f, id)
	if inst.op == .Room || steps == 0 do return true
	return (inst.op == .Add || inst.op == .Sub) && (in_frame(f, inst.a, steps - 1) || in_frame(f, inst.b, steps - 1))
}

// A word to add to another and take away again, as an address is made of another and an index. And what kind their sum has, where it would have this one:
// `check` wants no address added to what may be a word one day.
@(private = "file")
added :: proc(s: ^Scrambler, was: opt.Id, kind: opt.Kind) -> (x: opt.Id, sum: opt.Kind) {
	f, rnd := s.f, s.rnd
	x = some(s, false)
	switch below(rnd, 4) {
	case 0:
		by := [?]i64{2, 3, 4, 8, 16, 24, -1, -8, 1 << 31, 1 << 33}
		x = put(s, .Mul, .Word, x, opt.constant(f, one_from(rnd, by[:])))
	case 1: x = put(s, .Shl, .Word, x, opt.constant(f, i64(below(rnd, 64))))
	case 2: // whether something overflows, as a word
		op := one_in(rnd, 3) ? opt.Op.Add_Over : one_in(rnd, 2) ? .Sub_Over : .Mul_Over
		y := some(s, false)
		over: opt.Id
		if one_in(rnd, 2) {
			over = put(s, op, .Bool, x, y, width = 8, flags = {.Signed})
		} else {
			sign := one_in(rnd, 2) ? opt.Flags{.Signed} : {}
			a, b := put(s, .Extend, .Word, x, width = 4, flags = sign), put(s, .Extend, .Word, y, width = 4, flags = sign)
			over = put(s, op, .Bool, a, b, width = 4, flags = sign)
		}
		x = put(s, .Extend, .Word, over, width = 1)
	}
	if opt.get(f, x).op == .Const && in_frame(f, was) do x = opt.constant(f, i64(below(rnd, 4096)))
	return x, opt.get(f, x).kind == .Address ? .Word : kind
}

// An Add that makes an address makes one of what its a is of. So the two aren't swapped then, and an address that's come to in another way, as the
// difference from a number, is made as a word.
@(private = "file")
add :: proc(s: ^Scrambler, kind: opt.Kind, a, b: opt.Id) -> opt.Id {
	return kind == .Address ? put(s, .Add, kind, a, b) : either(s, .Add, kind, a, b)
}

@(private = "file")
same_word :: proc(s: ^Scrambler, was: opt.Id) -> opt.Id {
	f, rnd := s.f, s.rnd
	kind := opt.get(f, was).kind == .Address && !one_in(rnd, 4) ? opt.Kind.Address : .Word
	switch below(rnd, 12) {
	case 0:
		x, sum := added(s, was, kind)
		return put(s, .Sub, sum, add(s, sum, was, x), x)
	case 1:
		x, sum := added(s, was, kind)
		return add(s, sum, put(s, .Sub, sum, was, x), x)
	case 2:
		x, _ := added(s, was, kind)
		return put(s, .Sub, .Word, x, put(s, .Sub, .Word, x, was))
	case 3:
		x := some(s, false)
		return either(s, .Xor, .Word, either(s, .Xor, .Word, was, x), x)
	case 4: return either(s, one_in(rnd, 2) ? .Add : .Or, .Word, was, opt.constant(f, 0))
	case 5: return put(s, one_in(rnd, 2) ? .And : .Or, .Word, was, was)
	case 6: return one_in(rnd, 2) ? either(s, .Mul, .Word, was, opt.constant(f, 1)) : put(s, .Shl, .Word, was, opt.constant(f, 0))
	case 7:
		bits := i64(next_random(rnd))
		op := one_in(rnd, 2) ? opt.Op.Or : .Add
		return either(s, op, .Word, put(s, .And, .Word, was, opt.constant(f, bits)), put(s, .And, .Word, was, opt.constant(f, ~bits)))
	case 8: // in two halves
		bytes := u8(1) << below(rnd, 3)
		bits := opt.constant(f, i64(bytes) * 8)
		high := put(s, .Shl, .Word, put(s, one_in(rnd, 2) ? .Shr : .Sar, .Word, was, bits), bits)
		return either(s, .Or, .Word, put(s, .Extend, .Word, was, width = bytes), high)
	case 9: // by way of memory that's the function's own
		size := 8 + 8 * i64(below(rnd, 3))
		room := opt.make_room(f, size)
		put(s, .Store, .None, room, was, width = 8, imm = size - 8)
		// An address that's made of others can be from before an object, and none in memory is. So from there it's a word.
		return put(s, .Load, opt.has(opt.get(f, was).op, {.Floating, .Reads}) ? kind : .Word, room, width = 8, imm = size - 8)
	case 10: return chosen(s, was)
	}
	return again(s, was)
}

// Another word with the same low bytes.
@(private = "file")
same_low :: proc(s: ^Scrambler, was: opt.Id, bytes: u8) -> opt.Id {
	bits := opt.constant(s.f, i64(bytes) * 8)
	above := put(s, .Shl, .Word, some(s, false), bits)
	switch below(s.rnd, 5) {
	case 0: return either(s, .Add, .Word, was, above)
	case 1: return put(s, .Sub, .Word, was, above)
	case 2: return either(s, .Xor, .Word, was, above)
	case 3: return either(s, .Or, .Word, put(s, .Extend, .Word, was, width = bytes), above)
	}
	x := put(s, .Mul, .Word, either(s, .Add, .Word, was, above), opt.constant(s.f, 3))
	return put(s, .Mul, .Word, x, opt.constant(s.f, -0x5555555555555555)) // which makes 1 of 3
}

// Moves a number between an address and what's added to it where it's read or written.
@(private = "file")
shift :: proc(s: ^Scrambler) {
	f := s.f
	all := make([dynamic]Use)
	for use in uses(s) do if op := inst_of(s, use).op; use.what == .A && (op == .Load || op == .Store) do append(&all, use)
	if len(all) == 0 do return
	use := one_from(s.rnd, all[:])
	was := taken(s, use)^
	if is := opt.get(f, was); one_in(s.rnd, 2) && is.op == .Add {
		if number, known := opt.constant_of(f, is.b); known {
			inst_of(s, use).imm += number
			taken(s, use)^ = is.a
			return
		}
	}
	numbers := [?]i64{1, 8, -8, 4096, (1 << 31) - 1, -(1 << 31), 1 << 31, 1 << 40}
	number := one_from(s.rnd, in_frame(f, was) ? numbers[:4] : numbers[:])
	s.to = spot_before(s, use)
	now := put(s, .Add, .Address, was, opt.constant(f, number))
	use.at += 1
	taken(s, use)^ = now
	inst_of(s, use).imm -= number
}

// Makes something earlier than it is, in a block that every way there goes through.
@(private = "file")
hoist :: proc(s: ^Scrambler) {
	f := s.f
	b := one_from(s.rnd, f.order.items)
	code := &opt.get_block(f, b).code
	i := int(below(s.rnd, u64(len(code.items))))
	id := code.items[i]
	inst := opt.get(f, id)
	if !opt.has(inst.op, {.Pure}) || opt.has(inst.op, {.Guarded}) do return
	above := make([dynamic]opt.Block_Id)
	search: for up := s.shape.above[b]; up != opt.NOWHERE; up = s.shape.above[up] {
		for ids in opt.takes(f, inst) do for a in ids {
			if a == opt.NONE do continue
			is := opt.get(f, a)
			if !opt.has(is.op, {.Floating}) && !opt.is_over(&s.shape, is.block, up) do break search
		}
		append(&above, up)
	}
	if len(above) == 0 do return
	copy(code.items[i:], code.items[i + 1:])
	code.items = code.items[:len(code.items) - 1]
	to := last_spot(f, one_from(s.rnd, above[:]))
	insert(f, &opt.get_block(f, to.block).code, to.at, id)
	inst.block = to.block
}

// Takes a value into a block as a parameter, which is given it on every way there, and has some of what's after take that. A value that's a parameter of the
// block already can change places with that around a loop.
@(private = "file")
through :: proc(s: ^Scrambler) {
	f := s.f
	if len(f.order.items) < 2 do return
	b := one_from(s.rnd, f.order.items[1:])
	params := &opt.get_block(f, b).params
	like := -1 // or which of its parameters
	if len(params.items) > 0 && one_in(s.rnd, 2) do like = int(below(s.rnd, u64(len(params.items))))
	s.to = last_spot(f, s.shape.above[b])
	was := like >= 0 ? params.items[like] : some(s, one_in(s.rnd, 3))
	now := opt.make_inst(f, {op = .Phi, kind = opt.get(f, was).kind, block = b})
	opt.push(f.arena, params, now)
	last := len(params.items) - 1
	for pred in opt.preds_of(&s.shape, b) {
		edge := &opt.get_block(f, pred.from).out[pred.edge]
		args := opt.arena_make(f.arena, opt.Id, last + 1)
		copy(args, edge.args)
		args[last] = like >= 0 ? edge.args[like] : was
		edge.args = args
	}
	for use in uses(s, b) do if taken(s, use)^ == was && one_in(s.rnd, 2) do taken(s, use)^ = now
	if last == 0 do return
	other := below(s.rnd, u64(last)) // and it's another of them, not always the last
	params.items[other], params.items[last] = params.items[last], params.items[other]
	for pred in opt.preds_of(&s.shape, b) {
		args := opt.get_block(f, pred.from).out[pred.edge].args
		args[other], args[last] = args[last], args[other]
	}
}

// Puts a block on an edge, with nothing in it but maybe a comparison.
@(private = "file")
split :: proc(s: ^Scrambler) {
	f := s.f
	at := int(below(s.rnd, u64(len(f.order.items))))
	from := f.order.items[at]
	count := opt.out_count(f, from)
	if count == 0 do return
	e := below(s.rnd, u64(count))
	made := opt.new_block(f)
	opt.add_inst(f, made, {op = .Jump})
	edge := &opt.get_block(f, from).out[e]
	opt.get_block(f, made).out[0] = edge^
	edge^ = {to = made}
	insert(f, &f.order, at + 1, made)
	if one_in(s.rnd, 2) do return
	s.shape = opt.shape(f)
	go_both_ways(s, made)
}

// Has what only goes to one block go there by either way out of a Branch.
@(private = "file")
go_both_ways :: proc(s: ^Scrambler, from: opt.Block_Id) {
	f := s.f
	if opt.end_of(f, from).op != .Jump do return
	s.to = last_spot(f, from)
	truth := one_in(s.rnd, 3) ? some(s, true) : compared(s)
	end, block := opt.end_of(f, from), opt.get_block(f, from)
	end.op, end.a = .Branch, truth
	block.out[1] = {block.out[0].to, opt.arena_make(f.arena, opt.Id, len(block.out[0].args))}
	copy(block.out[1].args, block.out[0].args)
}

// Asks for the opposite, and goes the other way.
@(private = "file")
turn :: proc(s: ^Scrambler) {
	f := s.f
	from := one_from(s.rnd, f.order.items)
	asked := opt.end_of(f, from).a
	if opt.end_of(f, from).op != .Branch || opt.get(f, asked).op == .Unwound do return
	s.to = last_spot(f, from)
	no := put(s, .Eq, .Bool, asked, opt.constant(f, 0, .Bool))
	opt.end_of(f, from).a = no
	out := &opt.get_block(f, from).out
	out[0], out[1] = out[1], out[0]
}

// Another order of the blocks that's as good.
@(private = "file")
reorder :: proc(s: ^Scrambler) {
	f := s.f
	waits := make([]int, len(f.blocks.items)) // how many edges it comes after, which is all but those of a loop
	is_back :: proc(s: ^Scrambler, from, to: opt.Block_Id) -> bool {return s.shape.place[to] <= s.shape.place[from]}
	for b in f.order.items do for edge in edges_of(f, b) do if !is_back(s, b, edge.to) do waits[edge.to] += 1
	ready, made := make([dynamic]opt.Block_Id), make([dynamic]opt.Block_Id)
	append(&ready, 0)
	for len(ready) > 0 {
		i := int(below(s.rnd, u64(len(ready))))
		b := ready[i]
		ordered_remove(&ready, i)
		append(&made, b)
		for edge in edges_of(f, b) {
			if is_back(s, b, edge.to) do continue
			waits[edge.to] -= 1
			if waits[edge.to] == 0 do append(&ready, edge.to)
		}
	}
	copy(f.order.items, made[:])
}
