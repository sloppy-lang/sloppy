package opt

import "core:slice"

// Makes values of what's in the rooms of a function's frame that only its loads and stores know the address of.
//
// The address of such a room goes nowhere but into a load or a store, with a number that keeps it within the room. So nothing else can read or write there, and
// what a load gets is what the last store before it left, on whichever way it was come to. Once no load is left the stores write for nobody.
//
// What's read and written of a room is cut into parts, none of which meets another. One of up to 8 bytes becomes a word, with its bytes at the bottom and
// anything above them. If all of them are always read and written at once, a store makes the word what it stores, and a load takes the low bytes. If not,
// a store puts its bytes among those that are there, and a load takes them out from between. A larger part, as two stores of 8 make that meet halfway,
// stays in the room.

// A load or a store of a room.
@(private = "file")
Access :: struct {
	room:  u32,
	at:    i64,
	id:    Id,
	width: u8,
}

// The bytes of a room from `low` up to `high`.
@(private = "file")
Part :: struct {
	low, high: i64,
	address:   bool, // somebody loads an address from there
}

// What a part is at the end of a block, and the next one that's known of there.
@(private = "file")
End :: struct {
	part: u32,
	is:   Id,
	next: u32,
}

@(private = "file")
Rooms :: struct {
	using meeting: Meeting,
	block:         Block_Id, // the one that's gone over
	line:          [dynamic]Id, // and its code
	number:        []u32, // of a Room: which it is. Once the parts are known, of a load or a store: which part. Else NO_PLACE
	rooms:         [dynamic]Id,
	stays:         []bool, // of a room: whether anything in it has to be in memory
	accesses:      [dynamic]Access,
	parts:         [dynamic]Part,
	last:          []u32, // of a block: the first of its `ends`, or NO_PLACE
	ends:          [dynamic]End,
	here:          []u32, // of a part: which of `ends` says what it is in the block that's gone over
	asked_in:      []Block_Id, // of a part: the last block where one does
}

// Makes values of what's in the rooms that only loads and stores know the address of. Says whether there was any. `tidy` has gone over the function.
empty_rooms :: proc(f: ^Function) -> (any: bool, problem: Problem) {
	r := Rooms{meeting = {f = f, at_end = part_at_end, nothing = nothing_stored, kind = kind_of_part}}
	find_accesses(&r)
	if len(r.accesses) == 0 || !cut(&r) do return false, nil
	find_ways(&r)
	r.line = make([dynamic]Id)
	for b in f.order.items do go_over(&r, b) or_return
	settle(&r) or_return
	return true, nil
}

@(private = "file")
find_accesses :: proc(r: ^Rooms) {
	give_away :: proc(r: ^Rooms, id: Id) {
		if r.number[id] != NO_PLACE do r.stays[r.number[id]] = true
	}
	f := r.f
	r.number = scratch(u32, len(f.insts.items), NO_PLACE)
	r.rooms, r.accesses = make([dynamic]Id), make([dynamic]Access)
	for &inst, id in f.insts.items do if inst.op == .Room {
		r.number[id] = u32(len(r.rooms))
		append(&r.rooms, Id(id))
	}
	r.stays = make([]bool, len(r.rooms))
	for b in f.order.items {
		block := get_block(f, b)
		for id in block.code.items {
			inst := get(f, id)
			if (inst.op != .Load && inst.op != .Store) || .Atomic in inst.flags {
				for ids in takes(f, inst) do for taken in ids do if taken != NONE do give_away(r, taken)
				continue
			}
			if inst.op == .Store do give_away(r, inst.b)
			room := r.number[inst.a]
			if room == NO_PLACE do continue
			if inst.imm >= 0 && inst.imm <= get(f, inst.a).imm - i64(inst.width) do append(&r.accesses, Access{room, inst.imm, id, inst.width})
			else do r.stays[room] = true
		}
		for edge in block.out[:out_count(f, b)] do for id in edge.args do give_away(r, id)
	}
}

// Finds the parts, and says for each load and store which it's of. False if there are none that can be a word.
@(private = "file")
cut :: proc(r: ^Rooms) -> bool {
	f, accesses := r.f, r.accesses[:]
	slice.sort_by(accesses, proc(a, b: Access) -> bool {
		return a.room != b.room ? a.room < b.room : a.at != b.at ? a.at < b.at : a.id < b.id
	})
	slice.fill(r.number, NO_PLACE)
	r.parts = make([dynamic]Part)
	for from, to := 0, 0; from < len(accesses); from = to {
		first := accesses[from]
		part := Part{first.at, first.at + i64(first.width), false}
		for to = from; to < len(accesses) && accesses[to].room == first.room && accesses[to].at < part.high; to += 1 {
			part.high = max(part.high, accesses[to].at + i64(accesses[to].width))
			part.address ||= get(f, accesses[to].id).kind == .Address
		}
		if r.stays[first.room] do continue
		if part.high - part.low > 8 {
			r.stays[first.room] = true // this does, and what comes after it
			continue
		}
		for access in accesses[from:to] do r.number[access.id] = u32(len(r.parts))
		append(&r.parts, part)
	}
	for id, i in r.rooms do if !r.stays[i] do get(f, id).op = .Nothing // nobody asks for its address any more
	r.last = scratch(u32, len(f.blocks.items), NO_PLACE)
	r.ends = make([dynamic]End)
	r.here = scratch(u32, len(r.parts), NO_PLACE)
	r.asked_in = scratch(Block_Id, len(r.parts), NOWHERE)
	return len(r.parts) > 0
}

@(private = "file")
go_over :: proc(r: ^Rooms, b: Block_Id) -> Problem {
	f, code := r.f, &get_block(r.f, b).code
	from := 0
	for from < len(code.items) && r.number[code.items[from]] == NO_PLACE do from += 1
	if from == len(code.items) do return nil
	r.block = b
	clear(&r.line)
	append(&r.line, ..code.items[:from])
	for id in code.items[from:] {
		part := r.number[id]
		if part == NO_PLACE {
			append(&r.line, id)
			continue
		}
		inst := get(f, id)^
		if inst.op == .Load {
			is := loaded(r, inst, part) or_return
			replace(f, id, is)
		} else {
			is := stored(r, inst, part) or_return
			now(r, part, is) or_return
			get(f, id).op = .Nothing
		}
	}
	code.items = code.items[:0]
	reserve_list(f.arena, code, len(r.line))
	for id in r.line do push(f.arena, code, id)
	return nil
}

// What a part is where it's at. If it's told what, it's that from here on.
@(private = "file")
now :: proc(r: ^Rooms, part: u32, told := NONE) -> (is: Id, problem: Problem) {
	is = told
	if r.asked_in[part] == r.block {
		end := &r.ends[r.here[part]]
		if is != NONE do end.is = is
		return end.is, nil
	}
	if is == NONE do is = at_start(r, part, r.block) or_return
	r.asked_in[part], r.here[part] = r.block, u32(len(r.ends))
	append(&r.ends, End{part, is, r.last[r.block]})
	r.last[r.block] = r.here[part]
	return is, nil
}

@(private = "file")
stored :: proc(r: ^Rooms, store: Inst, which: u32) -> (is: Id, problem: Problem) {
	f, part := r.f, r.parts[which]
	is = resolve(f, store.b)
	if get(f, is).kind == .Bool do is = make_word(r, {op = .Extend, a = is, width = 1})
	if store.imm == part.low && store.imm + i64(store.width) == part.high do return is, nil
	// Only some of its bytes: the others stay as they were.
	up := uint(store.imm - part.low) * 8
	bytes := constant(f, i64(~(mask_of(store.width) << up)))
	was := now(r, which) or_return
	others := make_word(r, {op = .And, a = was, b = bytes})
	by := constant(f, i64(up))
	low := make_word(r, {op = .Extend, a = is, width = store.width})
	shifted := make_word(r, {op = .Shl, a = low, b = by})
	return make_word(r, {op = .Or, a = others, b = shifted}), nil
}

@(private = "file")
loaded :: proc(r: ^Rooms, load: Inst, which: u32) -> (is: Id, problem: Problem) {
	up := (load.imm - r.parts[which].low) * 8
	is = now(r, which) or_return
	if up != 0 do is = make_word(r, {op = .Shr, a = is, b = constant(r.f, up)})
	if load.width != 8 do is = make_word(r, {op = .Extend, a = is, width = load.width, flags = load.flags & {.Signed}})
	return is, nil
}

// A word that's made here, or what it comes out as.
@(private = "file")
make_word :: proc(r: ^Rooms, inst: Inst) -> Id {
	inst := inst
	inst.kind, inst.block = .Word, r.block
	if is := fold(r.f, &inst); is != NONE do return is
	id := make_inst(r.f, inst)
	append(&r.line, id)
	return id
}

@(private = "file")
part_at_end :: proc(m: ^Meeting, part: ^u32, way: Pred) -> Id {
	r := (^Rooms)(m)
	for i := r.last[way.from]; i != NO_PLACE; i = r.ends[i].next do if r.ends[i].part == part^ do return r.ends[i].is
	return NONE
}

// Which is as good as any, as nobody may read what was never written.
@(private = "file")
nothing_stored :: proc(m: ^Meeting, _: u32) -> (Id, Problem) {
	return constant(m.f, 0), nil
}

@(private = "file")
kind_of_part :: proc(m: ^Meeting, part: u32) -> Kind {
	return (^Rooms)(m).parts[part].address ? .Address : .Word
}
