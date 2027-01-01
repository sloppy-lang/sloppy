#+private
package lab

import opt ".."

// What can fail in a random function, and what's done then.

@(private = "file", rodata)
UNWOUND := opt.Lab_Sig{name = "lab_unwound", result = .Bool}
@(private = "file", rodata)
PANIC := opt.Lab_Sig{name = "lab_panic", count = 2, params = {0 = .Addr, 1 = .Addr}}

location :: proc(m: ^Maker) -> cstring {
	return with_number(m.arena, "random.slop:", u64(len(m.code)))
}

some_check :: proc(m: ^Maker) -> opt.Lab_Opcode {
	@(static, rodata)
	CHECKS := [?]opt.Lab_Opcode{.Add, .Sub, .Mul}
	return CHECKS[below(m, len(CHECKS))]
}

// A checked operation as a program writes it, which fails if what it makes doesn't fit.
or_panic :: proc(m: ^Maker, op: opt.Lab_Opcode, a, b: Value) -> Value {
	made := put(m, op, .I64, a, b)
	fail := Panic{tail = m.held}
	fail.text = {location(m), op == .Add ? "integer overflow in +" : op == .Sub ? "integer overflow in -" : "integer overflow in *"}
	to(m, &fail.label)
	append(&m.panics, fail)
	m.lowered = true
	return value(m, made, of('i'))
}

checked :: proc(m: ^Maker) {
	// Of any two words more would overflow than not.
	operand :: proc(m: ^Maker, op: opt.Lab_Opcode) -> Value {
		return chance(m, 60) ? bounded(m, op == .Mul ? 1 << 31 : 1 << 62) : word(m)
	}
	op := some_check(m)
	if m.fails && chance(m, 65) {
		a := operand(m, op)
		b := chance(m, 25) ? beside(m, a) : operand(m, op)
		made := or_panic(m, op, a, b)
		if chance(m, 15) do unchecked(m, made)
		return
	}
	// Of 4 bytes, where it can go anywhere.
	sign := chance(m, 60)
	a := some_extended(m, 4, sign)
	b := chance(m, 25) ? extended(m, beside(m, a), 4, sign) : some_extended(m, 4, sign)
	made := put(m, op, .I64, a, b, 0, 4, int(sign))
	over, after: Label
	to(m, &over)
	value(m, made, of('i', sign ? max(u64) : opt.mask_of(4)))
	if chance(m, 15) do unchecked(m, made)
	block(m)
	if chance(m, 50) {
		bind(m, &over)
		return
	}
	if !m.ended do jump(m, &after)
	bind(m, &over)
	block(m)
	bind(m, &after)
}

// Asks whether something failed, and goes to a label if it did.
guard_to :: proc(m: ^Maker, label: ^Label) {
	id := put(m, .Guard, .Void)
	m.code[id].callee = &UNWOUND
	to(m, label)
	m.lowered = true
}

guard :: proc(m: ^Maker) {
	guard_to(m, &m.tails[m.held].label)
}

// What some helpers give is whether they failed, so a When does for a Guard. That's told from other branches by the Unwind it leads to.
guard_by_bool :: proc(m: ^Maker) {
	if m.unwinds_by_return || !m.fails {
		call_outside(m)
		return
	}
	helper := some_callee(m, 0, proc(c: ^Callee) -> bool {return .Tells in c.name.flags})
	with := arguments_for(m, helper)
	put(m, .When, .Void, call(m, helper, with, .Bool))
	to(m, &m.tails[m.held].label)
	m.lowered = true
}

// A call that's made while something is being unwound, as that of a drop or a deferred call is, with what's there. Nobody looks at what it gives. What can end
// the unwinding is only for who goes on as if nothing had failed then.
call_cleaning :: proc(m: ^Maker, catching := false) {
	callee := some_callee_with(m, 90, catching, proc(c: ^Callee, catching: bool) -> bool {
		if c.catches != catching || c.name.prefix == .Var || among('r', c.name.params) do return false
		return !among(c.name.result, "frso") && !opt.two_words(result_kind(c.name.result))
	})
	if callee == nil do return
	params := callee.name.params
	with := make([]Value, len(params))
	for &it, i in with {
		it = params[i] == 'a' ? THE_TEXT : pick_suiting(m, params[i])
		if it == NOTHING do return
	}
	// Only the first two can be texts that the call itself has.
	if among('a', params[min(2, len(params)):]) || len(params) > 1 && params[0] != 'a' && params[1] == 'a' do return
	call(m, callee, with, .Void)
}

// Something fails, and it's said here where a program calls a function for that. Whoever looks next finds it, which can be right here.
fail_here :: proc(m: ^Maker) {
	if !m.fails || m.how.today {
		checked(m)
		return
	}
	only := begin_if(m, boolean(m))
	flag := symbol(m, "sl_unwinding", 2, of('r'))
	put(m, .Write, .Void, flag, number(m, 1), 0, 1)
	if m.left && chance(m, 60) do guard(m)
	end_if(m, &only)
	m.lowered = true
}

// Whether something is being unwound, and it isn't any more from here on.
@(private = "file")
caught :: proc(m: ^Maker) -> Value {
	m.catches = true
	flag := symbol(m, "sl_unwinding", 2, of('r'))
	calm := number(m, 0)
	if chance(m, 60) do return value(m, put(m, .Swap, .I64, flag, calm, 0, 1), of('i', 1))
	was := value(m, put(m, .Read, .I64, flag, 0, 0, 1), of('i', 1))
	put(m, .Write, .Void, flag, calm, 0, 1)
	return was
}

catch_here :: proc(m: ^Maker) {
	if m.how.today {
		some_read(m)
		return
	}
	was := caught(m)
	if chance(m, 60) do write(m, was, 8)
}

// Calls a function, and goes on if it fails, once that's over. The function that's called for it may leave it as it is, and then all that's called after has
// failed as well.
call_and_catch :: proc(m: ^Maker) {
	callee := m.left && m.fails ? some_callee(m, 90, can_fail_alone) : nil
	if callee == nil {
		catch_here(m)
		return
	}
	call_with_any(m, callee, taken_as(m, callee), looks = false)
	failed, after: Label
	guard_to(m, &failed)
	if chance(m, 60) do block(m)
	if !m.ended do jump(m, &after)
	bind(m, &failed)
	if chance(m, 70) do call_cleaning(m, true)
	else do catch_here(m)
	if chance(m, 50) do guard(m) // whether it is over, which who was called for it only may have done
	block(m)
	bind(m, &after)
}

// Writes one of two words that are there, or what's in a slot, while something is being cleaned up.
@(private = "file")
write_cleaning :: proc(m: ^Maker) {
	so := pick_a(m, 'b')
	one := pick_a(m, 'i')
	other := pick_a(m, 'i')
	slot := chance(m, 50) ? slot_for_any(m) : NOTHING
	if one == NOTHING do return
	if slot == NOTHING do slot = value(m, put(m, .Slot, .Slot, one), of('L'))
	if so != NOTHING && chance(m, 80) {
		after: Label
		go_if(m, so, &after)
		put(m, .Store, .Void, slot, other)
		bind(m, &after)
	}
	// To where nothing can fail, as there's no more to go to then.
	there := shared_data(m)
	what := load(m, slot)
	put(m, .Write, .Void, there, what, 8 * below(m, DATA_SIZE / 8), 8)
}

// What's gone to when something fails, after everything else, from the innermost out.
clean_up :: proc(m: ^Maker) {
	m.cleaning = true
	widen(m, 0) // what failed can have done so before that was known
	#reverse for &tail, t in m.tails {
		for &fail in m.panics {
			if fail.tail != t do continue
			if !m.ended do jump(m, &tail.label) // the one before
			bind(m, &fail.label)
			id := put(m, .Panic, .Void)
			m.code[id].callee = &PANIC
			m.code[id].text = fail.text
			m.given[id] = make([]Value, 2)
		}
		if m.ended && len(tail.label.from) == 0 do continue
		bind(m, &tail.label)
		if t == 0 {
			unwind(m)
			return
		}
		if m.left && chance(m, 30) do write_cleaning(m)
		if !m.how.today && chance(m, 12) do call_cleaning(m)
		release(m, tail.what)
		lose(m, tail.what)
		next := tail.parent + 1 == t // so the parent's comes right after this
		for fail in m.panics do if fail.tail == tail.parent do next = false
		if !next do jump(m, &m.tails[tail.parent].label)
	}
}

@(private = "file")
unwind :: proc(m: ^Maker) {
	m.ended = true
	if !m.unwinds_by_return {
		put(m, .Unwind, .Void)
		return
	}
	gives := m.sig.result
	if gives == .Void {
		put(m, .Return, .Void)
		return
	}
	// A word can be anything then, so what the call gave that failed is as good as a 0.
	had := m.name.result == 'i' && gives == .I64 && chance(m, 50) ? pick_a(m, 'i') : NOTHING
	if had != NOTHING {
		put(m, .Return, .Void, had)
		return
	}
	two := opt.two_words(gives)
	zero := put(m, .Const, two || gives == .F64 ? .I64 : gives)
	put(m, two ? .Pair : .Return, .Void, zero, zero)
}
