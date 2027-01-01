package opt

import "core:fmt"
import "core:strings"

// A module's function as ir.odin has one. It has to be one the compiler verified. The slots become values, the narrow operations the word's, a checked ADD an
// Add_Over that's branched on and an Add where it fits, GUARD an Unwound that's branched on, and BYTE_AT a call whose result is compared to 0. SOME, NONE,
// PAIR and UNWIND are Return and Return_Two. LOOP and DEFER_PUSH are gone.
//
// It goes over the code twice: once to find where blocks start and what puts something in each slot, and once to make the instructions.
//
// The compiler's verifiers hold the code to an order that makes this simple. Only a JUMP goes back, and only to a LOOP. So the blocks are in the order that
// ir.odin wants already, and when one is come to, all that goes there has been gone over, but for the jumps back.
//
// What a LOAD gives is looked for up from where it is, once it's asked for, as in "Simple and Efficient Construction of Static Single Assignment Form" by
// Braun and others: what was put in the slot last, or a parameter where that depends on the way. Where in the code something is put in the slot says which
// blocks and loops can be passed by, as nothing in them does. So few parameters turn out to have one value, which `tidy` takes out, and nothing is kept for
// each slot and block.
read :: proc(from: ^Lab_Fn, arena: ^Arena) -> (f: ^Function, problem: Problem) {
	f = without_blocks(arena, from.sig, len(from.code) + len(from.code) / 4 + 8)
	f.from = from
	r := Reader{f = f, code = from.code, ats = scratch(At, len(from.code), NOT_SEEN)}
	look(&r) or_return
	blocks := number(&r)
	r.places = scratch(Place, blocks + 1, NOT_MADE)
	f.blocks = {arena_some(arena, Block, blocks), u32(blocks)}
	f.order = {arena_some(arena, Block_Id, blocks), u32(blocks)}
	for &block, i in f.blocks.items {
		block = NO_BLOCK
		f.order.items[i] = Block_Id(i)
	}
	begin(&r, 0, 0)
	for &ins, i in r.code {
		at := &r.ats[i]
		if !at.reached do continue
		if at.starts {
			if r.open do jump(&r, at.block) or_return
			begin(&r, at.block, u32(i), at.until)
		}
		one(&r, u32(i), &ins) or_return
	}
	turn(&r) or_return
	give(&r)
	cool(f)
	tidy(f) or_return
	return
}

// What's known of each instruction of the code.
@(private = "file")
At :: struct {
	value:         Id, // what it makes. Of a SLOT and a STORE, what's in the slot after it
	block:         Block_Id, // the one that starts with it
	before, after: u32, // of a SLOT and a STORE, what puts something in the same slot before it and after it in the code
	last:          u32, // of a SLOT, the last of those in what has been gone over
	met:           u32, // of a SLOT, the first of its `mets`
	until:         u32, // of a loop's LOOP, the last instruction that can run before a jump back to it
	reached:       bool, // something comes to it
	starts:        bool, // something goes to it, or it comes after a branch, so a block starts with it
	splits:        bool, // a checked operation: a block starts after it where what it makes fits
	ends:          bool, // a call that never comes back, so its block ends there
}
@(private = "file")
NOT_SEEN :: At{block = NOWHERE, before = NO_PLACE, after = NO_PLACE, last = NO_PLACE, met = NO_PLACE}

// An edge into a block, and which is the next one into the same block. The jumps back to a loop's head come after the others.
@(private = "file")
Way_In :: struct {
	from: Block_Id,
	edge: u32,
	next: u32,
}

// What's known of each block.
@(private = "file")
Place :: struct {
	start:       u32, // its first instruction. It ends where the block after it starts
	above:       Block_Id, // the last block that every way here goes through
	first, last: u32, // the ways here
	until:       u32, // of a loop's head, as in At
	single:      bool, // there's one way here, but for jumps back
	apart:       bool, // a loop starts between `above` and here that has blocks after here
	warm:        bool, // something goes here that isn't a panic or a cleanup
}
@(private = "file")
NOT_MADE :: Place{start = NO_PLACE, above = NOWHERE, first = NO_PLACE, last = NO_PLACE}

// What a slot has in it where a block starts, once that had to be found out.
@(private = "file")
Met :: struct {
	block: Block_Id,
	value: Id,
	next:  u32,
}

// A parameter that was made for a slot, and what each way to its block gives it, from given[first]. A way that isn't among those is a jump back in a loop that
// puts nothing there, and gives it itself.
@(private = "file")
Param :: struct {
	id:           Id,
	block:        Block_Id,
	index:        u32, // which of the block's parameters it is
	slot, put:    u32, // what it's for, and what put something there last before the block
	first, count: u32, // none, of one in a loop that changes it, until all jumps back are there
}

// A block that has to know what each way to it brings: which is asked now, and where in `brought` what they did starts.
@(private = "file")
Asked :: struct {
	block:           Block_Id,
	way, put, first: u32,
}

@(private = "file")
Reader :: struct {
	f:              ^Function,
	code:           []Lab_Inst,
	ats:            []At,
	places:         []Place,
	ways:           [dynamic]Way_In,
	mets:           [dynamic]Met,
	params:         [dynamic]Param,
	asked:          [dynamic]Asked,
	given, brought: [dynamic]Id,
	loops:          [dynamic]Block_Id, // those that have blocks after here, the last one to start last
	block:          Block_Id, // the block that's being made
	open:           bool, // and whether it has no end yet
}

// Nothing the compiler verified comes to this, but for a loop that's gone into in two places, which it never makes.
@(private = "file")
broken :: proc(r: ^Reader, what: string) -> Problem {
	return fmt.aprintf("read: %s: %s", r.f.sig.name == nil ? "?" : r.f.sig.name, what)
}

// The first time over the code: what can run, where blocks start, where loops end, and what puts something in each slot.
@(private = "file")
look :: proc(r: ^Reader) -> Problem {
	here := true
	calls := 0
	for &ins, i in r.code {
		i, at := u32(i), &r.ats[i]
		here = here || at.starts
		if !here do continue // it comes after a TRAP or a call that never comes back, or only something like that goes to it
		at.reached = true
		if ins.callee != nil do calls += 1 // a Guard leaves room for calls copied by the inliner
		#partial switch ins.op {
		case .Slot: at.last = i
		case .Store:
			if u32(ins.a) >= i || r.ats[ins.a].last == NO_PLACE do return broken(r, "it stores to what's no slot")
			last := &r.ats[ins.a].last
			at.before = last^
			r.ats[last^].after = i
			last^ = i
		case .Jump:
			goes(r, i, ins.target) or_return
			here = false
		case .When, .Unless, .Guard, .Byte_At:
			goes(r, i, i + 1) or_return
			goes(r, i, ins.target) or_return
		case .Add, .Sub, .Mul:
			at.splits = true
			goes(r, i, ins.target) or_return
		case .Call, .Panic:
			at.ends = ins.callee != nil && !comes_back(ins.callee)
			here = !at.ends
		case .Return, .Some, .None, .Pair, .Unwind, .Trap: here = false
		}
	}
	if here do return broken(r, "its code ends before it returns")
	reserve_list(r.f.arena, &r.f.calls, calls)
	return nil
}

@(private = "file")
goes :: proc(r: ^Reader, i: u32, #any_int to: u32) -> Problem {
	if int(to) >= len(r.ats) do return broken(r, "it goes to where there's no code")
	at := &r.ats[to]
	if to <= i {
		if !at.reached do return broken(r, "a loop that's only gone into from below")
		at.until = i // the last jump back to it is left here
	}
	at.starts = true
	return nil
}

// Numbers the blocks as they are in the code, and says how many there are. Nothing goes back to where the function starts, so one that starts with a loop has a
// block before it.
@(private = "file")
number :: proc(r: ^Reader) -> (next: Block_Id) {
	loops: [dynamic]u32
	if r.ats[0].starts do next = 1
	for &at, i in r.ats {
		if !at.reached do continue
		if at.starts || i == 0 {
			at.block = next
			next += 1
		}
		if at.until != 0 do append(&loops, u32(i))
		if at.splits do next += 1
	}
	// The blocks of a loop inside another can come after the other's last jump back, and are part of both. So a loop goes on for as long as each that starts in
	// it. This goes from the last to the first, with those that are in none of the ones gone over after them, the nearest last.
	outer: [dynamic]u32
	#reverse for loop in loops {
		until := &r.ats[loop].until
		for len(outer) > 0 && outer[len(outer) - 1] <= until^ do until^ = max(until^, r.ats[pop(&outer)].until)
		append(&outer, loop)
	}
	return
}

// Starts the next block. `until` is where the loop it's the head of ends.
@(private = "file")
begin :: proc(r: ^Reader, b: Block_Id, start: u32, until: u32 = 0) {
	r.block, r.open = b, true
	place := &r.places[b]
	place.start, place.until = start, until
	place.single = place.first != NO_PLACE && r.ways[place.first].next == NO_PLACE
	for w := place.first; w != NO_PLACE; w = r.ways[w].next { // as `shape` does
		way := r.ways[w].from
		if place.above == NOWHERE do place.above = way
		for place.above != way {
			later := place.above > way ? &place.above : &way
			later^ = r.places[later^].above
		}
	}
	for len(r.loops) > 0 && r.places[r.loops[len(r.loops) - 1]].until < start do pop(&r.loops)
	place.apart = b != 0 && len(r.loops) > 0 && r.loops[len(r.loops) - 1] > place.above
	if until != 0 do append(&r.loops, b)
	get_block(r.f, b).cold = b != 0 && !place.warm
}

// Ends the block that's being made.
@(private = "file")
end :: proc(r: ^Reader, op: Op, a := NONE, b := NONE) {
	add(r, {op = op, a = a, b = b})
	r.open = false
}

// After a call that never comes back. The compiler has more code after one, as it writes the same for a panic that a task can catch. With that LLVM would keep
// what it needs in registers that this function then has to save, and what a check finds out wouldn't hold after the check.
@(private = "file")
end_there :: proc(r: ^Reader) {
	get_block(r.f, r.block).cold = true
	end(r, .Trap)
}

@(private = "file")
go :: proc(r: ^Reader, edge: u32, to: Block_Id, failing := false) -> Problem {
	block := get_block(r.f, r.block)
	block.out[edge].to = to
	place := &r.places[to]
	way := u32(len(r.ways))
	append(&r.ways, Way_In{r.block, edge, NO_PLACE})
	if place.last == NO_PLACE do place.first = way
	else do r.ways[place.last].next = way
	place.last = way
	if to > r.block {
		place.warm = place.warm || !(failing || block.cold)
		return nil
	}
	above := r.block
	for above > to do above = r.places[above].above
	if above != to do return broken(r, "a loop that's gone into in two places")
	get_block(r.f, to).head = true
	return nil
}

@(private = "file")
jump :: proc(r: ^Reader, to: Block_Id) -> Problem {
	end(r, .Jump)
	return go(r, 0, to)
}

// To one if it's so and to the other if it isn't. `failing` says that the first is for a panic.
@(private = "file")
branch :: proc(r: ^Reader, so: Id, yes, no: Block_Id, failing := false) -> Problem {
	if yes == no do return jump(r, yes)
	end(r, .Branch, so)
	go(r, 0, yes, failing) or_return
	return go(r, 1, no)
}

// One more in the block that's being made.
@(private = "file")
add :: proc(r: ^Reader, inst: Inst) -> Id {
	return add_inst(r.f, r.block, inst)
}

// What an instruction made: as it is, and as the word or the Bool that it's taken as. The compiler has one stand for the other.
@(private = "file")
of :: proc(r: ^Reader, #any_int i: int) -> (id: Id, problem: Problem) {
	if i < len(r.code) && r.code[i].op != .Slot && r.code[i].op != .Store do id = r.ats[i].value
	if id == NONE do problem = broken(r, "it takes what makes no value")
	return
}

@(private = "file")
as_word :: proc(r: ^Reader, id: Id) -> Id {
	return get(r.f, id).kind == .Bool ? add(r, {op = .Extend, kind = .Word, a = id, width = 1}) : id
}

// A word that's tested is tested whole, as both writers do it for a WHEN and an UNLESS. What the compiler gives a call for a Bool, or returns for one, is a
// Bool already.
@(private = "file")
as_bool :: proc(r: ^Reader, id: Id) -> Id {
	return get(r.f, id).kind == .Bool ? id : add(r, {op = .Ne, kind = .Bool, a = id, b = constant(r.f, 0)})
}

@(private = "file")
word :: proc(r: ^Reader, #any_int i: int) -> (id: Id, problem: Problem) {
	id = of(r, i) or_return
	return as_word(r, id), nil
}

// The two that an instruction takes as its a and b.
@(private = "file")
words :: proc(r: ^Reader, ins: ^Lab_Inst) -> (a, b: Id, problem: Problem) {
	a = word(r, ins.a) or_return
	b = word(r, ins.b) or_return
	return
}

@(private = "file")
word_kind :: proc(kind: Lab_Kind) -> Kind {
	return kind == .Str || kind == .Obj ? .Address : .Word
}

// What's in a slot at the end of a block, or as far as the block has got. `put` is what puts something there: the last that does before that end, or one after
// it. A parameter that's made for it is of this kind.
@(private = "file")
held :: proc(r: ^Reader, slot: u32, at: Block_Id, put: u32, kind: Kind) -> (id: Id, problem: Problem) {
	at, put := at, put
	for {
		is := up(r, slot, &at, &put, kind) or_return
		if is == NONE {
			append(&r.asked, Asked{at, r.places[at].first, put, u32(len(r.brought))})
			at = r.ways[r.places[at].first].from
			continue
		}
		// That's what one of the ways to the block that was asked last brings. If none was, it's what's wanted.
		for {
			if len(r.asked) == 0 do return is, nil
			last := &r.asked[len(r.asked) - 1]
			append(&r.brought, is)
			next := r.ways[last.way].next
			if next != NO_PLACE && r.ways[next].from < last.block {
				last.way = next
				at, put = r.ways[next].from, last.put
				break
			}
			is = meet(r, slot, last^, kind)
			resize(&r.brought, last.first)
			pop(&r.asked)
		}
	}
}

// Goes up from the end of a block to where it's known what's in a slot. If that's a block where it depends on the way there, it's NONE, and `at` is that block.
@(private = "file")
up :: proc(r: ^Reader, slot: u32, at: ^Block_Id, put: ^u32, kind: Kind) -> (id: Id, problem: Problem) {
	for {
		for put^ != NO_PLACE && put^ >= r.places[at^ + 1].start do put^ = r.ats[put^].before
		if put^ == NO_PLACE do return NONE, broken(r, "a slot that's loaded before there's something in it")
		place := &r.places[at^]
		if put^ >= place.start do return r.ats[put^].value, nil
		// Nothing in this block. If something in the loop it's the head of is, each turn can start with something else.
		turns := place.until != 0 && r.ats[put^].after <= place.until
		if !turns && (place.single || put^ < r.places[place.above + 1].start && !place.apart) {
			at^ = place.above // nothing after that block puts something there on a way here
			continue
		}
		for m := r.ats[slot].met; m != NO_PLACE; m = r.mets[m].next do if r.mets[m].block == at^ do return r.mets[m].value, nil
		return turns ? remember(r, slot, at^, param(r, slot, at^, put^, kind)) : NONE, nil
	}
}

// What a block starts with in a slot, of what each way there brought.
@(private = "file")
meet :: proc(r: ^Reader, slot: u32, asked: Asked, kind: Kind) -> Id {
	brought := r.brought[asked.first:]
	same := true
	for id in brought do same = same && id == brought[0]
	if same do return remember(r, slot, asked.block, brought[0])
	id := param(r, slot, asked.block, asked.put, kind)
	r.params[len(r.params) - 1].count = u32(len(brought))
	append(&r.given, ..brought)
	return remember(r, slot, asked.block, id)
}

@(private = "file")
remember :: proc(r: ^Reader, slot: u32, at: Block_Id, is: Id) -> Id {
	append(&r.mets, Met{at, is, r.ats[slot].met})
	r.ats[slot].met = u32(len(r.mets) - 1)
	return is
}

@(private = "file")
param :: proc(r: ^Reader, slot: u32, at: Block_Id, put: u32, kind: Kind) -> Id {
	id := make_inst(r.f, {op = .Phi, kind = kind, block = at})
	params := &get_block(r.f, at).params
	append(&r.params, Param{id = id, block = at, index = u32(len(params.items)), slot = slot, put = put, first = u32(len(r.given))})
	push(r.f.arena, params, id)
	return id
}

// Finds what's given to the parameters of loops that change them, now that all jumps back are there. That can make more of them.
@(private = "file")
turn :: proc(r: ^Reader) -> Problem {
	for p := 0; p < len(r.params); p += 1 {
		param := r.params[p]
		if param.count != 0 do continue
		to := len(r.given)
		for w := r.places[param.block].first; w != NO_PLACE; w = r.ways[w].next do append(&r.given, NONE)
		r.params[p].first, r.params[p].count = u32(to), u32(len(r.given) - to)
		for w := r.places[param.block].first; w != NO_PLACE; w = r.ways[w].next {
			put := param.put
			end := r.places[r.ways[w].from + 1].start
			for r.ats[put].after < end do put = r.ats[put].after
			is := held(r, param.slot, r.ways[w].from, put, get(r.f, param.id).kind) or_return
			r.given[to] = is
			to += 1
		}
	}
	return nil
}

// Puts what the parameters are given in the edges, now that it's known how many there are.
@(private = "file")
give :: proc(r: ^Reader) {
	for param in r.params {
		i: u32
		for w := r.places[param.block].first; w != NO_PLACE; w = r.ways[w].next {
			edge := &get_block(r.f, r.ways[w].from).out[r.ways[w].edge]
			if edge.args == nil do edge.args = arena_make(r.f.arena, Id, len(get_block(r.f, param.block).params.items))
			edge.args[param.index] = i < param.count ? r.given[param.first + i] : param.id
			i += 1
		}
	}
}

// A block that only leads to cold ones is cold too. The others were found as they were made.
@(private = "file")
cool :: proc(f: ^Function) {
	#reverse for &block, b in f.blocks.items {
		outs := block.out[:out_count(f, Block_Id(b))]
		cold := len(outs) > 0
		for edge in outs do cold = cold && edge.to > Block_Id(b) && get_block(f, edge.to).cold
		block.cold = block.cold || cold
	}
}

// The runtime's functions that start a panic or never come back. What runs after a call of one hardly ever does.
@(private = "file")
panics :: proc(name: string) -> bool {
	if !strings.has_prefix(name, "sl_") do return name == "abort"
	return strings.has_prefix(name, "sl_panic") || strings.contains(name, "_unfit") || name == "sl_invariant_failed"
}

@(private = "file")
call :: proc(r: ^Reader, ins: ^Lab_Inst, op: Op, target := NONE) -> (id: Id, problem: Problem) {
	f, sig := r.f, ins.callee
	if !lab_has_signature(ins) do return NONE, broken(r, "invalid call signature")
	is := new_call(sig, raw_data(arena_make(f.arena, Id, sig.count)))
	for kind, j in sig.params[:sig.count] {
		if kind == .Addr {
			if j >= len(is.text) || ins.text[j] == nil do return NONE, broken(r, "missing address argument")
			is.text[j] = ins.text[j]
			continue
		}
		if ins.args == nil do return NONE, broken(r, "missing call arguments")
		if kind == .Bool do is.args[j] = as_bool(r, of(r, ins.args[j]) or_return)
		else do is.args[j] = word(r, ins.args[j]) or_return
	}
	if ins.op == .Call || ins.op == .Call_Ptr do is.variadic = u8(ins.value)
	if op == .Call do is.effects = effects_of(sig)
	push(f.arena, &f.calls, is)
	id = add(r, {op = op, kind = kind_of(sig.result), a = target, c = Id(len(f.calls.items) - 1)})
	if op == .Call && panics(string(sig.name)) do get_block(f, r.block).cold = true
	return
}

// a + b * scale, or a - b.
@(private = "file")
offset :: proc(r: ^Reader, ins: ^Lab_Inst) -> (id: Id, problem: Problem) {
	a, b := words(r, ins) or_return
	kind := word_kind(ins.kind)
	if ins.value == -1 do return add(r, {op = .Sub, kind = kind, a = a, b = b}), nil
	if ins.value != 1 do b = add(r, {op = .Mul, kind = .Word, a = b, b = constant(r.f, ins.value)})
	return add(r, {op = .Add, kind = kind, a = a, b = b}), nil
}

@(private = "file")
compare :: proc(r: ^Reader, ins: ^Lab_Inst) -> (id: Id, problem: Problem) {
	a := of(r, ins.a) or_return
	b := of(r, ins.b) or_return
	same := ins.op == .Eq || ins.op == .Ne
	if !same || get(r.f, a).kind != get(r.f, b).kind { // two Bools are the same or not without being words
		a = as_word(r, a)
		b = as_word(r, b)
	}
	op: Op
	#partial switch ins.op {
	case .Eq: op = .Eq
	case .Ne: op = .Ne
	case .Lt: op = .Lt
	case .Le: op = .Le
	case .Gt: op, a, b = .Lt, b, a
	case .Ge: op, a, b = .Le, b, a
	case .Ult: op = .Ult
	case .Ule: op = .Ule
	}
	id = add(r, {op = op, kind = .Bool, a = a, b = b})
	return ins.kind == .Bool ? id : as_word(r, id), nil
}

// The word's operation. Of the ones on N bytes:
//
// The low N bytes of a sum, a difference, a product, an AND, an OR, an XOR and a SHL come from the low N bytes of what they're made of alone. So the word's
// makes the same there as the narrow one, whatever is above, and nothing reads more than that of it.
//
// A SHR is given a number with zeros above its N bytes, and the word's brings in the same zeros, by up to 8N - 1. A SAR's has its sign above, which is what
// comes in. A DIV or a REM is given two numbers that are extended, so as words they are the same two numbers. What's made of them has no more digits, as it's
// never the least number by -1, and is extended the same way. Without a sign the words are at least 0, but Udiv says so.
@(private = "file")
arithmetic :: proc(r: ^Reader, ins: ^Lab_Inst) -> (id: Id, problem: Problem) {
	a, b := words(r, ins) or_return
	narrow := ins.few[0] == 1 || ins.few[0] == 2 || ins.few[0] == 4
	natural := narrow && ins.few[1] != 1
	is := Inst{kind = .Word, a = a, b = b}
	#partial switch ins.op {
	case .And: is.op = .And
	case .Or: is.op = .Or
	case .Xor: is.op = .Xor
	case .Wmul: is.op = .Mul
	case .Shl: is.op = .Shl
	case .Shr: is.op = .Shr
	case .Sar: is.op = .Sar
	case .Div: is.op, is.width = natural ? .Udiv : .Div, narrow ? 4 : 8
	case .Rem: is.op, is.width = natural ? .Urem : .Rem, narrow ? 4 : 8
	case .Udiv: is.op, is.width = .Udiv, 8
	case .Urem: is.op, is.width = .Urem, 8
	}
	return add(r, is), nil
}

// A checked operation: whether it fits, and what it makes where it does, in a block that only that goes to. Of 4 bytes, the two are extended from them, so
// where it fits it's the number that the words make.
@(private = "file")
checked :: proc(r: ^Reader, i: u32, ins: ^Lab_Inst) -> (id: Id, problem: Problem) {
	a, b := words(r, ins) or_return
	over := Inst{kind = .Bool, width = ins.few[0] == 4 ? 4 : 8, a = a, b = b}
	if over.width == 8 || ins.few[1] != 0 do over.flags = {.Signed}
	is := Inst{kind = .Word, a = a, b = b}
	#partial switch ins.op {
	case .Add: over.op, is.op = .Add_Over, .Add
	case .Sub: over.op, is.op = .Sub_Over, .Sub
	case .Mul: over.op, is.op = .Mul_Over, .Mul
	}
	fits := r.block + 1
	branch(r, add(r, over), r.ats[ins.target].block, fits, true) or_return
	begin(r, fits, i + 1)
	return add(r, is), nil
}

@(private = "file")
floats :: proc(r: ^Reader, ins: ^Lab_Inst) -> (id: Id, problem: Problem) {
	if ins.value < 0 || ins.value > 7 do return NONE, broken(r, "an operation on floats that's none")
	a, b := words(r, ins) or_return
	op := Op(i64(Op.Fadd) + ins.value) // they're in the same order
	return add(r, {op = op, kind = ins.value < 4 ? .Word : .Bool, width = u8(ins.few[0]), a = a, b = b}), nil
}

@(private = "file")
convert :: proc(r: ^Reader, ins: ^Lab_Inst) -> (id: Id, problem: Problem) {
	a := word(r, ins.a) or_return
	from, to := ins.few[0], ins.few[1]
	if ins.value == 0 do return add(r, {op = .From_Int, kind = .Word, width = u8(to), a = a}), nil
	if ins.value == 1 do return add(r, {op = .To_Int, kind = .Word, width = u8(from), a = a, imm = i64(to)}), nil
	return from == to ? a : add(r, {op = .To_Float, kind = .Word, width = u8(from), a = a, imm = i64(to)}), nil
}

// Only what gives a word has a sign to bring down. The compiler's reads of a Bool or of 8 bytes can have anything in few[1].
@(private = "file")
load :: proc(r: ^Reader, ins: ^Lab_Inst) -> (id: Id, problem: Problem) {
	is := Inst{op = .Load, kind = .Word, width = u8(ins.few[0]), imm = ins.value}
	is.a = word(r, ins.a) or_return
	if is.width == 8 do is.kind = word_kind(ins.kind)
	if ins.kind == .I64 && is.width < 8 && ins.few[1] != 0 do is.flags += {.Signed}
	if ins.few[2] != 0 do is.flags += {.Atomic}
	id = add(r, is)
	return ins.kind == .Bool ? as_bool(r, id) : id, nil
}

@(private = "file")
store :: proc(r: ^Reader, ins: ^Lab_Inst) -> Problem {
	a := word(r, ins.a) or_return
	b := of(r, ins.b) or_return
	if ins.few[0] != 1 do b = as_word(r, b)
	add(r, {op = .Store, width = u8(ins.few[0]), a = a, b = b, imm = ins.value})
	return nil
}

// Returns these. What isn't given is 0.
@(private = "file")
give_back :: proc(r: ^Reader, a := NONE, b := NONE) {
	result := r.f.sig.result
	if result == .Void {
		end(r, .Return)
		return
	}
	zero := constant(r.f, 0, two_words(result) ? .Word : kind_of(result))
	first := a == NONE ? zero : a
	if two_words(result) do end(r, .Return_Two, first, b == NONE ? zero : b)
	else do end(r, .Return, first)
}

@(private = "file")
one :: proc(r: ^Reader, i: u32, ins: ^Lab_Inst) -> Problem {
	f, at := r.f, &r.ats[i]
	switch ins.op {
	case .Loop, .Defer_Push:
	case .Arg:
		if ins.a >= u16(f.sig.count) do return broken(r, "an argument that isn't there")
		at.value = floating(f, {op = .Param, kind = kind_of(f.sig.params[ins.a]), imm = i64(ins.a)})
	case .Const:
		if ins.kind == .Bool do at.value = constant(f, ins.value != 0 ? 1 : 0, .Bool)
		else do at.value = constant(f, ins.value, ins.value != 0 ? .Word : word_kind(ins.kind)) // the only address that's a constant is null
	case .Literal:
		if !lab_named(ins.text[0]) do return broken(r, "missing literal symbol")
		at.value = floating(f, {op = .Literal, kind = .Address}, ins.text[0])
	case .Symbol:
		if !lab_named(ins.text[0]) do return broken(r, "missing symbol name")
		flags: Flags = ins.value == 1 ? {.Weak} : ins.value == 2 ? {.Thread} : {}
		at.value = floating(f, {op = .Symbol, kind = .Address, flags = flags}, ins.text[0])
	case .Text:
		if ins.text[0] == nil do return broken(r, "missing text")
		at.value = floating(f, {op = .Text, kind = .Address}, ins.text[0])
	case .Room: at.value = make_room(f, ins.value)

	case .Slot:
		at.value = word(r, ins.a) or_return
		at.last = i
	case .Store:
		at.value = word(r, ins.b) or_return
		r.ats[ins.a].last = i
	case .Load:
		if u32(ins.a) >= i || r.code[ins.a].op != .Slot do return broken(r, "it loads what's no slot")
		is := held(r, u32(ins.a), r.block, r.ats[ins.a].last, word_kind(ins.kind)) or_return
		at.value = ins.kind == .Bool ? as_bool(r, is) : is

	case .Lt, .Le, .Gt, .Ge, .Eq, .Ne, .Ult, .Ule: at.value = compare(r, ins) or_return
	case .And, .Or, .Xor, .Wmul, .Shl, .Shr, .Sar, .Div, .Rem, .Udiv, .Urem: at.value = arithmetic(r, ins) or_return
	case .Add, .Sub, .Mul: at.value = checked(r, i, ins) or_return
	case .Offset: at.value = offset(r, ins) or_return
	case .At:
		a := word(r, ins.a) or_return
		at.value = add(r, {op = .Add, kind = word_kind(ins.kind), a = a, b = constant(f, ins.value)})
	case .Extend:
		a := word(r, ins.a) or_return
		at.value = add(r, {op = .Extend, kind = .Word, width = u8(ins.few[0]), flags = ins.value != 0 ? {.Signed} : {}, a = a})
	case .Float: at.value = floats(r, ins) or_return
	case .Convert: at.value = convert(r, ins) or_return

	case .Read: at.value = load(r, ins) or_return
	case .Write: store(r, ins) or_return
	case .Swap:
		a, b := words(r, ins) or_return
		at.value = add(r, {op = ins.value != 0 ? .Swap_Add : .Swap, kind = .Word, width = u8(ins.few[0]), a = a, b = b})
	case .Cas:
		a, b := words(r, ins) or_return
		was := word(r, ins.few[1]) or_return
		at.value = add(r, {op = .Cas, kind = .Word, width = u8(ins.few[0]), a = a, b = b, c = was})

	case .Call:
		at.value = call(r, ins, .Call) or_return
		if at.ends do end_there(r)
	case .Call_Ptr:
		target := word(r, ins.a) or_return
		at.value = call(r, ins, .Call_Ptr, target) or_return
	case .Payload:
		a := of(r, ins.a) or_return
		at.value = add(r, {op = .Second, kind = .Word, a = a})
	case .Panic:
		_ = call(r, ins, .Call) or_return
		get_block(f, r.block).cold = true
		if at.ends do end_there(r)
	case .Byte_At:
		at.value = call(r, ins, .Call) or_return
		fails := add(r, {op = .Lt, kind = .Bool, a = at.value, b = constant(f, 0)})
		return branch(r, fails, r.ats[ins.target].block, r.ats[i + 1].block, true)
	case .Guard:
		if !lab_has_signature(ins) do return broken(r, "invalid guard signature")
		fails := add(r, {op = .Unwound, kind = .Bool})
		return branch(r, fails, r.ats[ins.target].block, r.ats[i + 1].block, true)

	case .Jump: return jump(r, r.ats[ins.target].block)
	case .When:
		so := as_bool(r, of(r, ins.a) or_return)
		return branch(r, so, r.ats[ins.target].block, r.ats[i + 1].block)
	case .Unless:
		so := as_bool(r, of(r, ins.a) or_return)
		return branch(r, so, r.ats[i + 1].block, r.ats[ins.target].block)
	case .Return:
		if two_words(f.sig.result) do return broken(r, "it returns one word of two")
		#partial switch f.sig.result {
		case .Void: give_back(r)
		case .Bool: give_back(r, as_bool(r, of(r, ins.a) or_return))
		case: give_back(r, word(r, ins.a) or_return)
		}
	case .Pair:
		a, b := words(r, ins) or_return
		give_back(r, a, b)
	case .Some: // the first word says whether there's none
		b := word(r, ins.a) or_return
		give_back(r, b = b)
	case .None: give_back(r, constant(f, 1))
	case .Unwind: // whoever called looks at whether it's unwinding, and not at what this gives
		get_block(f, r.block).cold = true
		give_back(r)
	case .Trap:
		get_block(f, r.block).cold = true
		end(r, .Trap)
	case: return broken(r, "an operation that's none")
	}
	return nil
}
