#+private
package lab

import opt ".."

// Where a random function keeps something and finds it: slots, and memory that others see too.

// Slots.

word_slot :: proc(m: ^Maker, up_to := max(u64)) -> Value {
	first := up_to == max(u64) ? word(m) : bounded(m, up_to)
	return value(m, put(m, .Slot, .Slot, first), of('L', up_to))
}

load :: proc(m: ^Maker, slot: Value) -> Value {
	return value(m, put(m, .Load, .I64, slot), of('i', m.facts[slot].most))
}

loaded :: proc(m: ^Maker) -> Value {
	slot := pick_a(m, 'L')
	return slot != NOTHING ? load(m, slot) : read(m)
}

store :: proc(m: ^Maker) {
	slot := pick(m, proc(f: ^Fact) -> bool {return f.is == 'L' && !f.fixed})
	if slot == NOTHING {
		word_slot(m)
		return
	}
	up_to := m.facts[slot].most
	what := up_to == max(u64) ? word(m) : bounded(m, up_to)
	put(m, .Store, .Void, slot, what)
}

// A slot that any word can go in.
slot_for_any :: proc(m: ^Maker) -> Value {
	return pick(m, proc(f: ^Fact) -> bool {return f.is == 'L' && !f.fixed && f.most == max(u64)})
}

// Two of them for each other, as what goes around a loop does.
swap :: proc(m: ^Maker) {
	x := slot_for_any(m)
	y := slot_for_any(m)
	if x == NOTHING || x == y {
		store(m)
		return
	}
	a := load(m, x)
	b := load(m, y)
	put(m, .Store, .Void, x, b)
	put(m, .Store, .Void, y, a)
}

// Memory.

Place :: struct {
	base: Value,
	at:   int,
}

// The address of a symbol of world.odin. With a value of 1 it can be null, and with 2 it's this thread's.
symbol :: proc(m: ^Maker, name: cstring, is: int, fact: Fact) -> Value {
	id := put(m, .Symbol, .Obj, 0, 0, is)
	m.code[id].text[0] = name
	return value(m, id, fact)
}

// Room in the frame, with something in all of it, as nobody may read what was never written.
room :: proc(m: ^Maker, words: int) -> Value {
	id := put(m, .Room, .Obj, 0, 0, 8 * words)
	for i in 0 ..< words do put(m, .Write, .Void, id, word(m), 8 * i, 8)
	return value(m, id, of_bytes(8 * words, own = true))
}

// What the shared memory is called in an instruction. It's this text everywhere, as `smaller` takes two instructions for the same only if their texts are
// in one place.
@(rodata)
SHARED_NAME: cstring = "tab_shared"

shared_data :: proc(m: ^Maker) -> Value {
	return symbol(m, SHARED_NAME, 0, of_bytes(DATA_SIZE))
}

// The address of something else that everyone shares.
shared_at :: proc(m: ^Maker, #any_int at: int, fact: Fact) -> Value {
	base := shared_data(m)
	scale := chance(m, 50) ? 8 : 1
	by := number(m, at / scale)
	return value(m, put(m, .Offset, .Obj, base, by, scale), fact)
}

// An object that was made here and can still be written to.
pick_made :: proc(m: ^Maker) -> Value {
	return pick(m, proc(f: ^Fact) -> bool {return f.is == 'o' && f.reach != 0 && !f.maybe && !f.fixed})
}

@(private = "file")
new_address :: proc(m: ^Maker, write: bool) -> Value {
	if chance(m, 15) do if it := pick_made(m); it != NOTHING do return bytes_of(m, it)
	roll := percent(m)
	if roll < 55 do return shared_data(m)
	if roll < 70 do return symbol(m, "tls_data", 2, of_bytes(THREAD_SIZE))
	if roll < 80 && !write do return numbers_in(m, some_constant(m))
	return room(m, 1 + int(below(m, LENT / 8 + 2)))
}

// Where `size` bytes are.
place :: proc(m: ^Maker, size: int, write: bool, aligned := false) -> Place {
	Wanted :: struct {
		size:           int,
		write, aligned: bool,
	}
	if !write && chance(m, 12) do if found, is := place_in(m, some_constant(m), size); is do return found
	at := NOTHING
	if chance(m, 85) do at = pick_with(m, Wanted{size, write, aligned}, proc(m: ^Maker, id: Value, want: Wanted) -> bool {
		f := &m.facts[id]
		return f.is == 'd' && !f.maybe && f.reach >= want.size && !(want.write && f.fixed) && (!want.aligned || int(f.align) >= want.size)
	})
	if at == NOTHING do at = new_address(m, write)
	if m.facts[at].reach < size do at = shared_data(m)
	if chance(m, 25) && !aligned do at = further(m, at, size)
	// Often the same places, and sometimes ones that others are partly at.
	more := m.facts[at].reach - size
	if aligned || chance(m, 70) do return {at, size * int(below(m, u64(min(4, more / size + 1))))}
	return {at, int(below(m, u64(more + 1)))}
}

// An address that's further on, or back where it's known what's before it, with `size` bytes there at least.
further :: proc(m: ^Maker, base: Value, size: int) -> Value {
	@(static, rodata)
	SCALES := [?]int{1, 2, 4, 8, 8, 8, 16, 24}
	fact := m.facts[base]
	more := fact.reach - size
	scale := SCALES[below(m, len(SCALES))]
	back := fact.before >= scale && chance(m, 50)
	if !back && more < scale do return base
	there := fact
	there.from = NOTHING
	there.align = u8(min(int(fact.align), scale & -scale))
	if back || !m.how.today && chance(m, 20) {
		count := int(below(m, u64((back ? fact.before : more) / scale + 1)))
		by := back ? -count : count
		there.reach -= by * scale
		there.before += by * scale
		if !m.how.today && chance(m, 50) do return value(m, put(m, .At, .Obj, base, 0, by * scale), there)
		times := number(m, u64(by))
		return value(m, put(m, .Offset, .Obj, base, times, scale), there)
	}
	by := chance(m, 25) ? number(m, 1) : bounded(m, u64(min(more / scale, 15)))
	most := int(m.facts[by].most) * scale
	there.reach -= most
	if m.code[by].op == .Const do there.before += most
	return value(m, put(m, .Offset, .Obj, base, by, scale), there)
}

some_width :: proc(m: ^Maker) -> int {
	@(static, rodata)
	WIDTHS := [?]int{1, 1, 1, 2, 4, 4, 8, 8, 8, 8}
	return WIDTHS[below(m, len(WIDTHS))]
}

read :: proc(m: ^Maker) -> Value {
	width := some_width(m)
	from := place(m, width, false)
	sign := width < 8 && chance(m, 30)
	return value(m, put(m, .Read, .I64, from.base, 0, from.at, width, int(sign)), of('i', sign ? max(u64) : opt.mask_of(u8(width))))
}

some_read :: proc(m: ^Maker) {
	read(m)
}

write_something :: proc(m: ^Maker) {
	width := some_width(m)
	what := width == 1 && chance(m, 30) ? boolean(m) : low(m, width)
	write(m, what, width)
}

write :: proc(m: ^Maker, what: Value, width: int) {
	at := place(m, width, true)
	put(m, .Write, .Void, at.base, what, at.at, width)
}

// Operations that nothing else can come between.
atomic :: proc(m: ^Maker) {
	if m.how.today {
		write_something(m)
		return
	}
	width := chance(m, 50) ? 8 : 1 << below(m, 4)
	at := place(m, width, true, true)
	what := low(m, width)
	if_it_was := chance(m, 50) ? read(m) : low(m, width)
	address := at.at != 0 ? put(m, .At, .Obj, at.base, 0, at.at) : at.base
	roll := percent(m)
	made: Value
	if roll < 20 && width == 8 do made = put(m, .Read, .I64, address, 0, 0, 8, 0, 1)
	else if roll < 60 || !m.how.cas do made = put(m, .Swap, .I64, address, what, i64(roll < 40), width)
	else do made = put(m, .Cas, .I64, address, what, 0, width, int(if_it_was))
	value(m, made, of('i', opt.mask_of(u8(width))))
}

// Cells and bools, which are read as what they are.
cell :: proc(m: ^Maker) {
	had := chance(m, 70) ? pick_a(m, 'c') : NOTHING
	at := had != NOTHING ? had : cells(m)
	k := 8 * below(m, u64(m.facts[at].reach))
	if chance(m, 60) do value(m, put(m, .Read, .Obj, at, 0, k, 8), of_letter('u'))
	else do put(m, .Write, .Void, at, argument_for(m, 'u'), k, 8)
}

cells :: proc(m: ^Maker) -> Value {
	from := int(below(m, CELL_COUNT - CELLS_REACH + 1))
	fact := of('c')
	fact.reach = CELL_COUNT - from
	return shared_at(m, int(offset_of(Shared, cells)) + 8 * from, fact)
}

bool_in_memory :: proc(m: ^Maker) {
	at := argument_for(m, 'q')
	k := below(m, BOOL_COUNT)
	// A sign is nothing to a Bool, but the compiler says there's one.
	if chance(m, 60) do value(m, put(m, .Read, .Bool, at, 0, k, 1, int(chance(m, 50))), of('b'))
	else do put(m, .Write, .Void, at, boolean(m), k, 1)
}

// A symbol that needn't be there.
weak :: proc(m: ^Maker) {
	if m.how.today {
		some_read(m)
		return
	}
	fact := of_bytes(size_of(Shared{}.weak), own = true)
	fact.maybe = true
	symbol(m, chance(m, 60) ? "weak_here" : "weak_gone", 1, fact)
}
