#+private
package lab

import opt ".."

// Where a random function goes: branches, loops, and out of them.

// Goes to a label by a condition, or by one of a few, as the parts of an `and` do.
go_by_condition :: proc(m: ^Maker, other: ^Label) {
	for {
		go_if(m, boolean(m), other)
		if !chance(m, 20) do return
	}
}

// Goes to a label if that's true or, as often, if it isn't.
go_if :: proc(m: ^Maker, on: Value, other: ^Label) {
	put(m, chance(m, 50) ? .When : .Unless, .Void, on)
	to(m, other)
}

branch :: proc(m: ^Maker) {
	other, after: Label
	go_by_condition(m, &other)
	if chance(m, 5) { // both ways out of it go to one place
		bind(m, &other)
		return
	}
	block(m)
	if chance(m, 45) { // with nothing else to do
		bind(m, &other)
		return
	}
	if !m.ended do jump(m, &after)
	bind(m, &other)
	block(m)
	bind(m, &after)
}

// An `if` on what a call gives, or on its low bytes, which has been left in a slot before that. So the branch brings along what it goes by.
left_and_looked_at :: proc(m: ^Maker) {
	slot := word_slot(m)
	it := called(m)
	if chance(m, 50) do it = extended(m, it, 1 << below(m, 3), false)
	put(m, .Store, .Void, slot, it)
	none := number(m, 0)
	so := value(m, put(m, chance(m, 50) ? .Eq : .Ne, .Bool, it, none), of('b'))
	other: Label
	go_if(m, so, &other)
	was := begin_within(m)
	if chance(m, 50) do block(m)
	if !m.ended && chance(m, 70) do put(m, .Store, .Void, slot, word(m))
	end_within(m, was)
	bind(m, &other)
	load(m, slot)
}

// An `if` that gives something: each way leaves its own in a slot, or one of them leaves what was there, and it's taken out after. A pass that takes out a
// block with nothing but a store leaves a branch whose two ways go to one place and bring something else. Of some all that they bring is which way it was, as
// the parts of an `and` do.
choose :: proc(m: ^Maker) {
	leave_in :: proc(m: ^Maker, slot: Value, which: bool, so: u64) {
		was := begin_within(m)
		if chance(m, which ? 10 : 30) do block(m)
		if !m.ended do put(m, .Store, .Void, slot, which ? number(m, so) : word(m))
		end_within(m, was)
	}
	which := chance(m, 20)
	slot := word_slot(m, which ? 1 : max(u64))
	so := below(m, 2)
	if which do put(m, .Store, .Void, slot, number(m, 1 - so))
	other, after: Label
	go_by_condition(m, &other)
	leave_in(m, slot, which, so)
	if chance(m, 30) do bind(m, &other)
	else {
		if !m.ended do jump(m, &after)
		bind(m, &other)
		leave_in(m, slot, which, 1 - so)
		bind(m, &after)
	}
	if !m.ended do load(m, slot)
	if chance(m, 70) do forget(m, slot)
}

block :: proc(m: ^Maker) {
	was := begin_within(m)
	some_statements(m, 1 + below(m, 5))
	end_within(m, was)
}

@(private = "file")
some_statements :: proc(m: ^Maker, count: u64) {
	for left := count; left > 0 && !m.ended && len(m.code) < m.most; left -= 1 do statement(m)
}

// What's made from `begin_within` to `end_within` is a block of its own: what it holds is released at its end, and what it found out isn't known after.
Within :: struct {
	holds, known_before: int,
}

begin_within :: proc(m: ^Maker) -> Within {
	m.nested += 1
	return {m.held, len(m.narrowed)}
}

end_within :: proc(m: ^Maker, was: Within) {
	for !m.ended && chance(m, 60) && spend(m) {}
	if !m.ended do release_to(m, was.holds)
	m.held = was.holds
	widen(m, was.known_before)
	m.nested -= 1
}

// What's made from `begin_if` to `end_if`, and some more, is done only if that's true. Then it goes on.
If :: struct {
	not_so: Label,
	within: Within,
}

begin_if :: proc(m: ^Maker, so: Value) -> If {
	made: If
	put(m, .Unless, .Void, so)
	to(m, &made.not_so)
	made.within = begin_within(m)
	return made
}

end_if :: proc(m: ^Maker, made: ^If) {
	some_statements(m, below(m, 3))
	end_within(m, made.within)
	bind(m, &made.not_so)
}

// What was known to be there isn't any more, from the last on, until so many are left.
widen :: proc(m: ^Maker, left: int) {
	for len(m.narrowed) > left {
		one := pop(&m.narrowed)
		m.facts[one.id] = one.after
	}
}

// Something that may be null, which is looked at first.
unless_null :: proc(m: ^Maker) {
	it := pick(m, proc(f: ^Fact) -> bool {return f.maybe && f.is != 'R'})
	if it == NOTHING {
		cell(m)
		return
	}
	before := m.facts[it]
	asks := m.code[it].kind != .Obj || chance(m, 30)
	so := asks ? call_runtime(m, "lab_ref_present", .Bool, it) : put(m, .Eq, .Bool, it, put(m, .Const, .Obj))
	if_there, if_null: opt.Lab_Opcode = .Unless, .When
	if asks do if_there, if_null = .When, .Unless
	other, after: Label
	if chance(m, 25) {
		// Something more where it's null, which it can still be after that.
		put(m, if_there, .Void, so)
		to(m, &other)
		block(m)
		bind(m, &other)
		if !suits('u', &before) do return
		callee := some_callee(m, 100, proc(c: ^Callee) -> bool {return !is_outside(c) && among('u', c.name.params)})
		if callee != nil do call_and_hold(m, callee, it)
		return
	}
	if chance(m, 50) {
		// The rest of the block is for one that's there.
		put(m, if_there, .Void, so)
		to(m, &other)
		escape(m)
		bind(m, &other)
		m.facts[it].maybe = false
		append(&m.narrowed, Narrowed{it, before})
		return
	}
	put(m, if_null, .Void, so)
	to(m, &other)
	m.facts[it].maybe = false
	block(m)
	m.facts[it] = before
	if chance(m, 60) {
		bind(m, &other)
		return
	}
	if !m.ended do jump(m, &after)
	bind(m, &other)
	block(m)
	bind(m, &after)
}

// Leaves something of a value that nothing was done with. False if there's none.
@(private = "file")
spend :: proc(m: ^Maker) -> bool {
	what := pick_with(m, 0, proc(m: ^Maker, id: Value, _: int) -> bool {return m.uses[id] == 0 && (m.facts[id].is == 'i' || m.facts[id].is == 'b')})
	if what == NOTHING do return false
	is_bool := m.facts[what].is == 'b'
	switch {
	case m.total != NOTHING: add_up(m, is_bool ? word_of(m, what) : what)
	case is_bool: write(m, what, 1)
	case:
		slot := slot_for_any(m)
		if slot != NOTHING && chance(m, 60) do put(m, .Store, .Void, slot, what)
		else do write(m, what, 8)
	}
	return true
}

// As many turns as a number that's in a slot says, which nothing else stores to.
@(private = "file")
Turns :: struct {
	counter, count: Value,
	down:           bool,
}

loop :: proc(m: ^Maker) {
	test :: proc(m: ^Maker, turns: Turns, here: ^Loop) {
		at := load(m, turns.counter)
		by := turns.down ? number(m, 0) : turns.count
		more := value(m, put(m, turns.down ? .Ne : .Lt, .Bool, at, by), of('b'))
		put(m, .Unless, .Void, more)
		to(m, &here.out)
	}
	step :: proc(m: ^Maker, turns: Turns) {
		at := load(m, turns.counter)
		by := number(m, 1)
		// It's 0 already where the test comes last, and stays that.
		put(m, .Store, .Void, turns.counter, stepped(m, at, by, turns.down, 60))
	}
	if m.loops >= 3 || m.turns > 60 {
		store(m)
		return
	}
	down := chance(m, 30)
	late := chance(m, 30)
	count := bounded(m, 5)
	up_to := m.facts[count].most
	first := down ? count : number(m, 0)
	turns := Turns{value(m, put(m, .Slot, .Slot, first), of_own_slot(up_to + 1)), count, down}
	if chance(m, 20) do branch(m) // so more than one way leads to the loop
	if m.ended do return
	// And now and then another that has a number added each time round, which can be so large that it wraps.
	tally := chance(m, 25) ? value(m, put(m, .Slot, .Slot, number(m, below(m, 9))), of_own_slot()) : NOTHING
	head := put(m, .Loop, .Void)
	before := m.turns
	m.turns *= up_to + 1
	here := Loop{held = m.held}
	append(&m.around_here, &here)
	m.loops += 1
	early := chance(m, 40)
	if !late do test(m, turns, &here)
	if early && !late do step(m, turns)
	if tally != NOTHING do add_to(m, tally)
	block(m)
	bind(m, &here.next)
	if !m.ended {
		if late do test(m, turns, &here)
		if !early || late do step(m, turns)
		end := put(m, .Jump, .Void)
		m.code[end].target = head
		m.ended = true
	}
	m.loops -= 1
	pop(&m.around_here)
	m.turns = before
	bind(m, &here.out)
}

// So much more or less. This often in 100 it's checked, where that can be.
@(private = "file")
stepped :: proc(m: ^Maker, was, by: Value, down: bool, often: u64) -> Value {
	if m.fails && chance(m, often) do return or_panic(m, down ? .Sub : .Add, was, by)
	return value(m, put(m, .Offset, .I64, was, by, down ? -1 : 1), of('i'))
}

@(private = "file")
add_to :: proc(m: ^Maker, tally: Value) {
	compares :: proc(m: ^Maker, was: Value) -> Value {
		return compared(m, was, number(m, chance(m, 50) ? 0 : chance(m, 60) ? below(m, 9) : u64(1) << (58 + below(m, 5))))
	}
	adds :: proc(m: ^Maker, tally, was: Value) {
		by := number(m, chance(m, 40) ? 1 + below(m, 9) : u64(1) << (58 + below(m, 6)))
		down := chance(m, 30)
		if m.fails && chance(m, 15) do or_panic(m, down ? .Sub : .Add, was, number(m, 1 + below(m, 9))) // which says nothing of a larger one
		put(m, .Store, .Void, tally, stepped(m, was, by, down, 20))
	}
	was := load(m, tally)
	if chance(m, 60) do write(m, compares(m, was), 1)
	if chance(m, 60) {
		adds(m, tally, was)
		return
	}
	// Which way it is can say that it won't wrap.
	other: Label
	go_if(m, compares(m, was), &other)
	within := begin_within(m)
	adds(m, tally, was)
	end_within(m, within)
	bind(m, &other)
}

// Out of a loop, on to its next turn, or out of the function.
leave_early :: proc(m: ^Maker) {
	if m.nested == 0 {
		store(m)
		return
	}
	if count := len(m.around_here); count > 0 && m.held == m.around_here[count - 1].held && chance(m, 40) {
		// Straight from a branch, where there's nothing to release first.
		on := boolean(m)
		put(m, chance(m, 50) ? .When : .Unless, .Void, on)
		innermost := m.around_here[count - 1]
		to(m, chance(m, 60) ? &innermost.out : &innermost.next)
		return
	}
	if chance(m, 95) {
		escape(m)
		return
	}
	stop(m)
}

// Ends the program, which a writer needn't know. So something comes after it, as in what the compiler makes.
stop :: proc(m: ^Maker) {
	if chance(m, 50) {
		put(m, .Trap, .Void)
		return
	}
	at := put(m, .Text, .I64)
	why := put(m, .Text, .I64)
	m.code[at].text[0] = location(m)
	m.code[why].text[0] = "it was told to"
	call_runtime(m, "sl_panic", .Void, at, why)
}

@(private = "file")
escape :: proc(m: ^Maker) {
	count := len(m.around_here)
	if count == 0 || chance(m, 25) {
		leave(m)
		return
	}
	back := chance(m, 20) ? int(below(m, u64(count))) : 0
	out_of := m.around_here[count - 1 - back]
	release_to(m, out_of.held)
	jump(m, chance(m, 60) ? &out_of.out : &out_of.next)
}
