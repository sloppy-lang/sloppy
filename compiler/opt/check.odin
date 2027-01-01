package opt

import "core:fmt"
import "core:strings"

// Whether a function is what ir.odin says. It's looked at in the order it's in, and the first thing that's wrong is what's said, with its function, block and
// instruction as `text_of` has them. What's looked at first is what the rest relies on: the lists, then the edges, then the values.

// What's wrong with a function, or nil if it's as ir.odin says: every use after what makes it on all ways there, kinds and widths, one end to a block, edges with
// as many arguments as parameters, the order, loops with one way in, and Unwound and Second where they belong.
//
// It's for a function that a pass is done with and `tidy` has gone over. So it takes nothing that was removed, and nothing an operation has no use for: a width
// that was left on an Add, or an edge on a Return, would sooner or later be taken for something.
check_function :: proc(f: ^Function) -> Problem {
	c := Checker{f = f, block = NOWHERE}
	check_signature(&c, &f.sig, "the function's signature") or_return
	check_lists(&c) or_return
	check_edges(&c) or_return
	c.shape = shape(f)
	for &block, b in f.blocks.items {
		if !block.head do continue
		c.block = Block_Id(b)
		for pred in preds_of(&c.shape, c.block) {
			around := c.place[pred.from] >= c.place[b]
			must(&c, !around || is_over(&c.shape, c.block, pred.from), "a loop's head that some way into the loop doesn't go through") or_return
		}
	}
	c.called = make([]bool, len(f.calls.items))
	c.floated = make([]bool, len(f.insts.items))
	for b in f.order.items {
		c.block = b
		for param in get_block(f, b).params.items {
			c.id = param
			inst := get(f, param)
			must(&c, inst.kind in VALUE, "a parameter that's no value") or_return
			plain := inst.width == 0 && inst.flags == {} && inst.a == NONE && inst.b == NONE && inst.c == NONE && inst.imm == 0
			must(&c, plain, "a parameter has only its kind: what it's given is in the edges") or_return
		}
		for id in get_block(f, b).code.items {
			c.id = id
			check_instruction(&c, get(f, id)) or_return
		}
	}
	return nil
}

// All of a program's functions, and that `by_name` and each Call.to are right about them.
check_program :: proc(program: ^Program) -> Problem {
	for f in program.functions {
		if f == nil do continue
		check_function(f) or_return
		check_calls(program, f) or_return
		check_names(program, f) or_return
	}
	for f, i in program.functions {
		if f == nil do continue
		is, found := program.by_name[string(f.sig.name)]
		if !found || int(is) != i do return fmt.aprintf("%s: Program.by_name doesn't have it, or another by its name", f.sig.name)
	}
	// Whichever it comes to first, this is what it says.
	for _, i in program.by_name do if int(i) >= len(program.functions) do return "Program.by_name has a function that isn't there"
	return nil
}

check :: proc {
	check_function,
	check_program,
}

// Why a call can't say in Call.to that it goes to the function with this signature, though it has its name, or "" if it can. Whoever fills in Call.to asks
// this, and `check` does.
//
// The compiler doesn't always call a function by the signature it gave it, and that's fine where the machine passes the same in the same places. An I64, a
// Str, an Obj and an Addr stand for each other, a Bool for one of those and the other way around, and a call may drop a result of one word. All else has to be
// equal. Whoever puts the function in the call's place converts: an Addr is a Text, and a Bool for a word is an Extend of 1 byte. Where one side has a word for
// the other's Bool, given or returned, only its low byte is anything. So that's an Extend of 1 byte and then Ne 0.
misfit :: proc(call: ^Call, function: ^Lab_Sig) -> string {
	// What's passed in the next register for a word, and given back in the first, whatever the compiler calls it.
	is_one_word :: proc(kind: Lab_Kind) -> bool {
		return kind == .I64 || kind == .Str || kind == .Obj || kind == .Addr || kind == .Bool
	}
	stands_for :: proc(a, b: Lab_Kind) -> bool {
		return a == b || (is_one_word(a) && is_one_word(b))
	}
	sig := call.sig
	if call.variadic != 0 do return "it's variadic, and the function isn't"
	if sig.count != function.count do return "the function has another number of parameters"
	for kind, i in sig.params[:sig.count] do if !stands_for(kind, function.params[i]) do return "the function has a parameter that's passed in another way"
	if sig.result == .Void && is_one_word(function.result) do return ""
	return stands_for(sig.result, function.result) ? "" : "the function gives its result in another way, or none"
}

@(private = "file")
Kinds :: bit_set[Kind;u8]
@(private = "file")
VALUE :: Kinds{.Bool, .Word, .Address}
@(private = "file")
WORD :: Kinds{.Word, .Address}

// What's asked of each operation by itself. What's particular to one is in `check_particular`.
@(private = "file")
Rule :: struct {
	widths: u8, // the ones it can have, added up. 0 is none
	flags:  Flags, // the ones it can have
	imm:    bool, // whether it has one
	makes:  Kinds, // the kinds it can make
	takes:  Kinds, // and the kinds it can be given
}

@(private = "file", rodata)
OP_RULES := [Op]Rule {
	.Nothing    = {},
	.Copy       = {},
	.Param      = {0, {}, true, VALUE, {}},
	.Const      = {0, {}, true, VALUE, {}},
	.Literal    = {0, {}, false, {.Address}, {}},
	.Symbol     = {0, {.Weak, .Thread}, false, {.Address}, {}},
	.Text       = {0, {}, false, {.Address}, {}},
	.Room       = {0, {}, true, {.Address}, {}},
	.Phi        = {0, {}, false, VALUE, {}},
	.Add        = {0, {}, false, WORD, WORD},
	.Sub        = {0, {}, false, WORD, WORD},
	.Mul        = {0, {}, false, WORD, WORD},
	.And        = {0, {}, false, WORD, WORD},
	.Or         = {0, {}, false, WORD, WORD},
	.Xor        = {0, {}, false, WORD, WORD},
	.Shl        = {0, {}, false, WORD, WORD},
	.Shr        = {0, {}, false, WORD, WORD},
	.Sar        = {0, {}, false, WORD, WORD},
	.Div        = {4 | 8, {}, false, {.Word}, WORD},
	.Rem        = {4 | 8, {}, false, {.Word}, WORD},
	.Udiv       = {4 | 8, {}, false, {.Word}, WORD},
	.Urem       = {4 | 8, {}, false, {.Word}, WORD},
	.Extend     = {1 | 2 | 4, {.Signed}, false, {.Word}, VALUE},
	.Eq         = {0, {}, false, {.Bool}, VALUE},
	.Ne         = {0, {}, false, {.Bool}, VALUE},
	.Lt         = {0, {}, false, {.Bool}, WORD},
	.Le         = {0, {}, false, {.Bool}, WORD},
	.Ult        = {0, {}, false, {.Bool}, WORD},
	.Ule        = {0, {}, false, {.Bool}, WORD},
	.Add_Over   = {4 | 8, {.Signed}, false, {.Bool}, WORD},
	.Sub_Over   = {4 | 8, {.Signed}, false, {.Bool}, WORD},
	.Mul_Over   = {4 | 8, {.Signed}, false, {.Bool}, WORD},
	.Select     = {0, {}, false, VALUE, VALUE},
	.Fadd       = {4 | 8, {}, false, {.Word}, WORD},
	.Fsub       = {4 | 8, {}, false, {.Word}, WORD},
	.Fmul       = {4 | 8, {}, false, {.Word}, WORD},
	.Fdiv       = {4 | 8, {}, false, {.Word}, WORD},
	.Flt        = {4 | 8, {}, false, {.Bool}, WORD},
	.Fle        = {4 | 8, {}, false, {.Bool}, WORD},
	.Feq        = {4 | 8, {}, false, {.Bool}, WORD},
	.Fne        = {4 | 8, {}, false, {.Bool}, WORD},
	.From_Int   = {4 | 8, {}, false, {.Word}, WORD},
	.To_Int     = {4 | 8, {}, true, {.Word}, WORD},
	.To_Float   = {4 | 8, {}, true, {.Word}, WORD},
	.Load       = {1 | 2 | 4 | 8, {.Signed, .Atomic}, true, WORD, WORD},
	.Store      = {1 | 2 | 4 | 8, {}, true, {.None}, VALUE},
	.Swap       = {1 | 2 | 4 | 8, {}, false, WORD, WORD},
	.Swap_Add   = {1 | 2 | 4 | 8, {}, false, WORD, WORD},
	.Cas        = {1 | 2 | 4 | 8, {}, false, WORD, WORD},
	.Call       = {0, {}, false, VALUE + {.None}, {}},
	.Call_Ptr   = {0, {}, false, VALUE + {.None}, WORD},
	.Second     = {0, {}, false, {.Word}, VALUE},
	.Unwound    = {0, {}, false, {.Bool}, {}},
	.Jump       = {0, {}, false, {.None}, {}},
	.Branch     = {0, {}, false, {.None}, {.Bool}},
	.Return     = {0, {}, false, {.None}, VALUE},
	.Return_Two = {0, {}, false, {.None}, WORD},
	.Trap       = {0, {}, false, {.None}, {}},
}

@(private = "file")
Checker :: struct {
	f:       ^Function,
	shape:   Shape,
	place:   []u32, // of each block in `order`, or NO_PLACE
	at:      []u32, // where each instruction is in the function, or NO_PLACE
	called:  []bool, // which Calls some instruction has
	floated: []bool, // which floating values have been looked at
	// What's being looked at, for the message:
	block:   Block_Id,
	id:      Id,
}

@(private = "file")
wrong :: proc(c: ^Checker, why: ..string) -> Problem {
	b := strings.builder_make()
	fmt.sbprintf(&b, "%s: ", c.f.sig.name == nil || c.f.sig.name == "" ? "a function without a name" : c.f.sig.name)
	if c.block != NOWHERE do fmt.sbprintf(&b, "%s: ", block_name(c.f, c.block))
	if c.id != NONE do fmt.sbprintf(&b, "`%s`: ", inst_text(c.f, c.id))
	for part in why do strings.write_string(&b, part)
	return strings.to_string(b)
}

@(private = "file")
must :: #force_inline proc(c: ^Checker, so: bool, why: string) -> Problem {
	if so do return nil
	return wrong(c, why)
}

// The same of a value that what's being looked at takes, which is named.
@(private = "file")
must_be :: #force_inline proc(c: ^Checker, value: Id, so: bool, why: string) -> Problem {
	if so do return nil
	return wrong(c, value_name(c.f, value), why)
}

@(private = "file")
check_signature :: proc(c: ^Checker, sig: ^Lab_Sig, of: string) -> Problem {
	if sig.name == nil do return wrong(c, of, " has no name")
	if sig.count > LAB_MAX_PARAMS do return wrong(c, of, " has too many parameters")
	rooms := 0
	for kind in sig.params[:sig.count] {
		#partial switch kind {
		case .Bool, .I64, .Str, .Obj, .Addr, .F64, .Stack:
		case .Sret: rooms += 1
		case: return wrong(c, of, " has a parameter of a kind that's none")
		}
	}
	if rooms > 1 do return wrong(c, of, " has two results in memory")
	if sig.result > .F64_F64 || sig.result == .Slot || sig.result == .Addr || sig.result == .Stack {
		return wrong(c, of, " has a result of a kind that's none")
	}
	return nil
}

// Every block that isn't removed is in the order once, and every instruction in one block's list once, and says so itself.
@(private = "file")
check_lists :: proc(c: ^Checker) -> Problem {
	f := c.f
	must(c, f.arena != nil && len(f.insts.items) > 0 && len(f.blocks.items) > 0, "it was never made: `new_function` does") or_return
	must(c, get(f, NONE).op == .Nothing, "insts[0] is an instruction") or_return
	must(c, len(f.order.items) > 0 && f.order.items[0] == 0, "it doesn't start with blocks[0]") or_return
	c.place = scratch(u32, len(f.blocks.items), NO_PLACE)
	c.at = scratch(u32, len(f.insts.items), NO_PLACE)
	next := u32(0)
	for b, place in f.order.items {
		c.block = b
		must(c, is_block(f, b), "a block that isn't there") or_return
		block := get_block(f, b)
		must(c, c.place[b] == NO_PLACE, "it's in the order twice") or_return
		must(c, !block.gone, "it was removed, and is still in the order") or_return
		c.place[b] = u32(place)
		for param in block.params.items {
			check_listed(c, param, &next) or_return
			must(c, get(f, param).op == .Phi, "a parameter that isn't a Phi") or_return
		}
		must(c, len(block.code.items) > 0, "nothing is in it") or_return
		for id, i in block.code.items {
			check_listed(c, id, &next) or_return
			op := get(f, id).op
			must(c, op != .Nothing && op != .Copy, "it was removed, and is still in the block") or_return
			must(c, op != .Phi, "a Phi among a block's instructions") or_return
			must(c, !has(op, {.Floating}), "it belongs in no block") or_return
			must(c, !has(op, {.Ends}) || i + 1 == len(block.code.items), "there's more after what ends the block") or_return
		}
		c.id = NONE
		must(c, has(end_of(f, b).op, {.Ends}), "it has no end") or_return
	}
	for &block, b in f.blocks.items {
		c.block = Block_Id(b)
		must(c, block.gone || c.place[b] != NO_PLACE, "it's neither in the order nor removed") or_return
	}
	c.block = NOWHERE
	return nil
}

@(private = "file")
check_listed :: proc(c: ^Checker, id: Id, next: ^u32) -> Problem {
	c.id = NONE
	must(c, id != NONE && is_inst(c.f, id), "an instruction that isn't there") or_return
	c.id = id
	must(c, is_op(get(c.f, id).op), "it isn't an operation") or_return
	must(c, c.at[id] == NO_PLACE, "it's in a block twice, or in two") or_return
	must(c, get(c.f, id).block == c.block, "it says it's in another block") or_return
	c.at[id] = next^
	next^ += 1
	return nil
}

// Blocks are only gone to where the order lets them be.
@(private = "file")
check_edges :: proc(c: ^Checker) -> Problem {
	f := c.f
	from_earlier, from_later := make([]bool, len(f.blocks.items)), make([]bool, len(f.blocks.items))
	must(c, len(get_block(f, 0).params.items) == 0, "where the function starts has parameters, and nothing to give them") or_return
	for from in f.order.items {
		c.block = from
		c.id = last(get_block(f, from).code)^
		count := out_count(f, from)
		for edge, e in get_block(f, from).out {
			if e >= count {
				must(c, edge.to == NOWHERE && len(edge.args) == 0, "the block has an edge that its end doesn't go along") or_return
				continue
			}
			must(c, is_block(f, edge.to) && c.place[edge.to] != NO_PLACE, "it goes to a block that isn't there") or_return
			must(c, edge.to != 0, "it goes to where the function starts") or_return
			to := get_block(f, edge.to)
			must(c, len(edge.args) == len(to.params.items), "it doesn't give as many values as the block has parameters") or_return
			back := c.place[edge.to] <= c.place[from]
			must(c, !back || to.head, "it goes back to a block that isn't a loop's head") or_return
			if back do from_later[edge.to] = true
			else do from_earlier[edge.to] = true
		}
	}
	c.id = NONE
	for b in f.order.items {
		c.block = b
		must(c, b == 0 || from_earlier[b], "no block before it goes to it") or_return
		must(c, !get_block(f, b).head || from_later[b], "it's a loop's head, and nothing goes back to it") or_return
	}
	c.block = NOWHERE
	return nil
}

// A value that's used by the instruction that's looked at, which is where it is: it was made on every way there.
@(private = "file")
check_used :: proc(c: ^Checker, value: Id) -> (kind: Kind, problem: Problem) {
	f := c.f
	must(c, value != NONE, "it takes a value that's none") or_return
	must(c, is_inst(f, value), "it takes a value that isn't there") or_return
	made := get(f, value)
	must_be(c, value, is_op(made.op) && made.op != .Nothing && made.op != .Copy, " was removed, and is still used") or_return
	if has(made.op, {.Floating}) {
		if !c.floated[value] do check_floating(c, value, made) or_return
		return made.kind, nil
	}
	must_be(c, value, is_block(f, made.block) && c.at[value] != NO_PLACE, " is in no block, and is still used") or_return
	must_be(c, value, made.kind != .None, " is no value") or_return
	before := made.block == c.block ? c.at[value] < c.at[c.id] : is_over(&c.shape, made.block, c.block)
	must_be(c, value, before, " isn't made on every way here") or_return
	branched_on := get(f, c.id).op == .Branch && get(f, c.id).a == value
	must_be(c, value, made.op != .Unwound || branched_on, " says whether there's a panic now, and is used later") or_return
	return made.kind, nil
}

@(private = "file")
check_floating :: proc(c: ^Checker, value: Id, made: ^Inst) -> Problem {
	f, rule := c.f, OP_RULES[made.op]
	c.floated[value] = true
	must_be(c, value, made.block == NOWHERE, " floats, and says it's in a block") or_return
	must_be(c, value, made.kind in rule.makes, " is of a kind it can't be") or_return
	named := made.op == .Literal || made.op == .Symbol || made.op == .Text
	more := made.width != 0 || made.a != NONE || made.b != NONE || made.flags - rule.flags != {} || (!named && made.c != NONE) || (!rule.imm && made.imm != 0)
	must_be(c, value, !more, " has more than it has a use for") or_return
	name := named && int(made.c) < len(f.names.items) ? f.names.items[made.c] : nil
	must_be(c, value, !named || (name != nil && (made.op == .Text || name != "")), " has no name") or_return
	#partial switch made.op {
	case .Param:
		is := u64(made.imm) < u64(f.sig.count) && made.kind == kind_of(f.sig.params[made.imm])
		must_be(c, value, is, " isn't one of the function's parameters, of its kind") or_return
	case .Const:
		is := made.kind == .Word || (made.kind == .Bool ? u64(made.imm) < 2 : made.imm == 0)
		must_be(c, value, is, " isn't a value of its kind") or_return
	case .Symbol: must_be(c, value, made.flags != {.Weak, .Thread}, " is both weak and a thread's own") or_return
	case .Room:
		must_be(c, value, made.imm > 0 && made.imm <= 1 << 20, " isn't of 1 byte to a MiB") or_return
		return nil // each is a place of its own
	}
	return must_be(c, value, find_floating(f, made^, name) == value, " is there twice, or `floating` didn't make it")
}

@(private = "file")
check_instruction :: proc(c: ^Checker, inst: ^Inst) -> Problem {
	f, rule := c.f, OP_RULES[inst.op]
	must(c, inst.kind in rule.makes, "it can't make a value of that kind, or none") or_return
	one_width := inst.width != 0 && inst.width & (inst.width - 1) == 0 && inst.width & rule.widths != 0
	must(c, rule.widths != 0 ? one_width : inst.width == 0, "it can't have that width") or_return
	must(c, inst.flags - rule.flags == {}, "it can't have those flags") or_return
	must(c, rule.imm || inst.imm == 0, "it has an imm, and no use for it") or_return
	calls := inst.op == .Call || inst.op == .Call_Ptr
	count := int(OP_INFOS[inst.op].takes)
	if inst.op == .Return && f.sig.result == .Void do count = 0
	given := [3]Id{inst.a, inst.b, inst.c}
	needless := (count < 1 && inst.a != NONE) || (count < 2 && inst.b != NONE) || (count < 3 && inst.c != NONE && !calls)
	must(c, !needless, "it's given a value it has no use for") or_return
	kinds: [3]Kind
	for value, i in given[:count] {
		kinds[i] = check_used(c, value) or_return
		why := kinds[i] == .Bool ? "it's given a Bool where it takes a word" : "it's given a word where it takes a Bool"
		must(c, kinds[i] in rule.takes, why) or_return
	}
	if calls do check_call(c, inst) or_return
	check_particular(c, inst, kinds) or_return
	if !has(inst.op, {.Ends}) do return nil
	for edge in get_block(f, c.block).out[:out_count(f, c.block)] do for id, i in edge.args {
		kind := check_used(c, id) or_return
		must(c, id != inst.a || get(f, inst.a).op != .Unwound, "it gives whether there's a panic now to another block") or_return
		param := get(f, get_block(f, edge.to).params.items[i])
		must(c, (kind == .Bool) == (param.kind == .Bool), "it gives a Bool for a word, or a word for a Bool") or_return
	}
	return nil
}

@(private = "file")
check_particular :: proc(c: ^Checker, inst: ^Inst, kinds: [3]Kind) -> Problem {
	f := c.f
	code := get_block(f, c.block).code.items
	place := int(c.at[c.id] - c.at[code[0]]) // in the block
	a_bool, b_bool, c_bool := kinds[0] == .Bool, kinds[1] == .Bool, kinds[2] == .Bool
	#partial switch inst.op {
	case .Extend: return must(c, !a_bool || (inst.width == 1 && inst.flags == {}), "a Bool is a word by 1 byte with zeros above it")
	case .Add, .Sub:
		of_b := inst.kind == .Address && kinds[0] != .Address && kinds[1] == .Address
		return must(c, !of_b, "it makes an address of what its a is of, and only its b is one")
	case .Eq, .Ne: return must(c, a_bool == b_bool, "it compares a Bool to a word")
	case .Add_Over, .Sub_Over, .Mul_Over: return must(c, inst.width == 4 || .Signed in inst.flags, "of 8 bytes it's always signed")
	case .Select:
		must(c, a_bool, "it's chosen by a word") or_return
		return must(c, b_bool == c_bool && b_bool == (inst.kind == .Bool), "it chooses between a Bool and a word, or makes the other")
	case .To_Int: return must(c, inst.imm == 4 || inst.imm == 8, "it makes an integer of 4 or 8 bytes")
	case .To_Float: return must(c, inst.imm == 12 - i64(inst.width), "it makes a float of 4 bytes from one of 8, or the other way around")
	case .Load:
		must(c, inst.kind != .Address || inst.width == 8, "an address has 8 bytes") or_return
		must(c, .Signed not_in inst.flags || inst.width < 8, "8 bytes have nothing above them for the sign") or_return
		return must(c, .Atomic not_in inst.flags || inst.width == 8, "only 8 bytes are read atomically")
	case .Store:
		must(c, !a_bool, "a Bool isn't an address") or_return
		return must(c, !b_bool || inst.width == 1, "a Bool has 1 byte")
	case .Swap, .Swap_Add, .Cas: return must(c, inst.kind != .Address || inst.width == 8, "an address has 8 bytes")
	case .Second:
		before := place > 0 ? code[place - 1] : NONE
		of_a := before != NONE && before == inst.a && (get(f, before).op == .Call || get(f, before).op == .Call_Ptr)
		must(c, of_a, "it isn't right after the call it's of") or_return
		return must(c, two_words(get_call(f, get(f, before)).sig.result), "the call gives one word")
	case .Unwound:
		after := place + 1 < len(code) ? code[place + 1] : NONE
		return must(c, after != NONE && get(f, after).op == .Branch && get(f, after).a == c.id, "it isn't right before the Branch that it's for")
	case .Return:
		must(c, !two_words(f.sig.result), "the function gives two words") or_return
		return must(c, f.sig.result == .Void || a_bool == (f.sig.result == .Bool), "it gives a Bool for a word, or a word for a Bool")
	case .Return_Two: return must(c, two_words(f.sig.result), "the function gives one word, or none")
	}
	return nil
}

@(private = "file")
check_call :: proc(c: ^Checker, inst: ^Inst) -> Problem {
	must(c, int(inst.c) < len(c.f.calls.items), "it's of a call that isn't there") or_return
	must(c, !c.called[inst.c], "another instruction has the same Call") or_return
	c.called[inst.c] = true
	call := get_call(c.f, inst)
	must(c, call.sig != nil, "it has no signature") or_return
	sig := call.sig^
	if inst.op == .Call_Ptr do sig.name = "" // which has none
	check_signature(c, &sig, "what it calls") or_return
	must(c, inst.op == .Call_Ptr || sig.name != "", "what it calls has no name") or_return
	must(c, inst.kind == kind_of(sig.result), "it doesn't make what it calls gives") or_return
	must(c, call.variadic <= 1 + sig.count, "its `...` comes after more parameters than there are") or_return
	must(c, transmute(u8)call.effects >> len(Effect) == 0, "it has an effect that's none") or_return
	must(c, sig.count == 0 || call.args != nil, "it has no arguments") or_return
	for kind, i in sig.params[:sig.count] {
		if kind == .Addr {
			must(c, i == 0 || (i == 1 && sig.params[0] == .Addr), "a text that isn't its first argument, or its second after one") or_return
			must(c, call.args[i] == NONE && call.text[i] != nil, "an argument that's a text isn't there, or is a value too") or_return
			continue
		}
		must(c, i > 1 || call.text[i] == nil, "it has a text for what's a value") or_return
		given := check_used(c, call.args[i]) or_return
		must(c, (given == .Bool) == (kind == .Bool), "it's given a Bool for a word, or a word for a Bool") or_return
	}
	for i in int(sig.count) ..< 2 do must(c, call.text[i] == nil, "it has a text for no parameter") or_return
	return nil
}

// A call that says which of the program's functions it goes to has to be right about it.
@(private = "file")
check_calls :: proc(program: ^Program, f: ^Function) -> Problem {
	for b in f.order.items do for id in get_block(f, b).code.items {
		inst := get(f, id)
		if inst.op != .Call && inst.op != .Call_Ptr do continue
		call := get_call(f, inst)
		if call.to == NO_FUNCTION do continue
		c := Checker{f = f, block = b, id = id}
		must(&c, inst.op == .Call, "it calls an address, and says which function") or_return
		there := int(call.to) < len(program.functions) && program.functions[call.to] != nil
		must(&c, there, "it goes to a function that isn't there") or_return
		to := &program.functions[call.to].sig
		if to.name != call.sig.name do return wrong(&c, "it goes to ", string(to.name))
		if why := misfit(call, to); why != "" do return wrong(&c, why)
	}
	return nil
}

// A function that was removed can't be called or have its address taken any more, by its name either. A linker would only say so of a whole program.
@(private = "file")
check_names :: proc(program: ^Program, f: ^Function) -> Problem {
	is_gone :: proc(program: ^Program, name: cstring) -> bool {
		is, found := program.by_name[string(name)]
		return found && int(is) < len(program.functions) && program.functions[is] == nil
	}
	is_lost :: proc(program: ^Program, f: ^Function, value: Id) -> bool {
		return get(f, value).op == .Symbol && is_gone(program, name_of(f, value))
	}
	lost: cstring
	for b in f.order.items {
		c := Checker{f = f, block = b}
		for id in get_block(f, b).code.items {
			inst := get(f, id)
			if inst.op == .Call && is_gone(program, get_call(f, inst).sig.name) do lost = get_call(f, inst).sig.name
			if inst.op == .Unwound && is_gone(program, "lab_unwound") do lost = "lab_unwound" // which it's written as a call of
			for ids in takes(f, inst) do for value in ids do if value != NONE && is_lost(program, f, value) do lost = name_of(f, value)
			c.id = id
			if lost != nil do return wrong(&c, string(lost), " was removed")
		}
		c.id = NONE
		for edge in get_block(f, b).out[:out_count(f, b)] do for value in edge.args do if is_lost(program, f, value) do lost = name_of(f, value)
		if lost != nil do return wrong(&c, "it goes on with the address of ", string(lost), ", which was removed")
	}
	return nil
}
