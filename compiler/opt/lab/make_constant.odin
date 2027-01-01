#+private
package lab

import "core:fmt"
import opt ".."

// What a random function does with data that never changes, which data.odin makes of a name.

// What's known of some of it, by its name and where in it that is.
@(private = "file")
in_constant :: proc(m: ^Maker, name: cstring, at: int) -> Fact {
	which := 0
	for which < len(m.named) && m.named[which].name != name do which += 1
	if which == len(m.named) {
		is, fine := constant(name)
		assert(fine)
		append(&m.named, Named_Constant{name = name, is = is})
	}
	is := &m.named[which]
	fact := of('C')
	fact.data, fact.closure, fact.own = u16(which), is.closure && at == 0, true
	fact.reach, fact.before = int(is.size) - at, at
	return fact
}

// The address of some, of those that the module has already or of more, and of what's wanted.
@(private = "file")
constant_that :: proc(m: ^Maker, fits: proc(is: ^Constant) -> bool) -> Value {
	is_that :: proc(name: cstring, fits: proc(is: ^Constant) -> bool) -> bool {
		is, fine := constant(name)
		return fine && fits(&is)
	}
	had := &m.around.constants
	name: cstring
	if len(had) > 0 && chance(m, 70) do name = had[below(m, u64(len(had)))]
	if name == nil || !is_that(name, fits) {
		// The address of a function that's called by it is in most of these, and nobody would keep one of the module's for any other reason.
		holds: ^Callee
		if chance(m, 70) do holds = some_callee(m, 100, proc(c: ^Callee) -> bool {return is_x(c.name) && needed(string(c.text))})
		for {
			number := below(m, 1 << 20)
			name = holds != nil ? fmt.caprintf("con_%d_%s", number, holds.text) : fmt.caprintf("con_%d", number)
			if is_that(name, fits) do break
		}
		name = opt.arena_text(m.arena, string(name))
		append(had, name)
	}
	return symbol(m, name, 0, in_constant(m, name, 0))
}

some_constant :: proc(m: ^Maker) -> Value {
	had := chance(m, 60) ? pick_a(m, 'C') : NOTHING
	return had != NOTHING ? had : constant_that(m, proc(is: ^Constant) -> bool {return true})
}

closure :: proc(m: ^Maker) -> Value {
	had := chance(m, 60) ? pick(m, proc(f: ^Fact) -> bool {return f.closure}) : NOTHING
	return had != NOTHING ? had : constant_that(m, proc(is: ^Constant) -> bool {return is.closure})
}

counted_constant :: proc(m: ^Maker) -> Value {
	had := NOTHING
	if chance(m, 60) do had = pick_with(m, 0, proc(m: ^Maker, id: Value, _: int) -> bool {
		f := &m.facts[id]
		return f.closure || f.is == 'C' && f.before == 0 && m.named[f.data].object
	})
	return had != NOTHING ? had : constant_that(m, proc(is: ^Constant) -> bool {return is.object})
}

// Where there's so much of it that's no address, or one that's the same in every run.
@(private = "file")
Numbers :: struct {
	from, to: int,
}

@(private = "file")
numbers :: proc(m: ^Maker, fact: Fact, size: int) -> (there: Numbers, is: bool) {
	add :: proc(all: ^[dynamic]Numbers, from, to, size: int) {
		if from < to && size <= to - from do append(all, Numbers{from, to})
	}
	all := make([dynamic]Numbers)
	if fact.data == NOTHING do add(&all, CLOSURE_SIZE - 8, CLOSURE_SIZE, size)
	else {
		data := &m.named[fact.data]
		from := fact.before
		for address in data.addresses[:] {
			at := int(address.at)
			if address.fixed || at < from do continue
			add(&all, from, at, size)
			from = at + 8
		}
		add(&all, from, m.how.beyond ? len(data.bytes) : int(data.size), size)
	}
	if len(all) == 0 do return
	return all[below(m, u64(len(all)))], true
}

// Where `size` bytes of them are.
place_in :: proc(m: ^Maker, constant: Value, size: int) -> (place: Place, is: bool) {
	fact := m.facts[constant]
	there := numbers(m, fact, size) or_return
	at := there.from + int(below(m, u64(there.to - there.from - size + 1)))
	if chance(m, 70) do at = max(there.from, at / size * size)
	return {constant, at - fact.before}, true
}

// The address of some of those numbers, which are read as any other bytes are, but not written to.
numbers_in :: proc(m: ^Maker, constant: Value) -> Value {
	fact := m.facts[constant]
	there, is := numbers(m, fact, 1)
	if !is do return shared_data(m)
	scale := chance(m, 50) ? 8 : 1
	by := number(m, (there.from - fact.before) / scale)
	return value(m, put(m, .Offset, .Obj, constant, by, scale), of_bytes(there.to - there.from, own = true, fixed = true))
}

// An address that's there, of something that can be used as what it is.
@(private = "file")
address_in :: proc(m: ^Maker, constant: Value) {
	fact := m.facts[constant]
	if fact.data == NOTHING {
		function_in(m, constant)
		return
	}
	// They're in order.
	all := m.named[fact.data].addresses[:]
	for len(all) > 0 && int(all[0].at) < fact.before do all = all[1:]
	if len(all) == 0 {
		on_counted_constant(m)
		return
	}
	is := all[below(m, u64(len(all)))]
	there, add := of('x'), int(is.add)
	switch ([^]u8)(is.to)[0] {
	case 't': // tab_shared
		there = of_bytes(DATA_SIZE - add)
		there.before = add
	case 'm': there = add != 0 ? of_bytes(size_of(Counted) - add) : of('o') // one that looks like these, but is written to
	case 'c': there = in_constant(m, is.to, add)
	}
	value(m, address_at(m, constant, int(is.at) - fact.before), there)
}

function_in :: proc(m: ^Maker, closure: Value) -> Value {
	return value(m, address_at(m, closure, 16), of('x'))
}

// The compiler has the addresses of most functions as words.
@(private = "file")
address_at :: proc(m: ^Maker, constant: Value, at: int) -> Value {
	return as(m, .Obj, put(m, .Read, chance(m, 30) ? .I64 : .Obj, constant, 0, at, 8))
}

// Counting one of them does nothing, however it's come by.
@(private = "file")
on_counted_constant :: proc(m: ^Maker) {
	@(static, rodata)
	GIVES_IT := [3]cstring{"lab_ref_get_obj", "lab_ref_cast", "lab_ref_some_obj"}
	it := counted_constant(m)
	fact := m.facts[it]
	switch roll := percent(m); {
	case roll < 25: retain(m, it)
	case roll < 50: release(m, it)
	case:
		if chance(m, 50) do retain(m, it)
		hold(m, value(m, call_runtime(m, GIVES_IT[below(m, 3)], .Obj, it), fact))
	}
}

on_constant :: proc(m: ^Maker) {
	switch roll := percent(m); {
	case roll < 45: address_in(m, some_constant(m))
	case roll < 55: numbers_in(m, some_constant(m))
	case roll < 65: bool_in(m, some_constant(m))
	case: on_counted_constant(m)
	}
}

// A byte of it, if that's 0 or 1.
@(private = "file")
bool_in :: proc(m: ^Maker, constant: Value) {
	place, is := place_in(m, constant, 1)
	fact := m.facts[constant]
	if !is || fact.data == NOTHING do return
	data, at := &m.named[fact.data], u32(fact.before + place.at)
	if address_within(data, at, 1) != nil || data.bytes[at] > 1 do return
	value(m, put(m, .Read, .Bool, constant, 0, place.at, 1), of('b'))
}
