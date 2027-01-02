#+private
package lab

import "core:strings"
import opt ".."

// What a random function calls and with what, what it gives back itself, and what it does once more.

// Kinds.

// The kind that goes with a letter, or this often in 100 another that stands for the same word. A text's address is a word to who's given it.
some_kind :: proc(m: ^Maker, letter: u8, natural: opt.Lab_Kind, often: u64) -> opt.Lab_Kind {
	natural := natural == .Addr ? .I64 : natural
	if !among(letter, "indybsopuwcqxea") || !chance(m, often) do return natural
	if truth(letter) do return chance(m, 10) ? .Obj : natural == .Bool ? .I64 : .Bool
	switch below(m, 3) {
	case 0: return .I64
	case 1: return .Str
	}
	return .Obj
}

// The same word in another kind. A Bool becomes one in memory, and so does an address, which LLVM mustn't see come from nowhere. Of a word that becomes a
// Bool only the low byte says anything.
as :: proc(m: ^Maker, kind: opt.Lab_Kind, it: Value) -> Value {
	is := m.code[it]
	if is.kind == kind do return it
	constant := false
	#partial switch is.op {
	case .Symbol: constant = is.value == 0 && kind != .Str
	case .Text: constant = kind != .Str
	case .Literal: constant = kind != .I64
	}
	if constant && kind != .Bool && chance(m, 60) {
		made := put(m, is.op, kind)
		m.code[made].text[0] = is.text[0]
		return made
	}
	if kind == .Bool {
		all := number(m, 255)
		low := put(m, .And, .I64, as(m, .I64, it), all)
		return put(m, .Ne, .Bool, low, number(m, 0))
	}
	width := is.kind == .Bool ? 1 : 8
	at := put(m, .Room, .Obj, 0, 0, 8)
	put(m, .Write, .Void, at, it, 0, width)
	return as(m, kind, put(m, .Read, width == 1 ? .I64 : kind, at, 0, 0, width))
}

// What a parameter or a call gives can be used from here on, in the kind that goes with its letter. That was made from the word as it came, which a call can
// be given again.
settle :: proc(m: ^Maker, it: Value, letter: u8) -> Value {
	is, natural := m.code[it].kind, kind_of(letter, m.how.arm64)
	if letter == 'r' do return value(m, it, of('r')) // where nothing is yet
	if among(letter, "fka") || is == natural && letter != 'y' do return value(m, it, of_letter(letter))
	fact := letter == 'y' ? of('i', 1) : of_letter(letter)
	fact.from = it
	if truth(letter) && is != .Bool {
		m.facts[it] = of_letter('y')
		word := as(m, .I64, it)
		value(m, word, of_letter('y')) // a number that has only its low byte
		if letter == 'y' {
			if chance(m, 30) do return word
			return value(m, chance(m, 50) ? put(m, .Extend, .I64, word, 0, 0, 1) : put(m, .And, .I64, word, number(m, 255)), fact)
		}
	}
	return value(m, as(m, natural, it), fact)
}

argument :: proc(m: ^Maker, i: int) {
	letter, kind := m.name.params[i], m.sig.params[i]
	of_kind := kind
	#partial switch kind {
	case .F64, .Stack: of_kind = .I64
	case .Sret: of_kind = .Obj
	}
	id := put(m, .Arg, of_kind, Value(i))
	m.uses[i] -= 1 // it's no value that `a` says here
	m.facts[id] = of_letter(truth(letter) && kind != .Bool ? 'y' : letter)
}

// What a call is given.

// Room in the frame that's lent to a call. It's not always known by the address it has: that can be some way into more room, be one of two by which way it
// went, or have been in memory. So whoever wants to know if anyone else has an address in the frame has to look further than at what's passed.
@(private = "file")
lent_room :: proc(m: ^Maker) -> Value {
	it := chance(m, 60) ? room(m, LENT / 8) : further(m, room(m, LENT / 8 + 1 + int(below(m, 2))), LENT)
	roll := percent(m)
	if roll < 70 do return it
	if roll < 85 {
		here := as(m, .I64, it)
		slot := put(m, .Slot, .Slot, as(m, .I64, shared_data(m)))
		put(m, .When, .Void, boolean(m))
		after: Label
		to(m, &after)
		put(m, .Store, .Void, slot, here)
		bind(m, &after)
		return value(m, as(m, .Obj, put(m, .Load, .I64, slot)), of_letter('w'))
	}
	at := put(m, .Room, .Obj, 0, 0, 8)
	put(m, .Write, .Void, at, it, 0, 8)
	return value(m, put(m, .Read, .Obj, at, 0, 0, 8), m.facts[it])
}

argument_for :: proc(m: ^Maker, letter: u8) -> Value {
	if letter != 'i' && letter != 'k' && chance(m, 70) do if had := pick_suiting(m, letter); had != NOTHING do return had
	switch letter {
	case 'b': return boolean(m)
	case 'n', 'd': return bounded(m, of_letter(letter).most)
	case 'y': return bounded(m, 1)
	case 'f': return floating(m, 8)
	case 'u', 'p':
		if letter == 'u' && chance(m, 25) do return value(m, put(m, .Const, .Obj), of_letter('u'))
		fact := of_letter('p')
		fact.before = 8 * int(below(m, (DATA_SIZE - REACH) / 8 + 1))
		return shared_at(m, fact.before, fact)
	case 'w': return chance(m, 60) ? lent_room(m) : shared_data(m)
	case 'r': return put(m, .Room, .Obj, 0, 0, LENT)
	case 'c': return cells(m)
	case 'q': return shared_at(m, int(offset_of(Shared, bools)), of('q'))
	case 's': return literal(m)
	case 'o': return object(m)
	case 'x': return function(m)
	case 'e': return closure(m)
	case 'a': return chance(m, 50) ? THE_TEXT : some_text(m)
	}
	return word(m)
}

arguments_for :: proc(m: ^Maker, callee: ^Callee) -> []Value {
	with := make([]Value, len(callee.name.params))
	for &it, i in with do it = argument_for(m, callee.name.params[i])
	return with
}

// Whether a function is one that an `x` is the address of.
is_x :: proc(name: Name) -> bool {
	return name.result == 'i' && name.params == "iw"
}

// The address of one of those.
function :: proc(m: ^Maker) -> Value {
	some_name :: proc(m: ^Maker) -> cstring {
		own := chance(m, 50) ? some_callee(m, 100, proc(c: ^Callee) -> bool {return is_x(c.name)}) : nil
		return own != nil ? own.text : TABLE_NAMES[below(m, TABLE_COUNT)]
	}
	// The compiler has the addresses of most functions as words.
	as_word :: proc(m: ^Maker) -> Value {
		at := symbol(m, some_name(m), 0, of('x'))
		m.code[at].kind = .I64
		forget(m, at)
		return at
	}
	if chance(m, 35) do return function_in(m, closure(m))
	roll := percent(m)
	if roll < 56 do return symbol(m, some_name(m), 0, of('x'))
	if roll < 75 do return value(m, as(m, .Obj, as_word(m)), of('x'))
	if roll < 82 {
		// One of two, by which way it went.
		slot := put(m, .Slot, .Slot, as_word(m))
		put(m, .When, .Void, boolean(m))
		after: Label
		to(m, &after)
		put(m, .Store, .Void, slot, as_word(m))
		bind(m, &after)
		return value(m, as(m, .Obj, put(m, .Load, .I64, slot)), of('x'))
	}
	table := symbol(m, "tab_x", 0, of('t'))
	return value(m, put(m, .Read, .Obj, table, 0, 8 * below(m, TABLE_COUNT), 8), of('x'))
}

@(private = "file")
a_text :: proc(m: ^Maker) -> cstring {
	@(static, rodata)
	TEXTS := [?]cstring{"", "a", "random.slop:1", "a text"}
	return TEXTS[below(m, len(TEXTS))]
}

// And the same as a value.
@(private = "file")
some_text :: proc(m: ^Maker) -> Value {
	text := a_text(m)
	id := put(m, .Text, chance(m, 70) ? .I64 : .Obj)
	m.code[id].text[0] = text
	return value(m, id, of('a'))
}

// Calls.

// A function that can be called here, or nil: one of the module's this often in 100, if there's one.
some_callee :: proc(m: ^Maker, often: u64, $fits: proc(c: ^Callee) -> bool) -> ^Callee {
	return some_callee_with(m, often, 0, proc(c: ^Callee, _: int) -> bool {return fits(c)})
}

// The same by something else too.
some_callee_with :: proc(m: ^Maker, often: u64, with: $T, $fits: proc(c: ^Callee, with: T) -> bool) -> ^Callee {
	clear(&m.callees)
	for &c in m.own {
		// One that fails gives nothing that can be used, so somebody has to look.
		if fits(&c, with) && m.turns * c.cost + m.steps < 4000 && (m.fails || !c.unwinds || !needs_success(c.name.result)) do append(&m.callees, &c)
	}
	own := len(m.callees)
	for &c in m.outside do if fits(&c, with) do append(&m.callees, &c)
	from := m.callees[:own]
	if own == 0 || len(m.callees) > own && !chance(m, often) do from = m.callees[own:]
	return len(from) == 0 ? nil : from[below(m, u64(len(from)))]
}

// What a call is given for a value: that, what it was made from, or now and then one of another kind that's made of it here.
@(private = "file")
given_as :: proc(m: ^Maker, letter: u8, it: Value, callee: ^Callee, named: bool) -> Value {
	if it == THE_TEXT || m.cleaning do return it
	if from := m.facts[it].from; from != NOTHING && chance(m, 50) {
		if m.code[from].kind == .Bool {
			if truth(letter) do return from
		} else {
			// A bool's word as it came can have anything above its low byte. A parameter goes on like that to who looks at no more, which nobody can tell by
			// an address.
			looks := is_outside(callee) ? letter == 'y' : named
			if m.facts[from].is != 'n' || truth(letter) && looks && int(from) < len(m.name.params) do return from
		}
	}
	return chance(m, 8) ? as(m, some_kind(m, letter, m.code[it].kind, 100), it) : it
}

// Calls a function, by its name or by the address that's given, with each word in the kind of the value that's given. `gives` is the kind that the call says
// it gives. What that is can only be used once it's settled.
call :: proc(m: ^Maker, callee: ^Callee, with: []Value, gives: opt.Lab_Kind, address := NOTHING) -> Value {
	name, named := callee.name, address == NOTHING
	m.catches |= callee.catches
	sig := opt.arena_new(m.arena, opt.Lab_Sig)
	sig^ = {name = named ? callee.text : nil, result = gives, count = u8(len(with))}
	texts: [2]cstring
	for &it, i in with {
		letter := name.params[i]
		sig.params[i] = kind_of(letter, m.how.arm64)
		if among(letter, "fkr") || name.prefix == .Var do continue
		it = given_as(m, letter, it, callee, named)
		if it == THE_TEXT {
			if i == 0 || i == 1 && sig.params[0] == .Addr {
				texts[i] = a_text(m)
				it = 0
				continue
			}
			it = some_text(m)
		}
		// A string and an object are the same to a call as they are.
		kind := m.code[it].kind
		if (kind == .Str || kind == .Obj) && chance(m, 20) do kind = kind == .Str ? .Obj : .Str
		sig.params[i] = kind
	}
	two := opt.two_words(gives)
	id := put(m, named ? .Call : .Call_Ptr, two || gives == .F64 ? .I64 : gives, named ? 0 : address)
	m.code[id].callee, m.code[id].text = sig, texts
	// As many come before the `...` in each call of it, as it's declared once.
	if name.prefix == .Var do m.code[id].value = 1 + 1 + i64(name.number) % i64(len(with))
	for it, i in with do if sig.params[i] != .Addr do m.uses[it] += 1
	m.steps += m.turns * callee.cost
	if two {
		value(m, id, among(name.result, "lh") ? of_letter('f') : name.result == 't' ? of('i', 1) : of('i'))
		value(m, put(m, .Payload, .I64, id), of_letter(among(name.result, "mh") ? 'f' : 'i'))
	}
	for it, i in with do if name.params[i] == 'r' do value(m, it, of_letter('r')) // now there's something in it
	m.given[id] = with
	return id
}

// What a call says it gives, which can be another kind than the function says, or nothing.
taken_as :: proc(m: ^Maker, callee: ^Callee) -> opt.Lab_Kind {
	natural := result_kind(callee.name.result)
	return callee.name.prefix == .Var ? natural : some_kind(m, callee.name.result, natural, 15)
}

// What it gave, where one can use it.
taken :: proc(m: ^Maker, made: Value, result: u8) -> Value {
	kind := result_kind(result)
	if opt.two_words(kind) || kind == .Void || m.code[made].kind == .Void do return made
	if result == 'r' do return chance(m, 50) ? value(m, as(m, .Obj, made), of_letter('r')) : made // where the call was told to put it
	return settle(m, made, result)
}

// Whether somebody has to release what it gives.
gives_reference :: proc(callee: ^Callee) -> bool {
	return callee.name.result == 's' || callee.name.result == 'o'
}

// Calls it with arguments that suit it, the first word among them this one if there's any, or the first address that can be null, and looks at whether it
// failed. What it gives is still to be held.
call_with_any :: proc(m: ^Maker, callee: ^Callee, gives: opt.Lab_Kind, first := NOTHING, looks := true) -> Value {
	with := make([]Value, len(callee.name.params))
	first := first
	for &it, i in with {
		letter := callee.name.params[i]
		if first != NOTHING && letter == (m.facts[first].is == 'd' ? 'u' : 'i') do it, first = first, NOTHING
		else do it = argument_for(m, letter)
	}
	return call_and_look(m, callee, with, gives, looks)
}

@(private = "file")
call_and_look :: proc(m: ^Maker, callee: ^Callee, with: []Value, gives: opt.Lab_Kind, looks: bool) -> Value {
	result := callee.name.result
	address := callee.name.prefix != .Var && chance(m, 12) ? symbol(m, callee.text, 0, of('t')) : NOTHING
	made := call(m, callee, with, gives, address)
	// Where it's cleaned up after, what it gave is there too, and a pass can have left it in a slot by then.
	if result == 'i' && m.code[made].kind == .I64 {
		if !m.how.today do value(m, made, of('i'))
		if m.left && chance(m, 20) do if slot := slot_for_any(m); slot != NOTHING do put(m, .Store, .Void, slot, made)
	}
	// One that can't fail is looked at too now and then, as if nobody had known.
	if m.fails && looks && (can_fail(callee) ? needs_success(result) || chance(m, 94) : chance(m, 8)) do guard(m)
	return taken(m, made, result)
}

call_and_hold :: proc(m: ^Maker, callee: ^Callee, first := NOTHING) {
	holds, result := gives_reference(callee), callee.name.result
	drops := !holds && !opt.two_words(result_kind(result)) && !among(result, "fr") && callee.name.prefix != .Var && chance(m, 10)
	made := call_with_any(m, callee, drops ? .Void : taken_as(m, callee), first)
	if holds do hold(m, made)
}

// A word that a call gives, of this one if there's any.
called :: proc(m: ^Maker, with := NOTHING) -> Value {
	if m.total == NOTHING {
		if chance(m, 15) do return call_by_address(m, with)
		callee := some_callee_with(m, 60, with, proc(c: ^Callee, with: Value) -> bool {
			return c.name.result == 'i' && (with == NOTHING || among('i', c.name.params))
		})
		if callee != nil do return call_with_any(m, callee, taken_as(m, callee), with)
	}
	return with == NOTHING ? read(m) : extended(m, with, 4, true)
}

call_outside :: proc(m: ^Maker) {
	call_and_hold(m, &m.outside[below(m, u64(len(m.outside)))])
}

call_own :: proc(m: ^Maker) {
	callee := some_callee(m, 100, proc(c: ^Callee) -> bool {return !is_outside(c)})
	if callee == nil {
		call_outside(m)
		return
	}
	call_and_hold(m, callee)
}

// Calls one of the module's with an address, between a write or a read there and another. So it shows what's gone by of what the call may do: whether it reads
// what was left there, and whether it can have left something else.
call_in_between :: proc(m: ^Maker) {
	takes_address :: proc(c: ^Callee) -> bool {return !is_outside(c) && any_among(c.name.params, "pwo")}
	use :: proc(m: ^Maker, there: Value, at: int) {
		if chance(m, 50) do put(m, .Write, .Void, there, word(m), at, 8)
		else do write_word_at(m, there, at)
	}
	callee := chance(m, 70) ? some_callee(m, 100, proc(c: ^Callee) -> bool {return c.computes && takes_address(c)}) : nil
	if callee == nil do callee = some_callee(m, 100, takes_address)
	if callee == nil {
		call_own(m)
		return
	}
	with := arguments_for(m, callee)
	addresses := make([dynamic]int, 0, len(with))
	for _, i in with do if among(callee.name.params[i], "pwo") do append(&addresses, i)
	which := addresses[below(m, u64(len(addresses)))]
	there := with[which]
	at := callee.name.params[which] == 'o' ? 16 + 8 * int(below(m, 2)) : 8 * int(below(m, LENT / 8))
	use(m, there, at)
	made := call_and_look(m, callee, with, taken_as(m, callee), true)
	if gives_reference(callee) do hold(m, made)
	use(m, there, at)
}

can_fail_alone :: proc(c: ^Callee) -> bool {
	return can_fail(c) && c.name.prefix != .Var && !needs_success(c.name.result)
}

// Calls two functions, and only looks after the second, which may leave it as it was what the first did.
@(private = "file")
call_two :: proc(m: ^Maker) {
	one := m.fails ? some_callee(m, 95, can_fail_alone) : nil
	if one == nil {
		call_own(m)
		return
	}
	call_with_any(m, one, taken_as(m, one), looks = false)
	other := some_callee(m, 95, can_fail_alone)
	if other != nil do call_with_any(m, other, taken_as(m, other))
}

// Calls a function, and goes on in one place whether it failed or not, where what it gave is used. That's what a pass leaves of one that gives nothing where
// that was called.
call_and_meet :: proc(m: ^Maker) {
	callee: ^Callee
	if m.left && m.fails do callee = some_callee(m, 90, proc(c: ^Callee) -> bool {return can_fail_alone(c) && c.name.result == 'i'})
	if callee == nil {
		call_two(m)
		return
	}
	with := arguments_for(m, callee)
	made := value(m, call(m, callee, with, .I64), of('i'))
	failed, after: Label
	guard_to(m, &failed)
	if chance(m, 60) do block(m)
	if !m.ended && chance(m, 40) do write(m, made, 8)
	if !m.ended do jump(m, &after)
	bind(m, &failed)
	if chance(m, 40) do write(m, made, 8)
	if chance(m, 30) do call_cleaning(m)
	bind(m, &after)
	write(m, made, 8)
}

// Calls what an address says, of which only its signature is known.
@(private = "file")
call_by_address :: proc(m: ^Maker, with: Value) -> Value {
	like := Callee{cost = 100}
	like.name, _ = read_name("out_0_iw_i_u")
	at := argument_for(m, 'x')
	n := with == NOTHING ? word(m) : with
	there := argument_for(m, 'w')
	made := call(m, &like, copied({n, there}), taken_as(m, &like), at)
	if m.fails && chance(m, 94) do guard(m)
	return taken(m, made, like.name.result)
}

call_an_address :: proc(m: ^Maker) {
	call_by_address(m, NOTHING)
}

// Calls the function itself, or the one that it takes turns with, with less than it was called with.
recurse :: proc(m: ^Maker) {
	param := strings.index_byte(m.name.params, 'd')
	if param < 0 || m.turns != 1 || m.selves >= 1 || m.steps > 300 {
		call_own(m)
		return
	}
	m.selves += 1
	depth := m.params[param]
	only := begin_if(m, value(m, put(m, .Ne, .Bool, depth, number(m, 0)), of('b')))
	less := put(m, .Offset, .I64, depth, number(m, 1), -1)
	callee := Callee{name = m.name, text = m.text}
	// Where nobody here would look whether the other one failed, what it gives can't be something that isn't there then.
	if m.other != nil && chance(m, 85) && (m.fails || !needs_success(m.other.name.result)) do callee = m.other^
	with := make([]Value, len(callee.name.params))
	at := strings.index_byte(callee.name.params, 'd')
	for &it, i in with do it = i == at ? less : argument_for(m, callee.name.params[i])
	raw := call(m, &callee, with, taken_as(m, &callee))
	if m.fails do guard(m)
	made := taken(m, raw, callee.name.result)
	if gives_reference(&callee) do hold(m, made)
	end_if(m, &only)
}

// A function that's nothing but a call, with its own arguments and constants: a writer can jump there, if they're where they belong already.
pass_on :: proc(m: ^Maker) -> bool {
	callee := some_callee_with(m, 50, m, proc(c: ^Callee, m: ^Maker) -> bool {
		if c.name.result != m.name.result && !(truth(c.name.result) && truth(m.name.result)) do return false
		return len(c.name.params) >= len(m.name.params) && !c.unwinds && !any_among(c.name.params, "ra") && !opt.two_words(result_kind(m.name.result))
	})
	if callee == nil || m.name.result == 'r' do return false
	// Whether one of its own arguments can be passed on for a parameter.
	goes_on :: proc(m: ^Maker, id: int, letter: u8, callee: ^Callee) -> bool {
		if id >= len(m.name.params) do return false
		// A bool's word goes on as it came to who looks only at its low byte. A float is one of 8 bytes in a word, and so is what's after a `...`.
		low := truth(letter) && (letter == 'y' || !is_outside(callee))
		if !suits(letter, &m.facts[id]) && !(low && truth(m.name.params[id])) do return false
		is_word := among(letter, "fk") || callee.name.prefix == .Var
		return !is_word || m.code[id].kind == kind_of(letter == 'p' ? 'p' : 'i', false)
	}
	with := make([]Value, len(callee.name.params))
	for &it, i in with {
		letter := callee.name.params[i]
		other := int(below(m, opt.LAB_MAX_PARAMS))
		if goes_on(m, i, letter, callee) && chance(m, 90) do it = Value(i) // where it is
		else if goes_on(m, other, letter, callee) do it = Value(other)
		else if letter == 'i' do it = number(m, some_word(m))
		else do it = argument_for(m, letter)
	}
	made := call(m, callee, with, m.sig.result)
	put(m, .Return, .Void, m.name.result == 'v' ? 0 : made)
	m.ended = true
	return true
}

// Leaving.

// A word that's made of what wasn't used yet.
last_word :: proc(m: ^Maker) -> Value {
	what := word(m)
	for _ in 0 ..< 3 {
		more := pick_with(m, what, proc(m: ^Maker, id, what: Value) -> bool {return m.facts[id].is == 'i' && m.uses[id] == 0 && id != what})
		if more == NOTHING do continue
		sum := chance(m, 50)
		what = value(m, put(m, sum ? .Offset : .Xor, .I64, what, more, int(sum)), of('i'))
	}
	return what
}

// A string or an object for whoever called: one that's ours already, which then isn't released, or another.
@(private = "file")
last_reference :: proc(m: ^Maker) -> (it: Value, given_away: int) {
	for t := m.held; t != 0; t = m.tails[t].parent {
		it = m.tails[t].what
		fact := m.facts[it]
		if fact.maybe || fact.fixed || chance(m, 50) do continue
		if fact.is == 'R' && fact.kind == result_kind(m.name.result) do return put(m, .Load, fact.kind, it), t
		if fact.is == m.name.result do return it, t
	}
	it = argument_for(m, m.name.result)
	retain(m, it)
	return it, 0
}

// The same in the kind that the function gives, or as it came.
@(private = "file")
given_back :: proc(m: ^Maker, it: Value) -> Value {
	gives := m.sig.result
	if truth(m.name.result) && gives != .Bool && chance(m, 30) {
		came := pick_with(m, 0, proc(m: ^Maker, id: Value, _: int) -> bool {
			return int(id) < len(m.name.params) && m.facts[id].is == 'n' && truth(m.name.params[id])
		})
		if came != NOTHING do return came
	}
	from := m.facts[it].from
	if from != NOTHING && m.facts[from].is != 'n' && m.code[from].kind == gives && chance(m, 70) do return from
	// Any word can be given for another, but for a Bool.
	return (m.code[it].kind == .Bool) == (gives == .Bool) && chance(m, 50) ? it : as(m, gives, it)
}

leave :: proc(m: ^Maker) {
	first, second: Value
	given_away := 0
	by: opt.Lab_Opcode = opt.two_words(result_kind(m.name.result)) ? .Pair : .Return
	switch m.name.result {
	case 'v':
	case 'i': first = chance(m, 50) ? chained(m, 1 + below(m, 4)) : last_word(m)
	case 's', 'o': first, given_away = last_reference(m)
	case 't':
		by = chance(m, 40) ? .Some : chance(m, 50) ? .None : .Pair
		if by == .Pair {
			first = bounded(m, 1)
			second = last_word(m)
		} else if by == .Some do first = last_word(m)
	case 'j':
		first = word(m)
		second = last_word(m)
	case 'm':
		first = last_word(m)
		second = floating(m, 8)
	case 'l':
		first = floating(m, 8)
		second = last_word(m)
	case 'h':
		first = floating(m, 8)
		second = floating(m, 8)
	case 'r':
		for i := 0; i < LENT; i += 8 {
			what := i != 0 ? word(m) : last_word(m)
			put(m, .Write, .Void, 0, what, i, 8)
		}
		// And then where that is, which is the first argument.
	case 'b', 'y':
		// What another function says about it, often.
		asked := chance(m, 25) ? some_callee(m, 60, proc(c: ^Callee) -> bool {return truth(c.name.result)}) : nil
		switch {
		case asked != nil: first = call_with_any(m, asked, taken_as(m, asked))
		case m.name.result == 'y': first = argument_for(m, 'y')
		case: first = chance(m, 60) ? chained_boolean(m) : boolean(m)
		}
		if m.name.result == 'b' && m.facts[first].is != 'b' do first = as(m, .Bool, first)
	case: first = argument_for(m, m.name.result)
	}
	if by == .Return && !among(m.name.result, "vfr") do first = given_back(m, first)
	release_to(m, 0, given_away)
	put(m, by, .Void, first, second)
	m.ended = true
}

// Again.

// A checked operation on two values that are known to pass the check by now. It makes the same number, but for the other difference of two.
unchecked :: proc(m: ^Maker, id: Value) -> Value {
	same := m.code[id]
	turned := chance(m, 30)
	fact := turned && same.op == .Sub ? of('i') : m.facts[id]
	a, b := turned ? same.b : same.a, turned ? same.a : same.b
	return value(m, put(m, same.op == .Mul ? .Wmul : .Offset, .I64, a, b, same.op == .Add ? 1 : same.op == .Sub ? -1 : 0), fact)
}

// Whether it's a call that nobody can tell was made, and all it was given is still there.
@(private = "file")
can_repeat :: proc(m: ^Maker, id: Value, _: int) -> bool {
	ins := &m.code[id]
	if ins.op != .Call do return false
	name, is := read_name(string(ins.callee.name))
	if !is || !is_quiet(name) || .Fresh in name.flags || opt.two_words(result_kind(name.result)) do return false
	for letter, i in transmute([]u8)name.params {
		if letter == 's' || letter == 'o' || ins.callee.params[i] != .Addr && !in_scope(m, m.given[id][i]) do return false
	}
	return true
}

@(private = "file")
repeat :: proc(m: ^Maker, id: Value) {
	same, with, fact := m.code[id], m.given[id], m.facts[id]
	made := put(m, same.op, same.kind, same.a, same.b)
	m.code[made] = same
	for it, i in with do if same.callee.params[i] != .Addr do m.uses[it] += 1
	m.given[made] = with
	value(m, made, fact)
	if fact.is == 'i' && same.kind == .I64 && chance(m, 50) do write(m, made, 8)
}

// An operation again, on the same values: what a pass can find is the same.
again :: proc(m: ^Maker) {
	can_be_made_again :: proc(m: ^Maker, id: Value, _: int) -> bool {
		if !among(m.facts[id].is, "ibndf") do return false
		ins := &m.code[id]
		#partial switch ins.op {
		case .Payload, .Byte_At, .Swap, .Cas, .Arg, .Const, .Room, .Call, .Call_Ptr: return false
		case .Symbol: return true
		case .Read, .Extend, .Load, .Convert, .At: return in_scope(m, ins.a)
		}
		return in_scope(m, ins.a) && in_scope(m, ins.b)
	}
	if chance(m, 35) do if had := pick_with(m, 0, can_repeat); had != NOTHING {
		repeat(m, had)
		return
	}
	id := pick_with(m, 0, can_be_made_again)
	if id == NOTHING {
		compute(m)
		return
	}
	same, fact := m.code[id], m.facts[id]
	#partial switch same.op {
	case .Add, .Sub, .Mul:
		unchecked(m, id)
		return
	}
	if same.op == .Read && fact.is == 'd' do fact.maybe = true // there can be another by now
	made := put(m, same.op, same.kind, same.a, same.b)
	m.code[made] = same
	value(m, made, fact)
}
