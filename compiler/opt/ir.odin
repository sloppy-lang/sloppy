/*
Our own optimizer for a release. It takes a module as the compiler gives one to a writer, and makes a better one of it, which any writer takes.

`read` makes the form below of each function, the passes change it, and `write` makes a module of it again. Machine code can be selected from it as well.

A function is blocks of instructions. Each value is made once, by one instruction, and is named by that instruction's index. Where ways meet with
different values the block has parameters (Phi), and each edge to it gives them. There are no slots.

Every value is a word of 64 bits, as in the module, but for a Bool. Nothing is narrower than that: `read` makes the module's narrow operations (few[0] of
1, 2 or 4) the word's, which make the same low bytes, and what reads the low bytes is an Extend or a Store.

Nothing here is particular to a machine. What is, a Lab_Sig says: how a value travels in a call.
*/
package opt

Id :: distinct u32 // an instruction, and the value it makes. 0 is none
Block_Id :: distinct u32 // 0 is where the function starts

NONE :: Id(0)
NOWHERE :: Block_Id(max(u32)) // no block. It isn't what one that wasn't set has: see new_block and Inst.block
NO_FUNCTION :: max(u32)
NO_PLACE :: max(u32) // no index

// What went wrong, where a pass or what it was given is wrong, or nil. It fails the build. The text can be in `context.allocator`, so whoever empties that
// keeps it first.
Problem :: Maybe(string)

Kind :: enum u8 {
	None,
	Bool, // 0 or 1. As a word it's Extend's of 1 byte, and a word is a Bool by Ne 0, all of it. In a register only its low byte is anything, so that's
	// all there is of a word that was a Bool on the other side of a call: see `misfit`
	Word,
	Address, // a word too, and what's a Word can be given for it and the other way around. LLVM is told of it, and a pass may know more of one
}

Op :: enum u8 {
	Nothing, // one that was removed. Passes skip it, and `tidy` takes it out
	Copy, // a: what a value that was replaced becomes. `resolve` follows it, and `tidy` leaves none

	// Made before the function starts, and in no block: they can be used anywhere, and there's one of each (see Function.floats).
	Param, // parameter imm of the signature
	Const, // imm. Of a Bool, 0 or 1, and of an Address only 0
	Literal, // the word at the symbol text[0], which nothing changes: a string's or a record's address, never null, whose count isn't kept
	Symbol, // the address of the symbol text[0]. Weak: it can be null. Thread: it's this thread's
	Text, // the address of a C string with the bytes of text[0]
	Room, // the address of imm bytes of the function's frame, aligned to 8. Each is a place of its own

	Phi, // a parameter of the block it's in: Block.params has it, and no block's code

	// Words. They wrap. An Add or a Sub that makes an Address makes one of the same thing as its a, whatever kind that has: LLVM is told so, and takes what's
	// stored there to change nothing else. So its a and b aren't swapped, and what comes to an address in another way, as x - (x - p) does, makes a Word.
	Add, Sub, Mul, And, Or, Xor,
	Shl, Shr, Sar, // by b, from 0 to 63. Shr brings zeros in and Sar the sign
	// b is never 0, and with Div and Rem never -1 where a is the least number of `width` bytes: what comes before made sure, so none is to be moved to where
	// that isn't known. width 4: both fit in 4 bytes, signed for Div and Rem. Else it's 8. A pass that makes it 4 has to know all of this: it stays 8 where a
	// can be the least number of 4 bytes and b can be -1, as what those make doesn't fit.
	Div, Rem, Udiv, Urem,
	Extend, // the low `width` bytes of a, with zeros above or, if Signed, the sign. Of a Bool, with width 1
	Eq, Ne, Lt, Le, Ult, Ule, // Bool. Eq and Ne of two Bools too
	// Bool: whether a and b, in `width` bytes, 8 or 4, make what doesn't fit. Signed or not, and 8 always is. Of 4, both are extended from 4 as Signed says,
	// and what fits is what Add, Sub or Mul makes of the two words.
	Add_Over, Sub_Over, Mul_Over,
	Select, // b if a, else c. A module has no operation for it: `write` makes it a slot with c, and a branch around storing b there

	// Floats of `width` bytes, 4 or 8, as words with their bits. A 4-byte one has zeros above them, and what makes one does. Which NaN one makes isn't said, and
	// the same operation can make another the next time. So one can take the other's place, but what some use of it takes isn't to be made again for another.
	Fadd, Fsub, Fmul, Fdiv,
	Flt, Fle, Feq, Fne, // Bool. All but Fne are false of a NaN
	From_Int, // the signed word a as a float of `width`
	To_Int, // the float a, of `width`, as a signed integer of imm bytes, 4 or 8, zero-extended. It fits: what comes before made sure
	To_Float, // the float a, of `width`, as one of imm bytes

	// Memory. The address is a + imm.
	Load, // `width` bytes, with zeros above or, if Signed, the sign. Atomic: of 8, and sequentially consistent
	Store, // the low `width` bytes of b, which can be a Bool of 1. Makes nothing
	Swap, // atomically, the `width` bytes at a, which become b. imm is 0 here and in the two below. Zero-extended
	Swap_Add, // the same, and b is added to them
	Cas, // the same, and they become b if they were c

	// Calls. calls[c] says what's called and with what. The value is the callee's result, or the first word of two.
	Call,
	Call_Ptr, // of the address a
	Second, // the second word of the Call or Call_Ptr a, which it comes right after

	// Bool: whether a panic or a cancelled task is being unwound. A call that Unwinds can start that, and so can a write to the byte at the Symbol
	// sl_unwinding, though the compiler writes none. It comes right before the Branch that ends its block, which is all that uses it. A Load of that byte is
	// the same thing as a word: some of the compiler's helpers read it that way, anywhere.
	Unwound,

	// What ends a block, once.
	Jump, // to out[0]
	Branch, // to out[0] if a, else to out[1]
	Return, // a, or nothing where the signature's result is Void
	Return_Two, // a and b
	Trap, // stops the program
}

Flag :: enum u8 {Signed, Atomic, Weak, Thread}
Flags :: distinct bit_set[Flag;u8]

Inst :: struct {
	op:      Op,
	kind:    Kind,
	width:   u8,
	flags:   Flags,
	a, b, c: Id, // the values it takes: how many is Op_Info's. A Call's c is which of the calls it is, and a floating one's which of the names
	imm:     i64,
	block:   Block_Id, // the block it's in, a Phi's as well. NOWHERE for one that's in none, which `floating` and `make_room` see to, and `add_inst` to the rest
	mark:    u32, // for the pass that runs. It's anything when one starts
}
#assert(size_of(Inst) == 32)

Op_Flag :: enum u8 {
	Floating, // in no block
	Pure, // it's made of what it takes and nothing else, so one that does the same can take its place
	Guarded, // but it can't be moved to where it may not have run: Div and what's like it
	Commutes,
	Reads, // of memory
	Writes, // of memory, or more: it stays though nothing uses what it makes
	Ends, // a block
	Compares, // makes a Bool of two
}
Op_Flags :: distinct bit_set[Op_Flag;u16]

Op_Info :: struct {
	name:  string,
	takes: u8, // how many of a, b and c are values. Return's and Return_Two's a can be none
	flags: Op_Flags,
}

@(rodata)
OP_INFOS := [Op]Op_Info {
	.Nothing    = {"nothing", 0, {}},
	.Copy       = {"copy", 1, {.Pure}},
	.Param      = {"param", 0, {.Floating, .Pure}},
	.Const      = {"const", 0, {.Floating, .Pure}},
	.Literal    = {"literal", 0, {.Floating, .Pure}},
	.Symbol     = {"symbol", 0, {.Floating, .Pure}},
	.Text       = {"text", 0, {.Floating, .Pure}},
	.Room       = {"room", 0, {.Floating, .Pure}},
	.Phi        = {"phi", 0, {}},
	.Add        = {"add", 2, {.Pure, .Commutes}},
	.Sub        = {"sub", 2, {.Pure}},
	.Mul        = {"mul", 2, {.Pure, .Commutes}},
	.And        = {"and", 2, {.Pure, .Commutes}},
	.Or         = {"or", 2, {.Pure, .Commutes}},
	.Xor        = {"xor", 2, {.Pure, .Commutes}},
	.Shl        = {"shl", 2, {.Pure}},
	.Shr        = {"shr", 2, {.Pure}},
	.Sar        = {"sar", 2, {.Pure}},
	.Div        = {"div", 2, {.Pure, .Guarded}},
	.Rem        = {"rem", 2, {.Pure, .Guarded}},
	.Udiv       = {"udiv", 2, {.Pure, .Guarded}},
	.Urem       = {"urem", 2, {.Pure, .Guarded}},
	.Extend     = {"extend", 1, {.Pure}},
	.Eq         = {"eq", 2, {.Pure, .Commutes, .Compares}},
	.Ne         = {"ne", 2, {.Pure, .Commutes, .Compares}},
	.Lt         = {"lt", 2, {.Pure, .Compares}},
	.Le         = {"le", 2, {.Pure, .Compares}},
	.Ult        = {"ult", 2, {.Pure, .Compares}},
	.Ule        = {"ule", 2, {.Pure, .Compares}},
	.Add_Over   = {"add_over", 2, {.Pure, .Commutes}},
	.Sub_Over   = {"sub_over", 2, {.Pure}},
	.Mul_Over   = {"mul_over", 2, {.Pure, .Commutes}},
	.Select     = {"select", 3, {.Pure}},
	.Fadd       = {"fadd", 2, {.Pure, .Commutes}},
	.Fsub       = {"fsub", 2, {.Pure}},
	.Fmul       = {"fmul", 2, {.Pure, .Commutes}},
	.Fdiv       = {"fdiv", 2, {.Pure}},
	.Flt        = {"flt", 2, {.Pure, .Compares}},
	.Fle        = {"fle", 2, {.Pure, .Compares}},
	.Feq        = {"feq", 2, {.Pure, .Commutes, .Compares}},
	.Fne        = {"fne", 2, {.Pure, .Commutes, .Compares}},
	.From_Int   = {"from_int", 1, {.Pure}},
	.To_Int     = {"to_int", 1, {.Pure, .Guarded}},
	.To_Float   = {"to_float", 1, {.Pure}},
	.Load       = {"load", 1, {.Reads}},
	.Store      = {"store", 2, {.Writes}},
	.Swap       = {"swap", 2, {.Reads, .Writes}},
	.Swap_Add   = {"swap_add", 2, {.Reads, .Writes}},
	.Cas        = {"cas", 3, {.Reads, .Writes}},
	.Call       = {"call", 0, {.Reads, .Writes}},
	.Call_Ptr   = {"call_ptr", 1, {.Reads, .Writes}},
	.Second     = {"second", 1, {}},
	.Unwound    = {"unwound", 0, {}},
	.Jump       = {"jump", 0, {.Ends}},
	.Branch     = {"branch", 1, {.Ends}},
	.Return     = {"return", 1, {.Ends}},
	.Return_Two = {"return_two", 2, {.Ends}},
	.Trap       = {"trap", 0, {.Ends}},
}

// Whether an operation has any of these.
has :: #force_inline proc(op: Op, flags: Op_Flags) -> bool {
	return OP_INFOS[op].flags & flags != {}
}

// What a call may do besides giving its result. One that nothing is known of may do ANYTHING. One with none of Writes_Memory, Unwinds, Stays, Counts and
// Runtime gives the same for the same arguments, as long as nothing that it reads has changed.
Effect :: enum u8 {
	Reads_Memory, // that the program can write
	Writes_Memory, // that the program can read, whichever it is: Counts and Runtime are part of this
	// Unwound can say something else after it than before, so what's at sl_unwinding changes though Writes_Memory isn't there. One without it leaves that as it
	// was, whichever it was. So what ends unwinding or puts back what was has it too, as sl_defer_begin, sl_defer_end, sl_take_panic and sl_tasks_finish do,
	// and it doesn't say that nothing was unwinding before.
	Unwinds,
	Stays, // it does something else that has to happen, or may never return: it's not removed though its result isn't used
	// And a promise, which isn't in ANYTHING: what it gives is always the address of a new object, so no address from before the call is in it: never a
	// literal, an empty one that's shared, or what it was given. And nobody kept it, so it's nothing that's loaded until it has been stored. A block that was
	// freed is handed out again, so its address can be the number another had.
	Fresh,
	// Of a call without Writes_Memory, what it does write. It can read these as well, whether it has Reads_Memory or not:
	Counts, // objects' counts, the 4 bytes one starts with, and nothing else of one that's still alive. What it frees is gone
	// The runtime's own variables, as the free lists that an allocation takes from: what's at a Symbol, and at an address that was loaded from there, however
	// far. The program reads and writes these too, once sl_alloc's usual path is inlined.
	Runtime,
}
Effects :: distinct bit_set[Effect;u8]
ANYTHING :: Effects{.Reads_Memory, .Writes_Memory, .Unwinds, .Stays}

// What a value of a signature's kind is here, and whether a result of it is two words.
kind_of :: proc(kind: Lab_Kind) -> Kind {
	#partial switch kind {
	case .Void: return .None
	case .Bool: return .Bool
	case .Str, .Obj, .Addr, .Sret: return .Address
	}
	return .Word
}

two_words :: proc(result: Lab_Kind) -> bool {
	return result == .Optional || result == .Pair_F64 || result == .F64_I64 || result == .F64_F64
}

// Make one with `new_call`, which says what isn't known of it.
Call :: struct {
	sig:      ^Lab_Sig, // of the callee, and what it's called where it's not a Call_Ptr
	args:     [^]Id, // sig.count of them. NONE where the parameter is an Addr, which `text` has
	text:     [2]cstring, // of the Addr parameters, in order: always the first ones
	variadic: u8, // 1 + how many of the parameters come before the `...`, or 0
	effects:  Effects,
	to:       u32, // which of the program's functions it is, where it's one, or NO_FUNCTION. See `misfit`
}

new_call :: proc(sig: ^Lab_Sig, args: [^]Id) -> Call {
	return {sig = sig, args = args, effects = ANYTHING, to = NO_FUNCTION}
}

Edge :: struct {
	to:   Block_Id,
	args: []Id, // as many as the block has parameters
}
NO_EDGE :: Edge{to = NOWHERE}

// Make one with `new_block`, as its edges go nowhere until they're given.
Block :: struct {
	code:   List(Id), // its instructions, the last of which ends it
	params: List(Id), // each a Phi
	out:    [2]Edge, // Jump has the first, and Branch both. They can go to the same block
	head:   bool, // of a loop: an edge from a later block goes here
	cold:   bool, // it hardly ever runs: a panic, or what's done while one is unwound
	gone:   bool, // removed: it isn't in `order`, and nothing goes to it
}
NO_BLOCK :: Block{out = {NO_EDGE, NO_EDGE}}

// Make one with `new_function`.
Function :: struct {
	arena:       ^Arena, // what it's made of is in
	sig:         Lab_Sig,
	from:        ^Lab_Fn, // what it was read from, or nil
	data:        ^Data_At, // says what's at a Symbol that never changes, or nil where nobody can
	insts:       List(Inst), // the first is no instruction
	blocks:      List(Block),
	// The blocks that can run, each once, the first first. An edge goes to a block that's later here, or back to a loop's head, which every way into the loop
	// goes through. So going over it in order comes to a value before what uses it, but for what goes around a loop.
	order:       List(Block_Id),
	calls:       List(Call),
	names:       List(cstring), // what a Literal, Symbol or Text says: its c is which
	floats:      []Id, // the floating values there are, where a hash of each puts it. As long as a power of two, or empty
	float_count: u32,
	effects:     Effects, // what a call of it may do
	kept:        bool, // something besides this program's calls refers to it, so it's written though none is left
	taken:       bool, // a Symbol in the program takes its address, or data that one is of has it
}

Program :: struct {
	from:      ^Lab_Module,
	functions: [dynamic]^Function, // in the module's order, and then what passes added. Nil for one that was removed
	by_name:   map[string]u32,
	arm64:     bool, // what it's for, which only a signature depends on
	runtime:   bool, // it's linked with the kit's release runtime, so it can use the runtime's own variables
	arenas:    []Arena, // one for each thread that a pass may use, or nil where that's the one it runs on
}

// Data that never changes, as the objects that a program is linked with have it: an enum's units, an empty list, a lambda that captures nothing, a literal.
// This is what's at a symbol.
Datum :: struct {
	bytes:     []u8, // all that's known to be there
	addresses: []Datum_Address, // from the first to the last, and no two overlap
	// Whether it's a literal's, so what's there is the address of a string that never changes, which has this text. Then nothing else is said of it.
	literal:   bool,
	text:      string,
}

// The 8 bytes from `at` on are the address of the symbol `to`, and `add` more. What `bytes` has there says nothing.
Datum_Address :: struct {
	at:  u64,
	to:  cstring,
	add: i64,
}

// Says what's at a symbol, or gives false where nobody knows or where it can change. More than one thread asks at a time, and what it points to is there for
// as long as what's made of the program.
Data_At :: struct {
	ask:  proc(data: rawptr, symbol: cstring) -> (is: Datum, known: bool),
	data: rawptr,
}

// A function with nothing in it but where it starts. It's in the arena itself.
new_function :: proc(arena: ^Arena, sig: Lab_Sig) -> ^Function {
	f := without_blocks(arena, sig, 1)
	push(arena, &f.order, new_block(f))
	return f
}

// `read` knows how many blocks there are before it makes the first one.
@(private)
without_blocks :: proc(arena: ^Arena, sig: Lab_Sig, insts: int) -> ^Function {
	f := arena_new(arena, Function)
	f.arena, f.sig, f.effects, f.kept = arena, sig, ANYTHING, true
	reserve_list(arena, &f.insts, insts)
	push(arena, &f.insts, Inst{block = NOWHERE})
	return f
}

// One with nothing in it, which is in no order yet.
new_block :: proc(f: ^Function) -> Block_Id {
	push(f.arena, &f.blocks, NO_BLOCK)
	return Block_Id(len(f.blocks.items) - 1)
}

// An instruction. Making another one can move them all in memory, so this isn't kept across that.
get :: #force_inline proc(f: ^Function, id: Id) -> ^Inst {
	return &f.insts.items[id]
}

// A block, which making another one can move.
get_block :: #force_inline proc(f: ^Function, b: Block_Id) -> ^Block {
	return &f.blocks.items[b]
}

// The call that an instruction is.
get_call :: #force_inline proc(f: ^Function, inst: ^Inst) -> ^Call {
	return &f.calls.items[inst.c]
}

// What a value is now: what took its place, if something did.
resolve :: #force_inline proc(f: ^Function, id: Id) -> Id {
	is := id
	for f.insts.items[is].op == .Copy do is = f.insts.items[is].a
	return is
}

// An instruction as it's given, in no block's code yet. Its block has to be said.
make_inst :: proc(f: ^Function, inst: Inst) -> Id {
	push(f.arena, &f.insts, inst)
	return Id(len(f.insts.items) - 1)
}

// One at the end of a block, which has no end yet.
add_inst :: proc(f: ^Function, b: Block_Id, inst: Inst) -> Id {
	put := inst
	put.block = b
	id := make_inst(f, put)
	push(f.arena, &f.blocks.items[b].code, id)
	return id
}

// The floating value that's this, or NONE if there's none yet. A Literal, Symbol or Text has its name.
find_floating :: proc(f: ^Function, inst: Inst, name: cstring = nil) -> Id {
	return f.floats == nil ? NONE : f.floats[float_place(f, inst, name)]
}

// The same, made if there's none yet.
floating :: proc(f: ^Function, inst: Inst, name: cstring = nil) -> Id {
	holds(has(inst.op, {.Floating}))
	if int(f.float_count) * 2 >= len(f.floats) do more_floats(f)
	at := float_place(f, inst, name)
	if f.floats[at] != NONE do return f.floats[at]
	put := inst
	put.block = NOWHERE
	if name != nil {
		push(f.arena, &f.names, name)
		put.c = Id(len(f.names.items) - 1)
	}
	f.float_count += 1
	f.floats[at] = make_inst(f, put)
	return f.floats[at]
}

// A Room, which is a place of its own: another of the same size isn't this one, so `floating` doesn't make them.
make_room :: proc(f: ^Function, bytes: i64) -> Id {
	return make_inst(f, {op = .Room, kind = .Address, imm = bytes, block = NOWHERE})
}

constant :: proc(f: ^Function, value: i64, kind := Kind.Word) -> Id {
	return #force_inline floating(f, {op = .Const, kind = kind, imm = value})
}

constant_of :: proc(f: ^Function, id: Id) -> (value: i64, is: bool) {
	inst := get(f, id)
	return inst.imm, inst.op == .Const
}

// `was` is `now` from here on, wherever it's used. Whoever does this for a value that's in a block's code leaves it there, for `tidy`.
replace :: proc(f: ^Function, was, now: Id) {
	holds(was != now && resolve(f, now) != was)
	inst := get(f, was)
	inst.op, inst.a = .Copy, now
}

// The name of a Literal, a Symbol or a Text.
name_of :: #force_inline proc(f: ^Function, id: Id) -> cstring {
	return f.names.items[f.insts.items[id].c]
}

// Whether two names are the same. `==` first goes over the whole of both to see how long they are, and most of those that are compared differ early on.
same_name :: proc "contextless" (a, b: cstring) -> bool #no_bounds_check {
	a, b := ([^]u8)(a), ([^]u8)(b)
	if a == b do return true
	if a == nil || b == nil do return false
	for i := 0; a[i] == b[i]; i += 1 do if a[i] == 0 do return true
	return false
}

// What ends a block.
end_of :: #force_inline proc(f: ^Function, b: Block_Id) -> ^Inst {
	return get(f, last(f.blocks.items[b].code)^)
}

// How many edges it has.
out_count :: #force_inline proc(f: ^Function, b: Block_Id) -> int {
	op := end_of(f, b).op
	return op == .Branch ? 2 : int(op == .Jump)
}

// Where in `floats` it is, or would be.
@(private = "file")
float_place :: #force_inline proc(f: ^Function, inst: Inst, name: cstring) -> u32 {
	wrap := u32(len(f.floats) - 1)
	at := float_hash(inst, name) & wrap
	for ; f.floats[at] != NONE; at = (at + 1) & wrap {
		is := get(f, f.floats[at])
		if is.op == inst.op && is.kind == inst.kind && is.flags == inst.flags && is.imm == inst.imm && (name == nil || same_name(f.names.items[is.c], name)) do break
	}
	return at
}

@(private = "file")
float_hash :: proc(inst: Inst, name: cstring) -> u32 {
	hash := (u64(inst.op) << 16 | u64(inst.kind) << 8 | u64(transmute(u8)inst.flags)) * 0x9E3779B97F4A7C15 ~ u64(inst.imm)
	if name != nil do for c := ([^]u8)(name); c[0] != 0; c = c[1:] do hash = (hash ~ u64(c[0])) * 1099511628211
	hash *= 0xff51afd7ed558ccd
	return u32(hash ~ hash >> 32)
}

@(private = "file")
more_floats :: proc(f: ^Function) {
	was := f.floats
	f.floats = arena_make(f.arena, Id, max(len(was) * 2, 16))
	wrap := u32(len(f.floats) - 1)
	for id in was {
		if id == NONE || !has(get(f, id).op, {.Floating}) do continue // not one that was replaced
		inst := get(f, id)
		named := inst.op == .Literal || inst.op == .Symbol || inst.op == .Text
		at := float_hash(inst^, named ? name_of(f, id) : nil) & wrap
		for f.floats[at] != NONE do at = (at + 1) & wrap
		f.floats[at] = id
	}
}

// The values an instruction takes: those of a, b and c that are, and a call's arguments. Each can be changed where it is, and one can be NONE:
//
//	for ids in takes(f, inst) do for &id in ids do if id != NONE do id = resolve(f, id)
takes :: #force_inline proc(f: ^Function, inst: ^Inst) -> (ids: [2][]Id) {
	ids[0] = ([^]Id)(&inst.a)[:OP_INFOS[inst.op].takes]
	if inst.op == .Call || inst.op == .Call_Ptr {
		call := get_call(f, inst)
		ids[1] = call.args[:call.sig.count]
	}
	return
}
#assert(offset_of(Inst, b) == offset_of(Inst, a) + size_of(Id) && offset_of(Inst, c) == offset_of(Inst, b) + size_of(Id))

// A sum that makes an Address stays in the same object as its first
// operand. A word made with the same arithmetic can point anywhere.
is_address_sum :: proc(inst: ^Inst) -> bool {
	return inst.kind == .Address && (inst.op == .Add || inst.op == .Sub)
}

root_of :: proc(f: ^Function, id: Id) -> Id {
	is := resolve(f, id)
	for is_address_sum(get(f, is)) do is = resolve(f, get(f, is).a)
	return is
}

// A new object can also be returned as a word.
is_new :: proc(f: ^Function, id: Id) -> bool {
	inst := get(f, id)
	return (inst.op == .Call || inst.op == .Call_Ptr) && .Fresh in get_call(f, inst).effects
}

// The flag that Unwound asks about is one byte on its own. Its address
// can come through a parameter, memory or arithmetic.
can_be_flag :: proc(f: ^Function, address: Id, width: u8) -> bool {
	if width != 1 do return false
	root := root_of(f, address)
	at := get(f, root)
	#partial switch at.op {
	case .Room, .Literal, .Text: return false
	case .Symbol: return .Weak in at.flags || is_flag(f, root)
	case .Call, .Call_Ptr: return !is_new(f, root)
	}
	return true
}

// Whether the address is the flag itself.
is_flag :: proc(f: ^Function, address: Id) -> bool {
	return get(f, address).op == .Symbol && name_of(f, address) == "sl_unwinding"
}

// What's at a symbol, if somebody knows.
data_at :: proc(f: ^Function, symbol: cstring) -> (is: Datum, known: bool) {
	if f.data == nil do return
	return f.data.ask(f.data.data, symbol)
}

// The text of a literal, if that's known.
literal_text :: proc(f: ^Function, id: Id) -> (text: string, known: bool) {
	if get(f, id).op != .Literal do return
	is := data_at(f, name_of(f, id)) or_return
	return is.text, is.literal
}

// What a function's blocks are to each other. Made by `shape`, and out of date once an edge or a block changes.
Shape :: struct {
	place:         []u32, // of each block in `order`, or NO_PLACE
	first:         []u32, // the edges into block b are preds[first[b]] up to preds[first[b + 1]]
	preds:         []Pred,
	above:         []Block_Id, // the last block that every way to this one goes through, or NOWHERE for the first
	enter, leave:  []u32, // b is above c, however far, if enter[b] <= enter[c] and leave[c] <= leave[b]
	loop:          []Block_Id, // the head of the innermost loop it's in, or NOWHERE. A head is in its own
	outer:         []Block_Id, // of a head: the head of the innermost loop around its own, or NOWHERE
	depth:         []u32, // how many loops it's in
}

Pred :: struct {
	from: Block_Id,
	edge: u32,
}

// Whether every way to b goes through a, which is so of a itself.
is_over :: #force_inline proc(s: ^Shape, a, b: Block_Id) -> bool {
	return s.enter[a] <= s.enter[b] && s.leave[b] <= s.leave[a]
}

// The edges into a block.
preds_of :: #force_inline proc(s: ^Shape, b: Block_Id) -> []Pred {
	return s.preds[s.first[b]:s.first[b + 1]]
}
