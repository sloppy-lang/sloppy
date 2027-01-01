#+private
package lab

import opt ".."

// What a random function does with strings and objects, which are counted.

@(private = "file", rodata)
BYTE_AT := opt.Lab_Sig{name = "lab_byte_at", result = .I64, count = 3, params = {0 = .Addr, 1 = .Str, 2 = .I64}}

// Calls a function that the compiler knows by name. If there's a text, that comes before the others.
call_runtime :: proc(m: ^Maker, called: cstring, gives: opt.Lab_Kind, with: ..Value, text: cstring = nil) -> Value {
	first := text != nil ? 1 : 0
	all := make([]Value, first + len(with))
	copy(all[first:], with)
	sig := opt.arena_new(m.arena, opt.Lab_Sig)
	sig^ = {name = called, result = gives, count = u8(len(all))}
	for it, i in all {
		kind := m.code[it].kind
		sig.params[i] = kind == .Str && chance(m, 50) ? .Obj : kind
	}
	if text != nil do sig.params[0] = .Addr
	id := put(m, .Call, gives)
	m.code[id].callee = sig
	m.code[id].text[0] = text
	for it in all do m.uses[it] += 1
	m.given[id] = all
	return id
}

retain :: proc(m: ^Maker, what: Value) {
	call_runtime(m, "lab_retain", .Void, what)
}

// Of a slot it's what's in it.
release :: proc(m: ^Maker, what: Value) {
	fact := m.facts[what]
	call_runtime(m, "lab_release", .Void, fact.is == 'R' ? put(m, .Load, fact.kind, what) : what)
}

// It's ours until the end of the block, or until something fails.
hold :: proc(m: ^Maker, what: Value) {
	append(&m.tails, Tail{parent = m.held, what = what})
	m.held = len(m.tails) - 1
}

// Releases what's held in here and wasn't out there. One of them can be given to somebody instead.
release_to :: proc(m: ^Maker, out: int, but := 0) {
	for t := m.held; t != out; t = m.tails[t].parent {
		what := m.tails[t].what
		if t != but do release(m, what)
		lose(m, what)
	}
}

literal :: proc(m: ^Maker) -> Value {
	id := put(m, .Literal, .Str)
	m.code[id].text[0] = with_number(m.arena, "lab_str_", below(m, LITERAL_COUNT))
	return value(m, id, of('s'))
}

object :: proc(m: ^Maker) -> Value {
	if chance(m, 35) do return symbol(m, with_number(m.arena, "mut_", below(m, TWIN_COUNT)), 0, of('o'))
	return shared_at(m, int(offset_of(Shared, objects)) + size_of(Counted) * int(below(m, OBJECT_COUNT)), of('o'))
}

// One that somebody has to release, or one that's never counted if it can be that.
owned :: proc(m: ^Maker, kind: opt.Lab_Kind, fixed := false) -> Value {
	m.only = false
	if fixed && chance(m, 50) {
		it := counted_constant(m)
		if chance(m, 50) do retain(m, it)
		return it
	}
	if kind == .Obj && chance(m, 35) {
		made := allocated(m, chance(m, 25))
		m.only = true
		return made
	}
	letter: u8 = kind == .Str ? 's' : 'o'
	if chance(m, 65) {
		callee := some_callee_with(m, 50, letter, proc(c: ^Callee, letter: u8) -> bool {return c.name.result == letter})
		if callee != nil {
			made := call_with_any(m, callee, taken_as(m, callee))
			m.only = true
			return made
		}
	}
	it := argument_for(m, letter)
	retain(m, it)
	return it
}

// Somebody else has it from here on.
given_to_someone :: proc(m: ^Maker, it: Value) {
	if m.only do lose(m, it)
	m.only = false
}

take :: proc(m: ^Maker) {
	hold(m, owned(m, chance(m, 50) ? .Str : .Obj))
}

// A slot with nothing in it yet.
empty_slot :: proc(m: ^Maker) -> Value {
	return put(m, .Slot, .Slot, put(m, .Const, .I64))
}

// What's known of a slot that an object is in.
object_slot :: proc() -> Fact {
	fact := of('R')
	fact.kind = .Obj
	return fact
}

reference_slot :: proc(m: ^Maker) {
	fact := of('R')
	fact.kind = chance(m, 50) ? .Str : .Obj
	fact.maybe = chance(m, 35)
	fact.fixed = fact.kind == .Obj && chance(m, 40)
	first := fact.maybe && chance(m, 50) ? put(m, .Const, fact.kind) : owned(m, fact.kind, fact.fixed)
	slot := empty_slot(m)
	put(m, .Store, .Void, slot, first)
	given_to_someone(m, first)
	hold(m, value(m, slot, fact))
}

// What's in one, to be used right away, as it stays there.
lent_by :: proc(m: ^Maker, slot: Value) -> Value {
	it := put(m, .Load, m.facts[slot].kind, slot)
	put(m, .Store, .Void, slot, it)
	return it
}

// Nothing that can fail comes between taking out what's in a slot and putting something else there.
in_reference_slot :: proc(m: ^Maker) {
	slot := pick_a(m, 'R')
	if slot == NOTHING {
		reference_slot(m)
		return
	}
	fact := m.facts[slot]
	inside := of(fact.kind == .Str ? 's' : 'o')
	inside.maybe, inside.fixed = fact.maybe, fact.fixed
	roll := percent(m)
	if roll < 25 { // what's there is used outside of it too
		it := put(m, .Load, fact.kind, slot)
		retain(m, it)
		put(m, .Store, .Void, slot, it)
		hold(m, value(m, it, inside))
		return
	}
	if roll < 45 && fact.maybe { // or taken from it for good
		null := put(m, .Const, fact.kind)
		it := put(m, .Load, fact.kind, slot)
		put(m, .Store, .Void, slot, null)
		hold(m, value(m, it, inside))
		return
	}
	other := NOTHING
	if roll < 60 do other = pick_with(m, slot, proc(m: ^Maker, id, slot: Value) -> bool {
		f, one := &m.facts[id], &m.facts[slot]
		return f.is == 'R' && id != slot && f.kind == one.kind && f.maybe == one.maybe && f.fixed == one.fixed
	})
	if other != NOTHING {
		a := put(m, .Load, fact.kind, slot)
		b := put(m, .Load, fact.kind, other)
		put(m, .Store, .Void, slot, b)
		put(m, .Store, .Void, other, a)
		return
	}
	now := owned(m, fact.kind, fact.fixed)
	old := put(m, .Load, fact.kind, slot)
	put(m, .Store, .Void, slot, now)
	given_to_someone(m, now)
	release(m, old)
}

// Objects that are made here.

// A new one, all of which is 0 after what it starts with, but for the room that sl_alloc_more is asked for besides. How much there is can be a number that
// nobody sees.
allocated :: proc(m: ^Maker, box: bool) -> Value {
	sure := chance(m, 88)
	more := chance(m, 35)
	size := BOX_AT + 8
	if sure do size = BOX_AT + (box ? 8 : 0) + 8 * int(below(m, box ? 4 : 9))
	room := more && sure ? 8 * int(below(m, u64(BLOCK_SIZE - size) / 8 + 1)) : 0
	asked := number(m, size)
	if !sure {
		by := bounded(m, u64(BLOCK_SIZE - size) / 8)
		asked = value(m, put(m, .Offset, .I64, asked, by, 8), of('i'))
	}
	besides := more ? number(m, room) : NOTHING
	drop := chance(m, 40) ? put(m, .Const, .Obj) : function(m)
	made := more ? call_runtime(m, "sl_alloc_more", .Obj, asked, besides, drop) : call_runtime(m, "sl_alloc", .Obj, asked, drop)
	// What's in the room that it has besides can be anything, but it's the same in every run.
	fact := of('o')
	fact.reach, fact.box = size + room, box
	return value(m, made, fact)
}

// One that was made here and can still be written to, or a new one.
one_made :: proc(m: ^Maker) -> Value {
	had := chance(m, 75) ? pick_made(m) : NOTHING
	if had != NOTHING do return had
	made := allocated(m, chance(m, 25))
	hold(m, made)
	return made
}

// The bytes in one that anything can be written to: all after what it starts with, on one side of the object that's in it.
bytes_of :: proc(m: ^Maker, it: Value) -> Value {
	fact := m.facts[it]
	after := fact.box && fact.reach > BOX_AT + 8 && chance(m, 50)
	from := after ? BOX_AT + 8 : 16
	there := of_bytes((fact.box && !after ? BOX_AT : max(fact.reach, BOX_AT)) - from)
	there.object = it
	if !m.how.today && chance(m, 50) do return value(m, put(m, .At, .Obj, it, 0, from), there)
	by := number(m, from / 8)
	return value(m, put(m, .Offset, .Obj, it, by, 8), there)
}

// Reads or writes one of them, from where the object starts.
in_object :: proc(m: ^Maker, it: Value) {
	fact := m.facts[it]
	width := some_width(m)
	end := fact.box ? BOX_AT : max(fact.reach, BOX_AT)
	at := 16 + (chance(m, 75) ? width * int(below(m, u64((end - 16) / width))) : int(below(m, u64(end - 15 - width))))
	if chance(m, 50) {
		value(m, put(m, .Read, .I64, it, 0, at, width), of('i', opt.mask_of(u8(width))))
		return
	}
	what := low(m, width)
	put(m, .Write, .Void, it, what, at, width)
}

on_made :: proc(m: ^Maker) {
	it := one_made(m)
	roll := percent(m)
	switch {
	case roll < 45: for left := 1 + below(m, 3); left > 0 && !m.ended; left -= 1 do in_object(m, it)
	case roll < 60: look_at_start(m, it)
	case roll < 75: bytes_of(m, it)
	case roll < 90: call_outside_with(m, it)
	case: in_box(m)
	}
}

// What it starts with. A count is only ever asked whether it's one, and where the drop is isn't the same in every run.
@(private = "file")
look_at_start :: proc(m: ^Maker, it: Value) {
	is, other: Value
	drop := false
	switch below(m, 3) {
	case 0:
		is = put(m, .Read, .I64, it, 0, 0, 4)
		other = number(m, 1)
	case 1:
		is = put(m, .Read, .I64, it, 0, 4, 2)
		other = number(m, 0)
	case:
		is = put(m, .Read, .Obj, it, 0, 8, 8)
		other = put(m, .Const, .Obj)
		drop = true
	}
	value(m, put(m, drop || chance(m, 50) ? .Eq : .Ne, .Bool, is, other), of('b'))
}

// Shows it to somebody outside, who can write to it then or later.
@(private = "file")
call_outside_with :: proc(m: ^Maker, it: Value) {
	callee := some_callee(m, 20, proc(c: ^Callee) -> bool {return among('o', c.name.params) && c.name.prefix != .Var})
	if callee == nil {
		in_object(m, it)
		return
	}
	with := make([]Value, len(callee.name.params))
	given_it := false
	for &one, i in with {
		letter := callee.name.params[i]
		here := letter == 'o' && !given_it
		one = here ? it : argument_for(m, letter)
		given_it |= here
	}
	made := call(m, callee, with, taken_as(m, callee))
	if m.fails && can_fail(callee) do guard(m)
	gives := taken(m, made, callee.name.result)
	if gives_reference(callee) do hold(m, gives)
}

// Puts an object in another, or takes one out for as long as it's needed.
in_box :: proc(m: ^Maker) {
	box := pick(m, proc(f: ^Fact) -> bool {return f.is == 'o' && f.box && !f.maybe})
	if box == NOTHING {
		box = allocated(m, true)
		hold(m, box)
	}
	in_place(m, box, BOX_AT)
}

// Where everyone finds an object, as in what a program declares outside of its functions.
where_kept :: proc(m: ^Maker) {
	at := symbol(m, "kept", 0, of('r'))
	in_place(m, at, 8 * int(below(m, KEPT_COUNT)))
}

@(private = "file")
in_place :: proc(m: ^Maker, base: Value, at: int) {
	roll := percent(m)
	if roll < 45 {
		now := chance(m, 12) ? put(m, .Const, .Obj) : owned(m, .Obj)
		old := put(m, .Read, .Obj, base, 0, at, 8)
		put(m, .Write, .Void, base, now, at, 8)
		given_to_someone(m, now)
		release(m, old)
		return
	}
	what := word(m)
	it := put(m, .Read, .Obj, base, 0, at, 8)
	if roll < 65 {
		retain(m, it)
		hold(m, value(m, it, maybe_object()))
		return
	}
	use_field(m, it, chance(m, 75) ? 24 : 16, what, true) // or it's used right here, where nothing can take it away
}

@(private = "file")
maybe_object :: proc() -> Fact {
	fact := of('o')
	fact.maybe = true
	return fact
}

// Reads and writes a word of an object, or does nothing if it's null. It can have another name as well, by which that's done then too.
@(private = "file")
use_field :: proc(m: ^Maker, it: Value, field: int, what: Value, maybe: bool, other := NOTHING) {
	none: Label
	if maybe {
		null := put(m, .Const, .Obj)
		put(m, .When, .Void, put(m, .Eq, .Bool, it, null))
		to(m, &none)
	}
	for left := other != NOTHING ? 1 + below(m, 3) : 1; left > 0 && !m.ended; left -= 1 {
		by_other := other != NOTHING && chance(m, 40)
		by := by_other ? other : it
		at := by_other ? 16 + field % 16 : field // that one's address is the object's
		if chance(m, 50) do put(m, .Write, .Void, by, what, at, 8)
		else do write_word_at(m, by, at)
	}
	bind(m, &none)
}

// Reads a word that's there, and writes it somewhere else, where others can see what it was.
write_word_at :: proc(m: ^Maker, base: Value, at: int) {
	write(m, value(m, put(m, .Read, .I64, base, 0, at, 8), of('i')), 8)
}

// An object that's found by another name too: where everyone looks, in a slot, by a word that's made of its address, or by what a call gives back. What's
// written by the one is read by the other. Where it's found goes by which it is, and what's in here is about the same one. So all of it can come together, on
// whichever ways and in whichever loops that is.
by_two_names :: proc(m: ^Maker) {
	before := m.two_named
	inside := before != NOTHING && in_scope(m, before)
	it := inside ? before : one_made(m)
	m.two_named = it
	field := 16 + 8 * int(it & 1)
	for left := 1 + below(m, inside ? 3 : 6); left > 0 && !m.ended && len(m.code) < m.most; left -= 1 {
		if chance(m, 65) {
			by_another_name(m, it, field)
			continue
		}
		// What's only done some of the times, in more than one step, shows in what's there after it.
		if chance(m, 50) do put(m, .Write, .Void, it, word(m), field, 8)
		only := begin_if(m, boolean(m))
		for few := 1 + below(m, 3); few > 0 && !m.ended && len(m.code) < m.most; few -= 1 do by_another_name(m, it, field)
		end_if(m, &only)
		if !m.ended do write_word_at(m, it, field)
	}
	m.two_named = before
}

@(private = "file")
by_another_name :: proc(m: ^Maker, it: Value, field: int) {
	kept := 8 * int(it % KEPT_COUNT)
	roll := percent(m)
	switch {
	case roll < 12: put(m, .Write, .Void, it, word(m), field, 8)
	case roll < 30:
		is := value(m, put(m, .Read, .I64, it, 0, field, 8), of('i'))
		if chance(m, 60) do write(m, is, 8)
	case roll < 42:
		retain(m, it)
		at := symbol(m, "kept", 0, of('r'))
		old := put(m, .Read, .Obj, at, 0, kept, 8)
		put(m, .Write, .Void, at, it, kept, 8)
		release(m, old)
	case roll < 54:
		what := word(m)
		there := put(m, .Read, .Obj, symbol(m, "kept", 0, of('r')), 0, kept, 8)
		retain(m, there) // as somebody else can take it from there
		hold(m, value(m, there, maybe_object()))
		use_field(m, there, field, what, true, it)
	case roll < 68:
		had := chance(m, 60) ? pick(m, proc(f: ^Fact) -> bool {return f.is == 'R' && f.kind == .Obj && !f.fixed}) : NOTHING
		slot := put_in_slot(m, it, had)
		what := word(m)
		if chance(m, 70) do use_field(m, lent_by(m, slot), field, what, m.facts[slot].maybe, it)
	case roll < 79: by_a_word(m, it, field)
	case roll < 84:
		what := word(m)
		same := call_runtime(m, chance(m, 50) ? "lab_ref_cast" : "lab_ref_get_obj", .Obj, it) // which retain it
		hold(m, value(m, same, of('o')))
		use_field(m, same, field, what, false, it)
	case roll < 90: call_outside(m)
	case roll < 95: branch(m)
	case: loop(m)
	}
}

// Puts it in a slot that there is, or in a new one, on every way there or on one of two.
@(private = "file")
put_in_slot :: proc(m: ^Maker, it, slot: Value) -> Value {
	if slot != NOTHING {
		retain(m, it)
		old := put(m, .Load, .Obj, slot)
		put(m, .Store, .Void, slot, it)
		release(m, old)
		return slot
	}
	made := empty_slot(m)
	other, after: Label
	one_way := chance(m, 60)
	if one_way do go_by_condition(m, &other)
	retain(m, it)
	put(m, .Store, .Void, made, it)
	if one_way {
		jump(m, &after)
		bind(m, &other)
		another := owned(m, .Obj)
		put(m, .Store, .Void, made, another)
		given_to_someone(m, another)
		bind(m, &after)
	}
	hold(m, value(m, made, object_slot()))
	return made
}

// One that's made on one of two ways, and used where they've come together. Only one of them can be gone some of the times.
made_on_one_way :: proc(m: ^Maker) {
	fill :: proc(m: ^Maker, slot: Value) {
		what := word(m)
		it := chance(m, 70) ? allocated(m, false) : owned(m, .Obj)
		at := 16 + 8 * below(m, 2)
		if chance(m, 70) do put(m, .Write, .Void, it, what, at, 8)
		put(m, .Store, .Void, slot, it)
		lose(m, it)
	}
	slot := empty_slot(m)
	so := chance(m, 50) ? put(m, .Const, .Bool, 0, 0, below(m, 2)) : boolean(m)
	other, after: Label
	go_if(m, so, &other)
	fill(m, slot)
	jump(m, &after)
	bind(m, &other)
	fill(m, slot)
	bind(m, &after)
	hold(m, value(m, slot, object_slot()))
	it := lent_by(m, slot)
	write_word_at(m, it, 16)
	write_word_at(m, it, 24)
}

// One of two, as a condition says.
@(private = "file")
either :: proc(m: ^Maker, kind: opt.Lab_Kind, one, another: Value) -> Value {
	slot := empty_slot(m)
	turned := chance(m, 50)
	other, after: Label
	go_by_condition(m, &other)
	put(m, .Store, .Void, slot, turned ? another : one)
	jump(m, &after)
	bind(m, &other)
	put(m, .Store, .Void, slot, turned ? one : another)
	bind(m, &after)
	return put(m, .Load, kind, slot)
}

// By an address that's counted, from another that isn't known to be in it. Its count is looked at there too, before and after there's another.
@(private = "file")
by_a_word :: proc(m: ^Maker, it: Value, field: int) {
	// So many eights before the object, counted from its address or as a word. The passes rely on no address in memory being from before an object, so `as`
	// can't make one of that word. It's used as it is, which only what a pass left does.
	before :: proc(m: ^Maker, first, eights: Value, words: bool) -> Value {
		none := number(m, 0)
		far := put(m, .Offset, .I64, none, eights, words ? 8 : -1)
		if words do return put(m, .Offset, .I64, first, far, -1)
		return put(m, .Offset, .Obj, as(m, .Obj, first), far, 8)
	}
	counted_once :: proc(m: ^Maker, same: Value, at: u64, one: Value) -> Value {
		return value(m, put(m, .Eq, .Bool, put(m, .Read, .I64, same, 0, at, 4), one), of('b'))
	}
	if m.how.today {
		in_object(m, it)
		return
	}
	first := as(m, .I64, it)
	if chance(m, 40) do first = either(m, .I64, first, as(m, .I64, it)) // whichever way this comes, it's the same
	words := m.left && chance(m, 70)
	what := word(m)
	by := bounded(m, 3)
	same := before(m, first, by, words)
	// It's this far on from there, if it's this.
	is := below(m, m.facts[by].most + 1)
	// On another way it can be that by another name. Or it's the object itself, where what's this far on in it is only looked at.
	used := chance(m, 60)
	for chance(m, 30) {
		another := it
		if used || chance(m, 30) do another = before(m, first, number(m, is), words)
		same = either(m, .Obj, same, another)
	}
	not_there: Label
	put(m, .Unless, .Void, put(m, .Eq, .Bool, by, number(m, is)))
	to(m, &not_there)
	if used do use_field(m, same, int(8 * is) + field, what, false, it)
	else {
		one := number(m, 1)
		once := counted_once(m, same, 8 * is, one)
		retain(m, it)
		still := counted_once(m, same, 8 * is, one)
		release(m, it)
		write(m, once, 1)
		write(m, still, 1)
	}
	bind(m, &not_there)
}

// Writes to what somebody else has, by an address that doesn't say so: a word that's counted from an object made here, or what a call gives.
write_elsewhere :: proc(m: ^Maker) {
	computes := m.total != NOTHING
	what := word(m)
	it := computes && m.how.beyond ? room(m, 1 + int(below(m, 3))) : one_made(m)
	if m.how.today || !computes && chance(m, 40) {
		other := argument_for(m, 'o')
		same := call_runtime(m, chance(m, 50) ? "lab_ref_cast" : "lab_ref_get_obj", .Obj, other) // which retain it
		hold(m, value(m, same, of('o')))
		put(m, .Write, .Void, same, what, chance(m, 70) ? 24 : 16, 8)
		return
	}
	there := argument_for(m, chance(m, 50) ? 'p' : 'w')
	from := as(m, .I64, it)
	far := put(m, .Offset, .I64, as(m, .I64, there), from, -1)
	// So many eights and what's left, so that nothing puts the two together again.
	eights := put(m, .Sar, .I64, far, number(m, 3))
	left := put(m, .And, .I64, far, number(m, 7))
	at := put(m, .Offset, .I64, put(m, .Offset, .I64, from, eights, 8), left, 1)
	address := as(m, .Obj, at)
	put(m, .Write, .Void, address, what, 8 * below(m, LENT / 8), 8)
}

// Writes to an object that's in a slot: to itself if nobody else has it, and else to a copy that takes its place there. That's how a value is changed that
// others can have too, and if the count said the wrong thing they would see it.
change :: proc(m: ^Maker) {
	slot := pick_object_slot(m)
	if slot == NOTHING {
		reference_slot(m)
		return
	}
	what := word(m)
	it := lent_by(m, slot)
	before := copied(m.scope[:])
	copies, after: Label
	if chance(m, 50) do put(m, .Unless, .Void, call_runtime(m, "lab_con_unique", .Bool, it))
	else {
		flags := put(m, .Read, .I64, it, 0, 4, 2)
		put(m, .Unless, .Void, put(m, .Eq, .Bool, flags, number(m, 0)))
		to(m, &copies)
		count := put(m, .Read, .I64, it, 0, 0, 4)
		put(m, .Unless, .Void, put(m, .Eq, .Bool, count, number(m, 1)))
	}
	to(m, &copies)
	put(m, .Write, .Void, it, what, 24, 8)
	jump(m, &after)
	bind(m, &copies)
	size := number(m, size_of(Counted))
	none := put(m, .Const, .Obj)
	copy := call_runtime(m, "sl_alloc", .Obj, size, none)
	tag := put(m, .Read, .I64, it, 0, 16, 8)
	put(m, .Write, .Void, copy, tag, 16, 8)
	put(m, .Write, .Void, copy, what, 24, 8)
	old := put(m, .Load, .Obj, slot)
	put(m, .Store, .Void, slot, copy)
	release(m, old)
	set_scope(m, before)
	bind(m, &after)
}

// One that always has an object in it, which can be written to.
@(private = "file")
pick_object_slot :: proc(m: ^Maker) -> Value {
	return pick(m, proc(f: ^Fact) -> bool {return f.is == 'R' && f.kind == .Obj && !f.maybe && !f.fixed})
}

// What the runtime keeps for itself, which an allocation changes. A program reads that too once the usual way through one is in it.
in_pool :: proc(m: ^Maker) {
	MADE, TURN, NUMBER :: int(offset_of(Pool, made)), int(offset_of(Pool, turn)), int(offset_of(Turn, number))
	pool := symbol(m, "run_pool", 0, of('r'))
	switch roll := percent(m); {
	case roll < 30: value(m, put(m, .Read, .I64, pool, 0, MADE, 8), of('i'))
	case roll < 40: put(m, .Write, .Void, pool, word(m), MADE, 8)
	case !m.how.today && chance(m, 20):
		// Its address can have been made by counting, and doesn't say of what it is then.
		first := put(m, .Read, .I64, pool, 0, TURN, 8)
		at := put(m, .Offset, .I64, first, number(m, 1), NUMBER)
		value(m, put(m, .Read, .I64, as(m, .Obj, at), 0, 0, 8), of('i'))
	case: in_turn(m, put(m, .Read, .Obj, pool, 0, TURN, 8))
	}
}

// The same of one of the turns, or of the next.
@(private = "file")
in_turn :: proc(m: ^Maker, turn: Value) {
	NEXT, NUMBER :: int(offset_of(Turn, next)), int(offset_of(Turn, number))
	turn := turn
	if chance(m, 30) do turn = put(m, .Read, .Obj, turn, 0, NEXT, 8)
	else if chance(m, 30) {
		// Or it's one of two.
		slot := empty_slot(m)
		other, after: Label
		go_by_condition(m, &other)
		put(m, .Store, .Void, slot, turn)
		jump(m, &after)
		bind(m, &other)
		put(m, .Store, .Void, slot, put(m, .Read, .Obj, turn, 0, NEXT, 8))
		bind(m, &after)
		turn = put(m, .Load, .Obj, slot)
	}
	switch {
	case chance(m, 40):
		// What's there before an object is made, and after.
		before := put(m, .Read, .I64, turn, 0, NUMBER, 8)
		hold(m, allocated(m, false))
		after := put(m, .Read, .I64, turn, 0, NUMBER, 8)
		write(m, value(m, put(m, .Eq, .Bool, before, after), of('b')), 1)
	case chance(m, 25): put(m, .Write, .Void, turn, word(m), NUMBER, 8)
	case: value(m, put(m, .Read, .I64, turn, 0, NUMBER, 8), of('i'))
	}
}

// What was written somewhere a while ago is read there, or a part of it.
read_back :: proc(m: ^Maker) {
	clear(&m.found)
	for id in max(len(m.code) - 200, 0) ..< len(m.code) {
		ins := &m.code[id]
		if ins.op != .Write || !in_scope(m, ins.a) do continue
		f := &m.facts[ins.a]
		if (f.is == 'd' || f.is == 'o') && !f.maybe do append(&m.found, Value(id))
	}
	if len(m.found) == 0 {
		write_something(m)
		return
	}
	same := m.code[m.found[below(m, u64(len(m.found)))]]
	width, at := u64(same.few[0]), same.value
	if m.facts[same.a].box && at >= BOX_AT && at < BOX_AT + 8 { // another object, which is no number
		write_something(m)
		return
	}
	if width > 1 && chance(m, 35) {
		width /= 2
		at += i64(width * below(m, 2))
	}
	sign := width < 8 && chance(m, 30)
	value(m, put(m, .Read, .I64, same.a, 0, at, int(width), int(sign)), of('i', sign ? max(u64) : opt.mask_of(u8(width))))
}

// Whether a string is another one, or starts or ends with it, once or a few times as a `match` does. In a program the other is a literal most of the time.
@(private = "file")
compare_strings :: proc(m: ^Maker, it: Value) {
	@(static, rodata)
	ASKS := [?]cstring{"sl_string_eq", "sl_string_starts_with", "sl_string_ends_with"}
	other := chance(m, 50) ? literal(m) : argument_for(m, 's')
	for {
		turned := chance(m, 25)
		ask := ASKS[below(m, len(ASKS))]
		is := value(m, call_runtime(m, ask, .Bool, turned ? other : it, turned ? it : other), of('b'))
		if chance(m, 50) {
			at := shared_at(m, int(offset_of(Shared, bools)) + int(below(m, BOOL_COUNT)), of('q'))
			put(m, .Write, .Void, at, is, 0, 1)
		}
		if chance(m, 50) do other = literal(m)
		if !chance(m, 50) do return
	}
}

on_string :: proc(m: ^Maker) {
	it := argument_for(m, 's')
	roll := percent(m)
	switch {
	case roll < 25: value(m, call_runtime(m, "lab_length", .I64, it), of('i', 64))
	case roll < 50: compare_strings(m, it)
	case roll < 60 || !m.fails:
		// As an object that's there, which it is itself. And from that as what it was.
		fact := of('o')
		fact.fixed = true
		retain(m, it)
		some := value(m, call_runtime(m, "lab_ref_some_str", .Obj, it), fact)
		hold(m, some)
		if chance(m, 50) do hold(m, value(m, call_runtime(m, "lab_ref_get_str", .Str, some), of('s')))
	case:
		index := chance(m, 80) ? bounded(m, 7) : word(m)
		text := location(m)
		made := put(m, .Byte_At, .I64)
		m.code[made].callee = &BYTE_AT
		m.code[made].text[0] = text
		m.uses[it] += 1
		m.uses[index] += 1
		m.given[made] = copied({0, it, index})
		to(m, &m.tails[m.held].label)
		m.lowered = true
		value(m, made, of('i', 255))
	}
}

on_object :: proc(m: ^Maker) {
	slot := chance(m, 30) ? pick_object_slot(m) : NOTHING
	it := slot != NOTHING ? lent_by(m, slot) : argument_for(m, 'o')
	roll := percent(m)
	switch {
	case roll < 40:
		at := chance(m, 50) ? 16 : 24
		value(m, put(m, .Read, .I64, it, 0, at, 8, int(chance(m, 50))), of('i'))
	case roll < 65:
		what := chance(m, 70) ? word(m) : bounded(m, 1)
		put(m, .Write, .Void, it, what, chance(m, 80) ? 24 : 16, 8)
	case roll < 80: value(m, call_runtime(m, chance(m, 50) ? "lab_result_is_ok" : "lab_result_is_err", .Bool, it), of('b'))
	case roll < 90: value(m, call_runtime(m, "lab_result_get_i64", .I64, it), of('i'))
	case:
		fact := of('o')
		fact.maybe = chance(m, 50)
		if fact.maybe && chance(m, 50) {
			value(m, call_runtime(m, "lab_ref_none", .Obj), fact)
			return
		}
		if chance(m, 50) {
			hold(m, value(m, call_runtime(m, chance(m, 50) ? "lab_ref_get_obj" : "lab_ref_cast", .Obj, it), fact)) // which retain it
			return
		}
		retain(m, it)
		hold(m, value(m, call_runtime(m, "lab_ref_some_obj", .Obj, it), fact))
	}
}

// Division as a program writes it, which fails by 0.
divide_or_fail :: proc(m: ^Maker) {
	if !m.fails {
		divide_if_it_can_be(m)
		return
	}
	a := word(m)
	b := chance(m, 30) ? number(m, u64(1) << below(m, 9)) : chance(m, 70) ? bounded(m, 7) : word(m)
	rest := chance(m, 50)
	made := call_runtime(m, rest ? "lab_rem" : "lab_div", .I64, a, b, text = location(m))
	guard(m)
	value(m, made, of('i'))
	if rest && chance(m, 50) do compare_rest(m, made)
}
