package opt

import "core:fmt"
import "core:slice"

// The function as a module has it, in `arena`, for a writer. The names and signatures are borrowed, from what it was read from too. One that would be too long
// for a module has no code.
//
// A module's value is the instruction that makes it too, so most of this says each operation in the module's words, in the order the blocks have. These are
// what's different there:
//
// Blocks have no parameters. Each Phi is a SLOT, which is made at the end of the last block that every way to the Phi goes through, with what that block gives
// it if it goes there itself. If it doesn't, the slot is made before any loop that the block is in and the Phi isn't. Every other way stores in it, and the
// Phi's block starts by loading it. All that's stored are values that were made before, so two that are swapped on the way around a loop need no care.
//
// A branch goes to one place, and else comes to the next instruction. A way out of a Branch that has something to store has its own stretch of code after it,
// and so has one that goes back, as only a JUMP does that.
//
// What floats is made where it's first needed in each block, as the compiler does it. One that's made where the function starts would take a place in the
// native writer's frame from there on.
//
// Of a number with only its low bytes read, the operation says so (see lab.h, from 12), and LLVM makes it in that many.
//
// A Bool in memory is read as a byte and compared to 0. A module can read it as a Bool in one, but only where it's 0 or 1, and what says that the byte was one
// isn't there any more: the native writer takes it as it is, and a 2 would go on as a 2.
//
// It takes what `check` passes. What isn't that is a Problem where it would write an instruction that takes one that isn't there.
write :: proc(f: ^Function, arena: ^Arena) -> (is: Lab_Fn, problem: Problem) {
	blocks, order := len(f.blocks.items), f.order.items
	w := Writer{f = f, arena = arena, shape = shape(f), stretch = 1, now = NOWHERE}
	w.values = scratch(Value, len(f.insts.items), NOT_MADE)
	w.code = make([dynamic]Lab_Inst, 0, len(f.insts.items) + 16)
	w.labels = make([dynamic]u32, blocks)
	for &label in w.labels do label = NO_PLACE
	w.home = scratch(Block_Id, blocks, NOWHERE)
	w.made = scratch(Block_Id, blocks, NOWHERE)
	w.beside = scratch(Block_Id, blocks, NOWHERE)
	w.zeros[0].own = find_floating(f, {op = .Const, kind = .Word})
	w.zeros[1].own = find_floating(f, {op = .Const, kind = .Address})
	look(&w)
	#reverse for b, i in order { // backward, so that each list has the order's
		if i == 0 || len(get_block(f, b).params.items) == 0 do continue
		home := home_of(&w, b)
		w.home[b] = home
		w.beside[b] = w.made[home]
		w.made[home] = b
	}
	start(&w)
	for b, i in order do write_block(&w, b, i + 1 < len(order) ? order[i + 1] : NOWHERE) or_return
	return finish(&w), nil
}

@(private = "file")
MOST :: 32768 // the instructions and parameters of a function that the native writer can number

@(private = "file", rodata)
UNWOUND := Lab_Sig{name = "lab_unwound", result = .Bool} // what a GUARD calls

// What's known of each of the function's instructions.
@(private = "file")
Value :: struct {
	at:      u32, // the module's instruction with its value, once it's made. Of one that floats, the last that was
	stretch: u32, // of one that floats, the stretch of code that was made in: it has only surely run before the rest of the same one
	slot:    u32, // of a Phi
	uses:    u32,
	user:    Id, // what uses it, if that's one instruction. NONE for an edge
	low:     u8, // as many of its low bytes are all that's read of it
	later:   bool, // it's made with the Branch that's all that uses it
	byte:    bool, // a call of lab_byte_at that its block's Branch is on, and what it gives is only used where there was a byte
}
@(private = "file")
NOT_MADE :: Value{at = NO_PLACE}

@(private = "file")
Go :: struct {
	at, label: u32,
}

// A 0 of the function's own, if it has one, and else where one was made last.
@(private = "file")
Zero :: struct {
	own:         Id,
	at, stretch: u32,
}

@(private = "file")
Writer :: struct {
	f:            ^Function,
	arena:        ^Arena,
	shape:        Shape,
	values:       []Value,
	code:         [dynamic]Lab_Inst,
	labels:       [dynamic]u32, // where each is in the code: the blocks', and then those of the stretches after a Branch
	goes:         [dynamic]Go, // what goes to a label
	home:         []Block_Id, // of a block with parameters: the one that makes their slots
	made, beside: []Block_Id, // the blocks whose slots a block makes: the first, and the next after each
	stretch:      u32,
	now:          Block_Id, // that `look` is at
	zeros:        [2]Zero, // as a word and as an address
}

// What uses each value, and how much of it is read. Going backward comes to all that uses one before the one itself, so by then it's known whether anything
// does. If not, it doesn't count as using anything either.
@(private = "file")
look :: proc(w: ^Writer) {
	f := w.f
	for b in f.order.items do if call := asked_for_byte(f, b); call != NONE do w.values[call].byte = true
	#reverse for b in f.order.items {
		w.now = b
		block := get_block(f, b)
		for edge, e in block.out do for given in edge.args {
			use(w, given, NONE, 8)
			if w.values[given].byte && get(f, given).block == b && e == 0 do w.values[given].byte = false // that edge is where there's none
		}
		#reverse for id in block.code.items do look_at(w, id)
	}
}

@(private = "file")
use :: proc(w: ^Writer, id, by: Id, bytes: u8) {
	used := &w.values[id]
	used.user = used.uses == 0 ? by : NONE
	used.uses += 1
	used.low = max(used.low, bytes)
	if used.byte && !has_byte(w, get(w.f, id).block) do used.byte = false
}

// The call of lab_byte_at that this block's Branch is on, which goes along the first edge if there was no byte. NONE if it isn't on one.
@(private = "file")
asked_for_byte :: proc(f: ^Function, b: Block_Id) -> Id {
	end := end_of(f, b)
	if end.op != .Branch do return NONE
	asks := get(f, end.a)
	if asks.op != .Lt || !is_zero(f, asks.b) do return NONE
	inst := get(f, asks.a)
	if inst.op != .Call || inst.block != b do return NONE
	call := get_call(f, inst)
	return call.sig.result == .I64 && call.sig.count == 3 && call.variadic == 0 && call.sig.name == "lab_byte_at" ? asks.a : NONE
}

// Whether the block that's looked at is only come to where there was a byte, by the Branch of block b. In b itself nothing else can take it, or the call isn't
// what's written last before the Branch.
@(private = "file")
has_byte :: proc(w: ^Writer, b: Block_Id) -> bool {
	found := get_block(w.f, b).out[1].to
	if w.now == b do return true
	if !is_over(&w.shape, found, w.now) do return false
	for way in preds_of(&w.shape, found) do if (way.from != b || way.edge != 1) && !is_over(&w.shape, found, way.from) do return false
	return true
}

@(private = "file")
look_at :: proc(w: ^Writer, id: Id) {
	f, inst, is := w.f, get(w.f, id), &w.values[id]
	if is.uses == 0 && has(inst.op, {.Pure}) do return
	#partial switch inst.op {
	case .Extend:
		use(w, inst.a, id, inst.width)
		return
	case .Store: // what's atomic isn't among what lab.h lets read a number of few bytes. A CAS could compare all of the word
		use(w, inst.a, id, 8)
		use(w, inst.b, id, inst.width)
		return
	case .Add, .Sub, .Mul, .And, .Or, .Xor, .Shl:
		few := narrow(w, id)
		by := few != 0 ? Scaled{} : scaled(f, inst)
		if by.scale != 0 {
			use(w, by.base, id, 8)
			use(w, by.index, id, 8)
			return
		}
		use(w, inst.a, id, few != 0 ? few : 8)
		use(w, inst.b, id, few != 0 && inst.op != .Shl ? few : 8)
		return
	case .Eq, .Ne, .Lt, .Le, .Ult, .Ule:
		// The native writer makes one instruction of a comparison and the branch on it if they're side by side.
		is.later = is.user != NONE && get(f, is.user).op == .Branch && get(f, is.user).block == inst.block
	case .Add_Over, .Sub_Over, .Mul_Over: is.later = is.user != NONE && get(f, is.user).op == .Branch
	}
	for ids in takes(f, inst) do for taken in ids do if taken != NONE do use(w, taken, id, 8)
}

@(private = "file")
home_of :: proc(w: ^Writer, b: Block_Id) -> Block_Id {
	s, home := &w.shape, w.shape.above[b]
	out := get_block(w.f, home).out
	if out[0].to == b || out[1].to == b do return home
	depth := get_block(w.f, b).head ? s.depth[b] - 1 : s.depth[b]
	for s.depth[home] > depth do home = s.above[s.loop[home]]
	return home
}

// Facts about values.

@(private = "file")
fits :: proc(value: i64) -> bool {
	return value == i64(i32(value))
}

@(private = "file")
is_zero :: proc(f: ^Function, id: Id) -> bool {
	value, is := constant_of(f, id)
	return is && value == 0
}

// Whether a number is known to be from 0 to less than `limit`.
@(private = "file")
below :: proc(f: ^Function, id: Id, limit: i64) -> bool {
	constant_below :: proc(f: ^Function, id: Id, limit: i64) -> bool {
		value, is := constant_of(f, id)
		return is && value >= 0 && value < limit
	}
	inst := get(f, id)
	if inst.op == .And do return constant_below(f, inst.a, limit) || constant_below(f, inst.b, limit)
	return constant_below(f, id, limit)
}

// How many low bytes a number has all of, as one with a sign or without: extended from there it's the same.
@(private = "file")
bytes_of :: proc(f: ^Function, id: Id, signed: bool) -> u8 {
	if value, is := constant_of(f, id); is {
		for n in ([3]u8{1, 2, 4}) {
			half := i64(1) << (8 * uint(n) - 1)
			if signed ? value >= -half && value < half : value >= 0 && value < 2 * half do return n
		}
		return 8
	}
	inst := get(f, id)
	return (inst.op == .Extend || inst.op == .Load) && (.Signed in inst.flags) == signed ? inst.width : 8
}

// In how many bytes an operation is made as only those are read of it, or 0 for the word.
@(private = "file")
narrow :: proc(w: ^Writer, id: Id) -> u8 {
	low, inst := w.values[id].low, get(w.f, id)
	if inst.kind != .Word || low == 0 || low == 8 do return 0
	return inst.op != .Shl || below(w.f, inst.b, 8 * i64(low)) ? low : 0
}

// An Add of a Mul by a constant, or of a Shl, as an OFFSET has it. The Mul isn't made for it. Of any other the scale is 0.
@(private = "file")
Scaled :: struct {
	base, index: Id,
	scale:       i64,
}

@(private = "file")
scaled :: proc(f: ^Function, add: ^Inst) -> Scaled {
	if add.op != .Add do return {}
	by := times(f, add, add.b, add.a)
	return by.scale != 0 || add.kind == .Address ? by : times(f, add, add.a, add.b)
}

@(private = "file")
times :: proc(f: ^Function, add: ^Inst, id, base: Id) -> Scaled {
	inst := get(f, id)
	by := Scaled{base = base, index = inst.a}
	#partial switch inst.op {
	case .Mul:
		scale, is := constant_of(f, inst.b)
		if !is {
			scale, is = constant_of(f, inst.a)
			by.index = inst.b
		}
		if is do by.scale = scale
	case .Shl: if bits, is := constant_of(f, inst.b); is && bits > 0 && bits <= 30 do by.scale = i64(1) << uint(bits)
	}
	if by.scale < 2 || by.scale > 1 << 30 || get(f, base).op == .Const do return {}
	// An address in machine code has room for 2, 4 and 8. Another is only multiplied by here if it was in this block already, as it may have been moved out of
	// a loop.
	return by.scale == 2 || by.scale == 4 || by.scale == 8 || inst.block == add.block ? by : {}
}

@(private = "file")
wrong :: proc(w: ^Writer, id: Id, what: string) -> Problem {
	return fmt.aprintf("write: %s: %s %s", w.f.sig.name, value_name(w.f, id), what)
}

// The code.

// One more instruction. A function with too many of them for 16 bits isn't used.
@(private = "file")
put :: proc(w: ^Writer, op: Lab_Opcode, kind: Lab_Kind, a: u32 = 0, b: u32 = 0, value: i64 = 0, #any_int few: u16 = 0, #any_int more: u16 = 0) -> u32 {
	append(&w.code, Lab_Inst{op = op, kind = kind, a = u16(a), b = u16(b), value = value, few = {0 = few, 1 = more}})
	return u32(len(w.code) - 1)
}

@(private = "file")
number :: proc(w: ^Writer, value: i64, kind := Lab_Kind.I64) -> u32 {
	return put(w, .Const, kind, value = value)
}

@(private = "file")
zero :: proc(w: ^Writer, address := false) -> u32 {
	zero := &w.zeros[int(address)]
	if zero.own != NONE do return floated(w, zero.own)
	if zero.stretch != w.stretch {
		zero.at = number(w, 0, address ? .Obj : .I64)
		zero.stretch = w.stretch
	}
	return zero.at
}

// The instruction with this value, which is made now if it floats and this stretch of code has none.
@(private = "file")
value :: proc(w: ^Writer, id: Id) -> (at: u32, problem: Problem) {
	op := get(w.f, id).op
	if has(op, {.Floating}) && op != .Param && op != .Room do return floated(w, id), nil
	at = w.values[id].at
	if at == NO_PLACE do problem = wrong(w, id, "is used where it isn't made")
	return
}

@(private = "file")
floated :: proc(w: ^Writer, id: Id) -> u32 {
	inst, is := get(w.f, id), &w.values[id]
	if is.stretch == w.stretch do return is.at
	is.stretch = w.stretch
	kind: Lab_Kind = inst.kind == .Bool ? .Bool : inst.kind == .Address ? .Obj : .I64
	#partial switch inst.op {
	case .Const:
		is.at = number(w, inst.imm, kind)
		return is.at
	case .Literal: is.at = put(w, .Literal, .Str)
	case .Symbol: is.at = put(w, .Symbol, kind, value = .Weak in inst.flags ? 1 : .Thread in inst.flags ? 2 : 0)
	case: is.at = put(w, .Text, kind)
	}
	w.code[is.at].text[0] = name_of(w.f, id)
	return is.at
}

// Those of the two that an instruction takes as its a and b.
@(private = "file")
two :: proc(w: ^Writer, inst: ^Inst) -> (a, b: u32, problem: Problem) {
	a = value(w, inst.a) or_return
	b = value(w, inst.b) or_return
	return
}

// The same as an address: what an OFFSET of one starts from has to be one. LLVM makes one of a word that's added to null.
@(private = "file")
address_at :: proc(w: ^Writer, id: Id) -> (at: u32, problem: Problem) {
	at = value(w, id) or_return
	kind := w.code[at].kind
	if (kind == .Obj || kind == .Str) && !given_back(w.code[at].callee) do return
	null := zero(w, true)
	return put(w, .Offset, .Obj, null, at, 1), nil
}

// Whether a call of it gives back the address it was given for its result. LLVM's writer has that as a word.
@(private = "file")
given_back :: proc(callee: ^Lab_Sig) -> bool {
	return callee != nil && slice.contains(callee.params[:callee.count], Lab_Kind.Sret)
}

// Where memory is read or written, and what's left of the offset. A writer adds where something is in the frame to that, and it all has to fit in 32 bits.
// LLVM's unoptimized code is wrong where it doesn't.
@(private = "file")
place :: proc(w: ^Writer, inst: ^Inst) -> (at: u32, offset: i64, problem: Problem) {
	if inst.imm >= -(1 << 30) && inst.imm <= 1 << 30 {
		at = value(w, inst.a) or_return
		return at, inst.imm, nil
	}
	base := address_at(w, inst.a) or_return
	by := number(w, inst.imm)
	return put(w, .Offset, .Obj, base, by, 1), 0, nil
}

// The parameters come first, each at its own place, as the native writer looks for them in a function that only passes them on. Then there's room in the frame.
@(private = "file")
start :: proc(w: ^Writer) {
	f := w.f
	for kind, i in f.sig.params[:f.sig.count] {
		is := kind
		#partial switch kind {
		case .F64, .Stack: is = .I64
		case .Addr, .Sret: is = .Obj
		}
		put(w, .Arg, is, u32(i))
	}
	for &inst, id in f.insts.items {
		if inst.op == .Param do w.values[id].at = u32(inst.imm)
		if inst.op == .Room && w.values[id].uses != 0 do w.values[id].at = put(w, .Room, .Obj, value = inst.imm)
	}
}

@(private = "file")
write_block :: proc(w: ^Writer, b, next: Block_Id) -> Problem {
	f, block := w.f, get_block(w.f, b)
	w.stretch += 1
	w.labels[b] = u32(len(w.code))
	if block.head do put(w, .Loop, .Void)
	for param in block.params.items {
		phi := &w.values[param]
		if phi.uses != 0 do phi.at = load(w, phi.slot, get(f, param).kind)
	}
	// A call of lab_byte_at and the Branch on it are one instruction if nothing's made between them.
	code := block.code.items
	end := len(code) - 1
	call := end > 1 && w.values[code[end - 1]].later && w.values[code[end - 2]].byte ? end - 2 : end
	for id in code[:call] do one(w, id) or_return
	slots(w, b) or_return
	for id in code[call:end] do one(w, id) or_return
	return write_end(w, b, next)
}

// What's in a slot, which has a word also where it's a Bool.
@(private = "file")
load :: proc(w: ^Writer, slot: u32, kind: Kind) -> u32 {
	at := put(w, .Load, kind == .Address ? .Obj : .I64, slot)
	if kind != .Bool do return at
	nothing := zero(w)
	return put(w, .Ne, .Bool, at, nothing)
}

// The slots that this block makes.
@(private = "file")
slots :: proc(w: ^Writer, b: Block_Id) -> Problem {
	out := get_block(w.f, b).out
	for to := w.made[b]; to != NOWHERE; to = w.beside[to] {
		args := out[0].to == to ? out[0].args : out[1].to == to ? out[1].args : nil
		for param, k in get_block(w.f, to).params.items {
			phi := &w.values[param]
			if phi.uses == 0 do continue
			given := args != nil ? args[k] : NONE
			first: u32
			if given != NONE && !byte_of(w, b, given) do first = value(w, given) or_return
			else do first = zero(w)
			phi.slot = put(w, .Slot, .Slot, first)
		}
	}
	return nil
}

// Whether it's the byte that this block ends with asking for, which isn't there yet when the block's slots are made.
@(private = "file")
byte_of :: proc(w: ^Writer, b: Block_Id, id: Id) -> bool {
	return w.values[id].byte && get(w.f, id).block == b
}

// Whether the slot has what this edge gives already: this block made it with that, or the edge goes around a loop that changes nothing.
@(private = "file")
there :: proc(w: ^Writer, b: Block_Id, edge: Edge, k: int) -> bool {
	param, given := get_block(w.f, edge.to).params.items[k], edge.args[k]
	if w.values[param].uses == 0 || given == param do return true
	if w.home[edge.to] != b do return false
	out := get_block(w.f, b).out
	first := out[0].to == edge.to ? out[0] : out[1]
	return first.args[k] == given && !byte_of(w, b, given)
}

// Whether an edge out of a Branch has a stretch of code.
@(private = "file")
apart :: proc(w: ^Writer, b: Block_Id, edge: Edge) -> bool {
	if w.shape.place[edge.to] <= w.shape.place[b] do return true
	for k in 0 ..< len(edge.args) do if !there(w, b, edge, k) do return true
	return false
}

// Along an edge. It just goes on if that's where it comes to.
@(private = "file")
go :: proc(w: ^Writer, b: Block_Id, edge: Edge, next: Block_Id) -> Problem {
	for id, k in edge.args do if !there(w, b, edge, k) {
		given := value(w, id) or_return
		put(w, .Store, .Void, w.values[get_block(w.f, edge.to).params.items[k]].slot, given)
	}
	if edge.to != next do target(w, put(w, .Jump, .Void), u32(edge.to))
	return nil
}

@(private = "file")
target :: proc(w: ^Writer, at, label: u32) {
	append(&w.goes, Go{at, label})
}

@(private = "file")
new_label :: proc(w: ^Writer) -> u32 {
	append(&w.labels, NO_PLACE)
	return u32(len(w.labels) - 1)
}

@(private = "file")
write_end :: proc(w: ^Writer, b, next: Block_Id) -> Problem {
	f, inst, result := w.f, end_of(w.f, b), w.f.sig.result
	#partial switch inst.op {
	case .Jump: return go(w, b, get_block(f, b).out[0], next)
	case .Branch: return branch(w, b, inst, next)
	case .Return:
		a: u32
		if result != .Void do a = value(w, inst.a) or_return
		put(w, .Return, .Void, a)
	case .Return_Two:
		x, y := two(w, inst) or_return
		put(w, .Pair, .Void, x, y)
	case: // a TRAP ends nothing there, so something has to come after it that does
		put(w, .Trap, .Void)
		a: u32
		if result != .Void do a = number(w, 0, result == .Bool || result == .Str || result == .Obj ? result : .I64)
		if two_words(result) do put(w, .Pair, .Void, a, a)
		else do put(w, .Return, .Void, a)
	}
	return nil
}

// What branches goes along one of the two edges, and the other one follows it.
@(private = "file")
branch :: proc(w: ^Writer, b: Block_Id, inst: ^Inst, next: Block_Id) -> Problem {
	out := get_block(w.f, b).out
	own := [2]bool{apart(w, b, out[0]), apart(w, b, out[1])}
	on := get(w.f, inst.a)
	with := w.values[inst.a].later && w.values[inst.a].at == NO_PLACE
	taken: int
	at: u32
	if on.op == .Unwound {
		at = put(w, .Guard, .Void)
		w.code[at].callee = &UNWOUND
	} else if with && (on.op == .Add_Over || on.op == .Sub_Over || on.op == .Mul_Over) {
		at = checked(w, on) or_return
		made_with(w, on, at, out[1].to)
	} else if with && byte_of(w, b, on.a) && w.values[on.a].at == u32(len(w.code) - 1) {
		at = u32(len(w.code) - 1) // the call, which was written last
		w.code[at].op = .Byte_At
	} else {
		a: u32
		if with do a = compare(w, on) or_return
		else do a = value(w, inst.a) or_return
		// The edge that has a stretch of code follows. If both do, the last of them is the one that can go on to the next block, and if none does, the one that
		// follows is the next block.
		first_next := out[0].to == next
		taken = int(own[0] != own[1] ? own[0] : own[0] ? !first_next : first_next)
		at = put(w, taken == 1 ? .Unless : .When, .Void, a)
	}
	label := own[taken] ? new_label(w) : u32(out[taken].to)
	target(w, at, label)
	go(w, b, out[1 - taken], own[taken] ? NOWHERE : next) or_return
	if !own[taken] do return nil
	w.stretch += 1
	w.labels[label] = u32(len(w.code))
	return go(w, b, out[taken], next)
}

@(private = "file")
checked :: proc(w: ^Writer, over: ^Inst) -> (at: u32, problem: Problem) {
	a, b := two(w, over) or_return
	op: Lab_Opcode = over.op == .Add_Over ? .Add : over.op == .Sub_Over ? .Sub : .Mul
	if over.width == 4 do return put(w, op, .I64, a, b, 0, 4, int(.Signed in over.flags)), nil
	return put(w, op, .I64, a, b), nil
}

// A checked operation has the number as well, where that fits. So the Add there isn't made again.
@(private = "file")
made_with :: proc(w: ^Writer, over: ^Inst, at: u32, fits: Block_Id) {
	if len(preds_of(&w.shape, fits)) != 1 do return
	op: Op = over.op == .Add_Over ? .Add : over.op == .Sub_Over ? .Sub : .Mul
	for id in get_block(w.f, fits).code.items {
		inst := get(w.f, id)
		same := inst.a == over.a && inst.b == over.b || op != .Sub && inst.a == over.b && inst.b == over.a
		if inst.op != op || inst.kind != .Word || !same do continue
		w.values[id].at = at
		return
	}
}

@(private = "file")
compare :: proc(w: ^Writer, inst: ^Inst) -> (at: u32, problem: Problem) {
	a, b := two(w, inst) or_return
	op: Lab_Opcode
	#partial switch inst.op {
	case .Eq: op = .Eq
	case .Ne: op = .Ne
	case .Lt: op = .Lt
	case .Le: op = .Le
	case .Ult: op = .Ult
	case: op = .Ule
	}
	return put(w, op, .Bool, a, b), nil
}

// One instruction of a block that isn't its end.
@(private = "file")
one :: proc(w: ^Writer, id: Id) -> Problem {
	f, inst, made := w.f, get(w.f, id), &w.values[id]
	if made.at != NO_PLACE || made.later || inst.op == .Unwound || made.uses == 0 && has(inst.op, {.Pure}) do return nil
	#partial switch inst.op {
	case .Add, .Sub: made.at = sum(w, id, inst) or_return
	case .Mul: made.at = both(w, .Wmul, id, inst) or_return
	case .And: made.at = both(w, .And, id, inst) or_return
	case .Or: made.at = both(w, .Or, id, inst) or_return
	case .Xor: made.at = both(w, .Xor, id, inst) or_return
	case .Shl: made.at = both(w, .Shl, id, inst) or_return
	case .Shr, .Sar:
		signed := inst.op == .Sar
		few := bytes_of(f, inst.a, signed)
		a, b := two(w, inst) or_return
		made.at = put(w, signed ? .Sar : .Shr, .I64, a, b, 0, few < 8 && below(f, inst.b, 8 * i64(few)) ? few : 0)
	case .Div, .Rem, .Udiv, .Urem: made.at = divide(w, inst) or_return
	case .Extend:
		a := value(w, inst.a) or_return
		made.at = put(w, .Extend, .I64, a, 0, i64(.Signed in inst.flags), inst.width)
	case .Eq, .Ne, .Lt, .Le, .Ult, .Ule: made.at = compare(w, inst) or_return
	case .Add_Over, .Sub_Over, .Mul_Over: made.at = over(w, inst) or_return
	case .Select: made.at = select(w, inst) or_return
	case .Fadd, .Fsub, .Fmul, .Fdiv, .Flt, .Fle, .Feq, .Fne:
		a, b := two(w, inst) or_return
		made.at = put(w, .Float, has(inst.op, {.Compares}) ? .Bool : .I64, a, b, i64(inst.op) - i64(Op.Fadd), inst.width)
	case .From_Int:
		a := value(w, inst.a) or_return
		made.at = put(w, .Convert, .I64, a, 0, 0, 8, inst.width)
	case .To_Int, .To_Float:
		a := value(w, inst.a) or_return
		made.at = put(w, .Convert, .I64, a, 0, inst.op == .To_Int ? 1 : 2, inst.width, inst.imm)
	case .Load:
		a, offset := place(w, inst) or_return
		made.at = put(w, .Read, inst.kind == .Address ? .Obj : .I64, a, 0, offset, inst.width, int(.Signed in inst.flags))
		if .Atomic in inst.flags do w.code[made.at].few[2] = 1
	case .Store:
		a, offset := place(w, inst) or_return
		b := value(w, inst.b) or_return
		put(w, .Write, .Void, a, b, offset, inst.width)
	case .Swap, .Swap_Add, .Cas:
		a, b := two(w, inst) or_return
		c: u32
		if inst.op == .Cas do c = value(w, inst.c) or_return
		made.at = put(w, inst.op == .Cas ? .Cas : .Swap, .I64, a, b, i64(inst.op == .Swap_Add), inst.width, c)
	case .Call, .Call_Ptr: made.at = call(w, inst) or_return
	case .Second: made.at = w.values[inst.a].at + 1
	case: return wrong(w, id, "is an operation that can't be there")
	}
	return nil
}

@(private = "file")
both :: proc(w: ^Writer, op: Lab_Opcode, id: Id, inst: ^Inst) -> (at: u32, problem: Problem) {
	a, b := two(w, inst) or_return
	return put(w, op, .I64, a, b, 0, narrow(w, id)), nil
}

@(private = "file")
sum :: proc(w: ^Writer, id: Id, inst: ^Inst) -> (at: u32, problem: Problem) {
	sign: i64 = inst.op == .Sub ? -1 : 1
	if few := narrow(w, id); few != 0 {
		a, b := two(w, inst) or_return
		return put(w, .Offset, .I64, a, b, sign, few), nil
	}
	by := scaled(w.f, inst)
	if by.scale == 0 do by = {inst.a, inst.b, sign}
	if inst.kind == .Address { // of what a is one of, as an OFFSET is of what it starts from
		a := address_at(w, by.base) or_return
		b := value(w, by.index) or_return
		return put(w, .Offset, .Obj, a, b, by.scale), nil
	}
	if by.scale == 1 && get(w.f, by.base).op == .Const do by.base, by.index = by.index, by.base
	a := value(w, by.base) or_return
	added, is := constant_of(w.f, by.index)
	if is && (by.scale == 1 || by.scale == -1) && fits(added) && fits(-added) do return put(w, .At, .I64, a, 0, by.scale * added), nil
	b := value(w, by.index) or_return
	return put(w, .Offset, .I64, a, b, by.scale), nil
}

@(private = "file")
divide :: proc(w: ^Writer, inst: ^Inst) -> (at: u32, problem: Problem) {
	signed, whole := inst.op == .Div || inst.op == .Rem, inst.op == .Div || inst.op == .Udiv
	a, b := two(w, inst) or_return
	if inst.width == 8 {
		op: Lab_Opcode
		if signed do op = whole ? .Div : .Rem
		else do op = whole ? .Udiv : .Urem
		return put(w, op, .I64, a, b), nil
	}
	few := min(4, max(bytes_of(w.f, inst.a, signed), bytes_of(w.f, inst.b, signed)))
	// The least number of 1 or 2 bytes by -1 fits in 4, but not in those. If it isn't known what it's by, that could be -1.
	by, known := constant_of(w.f, inst.b)
	if signed && (!known || by == -1) do few = 4
	return put(w, whole ? .Div : .Rem, .I64, a, b, 0, few, int(signed)), nil
}

// Whether something overflows, where it's for more than one Branch.
@(private = "file")
over :: proc(w: ^Writer, inst: ^Inst) -> (at: u32, problem: Problem) {
	no := zero(w)
	yes := number(w, 1)
	slot := put(w, .Slot, .Slot, yes)
	label := new_label(w)
	is := checked(w, inst) or_return
	target(w, is, label)
	put(w, .Store, .Void, slot, no)
	w.labels[label] = u32(len(w.code))
	return load(w, slot, .Bool), nil
}

@(private = "file")
select :: proc(w: ^Writer, inst: ^Inst) -> (at: u32, problem: Problem) {
	a, b := two(w, inst) or_return
	c := value(w, inst.c) or_return
	slot := put(w, .Slot, .Slot, c)
	label := new_label(w)
	if inst.kind == .Bool do zero(w) // `load` takes it after the two ways meet, so it's made before they part
	target(w, put(w, .Unless, .Void, a), label)
	put(w, .Store, .Void, slot, b)
	w.labels[label] = u32(len(w.code))
	return load(w, slot, inst.kind), nil
}

@(private = "file")
call :: proc(w: ^Writer, inst: ^Inst) -> (at: u32, problem: Problem) {
	is := get_call(w.f, inst)
	sig := is.sig
	few: [12]u16
	long: []u16
	if int(sig.count) > len(few) do long = arena_make(w.arena, u16, sig.count)
	args := long != nil ? long : few[:]
	for id, i in is.args[:sig.count] {
		if id == NONE do continue
		arg := value(w, id) or_return
		args[i] = u16(arg)
	}
	callee: u32
	if inst.op == .Call_Ptr do callee = value(w, inst.a) or_return
	pair := two_words(sig.result)
	panics := inst.op == .Call && sig.count == 2 && is.text[1] != nil && sig.name == "lab_panic"
	op: Lab_Opcode = panics ? .Panic : inst.op == .Call ? .Call : .Call_Ptr
	at = put(w, op, pair || sig.result == .F64 ? .I64 : sig.result, callee, 0, i64(is.variadic))
	ins := &w.code[at]
	ins.callee, ins.text, ins.few, ins.args = sig, is.text, few, raw_data(long)
	if pair do put(w, .Payload, .I64, at) // always, as it's what takes the two apart
	return at, nil
}

@(private = "file")
finish :: proc(w: ^Writer) -> (is: Lab_Fn) {
	is.sig = w.f.sig
	if w.f.from != nil do is.file, is.name = w.f.from.file, w.f.from.name
	if len(w.code) + int(w.f.sig.count) > MOST do return
	for go in w.goes do w.code[go.at].target = u16(w.labels[go.label])
	is.code = arena_some(w.arena, Lab_Inst, len(w.code))
	copy(is.code, w.code[:])
	for &ins in is.code do if ins.callee != nil && ins.args == nil do ins.args = raw_data(ins.few[:])
	return
}
