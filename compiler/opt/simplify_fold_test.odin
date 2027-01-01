#+build !wasi
package opt

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"

// What `fold` makes of an operation, held to what the operation means: see meaning_test.odin.
//
// Every operation is made of every other, with two unknown words and the numbers where things change, folded, and tried with all pairs of the words near those
// numbers. Then bigger ones by chance, and more with something known of the words, tried with words of which it's so. An address has to stay one of the same
// thing too. That's millions of operations, so usually this does a few of them, always the same ones.
//
//	SLOPPY_OPT_FOLD=all      does everything, which takes minutes
//	SLOPPY_OPT_FOLD=3/20     does the third twentieth of that

@(private = "file", rodata)
CONSTANTS := [21]i64 {
	0, 1, -1, 2, 3, -2, 7, 8, 32, 48, 56, 63, 255, 256, 65535, 0xffffffff, 0x80000000, i64(max(i32)), i64(min(i32)), max(i64), min(i64),
}

// How much to do: what's from `part` on, in steps of `parts`.
@(private = "file")
Portion :: struct {
	part, parts: int,
}

// `usual` says which part is done when nothing's said.
@(private = "file")
portion :: proc(t: ^testing.T, usual: int) -> Portion {
	said := os.get_env("SLOPPY_OPT_FOLD", context.allocator)
	if said == "" do return {usual / 3, usual}
	if said == "all" do return {0, 1}
	of := strings.split(said, "/")
	part, part_is := strconv.parse_int(of[0])
	parts, parts_is := strconv.parse_int(len(of) == 2 ? of[1] : "")
	if !part_is || !parts_is || part < 1 || part > parts do testing.fail_now(t, "SLOPPY_OPT_FOLD is `all`, or a part as in 3/20")
	return {part - 1, parts}
}

// Numbers that are the same each time.
@(private = "file")
Random :: struct {
	state: u64,
}
@(private = "file")
random_from :: proc(seed: int) -> Random {
	return {u64(seed) * 0x9E3779B97F4A7C15 + 1}
}
@(private = "file")
below :: proc(r: ^Random, n: int) -> int {
	r.state ~= r.state >> 12
	r.state ~= r.state << 25
	r.state ~= r.state >> 27
	return int((r.state * 0x2545F4914F6CDD1D >> 32) * u64(n) >> 32)
}

// The two words, for each time the operations are worked out.
@(private = "file")
Inputs :: struct {
	x, y: [dynamic]u64,
}

// All pairs of what's near a number where something changes: near a few of them, or near all.
@(private = "file")
edges :: proc(all: bool) -> Inputs {
	words: [dynamic]u64
	for bit in ([]uint{0, 7, 8, 15, 16, 31, 32, 62, 63}) do for off in -1 ..= 1 {
		if !all && (bit == 7 || bit == 15 || bit == 16 || bit == 62 || off > 0) do continue
		word := (u64(1) << bit) + u64(i64(off))
		append(&words, word, -word)
	}
	append(&words, 3, 0x123456789abcdef, 0x3ff0000000000000, 0x7ff8000000000001)
	if all do append(&words, 5, 100, 0x5555555555555555, 0x7ff0000000000000, 0x3f800000, 0x7fc00000)
	pairs: Inputs
	for a in words do for b in words {
		append(&pairs.x, a)
		append(&pairs.y, b)
	}
	return pairs
}

// All pairs of 8 bits, as small numbers and at the top of the word, where they wrap.
@(private = "file")
bytes :: proc(up: uint) -> Inputs {
	pairs: Inputs
	for a in -128 ..< 128 do for b in -128 ..< 128 {
		append(&pairs.x, u64(i64(a)) << up)
		append(&pairs.y, u64(i64(b)) << up)
	}
	return pairs
}

// What a value is for each of the inputs, and whether it's ever worked out there.
@(private = "file")
Worked_Out :: struct {
	is:   []u64,
	runs: []bool,
}

// A function with what's made so far, and what each of it is for each of the inputs once something asks.
@(private = "file")
Values :: struct {
	f:      ^Function,
	inputs: Inputs,
	meant:  [dynamic]Inst, // what each was before it was folded, by its id
	of:     [dynamic]Worked_Out, // by its id, with nothing for one that nobody asked about
	x, y:   Id,
}

// `addresses` of the two words are addresses, x first. It's all in `memory`, which is emptied after.
@(private = "file")
values_of :: proc(memory: ^Arena, inputs: Inputs, addresses: int) -> ^Values {
	v := new(Values)
	v.f, v.inputs = new_function(memory, {}), inputs
	v.x = floating(v.f, {op = .Param, kind = addresses > 0 ? .Address : .Word})
	v.y = floating(v.f, {op = .Param, kind = addresses > 1 ? .Address : .Word, imm = 1})
	resize(&v.of, 3)
	always := scratch(bool, len(inputs.x), true)
	v.of[v.x], v.of[v.y] = {inputs.x[:], always}, {inputs.y[:], always}
	return v
}

@(private = "file")
worked_out :: proc(v: ^Values, id: Id) -> Worked_Out {
	if int(id) >= len(v.of) do resize(&v.of, int(id) + 1)
	if v.of[id].is == nil {
		inst := get(v.f, id)^
		count := len(v.inputs.x)
		v.of[id] = inst.op == .Const ? {scratch(u64, count, u64(inst.imm)), scratch(bool, count, true)} : work_out(v, v.meant[id])
	}
	return v.of[id]
}

@(private = "file")
work_out :: proc(v: ^Values, inst: Inst) -> Worked_Out {
	count, takes := len(v.inputs.x), OP_INFOS[inst.op].takes
	made := Worked_Out{make([]u64, count), make([]bool, count)}
	a := worked_out(v, takes > 0 ? inst.a : v.x)
	b := worked_out(v, takes > 1 ? inst.b : v.x)
	c := worked_out(v, takes > 2 ? inst.c : v.x)
	for i in 0 ..< count do if a.runs[i] && b.runs[i] && c.runs[i] do made.is[i], made.runs[i] = meaning(inst, a.is[i], b.is[i], c.is[i])
	return made
}

@(private = "file")
keep_as :: proc(v: ^Values, inst, was: Inst) -> Id {
	id := make_inst(v.f, inst)
	if int(id) >= len(v.meant) do resize(&v.meant, int(id) + 1)
	v.meant[id] = was
	return id
}

// What an address is of, as ir.odin says it of an Add and a Sub: x, y, or NONE for anything. What's of anything can come out as x where its number is always
// x's, but what's of x never as y.
@(private = "file")
thing_of :: proc(v: ^Values, inst: Inst) -> Id {
	if inst.kind != .Address || (inst.op != .Add && inst.op != .Sub) do return NONE
	return thing_at(v, inst.a)
}
@(private = "file")
thing_at :: proc(v: ^Values, id: Id) -> Id {
	inst := get(v.f, id)^
	if inst.kind != .Address do return NONE
	return id == v.x || id == v.y ? id : thing_of(v, inst)
}

@(private = "file")
shown :: proc(f: ^Function, i: Inst, deep := 0) -> string {
	if i.op == .Const do return i.kind == .Bool ? (i.imm != 0 ? "true" : "false") : fmt.tprint(i.imm)
	if i.op == .Param do return i.imm != 0 ? "y" : "x"
	s := strings.builder_make()
	fmt.sbprint(&s, OP_INFOS[i.op].name)
	if i.width != 0 do fmt.sbprint(&s, i.width)
	if .Signed in i.flags do fmt.sbprint(&s, " signed")
	if i.kind == .Address do fmt.sbprint(&s, " address")
	if deep > 6 do return fmt.sbprint(&s, "(...)")
	for id, n in ([]Id{i.a, i.b, i.c})[:OP_INFOS[i.op].takes] do fmt.sbprint(&s, n == 0 ? "(" : ", ", shown(f, get(f, id)^, deep + 1), sep = "")
	if i.op == .To_Int || i.op == .To_Float do fmt.sbprint(&s, " as", i.imm)
	return fmt.sbprint(&s, ")")
}

@(private = "file")
makes_bool :: proc(op: Op) -> bool {
	return has(op, {.Compares}) || op == .Add_Over || op == .Sub_Over || op == .Mul_Over
}

// Whether it's as `check` wants it: made of the kinds it can take, and of a width it can have.
@(private = "file")
fits :: proc(f: ^Function, inst: Inst) -> bool {
	is_bool :: proc(f: ^Function, id: Id) -> bool {return get(f, id).kind == .Bool}
	is_address :: proc(f: ^Function, id: Id) -> bool {return get(f, id).kind == .Address}
	takes := OP_INFOS[inst.op].takes
	if (takes > 0) != (inst.a != NONE) || (takes > 1) != (inst.b != NONE) || (takes > 2) != (inst.c != NONE) do return false
	if makes_bool(inst.op) && inst.kind != .Bool do return false
	if !makes_bool(inst.op) && inst.op != .Select && inst.kind == .Bool do return false
	if inst.imm != 0 && inst.op != .To_Int && inst.op != .To_Float do return false
	if inst.flags != {} && inst.op != .Extend && inst.op != .Add_Over && inst.op != .Sub_Over && inst.op != .Mul_Over do return false
	#partial switch inst.op {
	case .Eq, .Ne: return inst.width == 0 && is_bool(f, inst.a) == is_bool(f, inst.b)
	case .Extend:
		if is_bool(f, inst.a) do return inst.width == 1 && inst.flags == {}
		return inst.width == 1 || inst.width == 2 || inst.width == 4
	case .Select:
		return inst.width == 0 && is_bool(f, inst.a) && is_bool(f, inst.b) == is_bool(f, inst.c) && is_bool(f, inst.b) == (inst.kind == .Bool)
	case .Add, .Sub: if inst.kind == .Address && !is_address(f, inst.a) && is_address(f, inst.b) do return false
	}
	any_width := (inst.op >= .Div && inst.op <= .Urem) || (inst.op >= .Add_Over && inst.op <= .Mul_Over) || (inst.op >= .Fadd && inst.op <= .To_Float)
	if any_width ? inst.width != 4 && inst.width != 8 : inst.width != 0 do return false
	return !(takes > 0 && is_bool(f, inst.a)) && !(takes > 1 && is_bool(f, inst.b))
}

@(private = "file")
Trial :: struct {
	t:                    ^testing.T,
	tried, folded, wrong: int,
}

@(private = "file")
say :: proc(trial: ^Trial, f: ^Function, was: Inst, is: Id, now: Inst, how: string) {
	trial.wrong += 1
	if trial.wrong > 5 do return
	testing.expectf(trial.t, false, "%s: %s\n    became %s", how, shown(f, was), shown(f, is != NONE ? get(f, is)^ : now))
}

// Folds one and holds it to what it means, where `so` says it's reached, or everywhere. Gives the value it came out as, or if there's none, what it is as an
// instruction once `keep` says so.
@(private = "file")
try :: proc(trial: ^Trial, v: ^Values, was: Inst, keep: bool, known: ^Known = nil, so: []bool = nil) -> Id {
	f, inst := v.f, was
	is := fold(f, &inst, known)
	trial.tried += 1
	if is != NONE {
		trial.folded += 1
		if (get(f, is).kind == .Bool) != (was.kind == .Bool) do say(trial, f, was, is, inst, "of another kind")
		else if thing_of(v, was) != NONE && thing_at(v, is) != NONE && thing_at(v, is) != thing_of(v, was) do say(trial, f, was, is, inst, "the address of another thing")
		else do compare(trial, v, was, is, inst, worked_out(v, is), so)
		return is
	}
	good := true
	if inst != was {
		trial.folded += 1
		good = fits(f, inst) && (inst.kind == .Bool) == (was.kind == .Bool)
		if !good do say(trial, f, was, is, inst, "not right in itself")
		else if inst.kind == .Address && thing_of(v, inst) != thing_of(v, was) do say(trial, f, was, is, inst, "the address of another thing")
		else do compare(trial, v, was, is, inst, work_out(v, inst), so)
	}
	// What it is where something is known isn't what it is everywhere, so what's made of it later goes by what it was.
	return keep && good ? keep_as(v, inst, was) : NONE
}

@(private = "file")
compare :: proc(trial: ^Trial, v: ^Values, was: Inst, is: Id, now: Inst, made: Worked_Out, so: []bool) {
	right := work_out(v, was)
	for i in 0 ..< len(v.inputs.x) {
		if !right.runs[i] || (so != nil && !so[i]) do continue
		if made.runs[i] && made.is[i] == right.is[i] do continue
		makes := made.runs[i] ? fmt.tprintf("it makes %d", i64(made.is[i])) : "it can't be run"
		say(trial, v.f, was, is, now, fmt.tprintf("%s for x = %d and y = %d, and not %d", makes, i64(v.inputs.x[i]), i64(v.inputs.y[i]), i64(right.is[i])))
		return
	}
}

@(private = "file")
done :: proc(trial: ^Trial, least: int) {
	testing.expectf(trial.t, trial.wrong == 0, "%d wrong", trial.wrong)
	testing.expectf(trial.t, trial.folded >= least, "only %d of %d folded", trial.folded, trial.tried)
}

// The operations there are, in each width and with each flag.
@(private = "file")
operations :: proc() -> []Inst {
	all: [dynamic]Inst
	add :: proc(all: ^[dynamic]Inst, op: Op, width: u8 = 0, flags: Flags = {}, imm: i64 = 0, kind := Kind.Word) {
		append(all, Inst{op = op, kind = makes_bool(op) ? .Bool : kind, width = width, flags = flags, imm = imm, block = NOWHERE})
	}
	for op in ([]Op{.Add, .Sub, .Mul, .And, .Or, .Xor, .Shl, .Shr, .Sar, .Eq, .Ne, .Lt, .Le, .Ult, .Ule}) do add(&all, op)
	for op in ([]Op{.Add, .Sub}) do add(&all, op, kind = .Address)
	for op in ([]Op{.Div, .Rem, .Udiv, .Urem}) do for width in ([]u8{4, 8}) do add(&all, op, width)
	for width in ([]u8{1, 2, 4}) do for flags in ([]Flags{{}, {.Signed}}) do add(&all, .Extend, width, flags)
	for op in ([]Op{.Add_Over, .Sub_Over, .Mul_Over}) {
		add(&all, op, 4)
		add(&all, op, 4, {.Signed})
		add(&all, op, 8, {.Signed})
	}
	for op in ([]Op{.Fadd, .Fsub, .Fmul, .Fdiv, .Flt, .Fle, .Feq, .Fne, .From_Int}) do for width in ([]u8{4, 8}) do add(&all, op, width)
	for width in ([]u8{4, 8}) do for imm in ([]i64{4, 8}) do add(&all, .To_Int, width, imm = imm)
	add(&all, .To_Float, 4, imm = 8)
	add(&all, .To_Float, 8, imm = 4)
	add(&all, .Select)
	return all[:]
}

// Every operation of x, y and the numbers, and every other of each of those.
@(private = "file")
try_pairs :: proc(trial: ^Trial, inputs: Inputs, addresses: int, some: Portion) {
	memory: Arena
	defer arena_clear(&memory)
	all := operations()
	which := 0
	for first in all {
		two_sides := OP_INFOS[first.op].takes > 1
		for c in (two_sides ? 0 : len(CONSTANTS)) ..= len(CONSTANTS) {
			which += 1
			if (which - 1) % some.parts != some.part do continue
			for side in 0 ..< (two_sides ? 2 : 1) { // y, or a number on either side
				arena_empty(&memory)
				context.allocator = arena_allocator(&memory)
				context.temp_allocator = context.allocator
				v := values_of(&memory, inputs, addresses)
				other := c == len(CONSTANTS) ? v.y : constant(v.f, CONSTANTS[c])
				one := first
				one.a, one.b = v.x, two_sides ? other : NONE
				if side == 1 do one.a, one.b = one.b, one.a
				if one.op == .Select do one.a, one.b, one.c = constant(v.f, i64(side), .Bool), v.x, other
				if !fits(v.f, one) do continue
				if a := try(trial, v, one, true); a != NONE do for second in all do try_second(trial, v, a, second)
			}
		}
	}
}

// An operation of a value and each of the numbers, x and y, on either side.
@(private = "file")
try_second :: proc(trial: ^Trial, v: ^Values, a: Id, second: Inst) {
	takes, of_bools := OP_INFOS[second.op].takes, get(v.f, a).kind == .Bool
	for d in 0 ..< len(CONSTANTS) + 2 {
		b: Id
		switch {
		case d == len(CONSTANTS): b = v.y
		case d > len(CONSTANTS): b = v.x
		case: b = of_bools ? constant(v.f, CONSTANTS[d] & 1, .Bool) : constant(v.f, CONSTANTS[d])
		}
		if of_bools && d > 1 do return
		for side in 0 ..< (takes > 1 ? 2 : 1) {
			two := second
			two.a, two.b = a, takes > 1 ? b : NONE
			if side == 1 do two.a, two.b = b, a
			if two.op == .Select do two.a, two.b, two.c = a, side == 1 ? v.x : b, side == 1 ? b : v.x
			if fits(v.f, two) do try(trial, v, two, false)
		}
		if takes < 2 do return
	}
}

// What a test knows: of x, what it's from and to, and how it compares to y.
@(private = "file")
Said :: struct {
	using known: Known,
	x, y:        Id,
	of_x:        Span,
	can:         Ways,
}

@(private = "file")
said_of :: proc(v: ^Values) -> Said {
	span :: proc(known: ^Known, id: Id) -> (is: Span, more: bool) {
		said := (^Said)(known)
		return said.of_x, id == said.x
	}
	ways :: proc(known: ^Known, a, b: Id) -> Ways {
		said := (^Said)(known)
		return a == said.x && b == said.y ? said.can : a == said.y && b == said.x ? turned(said.can) : ANY_WAY
	}
	return {known = {span, ways}, x = v.x, y = v.y, of_x = ANY_WORD, can = ANY_WAY}
}

@(private = "file")
way_of :: proc(p, q: u64) -> Way {
	a, b := i64(p), i64(q)
	if a == b do return .Same
	if a < b do return p < q ? .Less_Less : .Less_More
	return p < q ? .More_Less : .More_More
}

// A handful made of each other by chance.
@(private = "file")
try_random :: proc(trial: ^Trial, inputs: Inputs, random: ^Random, rounds: int, with_known: bool) {
	memory: Arena
	defer arena_clear(&memory)
	all := operations()
	number :: proc(random: ^Random) -> i64 {return CONSTANTS[below(random, len(CONSTANTS))]}
	word :: proc(v: ^Values, random: ^Random, words: []Id) -> Id {
		return below(random, 3) != 0 ? words[len(words) - 1 - below(random, min(len(words), 5))] : constant(v.f, number(random))
	}
	truth :: proc(v: ^Values, random: ^Random, bools: []Id) -> Id {
		return len(bools) == 0 || below(random, 4) == 0 ? constant(v.f, i64(below(random, 2)), .Bool) : bools[below(random, len(bools))]
	}
	for _ in 0 ..< rounds {
		arena_empty(&memory)
		context.allocator = arena_allocator(&memory)
		context.temp_allocator = context.allocator
		v := values_of(&memory, inputs, below(random, 3))
		said := said_of(v)
		so: []bool
		if with_known {
			from, to := number(random), number(random)
			if below(random, 4) != 0 do said.of_x = {min(from, to), max(from, to)}
			if below(random, 4) != 0 do said.can = transmute(Ways)u8(below(random, 31) + 1)
			so = make([]bool, len(inputs.x))
			any := false
			for &is, i in so {
				is = span_has(said.of_x, i64(inputs.x[i])) && way_of(inputs.x[i], inputs.y[i]) in said.can
				any ||= is
			}
			if !any do continue
		}
		words, bools := make([dynamic]Id), make([dynamic]Id)
		append(&words, v.x, v.y, v.x, v.y)
		for _ in 0 ..< 8 {
			inst := all[below(random, len(all))]
			takes := OP_INFOS[inst.op].takes
			of_bools := len(bools) > 0 && (inst.op == .Eq || inst.op == .Ne || inst.op == .Extend) && below(random, 2) != 0
			inst.a = of_bools ? truth(v, random, bools[:]) : word(v, random, words[:])
			if takes > 1 do inst.b = of_bools ? truth(v, random, bools[:]) : word(v, random, words[:])
			if inst.op == .Select {
				inst.a, inst.b, inst.c = truth(v, random, bools[:]), word(v, random, words[:]), word(v, random, words[:])
				if below(random, 3) == 0 do inst.b, inst.c, inst.kind = truth(v, random, bools[:]), truth(v, random, bools[:]), .Bool
			}
			if of_bools && inst.op == .Extend do inst.width, inst.flags = 1, {}
			if !fits(v.f, inst) do continue
			if is := try(trial, v, inst, true, with_known ? &said : nil, so); is != NONE do append(get(v.f, is).kind == .Bool ? &bools : &words, is)
		}
	}
}

@(test)
what_is_folded_is_what_it_was_near_where_something_changes :: proc(t: ^testing.T) {
	memory: Arena
	defer arena_clear(&memory)
	context.allocator = arena_allocator(&memory)
	trial := Trial{t = t}
	some := portion(t, 211)
	few, near := edges(false), edges(true)
	for addresses in 0 ..< 3 do try_pairs(&trial, few, addresses, some)
	random := random_from(some.part + 1)
	try_random(&trial, near, &random, 12000 / some.parts + 1, false)
	try_random(&trial, near, &random, 24000 / some.parts + 1, true)
	done(&trial, 3000)
}

@(test)
what_is_folded_is_what_it_was_for_all_pairs_of_bytes :: proc(t: ^testing.T) {
	memory: Arena
	defer arena_clear(&memory)
	context.allocator = arena_allocator(&memory)
	trial := Trial{t = t}
	some := portion(t, 2999)
	random := random_from(some.part + 1)
	for up in ([]uint{0, 56}) {
		all := bytes(up)
		if some.parts < 2999 do try_pairs(&trial, all, 0, {some.part * 20, some.parts * 20}) // which is 20 times as much as the others
		try_random(&trial, all, &random, 10000 / some.parts + 1, false)
		try_random(&trial, all, &random, 10000 / some.parts + 1, true)
	}
	done(&trial, 10)
}

// Of a Load and a Store, the address and what's stored.
@(test)
what_is_read_and_written_stays_where_it_is :: proc(t: ^testing.T) {
	memory: Arena
	defer arena_clear(&memory)
	context.allocator = arena_allocator(&memory)
	f := new_function(&memory, {})
	base := floating(f, {op = .Param, kind = .Address})
	x := floating(f, {op = .Param, kind = .Word, imm = 1})
	truth := floating(f, {op = .Param, kind = .Bool, imm = 2})
	at := make_inst(f, {op = .Add, kind = .Address, a = base, b = constant(f, 16), block = NOWHERE})
	far := make_inst(f, {op = .Add, kind = .Address, a = base, b = constant(f, i64(max(i32))), block = NOWHERE})

	load := Inst{op = .Load, kind = .Word, a = at, width = 8, imm = 24, block = NOWHERE}
	testing.expect(t, fold(f, &load) == NONE && load.a == base && load.imm == 40, "a Load takes what was added to its address")
	load.a, load.imm = far, 1
	testing.expect(t, fold(f, &load) == NONE && load.a == far && load.imm == 1, "a Load's offset stays within 4 bytes")
	load.a, load.imm = far, -1
	testing.expect(t, fold(f, &load) == NONE && load.a == base && load.imm == i64(max(i32)) - 1, "a Load's offset can be nearly as much as 4 bytes hold")

	// What's stored of a value that's made of another: that one, or NONE if it's the value itself.
	stored :: proc(f: ^Function, base: Id, width: u8, value: Inst) -> Id {
		put := value
		put.kind, put.block = .Word, NOWHERE
		id := make_inst(f, put)
		store := Inst{op = .Store, a = base, b = id, width = width, block = NOWHERE}
		fold(f, &store)
		return store.b == id ? NONE : store.b
	}
	testing.expect(t, stored(f, base, 1, {op = .Extend, a = x, width = 1}) == x, "a byte is stored without cutting it off first")
	testing.expect(t, stored(f, base, 2, {op = .Extend, a = x, width = 1}) == NONE, "two bytes of what one was cut from are others")
	testing.expect(t, stored(f, base, 2, {op = .Extend, a = x, width = 4, flags = {.Signed}}) == x, "two bytes of what's extended from four are the same")
	testing.expect(t, stored(f, base, 1, {op = .Extend, a = truth, width = 1}) == truth, "a Bool is stored as a byte")
	testing.expect(t, stored(f, base, 4, {op = .Extend, a = truth, width = 1}) == NONE, "but not as four")
	testing.expect(t, stored(f, base, 2, {op = .And, a = x, b = constant(f, 0xffff)}) == x, "two bytes with these bits are the same")
	testing.expect(t, stored(f, base, 2, {op = .And, a = x, b = constant(f, 0xfffe)}) == NONE, "and without one of them they aren't")
}

@(test)
which_addresses_are_null_and_which_are_the_same :: proc(t: ^testing.T) {
	memory: Arena
	defer arena_clear(&memory)
	context.allocator = arena_allocator(&memory)
	f := new_function(&memory, {})
	symbol, other := floating(f, {op = .Symbol, kind = .Address}, "a"), floating(f, {op = .Symbol, kind = .Address}, "c")
	weak, room := floating(f, {op = .Symbol, kind = .Address, flags = {.Weak}}, "b"), make_room(f, 8)
	null := constant(f, 0, .Address)
	// Whether they're equal, or 2 if it stays.
	compared :: proc(t: ^testing.T, f: ^Function, a, b: Id) -> i64 {
		eq := Inst{op = .Eq, kind = .Bool, a = a, b = b, block = NOWHERE}
		made := fold(f, &eq)
		if made == NONE do return 2
		is, number := constant_of(f, made)
		testing.expect(t, number, "it's a number, or it stays")
		return is
	}
	testing.expect(t, compared(t, f, symbol, null) == 0, "a symbol's address isn't null")
	testing.expect(t, compared(t, f, null, room) == 0, "what's in the frame isn't null")
	testing.expect(t, compared(t, f, weak, null) == 2, "a weak one's can be")
	testing.expect(t, compared(t, f, symbol, other) == 2, "two names can be of one place")
}

@(test)
what_is_one_of_two_can_be_either :: proc(t: ^testing.T) {
	memory: Arena
	defer arena_clear(&memory)
	context.allocator = arena_allocator(&memory)
	f := new_function(&memory, {})
	truth := floating(f, {op = .Param, kind = .Bool})
	few, many := constant(f, 3), constant(f, 200)
	// Whether it's less, or 2 if that isn't known.
	less :: proc(f: ^Function, a: Id, than: i64) -> i64 {
		lt := Inst{op = .Lt, kind = .Bool, a = a, b = constant(f, than), block = NOWHERE}
		is, number := constant_of(f, fold(f, &lt))
		return number ? is : 2
	}
	for either in ([]Id {
		make_inst(f, {op = .Select, kind = .Word, a = truth, b = few, c = many, block = NOWHERE}),
		make_inst(f, {op = .Select, kind = .Word, a = truth, b = many, c = few, block = NOWHERE}),
	}) {
		testing.expect_value(t, less(f, either, 3), 0)
		testing.expect_value(t, less(f, either, 4), 2)
		testing.expect_value(t, less(f, either, 200), 2)
		testing.expect_value(t, less(f, either, 201), 1)
	}
}

// A float of 8 bytes that's known is only made one of 4 where it's no larger than those go, and a 4-byte one always fits in 8.
@(test)
a_float_is_made_smaller_up_to_the_largest_there_is :: proc(t: ^testing.T) {
	memory: Arena
	defer arena_clear(&memory)
	context.allocator = arena_allocator(&memory)
	f := new_function(&memory, {})
	smaller :: proc(f: ^Function, v: f64) -> (bits: i64, folded: bool) {
		inst := Inst{op = .To_Float, kind = .Word, width = 8, imm = 4, a = constant(f, transmute(i64)v), block = NOWHERE}
		return constant_of(f, fold(f, &inst))
	}
	largest := f64(max(f32))
	for sign in ([]f64{1, -1}) {
		bits, folded := smaller(f, sign * largest)
		testing.expect(t, folded && bits == i64(transmute(u32)(f32(sign) * max(f32))), "the largest one fits")
		_, folded = smaller(f, sign * transmute(f64)(transmute(u64)largest + 1))
		testing.expect(t, !folded, "the next one after that doesn't")
	}
}

// Spans with ends near where something changes, and numbers in them near their ends. What's left has every number for which it's so, and no end that it's
// never so for.
@(test)
what_a_comparison_leaves_of_two_spans :: proc(t: ^testing.T) {
	random := random_from(1)
	span :: proc(random: ^Random) -> Span {
		if below(random, 3) == 0 {
			low := i64(below(random, 6)) - 3
			return {low, low + i64(below(random, 5))}
		}
		end :: proc(random: ^Random) -> i64 {
			near := [?]i64{0, 1, -1, 7, i64(max(i32)), i64(min(i32)), max(i64), min(i64)}
			return near[below(random, len(near))] + i64(below(random, 5)) - 2
		}
		one, other := end(random), end(random)
		return {min(one, other), max(one, other)}
	}
	// The numbers of a span that are near an end of any of them.
	Near :: struct {
		of:    [25]i64,
		count: int,
	}
	numbers :: proc(whole, a, b: Span) -> (near: Near) {
		for end in ([]i64{a.low, a.high, b.low, b.high, 0}) do for off in -2 ..= 2 do if v := end + i64(off); span_has(whole, v) {
			near.of[near.count] = v
			near.count += 1
		}
		return
	}
	for _ in 0 ..< 60000 {
		a, b := span(&random), span(&random)
		can := transmute(Ways)u8(below(&random, 31) + 1)
		x, y := narrow(a, b, can)
		p, q := numbers(a, a, b), numbers(b, a, b)
		any := false
		ends: [4]bool
		for v in p.of[:p.count] do for w in q.of[:q.count] {
			if way_of(u64(v), u64(w)) not_in can do continue
			any = true
			if !span_has(x, v) || !span_has(y, w) {
				testing.expectf(t, false, "%v of %v and %v leaves %v and %v, without %d and %d", can, a, b, x, y, v, w)
				return
			}
			ends = {ends[0] || v == x.low, ends[1] || v == x.high, ends[2] || w == y.low, ends[3] || w == y.high}
		}
		if any ? ends != {true, true, true, true} : x != a || y != b {
			testing.expectf(t, false, "%v of %v and %v leaves %v and %v%s", can, a, b, x, y, any ? ", with an end that it's never so for" : ", though it never is")
			return
		}
	}
}

// What's made of a word that's known to be in a span, with a number near 0 or with another from that span, is in the span that's said of it.
@(test)
what_is_made_of_a_span_is_in_its_own :: proc(t: ^testing.T) {
	memory: Arena
	defer arena_clear(&memory)
	context.allocator = arena_allocator(&memory)
	v := values_of(&memory, {}, 0)
	said := said_of(v)
	said.known.span = proc(known: ^Known, id: Id) -> (is: Span, more: bool) {
		said := (^Said)(known)
		return said.of_x, id == said.x || id == said.y
	}
	for inst in operations() {
		if inst.kind != .Word || OP_INFOS[inst.op].takes != 2 || has(inst.op, {.Floating}) do continue
		for n in i64(-5) ..= 6 {
			two := n == 6
			made := inst
			made.a, made.b = v.x, two ? v.y : constant(v.f, n)
			if !fits(v.f, made) do continue
			id := make_inst(v.f, made)
			for low in i64(-7) ..= 7 do for high in low ..= 7 {
				said.of_x = {low, high}
				is := span_of(v.f, id, &said)
				for x in low ..= high do for y in (two ? low : n) ..= (two ? high : n) {
					word, runs := meaning(made, u64(x), u64(y), 0)
					if !runs || span_has(is, i64(word)) do continue
					said_to_be :: "%s of %d and %d is %d, and with words from %d to %d it's said to be from %d to %d"
					testing.expectf(t, false, said_to_be, OP_INFOS[inst.op].name, x, y, i64(word), low, high, is.low, is.high)
					return
				}
			}
		}
	}
}

@(test)
a_sum_that_is_known_to_fit_is_in_its_span :: proc(t: ^testing.T) {
	random := random_from(2)
	word :: proc(random: ^Random) -> i64 {
		near := [?]i64{0, 1, -1, 100, i64(max(i32)), i64(min(i32)), max(i64), min(i64), i64(max(u32))}
		return near[below(random, len(near))] + i64(below(random, 9)) - 4
	}
	fitted := 0
	for _ in 0 ..< 200000 {
		width: u8 = below(&random, 2) != 0 ? 8 : 4
		sign := width == 8 || below(&random, 2) != 0
		op: Op = below(&random, 3) == 0 ? .Add_Over : below(&random, 2) != 0 ? .Sub_Over : .Mul_Over
		v, w := word(&random), word(&random)
		if width == 4 do v, w = sign ? i64(i32(v)) : i64(u32(v)), sign ? i64(i32(w)) : i64(u32(w))
		made := op == .Add_Over ? i128(v) + i128(w) : op == .Sub_Over ? i128(v) - i128(w) : i128(v) * i128(w)
		whole := width == 8 ? ANY_WORD : sign ? Span{i64(min(i32)), i64(max(i32))} : Span{0, i64(max(u32))}
		if made < i128(whole.low) || made > i128(whole.high) do continue
		fitted += 1
		a, b := Span{v, v}, Span{w, w}
		for s in ([]^Span{&a, &b}) { // any that have them
			if below(&random, 2) != 0 do s.low = min(s.low, word(&random))
			if below(&random, 2) != 0 do s.high = max(s.high, word(&random))
		}
		if !span_has(fits_span(op, a, b, width, sign), i64(made)) {
			testing.expectf(t, false, "%v of %v and %v, in %d bytes, leaves out %d", op, a, b, width, made)
			return
		}
	}
	testing.expectf(t, fitted > 20000, "only %d of them fit", fitted)
}
