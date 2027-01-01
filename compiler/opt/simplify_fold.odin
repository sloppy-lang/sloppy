package opt

import "base:intrinsics"

// What an operation comes out as by what it takes: `fold`.
//
// Every rule holds for all the values there are. One that needs more asks `span_of` or `ways_between`, which go by what a value is made of, or by what's known
// where it's folded. simplify_fold_test.odin tries each against what the operations mean.
//
// An address is more than its number: one that an Add or a Sub makes is of what its a is of, and LLVM goes by that. So what comes out as another address has
// to be of the same thing. Where an Add starts from something else than it did it makes a word, which can be the address of anything. A word that is an
// address by how it's made, as p + 0 or (p + x) - x, is that address, as LLVM has it too.

@(private = "file")
LEAST :: min(i64)
@(private = "file")
MOST :: max(i64)
@(private = "file")
CHANGED :: Id(max(u32)) // `inst` is another operation now, which may be simpler still
@(private = "file")
BACK :: 3 // how many steps `span_of` looks at what a value is made of

// What `inst` comes out as: a value there is already, which can be a constant this makes, or NONE, and then `inst` is what to make, which can be simpler than
// what was given. What it takes is resolved. This looks at what that's made of, never at who uses it or at memory that can change, and puts nothing in a block.
// It does the Pure ones, and of a Load and a Store the address and what's stored. A Load from data that never changes is what's there, so it can become a Pure
// one. Any other is left as it is, and so is one that can't be done, as a division by 0.
//
// What it gives is right wherever `inst` could have been, and if `known` is given, wherever that holds. It can make a constant, which moves the function's
// instructions in memory, so `inst` can't be one of those itself.
fold :: proc(f: ^Function, inst: ^Inst, known: ^Known = nil) -> Id {
	for _ in 0 ..< 16 { // each is simpler than the last, and a few are all it takes
		is := fold_once(f, inst, known)
		if is != CHANGED do return is
	}
	return NONE
}

// Whether a value is an address that's never null.
never_null :: proc(f: ^Function, id: Id) -> bool {
	i := get(f, id)
	#partial switch i.op {
	case .Call, .Call_Ptr: return .Fresh in get_call(f, i).effects // a new object
	case .Literal, .Text, .Room: return true
	case .Symbol: return .Weak not_in i.flags
	}
	return false
}

// Numbers.

// The bits of the low `width` bytes of a word.
mask_of :: proc(width: u8) -> u64 {
	return width >= 8 ? max(u64) : (u64(1) << (8 * width)) - 1
}

// The low `width` bytes of a word, extended.
low_bytes :: proc(v: i64, width: u8, sign: bool) -> i64 {
	if width >= 8 do return v
	above := 64 - 8 * width
	return sign ? (v << above) >> above : i64(u64(v) & mask_of(width))
}

// What fits in `width` bytes.
@(private = "file")
fitting :: proc(width: u8, sign: bool) -> Span {
	if width >= 8 do return ANY_WORD
	if !sign do return {0, i64(mask_of(width))}
	high := i64(mask_of(width) >> 1)
	return {-high - 1, high}
}

// The bits that a number from 0 up to `v` can have.
@(private = "file")
bits_up_to :: proc(v: i64) -> i64 {
	bits := u64(v)
	for by := uint(1); by < 64; by *= 2 do bits |= bits >> by
	return i64(bits)
}

@(private = "file")
one_bit :: proc(v: i64) -> bool {
	return v != 0 && v & (v - 1) == 0
}

@(private = "file")
which_bit :: proc(v: i64) -> i64 {
	return i64(intrinsics.count_trailing_zeros(u64(v)))
}

span_has :: #force_inline proc(s: Span, v: i64) -> bool {
	return s.low <= v && v <= s.high
}

// Whether all of it is in another.
span_within :: #force_inline proc(s, whole: Span) -> bool {
	return whole.low <= s.low && s.high <= whole.high
}

// What's in both. Where nothing is, the place can't be reached, and it stays as it was.
span_meet :: proc(s, other: Span) -> Span {
	both := Span{max(s.low, other.low), min(s.high, other.high)}
	return both.low <= both.high ? both : s
}

// From the least of the two to the most.
span_join :: proc(s, other: Span) -> Span {
	return {min(s.low, other.low), max(s.high, other.high)}
}

// The span of a sum, a difference or a product. False if one of them can be more than a word.
@(private = "file")
exactly :: proc(op: Op, a, b: Span) -> (made: Span, is: bool) {
	past: [4]bool
	#partial switch op {
	case .Add, .Add_Over:
		made.low, past[0] = intrinsics.overflow_add(a.low, b.low)
		made.high, past[1] = intrinsics.overflow_add(a.high, b.high)
		return made, !past[0] && !past[1]
	case .Sub, .Sub_Over:
		made.low, past[0] = intrinsics.overflow_sub(a.low, b.high)
		made.high, past[1] = intrinsics.overflow_sub(a.high, b.low)
		return made, !past[0] && !past[1]
	case .Mul, .Mul_Over:
		of: [4]i64
		of[0], past[0] = intrinsics.overflow_mul(a.low, b.low)
		of[1], past[1] = intrinsics.overflow_mul(a.low, b.high)
		of[2], past[2] = intrinsics.overflow_mul(a.high, b.low)
		of[3], past[3] = intrinsics.overflow_mul(a.high, b.high)
		return {min(of[0], of[1], of[2], of[3]), max(of[0], of[1], of[2], of[3])}, past == {}
	}
	return
}

// A float by its bits, which are the low ones of a word, and the word it is, with zeros above them.
@(private = "file")
bits_as :: #force_inline proc($F: typeid, bits: i64) -> F {
	when F == f32 do return transmute(f32)u32(bits)
	else do return transmute(f64)bits
}
@(private = "file")
bits_of :: #force_inline proc(v: $F) -> i64 {
	when F == f32 do return i64(transmute(u32)v)
	else do return transmute(i64)v
}

// An operation on two floats that are known. Which NaN a machine makes isn't the same on all of them, so one that makes one stays.
@(private = "file")
compute_float :: proc($F: typeid, op: Op, a, b: i64) -> (made: i64, is: bool) {
	x, y := bits_as(F, a), bits_as(F, b)
	z: F
	#partial switch op {
	case .Flt: return i64(x < y), true
	case .Fle: return i64(x <= y), true
	case .Feq: return i64(x == y), true
	case .Fne: return i64(x != y), true
	case .Fadd: z = x + y
	case .Fsub: z = x - y
	case .Fmul: z = x * y
	case .Fdiv: z = x / y
	case: return 0, false
	}
	if x != x || y != y || z != z do return 0, false
	return bits_of(z), true
}

// What a Pure operation makes of numbers. False if that isn't certain, or if it can't be done.
@(private = "file")
compute :: proc(inst: ^Inst, a, b: i64) -> (made: i64, is: bool) {
	x, y := u64(a), u64(b)
	float4 := inst.width == 4
	#partial switch inst.op {
	case .Add: return a + b, true
	case .Sub: return a - b, true
	case .Mul: return a * b, true
	case .And: return a & b, true
	case .Or: return a | b, true
	case .Xor: return a ~ b, true
	case .Shl: return y < 64 ? i64(x << y) : 0, y < 64
	case .Shr: return y < 64 ? i64(x >> y) : 0, y < 64
	case .Sar: return y < 64 ? a >> y : 0, y < 64
	case .Div, .Rem: // code that never runs can have any numbers here
		if b == 0 || (b == -1 && a == LEAST) do return 0, false
		if inst.width == 4 && (a != i64(i32(a)) || b != i64(i32(b)) || (b == -1 && a == i64(min(i32)))) do return 0, false
		return inst.op == .Div ? a / b : a % b, true
	case .Udiv, .Urem:
		if b == 0 || (inst.width == 4 && (x != u64(u32(x)) || y != u64(u32(y)))) do return 0, false
		return i64(inst.op == .Udiv ? x / y : x % y), true
	case .Extend: return low_bytes(a, inst.width, .Signed in inst.flags), true
	case .Eq: return i64(a == b), true
	case .Ne: return i64(a != b), true
	case .Lt: return i64(a < b), true
	case .Le: return i64(a <= b), true
	case .Ult: return i64(x < y), true
	case .Ule: return i64(x <= y), true
	case .Add_Over, .Sub_Over, .Mul_Over:
		one, is_word := exactly(inst.op, {a, a}, {b, b})
		return i64(!is_word || !span_has(fitting(inst.width, .Signed in inst.flags), one.low)), true
	case .Fadd, .Fsub, .Fmul, .Fdiv, .Flt, .Fle, .Feq, .Fne:
		if float4 do return compute_float(f32, inst.op, a, b)
		return compute_float(f64, inst.op, a, b)
	case .From_Int: return float4 ? bits_of(f32(a)) : bits_of(f64(a)), true
	case .To_Int:
		v := float4 ? f64(bits_as(f32, a)) : bits_as(f64, a)
		// What's past the ends doesn't fit, and neither does a NaN. The ends are floats exactly.
		if inst.imm == 4 {
			if !(v > f64(min(i32)) - 1 && v < f64(max(i32)) + 1) do return 0, false
			return i64(u32(i32(v))), true
		}
		if !(v >= -9223372036854775808.0 && v < 9223372036854775808.0) do return 0, false
		return i64(v), true
	case .To_Float:
		v := float4 ? f64(bits_as(f32, a)) : bits_as(f64, a)
		if v != v || (inst.imm == 4 && !(v >= -f64(max(f32)) && v <= f64(max(f32)))) do return 0, false
		return inst.imm == 4 ? bits_of(f32(v)) : bits_of(v), true
	}
	return 0, false
}

// What a word or a Bool can be, going by what it's made of a few steps back.
span_of :: proc(f: ^Function, id: Id, known: ^Known = nil, left := BACK) -> Span {
	if known != nil do if is, more := known->span(id); more do return is
	return span_made(f, get(f, id), known, left)
}

// What an instruction makes can be, by what it takes can be, which is looked for as many steps back as are left.
span_made :: proc(f: ^Function, i: ^Inst, known: ^Known = nil, left := BACK) -> Span {
	if i.op == .Const do return {i.imm, i.imm}
	if i.kind == .Bool do return {0, 1}
	if left == 0 do return ANY_WORD
	n, by := constant_of(f, i.b) // what's on the right is a number. What takes one value has none there
	#partial switch i.op {
	case .Extend:
		whole, a := fitting(i.width, .Signed in i.flags), span_of(f, i.a, known, left - 1)
		return span_within(a, whole) ? a : whole
	case .Load: return fitting(i.width, .Signed in i.flags)
	case .Swap, .Swap_Add, .Cas: return fitting(i.width, false)
	case .Fadd, .Fsub, .Fmul, .Fdiv, .From_Int: return fitting(i.width, false)
	case .To_Int, .To_Float: return fitting(u8(i.imm), false)
	case .And:
		a, b := span_of(f, i.a, known, left - 1), span_of(f, i.b, known, left - 1)
		if a.low >= 0 || b.low >= 0 do return {0, min(a.low >= 0 ? a.high : MOST, b.low >= 0 ? b.high : MOST)}
	case .Or, .Xor:
		a, b := span_of(f, i.a, known, left - 1), span_of(f, i.b, known, left - 1)
		if a.low >= 0 && b.low >= 0 do return {i.op == .Or ? max(a.low, b.low) : 0, bits_up_to(max(a.high, b.high))}
	case .Add, .Sub, .Mul:
		if made, is := exactly(i.op, span_of(f, i.a, known, left - 1), span_of(f, i.b, known, left - 1)); is do return made
	case .Shl:
		if !by || n < 0 || n >= 63 do break
		a := span_of(f, i.a, known, left - 1)
		if span_within(a, {LEAST >> uint(n), MOST >> uint(n)}) do return {a.low << uint(n), a.high << uint(n)}
	case .Shr:
		a := span_of(f, i.a, known, left - 1)
		at_least := by && n >= 0 && n < 64 ? uint(n) : 0
		if a.low >= 0 do return {by ? a.low >> at_least : 0, a.high >> at_least}
		if at_least != 0 do return {0, i64(max(u64) >> at_least)}
	case .Sar:
		a := span_of(f, i.a, known, left - 1)
		if by && n >= 0 && n < 64 do return {a.low >> uint(n), a.high >> uint(n)}
		return {min(a.low, 0), max(a.high, -1)}
	case .Div:
		if !by || n <= 0 do break
		a := span_of(f, i.a, known, left - 1)
		return {a.low / n, a.high / n}
	case .Rem:
		if !by || n == 0 || n == LEAST do break
		a := span_of(f, i.a, known, left - 1)
		end := (n < 0 ? -n : n) - 1
		return {a.low >= 0 ? 0 : max(-end, a.low), a.high <= 0 ? 0 : min(end, a.high)}
	case .Udiv:
		a := span_of(f, i.a, known, left - 1)
		if a.low >= 0 do return by && n > 0 ? Span{a.low / n, a.high / n} : Span{0, a.high}
		if by && n > 1 do return {0, i64(max(u64) / u64(n))}
	case .Urem:
		a, b := span_of(f, i.a, known, left - 1), span_of(f, i.b, known, left - 1)
		s := a.low >= 0 ? Span{0, a.high} : ANY_WORD
		if b.low >= 0 && b.high > 0 do s = {0, min(s.high, b.high - 1)} // it isn't 0
		return s
	case .Select:
		return span_join(span_of(f, i.b, known, left - 1), span_of(f, i.c, known, left - 1))
	}
	return ANY_WORD
}

// Comparisons.

// The ways in which a comparison of two words is true.
ways_of :: proc(op: Op) -> Ways {
	#partial switch op {
	case .Eq: return {.Same}
	case .Ne: return ANY_WAY - {.Same}
	case .Lt: return {.Less_Less, .Less_More}
	case .Le: return {.Less_Less, .Less_More, .Same}
	case .Ult: return {.Less_Less, .More_Less}
	case .Ule: return {.Less_Less, .More_Less, .Same}
	}
	return {}
}

// The same ways, seen from the other word.
turned :: proc(ways: Ways) -> Ways {
	is := ways & {.Same}
	if .Less_Less in ways do is += {.More_More}
	if .Less_More in ways do is += {.More_Less}
	if .More_Less in ways do is += {.Less_More}
	if .More_More in ways do is += {.Less_Less}
	return is
}

// The ways in which two words can compare.
ways_between :: proc(f: ^Function, a, b: Id, known: ^Known = nil) -> Ways {
	if a == b do return {.Same}
	s, t := span_of(f, a, known), span_of(f, b, known)
	can: Ways
	apart := (t == {0, 0} && never_null(f, a)) || (s == {0, 0} && never_null(f, b))
	if s.low <= t.high && t.low <= s.high && !apart do can += {.Same}
	// Two without a sign, or two with one, compare the same as signed and as unsigned numbers. One with a sign is less than one without as a signed number, and
	// more as an unsigned one.
	if s.high >= 0 && t.high >= 0 {
		if max(s.low, 0) < t.high do can += {.Less_Less}
		if s.high > max(t.low, 0) do can += {.More_More}
	}
	if s.low < 0 && t.low < 0 {
		if s.low < min(t.high, -1) do can += {.Less_Less}
		if min(s.high, -1) > t.low do can += {.More_More}
	}
	if s.low < 0 && t.high >= 0 do can += {.Less_More}
	if s.high >= 0 && t.low < 0 do can += {.More_Less}
	if known != nil do can &= known->ways(a, b)
	return can
}

// What's left of what two words can be where they compare in one of these ways, as after a branch on it. Where none is left the place can't be reached, and
// both stay as they were.
narrow :: proc(a, b: Span, ways: Ways) -> (Span, Span) {
	BELOW :: Span{LEAST, -1} // with a sign
	ABOVE :: Span{0, MOST} // and without
	Left :: struct {
		a, b: Span,
		any:  bool,
	}
	can :: proc(left: ^Left, p, q: Span) {
		if left.any do left.a, left.b = span_join(left.a, p), span_join(left.b, q)
		else do left^ = {p, q, true}
	}
	both :: proc(p, q: Span) -> (is: Span, any: bool) {
		is = {max(p.low, q.low), min(p.high, q.high)}
		return is, is.low <= is.high
	}
	// Of two spans on the same side, where the first is less: it's less than the most of the second, which is more than the least of the first.
	less :: proc(p, q: Span) -> (low, high: Span, any: bool) {
		if p.low >= q.high do return
		return {p.low, min(p.high, q.high - 1)}, {max(q.low, p.low + 1), q.high}, true
	}
	left: Left
	if .Same in ways do if is, any := both(a, b); any do can(&left, is, is)
	for side in ([2]Span{BELOW, ABOVE}) {
		p, p_any := both(a, side)
		q, q_any := both(b, side)
		if !p_any || !q_any do continue
		if .Less_Less in ways do if low, high, any := less(p, q); any do can(&left, low, high)
		if .More_More in ways do if low, high, any := less(q, p); any do can(&left, high, low)
	}
	if .Less_More in ways {
		p, p_any := both(a, BELOW)
		q, q_any := both(b, ABOVE)
		if p_any && q_any do can(&left, p, q)
	}
	if .More_Less in ways {
		p, p_any := both(a, ABOVE)
		q, q_any := both(b, BELOW)
		if p_any && q_any do can(&left, p, q)
	}
	if !left.any do return a, b
	return left.a, left.b
}

// What a sum, a difference or a product can be where it's known to fit in `width` bytes, for the checked operation that says so there.
fits_span :: proc(over: Op, a, b: Span, width: u8, sign: bool) -> Span {
	// Each end by itself. One that's more than a word has is past the end of what fits, so the end of a word does for it.
	end :: proc(over: Op, x, y: i64) -> i64 {
		#partial switch over {
		case .Add_Over:
			made, past := intrinsics.overflow_add(x, y)
			return !past ? made : y < 0 ? LEAST : MOST
		case .Sub_Over:
			made, past := intrinsics.overflow_sub(x, y)
			return !past ? made : y < 0 ? MOST : LEAST
		}
		made, past := intrinsics.overflow_mul(x, y)
		return !past ? made : (x < 0) == (y < 0) ? MOST : LEAST
	}
	p, q, r, s := end(over, a.low, b.low), end(over, a.low, b.high), end(over, a.high, b.low), end(over, a.high, b.high)
	return span_meet(fitting(width, sign), {min(p, q, r, s), max(p, q, r, s)})
}

// What each rule says of `inst`. One that it makes another operation is CHANGED.

@(private = "file")
fold_once :: proc(f: ^Function, inst: ^Inst, known: ^Known) -> Id {
	is := &OP_INFOS[inst.op]
	if inst.op == .Load || inst.op == .Store do return fold_memory(f, inst)
	if .Pure not_in is.flags || .Floating in is.flags do return NONE
	if is.takes < 3 {
		x, x_is := constant_of(f, inst.a)
		y, y_is := constant_of(f, inst.b)
		if is.takes == 1 do y, y_is = 0, true
		if x_is && y_is do if made, can := compute(inst, x, y); can do return constant(f, made, inst.kind == .Address && made != 0 ? .Word : inst.kind)
	}
	#partial switch inst.op {
	case .Copy: return inst.a
	case .Add, .Sub:
		// What it takes can be another value by now, and then it can be a word that an address is added to.
		if inst.kind == .Address && !is_address(f, inst.a) && is_address(f, inst.b) do inst.kind = .Word
		return inst.op == .Add ? fold_add(f, inst) : fold_sub(f, inst)
	case .Mul: return fold_mul(f, inst)
	case .And: return fold_and(f, inst, known)
	case .Or: return fold_or(f, inst)
	case .Xor: return fold_xor(f, inst)
	case .Shl, .Shr, .Sar: return fold_shift(f, inst, known)
	case .Div, .Rem, .Udiv, .Urem: return fold_divide(f, inst, known)
	case .Extend: return fold_extend(f, inst, known)
	case .Eq, .Ne: return fold_same(f, inst, known)
	case .Lt, .Le, .Ult, .Ule: return fold_less(f, inst, known)
	case .Add_Over, .Sub_Over, .Mul_Over: return fold_over(f, inst, known)
	case .Select: return fold_select(f, inst)
	}
	return NONE // a float's bits are only certain where both are known
}

@(private = "file")
is_zero :: proc(f: ^Function, id: Id) -> bool {
	i := get(f, id)
	return i.op == .Const && i.imm == 0
}

@(private = "file")
is_bool :: proc(f: ^Function, id: Id) -> bool {
	return get(f, id).kind == .Bool
}

@(private = "file")
is_address :: proc(f: ^Function, id: Id) -> bool {
	return get(f, id).kind == .Address
}

@(private = "file")
truth :: proc(f: ^Function, v: bool) -> Id {
	return constant(f, i64(v), .Bool)
}

// `inst` is this now, and what it makes is a word or a Bool, as it was.
@(private = "file")
becomes :: proc(inst: ^Inst, op: Op, a: Id, b := NONE) -> Id {
	inst^ = {op = op, kind = inst.kind == .Address ? .Word : inst.kind, a = a, b = b, block = inst.block, mark = inst.mark}
	return CHANGED
}

@(private = "file")
becomes_extend :: proc(inst: ^Inst, a: Id, width: u8, sign: bool) -> Id {
	becomes(inst, .Extend, a)
	inst.width, inst.flags = width, sign ? {.Signed} : {}
	return CHANGED
}

// An operation of as many bytes on others.
@(private = "file")
becomes_as_wide :: proc(inst: ^Inst, op: Op, a, b: Id) -> Id {
	inst.op, inst.a, inst.b = op, a, b
	return CHANGED
}

// Whether an address that's of what `from` is of is of what `now` is of too, as `from` was made of it by Adds and Subs that make addresses.
@(private = "file")
same_thing :: proc(f: ^Function, from, now: Id) -> bool {
	at := from
	for _ in 0 ..< 8 {
		if at == now do return true
		i := get(f, at)
		if i.kind != .Address || (i.op != .Add && i.op != .Sub) do return false
		at = i.a
	}
	return false
}

// An Add or a Sub that's another one now. What was an address is a word if it isn't of the same thing any more.
@(private = "file")
becomes_sum :: proc(f: ^Function, inst: ^Inst, op: Op, a, b: Id) -> Id {
	if !same_thing(f, inst.a, a) do inst.kind = .Word
	inst.op, inst.a, inst.b = op, a, b
	return CHANGED
}

// A value that's there already and has the number that an Add or a Sub makes.
@(private = "file")
given :: proc(f: ^Function, inst: ^Inst, id: Id) -> Id {
	return inst.kind == .Address && is_address(f, id) && !same_thing(f, inst.a, id) ? NONE : id
}

// A number is written on the right. Two others stay as they are, so whoever looks for the same operation has to look both ways: a sum that goes on is on the
// left, and machine code for it on the right needs a register more.
@(private = "file")
number_right :: proc(f: ^Function, inst: ^Inst) {
	if get(f, inst.a).op == .Const do inst.a, inst.b = inst.b, inst.a
}

@(private = "file")
fold_add :: proc(f: ^Function, inst: ^Inst) -> Id {
	if get(f, inst.a).op == .Const { // which isn't a thing, so it was an address of anything
		inst.a, inst.b = inst.b, inst.a
		inst.kind = .Word
	}
	a, b := get(f, inst.a)^, get(f, inst.b)^
	if y, is := constant_of(f, inst.b); is {
		if y == 0 do return inst.a
		if c, known := constant_of(f, a.b); known && a.op == .Add do return becomes_sum(f, inst, .Add, a.a, constant(f, c + y))
		if c, known := constant_of(f, a.a); known && a.op == .Sub do return becomes_sum(f, inst, .Sub, constant(f, c + y), a.b)
		return NONE
	}
	if b.op == .Sub {
		if b.b == inst.a do return given(f, inst, b.a)
		if is_zero(f, b.a) do return becomes_sum(f, inst, .Sub, inst.a, b.b)
	}
	if a.op == .Sub {
		if a.b == inst.b do return given(f, inst, a.a)
		if is_zero(f, a.a) do return becomes_sum(f, inst, .Sub, inst.b, a.b)
	}
	return NONE
}

@(private = "file")
fold_sub :: proc(f: ^Function, inst: ^Inst) -> Id {
	if inst.a == inst.b do return constant(f, 0)
	if y, is := constant_of(f, inst.b); is do return y != 0 ? becomes_sum(f, inst, .Add, inst.a, constant(f, -y)) : inst.a
	a, b := get(f, inst.a)^, get(f, inst.b)^
	if x, is := constant_of(f, inst.a); is {
		if c, known := constant_of(f, b.b); known && b.op == .Add do return becomes_sum(f, inst, .Sub, constant(f, x - c), b.a)
		if c, known := constant_of(f, b.a); known && b.op == .Sub do return becomes_sum(f, inst, .Add, b.b, constant(f, x - c))
		if b.op == .Sub && x == 0 do return becomes_sum(f, inst, .Sub, b.b, b.a)
		return NONE
	}
	if a.op == .Add {
		if a.a == inst.b do return given(f, inst, a.b)
		if a.b == inst.b do return given(f, inst, a.a)
		if b.op == .Add {
			if a.a == b.a do return becomes_sum(f, inst, .Sub, a.b, b.b)
			if a.b == b.b do return becomes_sum(f, inst, .Sub, a.a, b.a)
			if a.a == b.b do return becomes_sum(f, inst, .Sub, a.b, b.a)
			if a.b == b.a do return becomes_sum(f, inst, .Sub, a.a, b.b)
		}
	}
	if a.op == .Sub && a.a == inst.b do return becomes_sum(f, inst, .Sub, constant(f, 0), a.b)
	if b.op == .Add {
		if b.a == inst.a do return becomes_sum(f, inst, .Sub, constant(f, 0), b.b)
		if b.b == inst.a do return becomes_sum(f, inst, .Sub, constant(f, 0), b.a)
	}
	if b.op == .Sub {
		if b.a == inst.a do return given(f, inst, b.b)
		if is_zero(f, b.a) do return becomes_sum(f, inst, .Add, inst.a, b.b)
	}
	return NONE
}

@(private = "file")
fold_mul :: proc(f: ^Function, inst: ^Inst) -> Id {
	number_right(f, inst)
	a := get(f, inst.a)^
	y, is := constant_of(f, inst.b)
	if !is do return NONE
	if y == 0 do return constant(f, 0)
	if y == 1 do return inst.a
	if y == -1 do return becomes(inst, .Sub, constant(f, 0), inst.a)
	if one_bit(y) do return becomes(inst, .Shl, inst.a, constant(f, which_bit(y)))
	if c, known := constant_of(f, a.b); known {
		if a.op == .Mul do return becomes(inst, .Mul, a.a, constant(f, c * y))
		if a.op == .Shl && c >= 0 && c < 64 do return becomes(inst, .Mul, a.a, constant(f, y << uint(c)))
	}
	if a.op == .Sub && is_zero(f, a.a) do return becomes(inst, .Mul, a.b, constant(f, -y))
	return NONE
}

@(private = "file")
fold_and :: proc(f: ^Function, inst: ^Inst, known: ^Known) -> Id {
	number_right(f, inst)
	if inst.a == inst.b do return inst.a
	a, b := get(f, inst.a)^, get(f, inst.b)^
	y, is := constant_of(f, inst.b)
	if !is {
		if b.op == .Or && (b.a == inst.a || b.b == inst.a) do return inst.a
		if a.op == .Or && (a.a == inst.b || a.b == inst.b) do return inst.b
		return NONE
	}
	if y == 0 do return constant(f, 0)
	if y == -1 do return inst.a
	if s := span_of(f, inst.a, known); s.low >= 0 {
		can := bits_up_to(s.high)
		if can & ~y == 0 do return inst.a
		if can & y == 0 do return constant(f, 0)
	}
	if c, by := constant_of(f, a.b); by {
		if a.op == .And do return becomes(inst, .And, a.a, constant(f, c & y))
		if (a.op == .Or || a.op == .Xor) && c & y == 0 do return becomes(inst, .And, a.a, inst.b)
	}
	if a.op == .Extend && !is_bool(f, a.a) && u64(y) & ~mask_of(a.width) == 0 do return becomes(inst, .And, a.a, inst.b)
	for width in ([3]u8{1, 2, 4}) do if u64(y) == mask_of(width) do return becomes_extend(inst, inst.a, width, false)
	return NONE
}

@(private = "file")
fold_or :: proc(f: ^Function, inst: ^Inst) -> Id {
	number_right(f, inst)
	if inst.a == inst.b do return inst.a
	a, b := get(f, inst.a)^, get(f, inst.b)^
	y, is := constant_of(f, inst.b)
	if !is {
		if b.op == .And && (b.a == inst.a || b.b == inst.a) do return inst.a
		if a.op == .And && (a.a == inst.b || a.b == inst.b) do return inst.b
		return NONE
	}
	if y == 0 do return inst.a
	if y == -1 do return constant(f, -1)
	if c, known := constant_of(f, a.b); known && a.op == .Or do return becomes(inst, .Or, a.a, constant(f, c | y))
	return NONE
}

@(private = "file")
fold_xor :: proc(f: ^Function, inst: ^Inst) -> Id {
	number_right(f, inst)
	if inst.a == inst.b do return constant(f, 0)
	a, b := get(f, inst.a)^, get(f, inst.b)^
	y, is := constant_of(f, inst.b)
	if !is {
		if a.op == .Xor && (a.a == inst.b || a.b == inst.b) do return a.a == inst.b ? a.b : a.a
		if b.op == .Xor && (b.a == inst.a || b.b == inst.a) do return b.a == inst.a ? b.b : b.a
		return NONE
	}
	if y == 0 do return inst.a
	if c, known := constant_of(f, a.b); known && a.op == .Xor do return becomes(inst, .Xor, a.a, constant(f, c ~ y))
	return NONE
}

@(private = "file")
fold_shift :: proc(f: ^Function, inst: ^Inst, known: ^Known) -> Id {
	if is_zero(f, inst.a) do return constant(f, 0)
	n, is := constant_of(f, inst.b)
	if !is || n < 0 || n > 63 do return NONE // more than 63 is only in code that never runs
	if n == 0 do return inst.a
	by := uint(n)
	a := get(f, inst.a)^
	c, right := constant_of(f, a.b)
	again := right && c >= 0 && c < 64
	if inst.op == .Shl {
		if again && a.op == .Shl do return n + c > 63 ? constant(f, 0) : becomes(inst, .Shl, a.a, constant(f, n + c))
		if again && (a.op == .Shr || a.op == .Sar) && c == n do return becomes(inst, .And, a.a, constant(f, i64(-1) << by))
		if a.op == .Extend && !is_bool(f, a.a) && 8 * uint(a.width) + by >= 64 do return becomes(inst, .Shl, a.a, inst.b)
		if right && a.op == .And && c << by == i64(-1) << by do return becomes(inst, .Shl, a.a, inst.b)
		return NONE
	}
	s := span_of(f, inst.a, known)
	if inst.op == .Shr {
		if s.low >= 0 && s.high >> by == 0 do return constant(f, 0)
		if again && a.op == .Shr do return n + c > 63 ? constant(f, 0) : becomes(inst, .Shr, a.a, constant(f, n + c))
		if again && a.op == .Shl && c == n do return becomes(inst, .And, a.a, constant(f, i64(max(u64) >> by)))
		return NONE
	}
	if s.low >> by == s.high >> by do return constant(f, s.low >> by)
	if s.low >= 0 do return becomes(inst, .Shr, inst.a, inst.b)
	if again && a.op == .Sar do return becomes(inst, .Sar, a.a, constant(f, min(n + c, 63)))
	if again && a.op == .Shl && c == n && (n == 32 || n == 48 || n == 56) do return becomes_extend(inst, a.a, u8(8 - n / 8), true)
	return NONE
}

// By a power of two, what may have a sign takes more than one operation: `simplify` makes those.
@(private = "file")
fold_divide :: proc(f: ^Function, inst: ^Inst, known: ^Known) -> Id {
	rest, sign := inst.op == .Rem || inst.op == .Urem, inst.op == .Div || inst.op == .Rem
	if is_zero(f, inst.a) do return constant(f, 0)
	if inst.a == inst.b do return constant(f, rest ? 0 : 1)
	s := span_of(f, inst.a, known)
	y, by_number := constant_of(f, inst.b)
	if by_number && y == 0 do return NONE // only in code that never runs
	if by_number && y == 1 do return rest ? constant(f, 0) : inst.a
	if by_number && sign {
		if y == -1 do return rest ? constant(f, 0) : becomes(inst, .Sub, constant(f, 0), inst.a)
		// What's left has the sign of what was divided.
		if rest && y < 0 && y > (inst.width == 4 ? i64(min(i32)) : LEAST) do return becomes_as_wide(inst, .Rem, inst.a, constant(f, -y))
		if y > 0 && span_within(s, {1 - y, y - 1}) do return rest ? inst.a : constant(f, 0)
	}
	if sign && s.low >= 0 && span_of(f, inst.b, known).low >= 0 do return becomes_as_wide(inst, rest ? .Urem : .Udiv, inst.a, inst.b)
	if by_number && !sign {
		if s.low >= 0 && (y < 0 || s.high < y) do return rest ? inst.a : constant(f, 0)
		if one_bit(y) do return rest ? becomes(inst, .And, inst.a, constant(f, y - 1)) : becomes(inst, .Shr, inst.a, constant(f, which_bit(y)))
		a := get(f, inst.a)^
		if c, again := constant_of(f, a.b); again && !rest && a.op == .Udiv && a.width == inst.width && c > 0 && y > 0 {
			both, past := intrinsics.overflow_mul(c, y)
			if !past && (inst.width == 8 || span_has(fitting(4, false), both)) do return becomes_as_wide(inst, .Udiv, a.a, constant(f, both))
		}
	}
	// One of 4 bytes takes a machine much less time.
	if inst.width == 8 {
		t, whole := span_of(f, inst.b, known), fitting(4, sign)
		if span_within(s, whole) && span_within(t, whole) && !(sign && s.low == i64(min(i32)) && span_has(t, -1)) do inst.width = 4
	}
	return NONE
}

@(private = "file")
fold_extend :: proc(f: ^Function, inst: ^Inst, known: ^Known) -> Id {
	if is_bool(f, inst.a) {
		inst.width, inst.flags = 1, {}
		return NONE
	}
	sign := .Signed in inst.flags
	if span_within(span_of(f, inst.a, known), fitting(inst.width, sign)) do return inst.a
	a := get(f, inst.a)^
	if a.op == .Extend && !is_bool(f, a.a) && a.width >= inst.width do return becomes_extend(inst, a.a, inst.width, sign)
	if c, by := constant_of(f, a.b); by && a.op == .And && ~u64(c) & mask_of(inst.width) == 0 do return becomes_extend(inst, a.a, inst.width, sign)
	return NONE
}

// Eq and Ne of two Bools. The opposite of one is written as Eq with false.
@(private = "file")
fold_same_bools :: proc(f: ^Function, inst: ^Inst) -> Id {
	same := inst.op == .Eq
	a := get(f, inst.a)^
	y, is := constant_of(f, inst.b)
	if !is do return NONE
	if (y != 0) == same do return inst.a
	#partial switch a.op {
	case .Eq:
		if is_bool(f, a.a) && is_zero(f, a.b) do return a.a
		return becomes(inst, .Ne, a.a, a.b)
	case .Ne: return becomes(inst, .Eq, a.a, a.b)
	case .Lt: return becomes(inst, .Le, a.b, a.a)
	case .Le: return becomes(inst, .Lt, a.b, a.a)
	case .Ult: return becomes(inst, .Ule, a.b, a.a)
	case .Ule: return becomes(inst, .Ult, a.b, a.a)
	case .Feq, .Fne: // Flt and Fle are both false of a NaN, so they have no opposite
		becomes(inst, a.op == .Feq ? .Fne : .Feq, a.a, a.b)
		inst.width = a.width
		return CHANGED
	}
	return same ? NONE : becomes(inst, .Eq, inst.a, truth(f, false))
}

@(private = "file")
fold_same :: proc(f: ^Function, inst: ^Inst, known: ^Known) -> Id {
	op := inst.op
	if inst.a == inst.b do return truth(f, op == .Eq)
	number_right(f, inst)
	if is_bool(f, inst.a) do return fold_same_bools(f, inst)
	a, b := get(f, inst.a)^, get(f, inst.b)^
	if y, is := constant_of(f, inst.b); is {
		if b.kind == .Address do inst.b = constant(f, 0) // null is written one way too
		if a.op == .Extend && is_bool(f, a.a) do return y == 0 || y == 1 ? becomes(inst, op, a.a, truth(f, y != 0)) : truth(f, op == .Ne)
		if c, by := constant_of(f, a.b); by && a.op == .Add do return becomes(inst, op, a.a, constant(f, y - c))
		if c, by := constant_of(f, a.a); by && a.op == .Sub do return becomes(inst, op, a.b, constant(f, c - y))
		if c, by := constant_of(f, a.b); by && a.op == .Xor do return becomes(inst, op, a.a, constant(f, c ~ y))
		if y == 0 && (a.op == .Sub || a.op == .Xor) do return becomes(inst, op, a.a, a.b)
		if c, by := constant_of(f, a.b); by && a.op == .And && y != 0 && c == y && one_bit(y) {
			return becomes(inst, op == .Eq ? .Ne : .Eq, inst.a, constant(f, 0))
		}
	} else {
		if a.op == .Add && (a.a == inst.b || a.b == inst.b) do return becomes(inst, op, a.a == inst.b ? a.b : a.a, constant(f, 0))
		if b.op == .Add && (b.a == inst.a || b.b == inst.a) do return becomes(inst, op, b.a == inst.a ? b.b : b.a, constant(f, 0))
		if a.op == .Add && b.op == .Add {
			if a.a == b.a do return becomes(inst, op, a.b, b.b)
			if a.b == b.b do return becomes(inst, op, a.a, b.a)
		}
		if a.op == .Extend && b.op == .Extend && is_bool(f, a.a) && is_bool(f, b.a) do return becomes(inst, op, a.a, b.a)
	}
	can := ways_between(f, inst.a, inst.b, known)
	if .Same not_in can do return truth(f, op == .Ne)
	if can == {.Same} do return truth(f, op == .Eq)
	return NONE
}

@(private = "file")
fold_less :: proc(f: ^Function, inst: ^Inst, known: ^Known) -> Id {
	can, yes := ways_between(f, inst.a, inst.b, known), ways_of(inst.op)
	if can - yes == {} do return truth(f, true)
	if can & yes == {} do return truth(f, false)
	if can & yes == {.Same} do return becomes(inst, .Eq, inst.a, inst.b)
	if can - yes == {.Same} do return becomes(inst, .Ne, inst.a, inst.b)
	// Where both have a sign or neither has, one kind of comparison does for both.
	if can & {.Less_More, .More_Less} == {} && (inst.op == .Ult || inst.op == .Ule) {
		return becomes(inst, inst.op == .Ult ? .Lt : .Le, inst.a, inst.b)
	}
	// With a number it's written as less than, and next to the end of what there can be it's the same as that end.
	if y, is := constant_of(f, inst.b); is {
		if inst.op == .Le && y != MOST do return becomes(inst, .Lt, inst.a, constant(f, y + 1))
		if inst.op == .Ule && y != -1 do return becomes(inst, .Ult, inst.a, constant(f, y + 1))
		if inst.op == .Lt && y != LEAST && span_of(f, inst.a, known).low == y - 1 do return becomes(inst, .Eq, inst.a, constant(f, y - 1))
		if inst.op == .Ult && y == 1 do return becomes(inst, .Eq, inst.a, constant(f, 0))
	} else if x, x_is := constant_of(f, inst.a); x_is {
		if inst.op == .Le && x != LEAST do return becomes(inst, .Lt, constant(f, x - 1), inst.b)
		if inst.op == .Ule && x != 0 do return becomes(inst, .Ult, constant(f, x - 1), inst.b)
		if inst.op == .Lt && x != MOST && span_of(f, inst.b, known).high == x + 1 do return becomes(inst, .Eq, inst.b, constant(f, x + 1))
	}
	return NONE
}

@(private = "file")
fold_over :: proc(f: ^Function, inst: ^Inst, known: ^Known) -> Id {
	sign := .Signed in inst.flags || inst.width == 8
	if inst.op != .Sub_Over do number_right(f, inst)
	whole := fitting(inst.width, sign)
	if made, is := exactly(inst.op, span_of(f, inst.a, known), span_of(f, inst.b, known)); is && span_within(made, whole) do return truth(f, false)
	if inst.op != .Sub_Over do return NONE
	if inst.a == inst.b do return truth(f, false)
	y, is := constant_of(f, inst.b)
	if !is do return NONE
	// `fold_sub` writes one by a number as an Add, and the two still go together this way.
	if sign do return y == whole.low || !span_has(whole, y) ? NONE : becomes_as_wide(inst, .Add_Over, inst.a, constant(f, -y))
	return becomes(inst, .Lt, inst.a, inst.b)
}

@(private = "file")
fold_select :: proc(f: ^Function, inst: ^Inst) -> Id {
	if x, is := constant_of(f, inst.a); is do return x != 0 ? inst.b : inst.c
	if inst.b == inst.c do return inst.b
	a := get(f, inst.a)^
	if a.op == .Eq && is_bool(f, a.a) && is_zero(f, a.b) {
		inst.a, inst.b, inst.c = a.a, inst.c, inst.b
		return CHANGED
	}
	x, x_is := constant_of(f, inst.b)
	y, y_is := constant_of(f, inst.c)
	if !x_is || !y_is do return NONE
	if inst.kind == .Bool do return x != 0 ? inst.a : becomes(inst, .Eq, inst.a, truth(f, false)) // the two aren't the same
	return x == 1 && y == 0 ? becomes_extend(inst, inst.a, 1, false) : NONE
}

@(private = "file")
fold_memory :: proc(f: ^Function, inst: ^Inst) -> Id {
	for {
		a := get(f, inst.a)
		c, is := constant_of(f, a.b)
		at, past := intrinsics.overflow_add(inst.imm, c)
		if a.op != .Add || !is || past || at != i64(i32(at)) do break // a writer has 4 bytes for it
		inst.a, inst.imm = a.a, at
	}
	for inst.op == .Store && inst.width < 8 { // the low bytes are the same before something is extended or cut off above them
		b := get(f, inst.b)
		c, is := constant_of(f, b.b)
		same := (b.op == .Extend && b.width >= inst.width) || (b.op == .And && is && ~u64(c) & mask_of(inst.width) == 0)
		if !same do break
		inst.b = b.a
	}
	return inst.op == .Load && f.data != nil ? fold_never_changes(f, inst) : NONE
}

// A load from data that never changes is what's there: a number, or the address of something. One stays that reaches past what's known, or that takes only part
// of an address, which nobody can say before the program is linked. So does an atomic one, which orders what's around it.
@(private = "file")
fold_never_changes :: proc(f: ^Function, inst: ^Inst) -> Id {
	if .Atomic in inst.flags do return NONE
	// A string's length is a word even when the load asked for an address.
	if inst.imm == OBJECT_START && inst.width == 8 do if text, is := literal_text(f, inst.a); is do return constant(f, i64(len(text)))
	from := get(f, inst.a)^
	if from.op != .Symbol || from.flags != {} do return NONE
	there, known := data_at(f, f.names.items[from.c])
	if !known do return NONE
	at := u64(inst.imm)
	end := at + u64(inst.width)
	if inst.imm < 0 || end > u64(len(there.bytes)) do return NONE
	first, last := 0, len(there.addresses) // of the addresses, the first that ends after where it's read
	for first < last {
		middle := (first + last) / 2
		if there.addresses[middle].at + 8 <= at do first = middle + 1
		else do last = middle
	}
	if first < len(there.addresses) && there.addresses[first].at < end {
		is := there.addresses[first]
		if is.at != at || inst.width != 8 do return NONE
		of := floating(f, {op = .Symbol, kind = .Address}, is.to)
		if is.add == 0 do return of
		becomes(inst, .Add, of, constant(f, is.add))
		inst.kind = .Address
		return CHANGED
	}
	number: i64
	for i in 0 ..< inst.width do number |= i64(there.bytes[at + u64(i)]) << (8 * i) // whose low bytes come first on every machine this is for
	number = low_bytes(number, inst.width, .Signed in inst.flags)
	return constant(f, number, inst.kind == .Address && number != 0 ? .Word : inst.kind)
}
