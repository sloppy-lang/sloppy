#+private
package lab

import opt ".."

// What a random function computes: words, bools and floats.

// A number. Where there can't be a 0 among the constants, that's made of another.
number :: proc(m: ^Maker, #any_int n: u64) -> Value {
	if n != 0 || m.has_zero do return value(m, put(m, .Const, .I64, 0, 0, i64(n)), of('i', n))
	one := number(m, 1)
	return value(m, put(m, .Shr, .I64, one, one), of('i', 0))
}

// Any word.
word :: proc(m: ^Maker) -> Value {
	if m.deep == 0 && chance(m, 12) do return passing(m, chained(m, 1 + below(m, 3)))
	roll := percent(m)
	if roll < 62 do if had := pick_a(m, 'i'); had != NOTHING do return had
	if roll < 80 || m.deep > 2 do return number(m, chance(m, 40) ? below(m, 9) : some_word(m))
	return compute(m)
}

// One of which the low bytes are a number.
low :: proc(m: ^Maker, width: int) -> Value {
	if width == 8 do return word(m)
	if chance(m, 40) {
		had := pick_with(m, width, proc(m: ^Maker, id: Value, width: int) -> bool {return m.facts[id].is == 'n' && int(m.facts[id].low) >= width})
		if had != NOTHING do return had
	}
	return m.deep > 2 || chance(m, 60) ? word(m) : some_narrow(m, width)
}

// One that's no more than this, without a sign.
bounded :: proc(m: ^Maker, up_to: u64) -> Value {
	if chance(m, 50) {
		had := pick_with(m, up_to, proc(m: ^Maker, id: Value, up_to: u64) -> bool {return m.facts[id].is == 'i' && m.facts[id].most <= up_to})
		if had != NOTHING do return had
	}
	if m.deep > 2 || chance(m, 50) do return number(m, below(m, up_to + 1))
	mask := up_to
	for i := uint(1); i < 64; i *= 2 do mask |= mask >> i
	if mask != up_to do mask >>= 1
	m.deep += 1
	from := word(m)
	m.deep -= 1
	by := number(m, mask)
	return value(m, put(m, .And, .I64, from, by), of('i', mask))
}

boolean :: proc(m: ^Maker) -> Value {
	if m.deep == 0 && chance(m, 30) do return passing(m, chained_boolean(m))
	roll := percent(m)
	if roll < 45 do if had := pick_a(m, 'b'); had != NOTHING do return had
	if roll < 49 do return value(m, put(m, .Const, .Bool, 0, 0, below(m, 2)), of('b'))
	if roll < 53 do return opposite(m, boolean(m))
	return compare(m)
}

// Of a call's Bool, and of whether a float is less, there's no other operation that says the opposite.
@(private = "file")
opposite :: proc(m: ^Maker, so: Value) -> Value {
	is := word_of(m, so)
	equal := chance(m, 50)
	return value(m, put(m, equal ? .Eq : .Ne, .Bool, is, number(m, equal ? 0 : 1)), of('b'))
}

// What's made for what comes next alone, as most of what a compiler makes is. Now and then something else takes it too.
passing :: proc(m: ^Maker, made: Value) -> Value {
	if chance(m, 75) do forget(m, made)
	return made
}

// So many operations one after another, each on what the one before made. Of two like that a writer or a pass often makes one, which has to do what the two
// did. `beside` and `next_to` give those the numbers that make a difference.
chained :: proc(m: ^Maker, operations: u64) -> Value {
	m.deep += 1
	roll := percent(m)
	it := roll < 40 ? read(m) : roll < 60 ? called(m) : roll < 72 ? loaded(m) : roll < 84 ? word_of(m, boolean(m)) : compute(m)
	for _ in 0 ..< operations do it = next_to(m, passing(m, it))
	m.deep -= 1
	return it
}

chained_boolean :: proc(m: ^Maker) -> Value {
	it := passing(m, chained(m, chance(m, 40) ? 0 : 1 + below(m, 3)))
	return compared(m, it, chance(m, 30) ? number(m, 0) : beside(m, it))
}

// A number that an operation on this one can go wrong at: none, one and all of the bits, how far it goes, where its low bytes end, and powers of two. Or the
// number itself, or this often in 100 any word.
beside :: proc(m: ^Maker, it: Value, often: u64 = 20) -> Value {
	roll := percent(m)
	if roll < 5 do return it
	if roll < 5 + often do return word(m)
	most, low := m.facts[it].most, opt.mask_of(1 << below(m, 3))
	power := u64(1) << (chance(m, 50) ? below(m, 6) : below(m, 64))
	numbers := [?]u64 {
		0, 0, 0, 0, 0, 1, 1, max(u64), max(u64), most, most + 1, low, low + 1, low / 2, low / 2 + 1, ~(low / 2), power, power - 1, 0 - power,
		2, 2 + below(m, 18),
	}
	return number(m, numbers[below(m, len(numbers))])
}

// Operations.

some_narrow :: proc(m: ^Maker, width: int) -> Value {
	m.deep += 1
	a := low(m, width)
	m.deep -= 1
	return narrow(m, a, width)
}

// A narrow operation on this, of which only the low bytes are a number.
narrow :: proc(m: ^Maker, a: Value, width: int) -> Value {
	@(static, rodata)
	OPS := [?]opt.Lab_Opcode{.Offset, .Wmul, .And, .Or, .Xor, .Shl}
	op := OPS[below(m, len(OPS))]
	m.deep += 1
	b := op == .Shl ? bounded(m, u64(8 * width - 1)) : low(m, width)
	m.deep -= 1
	by := op != .Offset ? 0 : chance(m, 50) ? 1 : -1
	return value(m, put(m, op, .I64, a, b, by, width), of_low('n', width))
}

some_extended :: proc(m: ^Maker, width: int, sign: bool) -> Value {
	return extended(m, low(m, width), width, sign)
}

// The low bytes of this, extended.
extended :: proc(m: ^Maker, from: Value, width: int, sign: bool) -> Value {
	most, mask := m.facts[from].is == 'n' ? max(u64) : m.facts[from].most, opt.mask_of(u8(width))
	if most > mask >> uint(sign) do most = sign ? max(u64) : mask
	return value(m, put(m, .Extend, .I64, from, 0, i64(sign), width), of('i', most))
}

// A number of which these low bytes are neither 0 nor, with a sign, -1.
@(private = "file")
divisor :: proc(m: ^Maker, width: int, sign: bool) -> Value {
	all := opt.mask_of(u8(width))
	if chance(m, 50) {
		n := chance(m, 50) ? some_word(m) : 1 + below(m, 9)
		return number(m, n & all == 0 || sign && n & all == all ? 3 : n)
	}
	some := bounded(m, width == 8 ? opt.mask_of(1 << below(m, 3)) : all >> 1)
	one := number(m, 1)
	return value(m, put(m, .Or, .I64, some, one), of('i', m.facts[some].most | 1))
}

// A Bool as a word, which it becomes in memory.
word_of :: proc(m: ^Maker, so: Value) -> Value {
	fact := of('i', 1)
	fact.from = so
	return passing(m, value(m, as(m, .I64, so), fact))
}

// Makes a word of others.
compute :: proc(m: ^Maker) -> Value {
	m.deep += 1
	defer m.deep -= 1
	switch below(m, 12) {
	case 0:
		width := 1 << below(m, 3)
		return some_extended(m, width, chance(m, 50))
	case 1: return loaded(m)
	case 2: return read(m)
	}
	return next_to(m, word(m), 60)
}

// Any operation on this word that makes one. What's on the other side is any word this often in 100.
@(private = "file")
next_to :: proc(m: ^Maker, it: Value, often: u64 = 20) -> Value {
	// With a number, the one way around or, a quarter of the time, the other.
	with_another :: proc(m: ^Maker, it: Value, often: u64) -> (a, b: Value) {
		by := beside(m, it, often)
		if chance(m, 75) do return it, by
		return by, it
	}
	@(static, rodata)
	PLAIN := [?]opt.Lab_Opcode{.And, .Or, .Xor, .Wmul}
	@(static, rodata)
	SHIFTS := [?]opt.Lab_Opcode{.Shl, .Shr, .Sar}
	@(static, rodata)
	SCALES := [?]i64{1, 1, 1, 1, -1, -1, -1, 2, 4, 8, 8, 24}
	roll := percent(m)
	if roll < 5 do return called(m, it)
	if roll < 11 && m.fails {
		op := some_check(m)
		by := chance(m, 60) ? number(m, 1 + below(m, 3)) : beside(m, it, often)
		return chance(m, 25) ? or_panic(m, op, by, it) : or_panic(m, op, it, by)
	}
	width := 1 << below(m, 3)
	sign := chance(m, 50)
	switch below(m, 10) {
	case 0, 1, 2:
		op := PLAIN[below(m, len(PLAIN))]
		a, b := with_another(m, it, often)
		return value(m, put(m, op, .I64, a, b), of('i', op == .And ? min(m.facts[a].most, m.facts[b].most) : max(u64)))
	case 3:
		by := bounded(m, 63)
		return value(m, put(m, SHIFTS[below(m, len(SHIFTS))], .I64, it, by), of('i'))
	case 4, 5:
		a, b := with_another(m, it, often)
		return value(m, put(m, .Offset, .I64, a, b, chance(m, 85) ? SCALES[below(m, len(SCALES))] : 1 + i64(below(m, 1 << 30))), of('i'))
	case 6, 7: return extended(m, it, width, sign)
	case 8:
		made := passing(m, narrow(m, it, width))
		return extended(m, made, width > 1 && chance(m, 40) ? width / 2 : width, sign)
	}
	return chance(m, 50) ? divided(m, it) : narrow_whole(m, it, width, sign)
}

@(private = "file")
divided :: proc(m: ^Maker, a: Value) -> Value {
	// Whether it's known not to be the least number, which is the one that -1 can't divide.
	fits_in_less :: proc(m: ^Maker, a: Value) -> bool {
		ins := &m.code[a]
		return m.facts[a].most <= max(u64) >> 1 || ins.op == .Extend || ins.op == .Read && ins.few[0] < 8
	}
	sign := chance(m, 50)
	by := chance(m, 10) && fits_in_less(m, a) ? number(m, max(u64)) : divisor(m, 8, sign)
	return divided_by(m, a, by, sign)
}

@(private = "file")
divided_by :: proc(m: ^Maker, a, b: Value, sign: bool) -> Value {
	op: opt.Lab_Opcode = chance(m, 50) ? sign ? .Div : .Udiv : sign ? .Rem : .Urem
	return value(m, put(m, op, .I64, a, b), of('i'))
}

// The operations of so many bytes that take numbers extended from them, and give one.
@(private = "file")
narrow_whole :: proc(m: ^Maker, it: Value, width: int, sign: bool) -> Value {
	a := passing(m, extended(m, it, width, sign))
	gives := of('i', sign ? max(u64) : opt.mask_of(u8(width)))
	if chance(m, 50) {
		by := bounded(m, u64(8 * width - 1))
		return value(m, put(m, sign ? .Sar : .Shr, .I64, a, by, 0, width), gives)
	}
	by := passing(m, extended(m, divisor(m, width, sign), width, sign))
	return value(m, put(m, chance(m, 50) ? .Div : .Rem, .I64, a, by, 0, width, int(sign)), gives)
}

// Division by a number that has to be looked at first, so it can't be done before that.
divide_if_it_can_be :: proc(m: ^Maker) {
	by := word(m)
	one := number(m, 1)
	more := value(m, put(m, .Offset, .I64, by, one, 1), of('i')) // 0 and -1 are 1 and 0 then
	fine := value(m, put(m, .Ult, .Bool, one, more), of('b'))
	only := begin_if(m, fine)
	a := word(m)
	divided_by(m, a, by, chance(m, 50))
	end_if(m, &only)
}

// Floats.

@(private = "file")
float_constant :: proc(m: ^Maker, width: int) -> Value {
	return value(m, put(m, .Const, .I64, 0, 0, i64(width == 8 ? some_float(m) : u64(some_float4(m)))), of_low('f', width))
}

floating :: proc(m: ^Maker, width: int) -> Value {
	roll := percent(m)
	if roll < 40 {
		had := pick_with(m, width, proc(m: ^Maker, id: Value, width: int) -> bool {return m.facts[id].is == 'f' && int(m.facts[id].low) == width})
		if had != NOTHING do return had
	}
	if roll < 50 && width == 8 do if slot := pick_a(m, 'F'); slot != NOTHING do return value(m, put(m, .Load, .I64, slot), of_low('f', 8))
	if roll < 58 && width == 8 do return word(m) // any word is the bits of a float
	if roll < 75 || m.deep > 2 do return float_constant(m, width)
	return compute_float(m, width)
}

compute_float :: proc(m: ^Maker, width: int) -> Value {
	m.deep += 1
	made: Value
	roll := percent(m)
	switch {
	case roll < 60:
		a := floating(m, width)
		b := floating(m, width)
		made = put(m, .Float, .I64, a, b, below(m, 4), width)
	case roll < 80: made = put(m, .Convert, .I64, word(m), 0, 0, 8, width)
	case roll < 90:
		other := 12 - width
		made = put(m, .Convert, .I64, floating(m, other), 0, 2, other, width)
	case:
		from := place(m, width, false)
		made = put(m, .Read, .I64, from.base, 0, from.at, width)
	}
	m.deep -= 1
	return value(m, made, of_low('f', width))
}

compare_floats :: proc(m: ^Maker) -> Value {
	width := chance(m, 80) ? 8 : 4
	m.deep += 1
	a := floating(m, width)
	b := chance(m, 10) ? a : floating(m, width)
	m.deep -= 1
	return value(m, put(m, .Float, .Bool, a, b, 4 + below(m, 4), width), of('b'))
}

// A float as an integer, where it fits in one.
float_to_integer :: proc(m: ^Maker) {
	constant :: proc(m: ^Maker, n: f64, width: int) -> Value {
		return put(m, .Const, .I64, 0, 0, width == 8 ? transmute(i64)n : i64(transmute(u32)f32(n)))
	}
	from := chance(m, 80) ? 8 : 4
	to := chance(m, 80) ? 8 : 4
	it := floating(m, from)
	end := to == 8 ? 9223372036854775808.0 : 2147483648.0
	least := constant(m, -end, from)
	over := constant(m, end, from)
	above := begin_if(m, value(m, put(m, .Float, .Bool, least, it, 5, from), of('b')))
	under := begin_if(m, value(m, put(m, .Float, .Bool, it, over, 4, from), of('b')))
	value(m, put(m, .Convert, .I64, it, 0, 1, from, to), of('i', opt.mask_of(u8(to))))
	end_if(m, &under)
	end_if(m, &above)
}

float_slot :: proc(m: ^Maker) {
	had := chance(m, 70) ? pick_a(m, 'F') : NOTHING
	what := floating(m, 8)
	if had != NOTHING do put(m, .Store, .Void, had, what)
	else do value(m, put(m, .Slot, .Slot, what), of('F'))
}

// Comparisons.

compare :: proc(m: ^Maker) -> Value {
	if chance(m, 8) do return compare_addresses(m)
	if chance(m, 6) do return compare_rest(m, rest_of_halves(m))
	// What two were compared to be says something of any other comparison of the same two.
	if chance(m, 12) do if before := pick_with(m, 0, compares_words); before != NOTHING do return compared(m, m.code[before].a, m.code[before].b)
	m.deep += 1
	a := word(m)
	// Something near it, so it's sometimes true and sometimes not.
	up_to := m.facts[a].most
	b: Value
	switch {
	case chance(m, 30): b = beside(m, a)
	case up_to < 256: b = number(m, below(m, up_to + 1))
	case chance(m, 50): b = word(m)
	case: b = number(m, chance(m, 50) ? below(m, 5) - 2 : some_word(m))
	}
	m.deep -= 1
	return compared(m, a, b)
}

// What's left of a number by a power of two.
@(private = "file")
rest_of_halves :: proc(m: ^Maker) -> Value {
	few := chance(m, 40)
	halvings := 1 + (chance(m, 80) ? below(m, 8) : below(m, few ? 30 : 62))
	m.deep += 1
	a := word(m)
	if few do a = passing(m, extended(m, a, 4, true))
	m.deep -= 1
	by := number(m, u64(1) << halvings)
	if few do by = extended(m, by, 4, true)
	return value(m, few ? put(m, .Rem, .I64, a, by, 0, 4, 1) : put(m, .Rem, .I64, a, by), of('i'))
}

// What's left of a division is mostly looked at to see whether it's 0, or some other small number.
compare_rest :: proc(m: ^Maker, rest: Value) -> Value {
	is := chance(m, 50) ? 0 : i64(below(m, 9))
	if chance(m, 25) do is = -is
	with := value(m, put(m, .Const, .I64, 0, 0, is), of('i'))
	return value(m, put(m, chance(m, 50) ? .Eq : .Ne, .Bool, rest, with), of('b'))
}

@(private = "file")
compares_words :: proc(m: ^Maker, id: Value, _: int) -> bool {
	there :: proc(m: ^Maker, v: Value) -> bool {return m.code[v].kind == .I64 && in_scope(m, v)}
	if m.facts[id].is != 'b' do return false
	ins := &m.code[id]
	#partial switch ins.op {
	case .Eq, .Ne, .Lt, .Le, .Gt, .Ge, .Ult, .Ule: return there(m, ins.a) && there(m, ins.b)
	}
	return false
}

// Whether two addresses are the same, or one is null. Each is of something that's there, so it's the same answer in every run.
@(private = "file")
compare_addresses :: proc(m: ^Maker) -> Value {
	fits :: proc(f: ^Fact) -> bool {return (f.is == 'd' || f.is == 'C') && f.reach != 0}
	a := pick(m, fits)
	if a == NOTHING do a = shared_data(m)
	b: Value
	switch {
	// A null with something added to it isn't null any more, and no address either.
	case chance(m, 25): b = put(m, .Const, .Obj)
	case chance(m, 40) && m.facts[a].is == 'd' && !m.facts[a].maybe: b = further(m, a, 1)
	case: b = pick(m, fits)
	}
	turned := chance(m, 50)
	return value(m, put(m, .Eq, .Bool, turned ? b : a, turned ? a : b), of('b'))
}

compared :: proc(m: ^Maker, a, b: Value) -> Value {
	@(static, rodata)
	OPS := [?]opt.Lab_Opcode{.Eq, .Ne, .Eq, .Ne, .Lt, .Le, .Gt, .Ge, .Ult, .Ule} // the last isn't made yet
	turned := chance(m, 25)
	return value(m, put(m, OPS[below(m, m.how.today ? 9 : 10)], .Bool, turned ? b : a, turned ? a : b), of('b'))
}
