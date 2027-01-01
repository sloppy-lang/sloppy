package opt

import "core:slice"

// What's in memory where `simplify` is at.
//
// A store says what's in some bytes from there on, and a load what has been in them. Both are kept as a cell. Whatever can write is an event, and what a
// cell says holds for as long as no event since then can have changed those bytes.
//
// That's asked further down than the cell was made, so the first place is above the second, and every way to the second goes through it. Take the last
// time that it did. Each block that's gone through from there on is under the first place too: if one could be come to without it, then so could the
// second place. So nothing that's above the first place was made again since, and a value of there is the same word in both. And all that can have been
// written since is in the blocks above the second place, down from the first, and in those that lie on a way from one of these to the next that doesn't
// come back to the one it left. `between` finds the latter backward, from each block to the one right above it. Where a loop starts these are the loop's
// own, and they haven't been gone over yet. So what's asked of them holds for any instruction that can come of one: a store stays at its address.
//
// An address is made of a value and a number, its base, and is one in what its root is an address of. The root is found by going back over the sums that
// make an Address, as ir.odin says that each is of the same thing as its a. Two addresses with the same base meet if their bytes do. Any others can,
// unless:
//
// - Both are of something with a name, or of a room, and these aren't the same.
// - One is of a new object, and the other's root was there before that was made. It's `turn_of` that says so: both are above the place that's asked about, or
//   between it and the first one. Of two values on the way to one place, the one that was come to first is above the other. One that hasn't been come to is in a
//   loop's blocks, and is made after whatever is known now.
// - One is of a room or a new object that's private: nobody has been given its address. All that has it then is a sum that makes an Address, and so has the same
//   root, or a comparison. Whatever else is made of an address is an event too, that keeps it: storing it, a call that's given it, a parameter, or a sum that makes
//   a Word. For a new object only those count that come after it was made, as the one that was made there before is another. A value can turn out to be such an
//   address while blocks are gone over, and is that from then on for all that takes it. In a loop's blocks that weren't gone over nobody knows yet, but the first
//   that makes something else of the address is told from what it takes, and keeps it for the others.
//
// Where only one way is left to a block a parameter is what that gives it, and that can be a new object of a block that isn't above by the shape that the
// walk goes by. So what's known of one by when it was made is forgotten once all that's under its block has been gone over.

@(private = "file")
MOST_EVENTS :: 64 // as many are looked at for one question. What's from before them isn't known any more
@(private = "file")
MOST_BETWEEN :: 32 // as many blocks can lie between one and the one right above it
@(private = "file")
MOST_PENDING :: 16 // stores in one block, and retains
@(private = "file")
MOST_SOURCES :: 64 // values that an address can come from
@(private = "file")
MOST_CHOICES :: 8 // values looked at for one that's one of several. In large programs 32 find nothing more

// An address: what it's made of and a number, and what it's an address in.
@(private = "file")
Place :: struct {
	base: Id,
	at:   i64,
	root: Id,
}

// What's in some bytes of memory, once so many events have been: the low ones of a value.
@(private = "file")
Cell :: struct {
	base:   Id,
	events: u32,
	at:     i64,
	value:  Id,
	width:  u8,
	slot:   u32, // of `table`
	before: u32, // the cell that was there before this one, or NO_PLACE
}

@(private = "file")
Pending :: struct {
	id:    Id,
	place: Place,
	width: u8,
}

@(private = "file")
Retained :: struct {
	id, object: Id,
}

@(private = "file")
Kept :: struct {
	id:     Id,
	before: u32,
	made:   bool,
}

@(private = "file")
Raised :: struct {
	events: u32,
	so:     bool,
}

// Of a value.
@(private = "file")
Of :: struct {
	turn:    u32, // the how manieth it was that was come to, or NO_PLACE if it hasn't been
	kept:    u32, // of a room or a new object: the first event that somebody else can have its address at, or NO_PLACE
	born:    u32, // of a new object: how many events there had been, or NO_PLACE if it wasn't made in a block that's above where it's at
	asked:   u32, // the last question that looked at it
	runtime: enum u8 {Unasked, No, Yes}, // whether it can be the address of something that the runtime has for itself
}

// What a block does: which of `does` that is, and whether one of them is a call that can do anything.
@(private = "file")
Run :: struct {
	first, last: u32,
	heavy:       bool,
}

@(private = "file")
Found :: struct {
	block: Block_Id,
	run:   Run,
}

@(private = "file")
Bounds :: struct {
	// How many events there were after the last that nothing is known of, that writes to all that can be got at, and that can start or end unwinding.
	floor, writes, unwinds: u32,
	below:                  u32, // how many cells there were at the first of these
	hidden:                 u32, // how many rooms and new objects are private
	made:                   u32, // how many events there were when the last new object was made and 1, or 0
}

// How much was known when a block was opened.
@(private = "file")
Scope :: struct {
	events, cells, kept, raised: u32,
	bounds:                      Bounds,
}

// Says what's in memory where a pass is at, while that goes over the blocks, each after the one that's right above it. It's told of all that's done in
// each, in order, and of a block's end once all that's under that one has been.
Memory :: struct {
	f:            ^Function,
	shape:        ^Shape,
	goes:         []u8, // of a block: a bit for each of its edges that can be gone along. It's known once the block has been gone over
	using bounds: Bounds,
	of:           []Of,
	runs:         []Run, // of a block that has been gone over. `first` is NO_PLACE if nobody has asked yet
	does:         [dynamic]Id, // all that writes to memory, or can let somebody have an address
	events:       [dynamic]Id, // those that write, on the way to where it's at
	cells:        [dynamic]Cell,
	table:        []u32, // the last of `cells` in each slot, or NO_PLACE. As long as a power of two
	kept:         [dynamic]Kept, // what Of.kept had, and whether the object was made then
	raised:       [dynamic]Raised,
	scopes:       []Scope, // of a block
	pending:      [dynamic]Pending, // the stores of this block that nothing has read
	retained:     [dynamic]Retained, // the retains of this block since which nobody has looked at that count, nor let go of anything
	seen:         []Block_Id, // of a block: the last one that was entered with it on the way
	found:        [dynamic]Found, // the blocks between
	left:         [dynamic]Id, // values to look at
	clock:        u32,
	questions:    u32,
}

// Whether it's a sum that makes an Address, which is one of the same thing as its a.
is_address_sum :: proc(inst: ^Inst) -> bool {
	return inst.kind == .Address && (inst.op == .Add || inst.op == .Sub)
}

// Whether a Pure instruction makes something of an address that doesn't show any more of what.
@(private = "file")
hides_address :: proc(f: ^Function, inst: ^Inst) -> bool {
	is_address :: proc(f: ^Function, id: Id) -> bool {return id != NONE && get(f, resolve(f, id)).kind == .Address}
	if inst.kind == .Bool do return false // which isn't one
	return (is_address(f, inst.a) && !is_address_sum(inst)) || is_address(f, inst.b) || is_address(f, inst.c)
}

// Whether nothing of what's known holds after a call, but for what's in a room or a new object that's private.
@(private = "file")
is_heavy :: proc(call: ^Call) -> bool {
	return .Writes_Memory in call.effects && .Unwinds in call.effects
}

// What a parameter is given, on each way to its block:
//
//	it := given(f, shape, param)
//	for id in next_given(&it) do ...
@(private = "file")
Given :: struct {
	f:     ^Function,
	ways:  []Pred,
	which: int, // of the block's parameters
}

@(private = "file")
given :: proc(f: ^Function, shape: ^Shape, param: Id) -> Given {
	b, which := get(f, param).block, 0
	for get_block(f, b).params.items[which] != param do which += 1
	return {f, preds_of(shape, b), which}
}

@(private = "file")
next_given :: proc(it: ^Given) -> (id: Id, more: bool) {
	if len(it.ways) == 0 do return
	way := it.ways[0]
	it.ways = it.ways[1:]
	return get_block(it.f, way.from).out[way.edge].args[it.which], true
}

// Whether an address can be from before an object, as far as can be told by itself: a word can, and so can what's made of others, as a sum is of what isn't
// known. One that was loaded or given is of something: the compiler keeps none that's from before an object.
@(private = "file")
can_be_before :: proc(inst: ^Inst) -> bool {
	return inst.kind != .Address || !(has(inst.op, {.Floating, .Reads}) || is_one_of_several(inst))
}

// Whether any of those can that this one is one of. Where there are too many to look at one can, as far as anybody knows.
@(private = "file")
any_can_be_before :: proc(f: ^Function, shape: ^Shape, several: Id) -> bool {
	Choices :: struct {
		ids:   [MOST_CHOICES]Id,
		count: int,
	}
	// Whether this one can. If it can't, what it's one of is looked at too, once.
	look :: proc(f: ^Function, all: ^Choices, id: Id) -> bool {
		is := resolve(f, id)
		if slice.contains(all.ids[:all.count], is) do return false
		if can_be_before(get(f, is)) || all.count == MOST_CHOICES do return true
		all.ids[all.count] = is
		all.count += 1
		return false
	}
	all: Choices
	all.ids[0], all.count = several, 1
	for next := 0; next < all.count; next += 1 {
		inst := get(f, all.ids[next])
		#partial switch inst.op {
		case .Select: if look(f, &all, inst.b) || look(f, &all, inst.c) do return true
		case .Phi:
			it := given(f, shape, all.ids[next])
			for id in next_given(&it) do if look(f, &all, id) do return true
		}
	}
	return false
}

// Whether an address, some value and a number, can be that of a count: it's what an object starts with. So it isn't one if it's further on than that from an
// address that isn't from before an object.
@(private = "file")
can_be_count :: proc(f: ^Function, shape: ^Shape, base: Id, at: i64) -> bool {
	if at < OBJECT_COUNT + 4 || can_be_before(get(f, base)) do return true
	return is_one_of_several(get(f, base)) && any_can_be_before(f, shape, base)
}

// Whether something can have to do with how often an object is counted: look at a count, let go of an object, or let another task or thread do so. For two
// changes of a count to become one, or none, nothing that does may be between them. Only of a load or a store by an address that's one of several does it
// ask for the function's shape.
//
// - A load that can be of a count looks at it, and a store there changes it. Whether an object is only held once decides whether it's changed in place, and a
//   change that should have been made to a copy shows in what the others hold.
// - A call that reads memory can look at one too. One that writes to memory, or counts, can let go of an object, by its name, by another, or by what holds it. One
//   that unwinds lets go of what it holds on its way out, and while one waits, other tasks run, and the cycle collector, which looks at all counts. That leaves the
//   calls that do nothing but give a result, and those that take memory from the runtime, which is a block that nobody holds any more.
// - What's atomic is how another thread is told of an object, or that it can let go of one.
minds_counts :: proc(f: ^Function, shape: ^Shape, inst: ^Inst) -> bool {
	#partial switch inst.op {
	case .Load, .Store: return .Atomic in inst.flags || can_be_count(f, shape, inst.a, inst.imm)
	case .Call, .Call_Ptr: return get_call(f, inst).effects - {.Fresh, .Runtime} != {}
	}
	return has(inst.op, {.Reads, .Writes})
}

is_one_of_several :: proc(inst: ^Inst) -> bool {
	return inst.op == .Phi || inst.op == .Select
}

// Nothing is known yet. `rooms` is how many the function has, and `cells` how many loads and stores there can be.
memory_of :: proc(f: ^Function, shape: ^Shape, goes: []u8, rooms, cells: u32) -> Memory {
	blocks := len(f.blocks.items)
	m := Memory{f = f, shape = shape, goes = goes, hidden = rooms}
	m.of = scratch(Of, len(f.insts.items), Of{turn = NO_PLACE, kept = NO_PLACE, born = NO_PLACE})
	m.runs = scratch(Run, blocks, Run{NO_PLACE, NO_PLACE, false})
	m.scopes = scratch(Scope, blocks, Scope{})
	m.seen = scratch(Block_Id, blocks, NOWHERE)
	size: u32 = 16
	for size < cells do size *= 2
	m.table = scratch(u32, size, NO_PLACE)
	return m
}

// An instruction or a parameter that's come to. Whichever is asked for first in a function is made before the others.
memory_come_to :: proc(m: ^Memory, id: Id) {
	if int(id) >= len(m.of) do return
	m.clock += 1
	m.of[id].turn = m.clock
}

// Before anything is said of a block.
memory_open :: proc(m: ^Memory, b: Block_Id) {
	m.scopes[b] = {u32(len(m.events)), u32(len(m.cells)), u32(len(m.kept)), u32(len(m.raised)), m.bounds}
}

// And what was found out since then isn't known any more.
memory_close :: proc(m: ^Memory, b: Block_Id) {
	to := m.scopes[b]
	for u32(len(m.cells)) > to.cells {
		cell := pop(&m.cells)
		m.table[cell.slot] = cell.before
	}
	for u32(len(m.kept)) > to.kept {
		was := pop(&m.kept)
		m.of[was.id].kept = was.before
		if was.made do m.of[was.id].born = NO_PLACE
	}
	shorten(&m.events, to.events)
	shorten(&m.raised, to.raised)
	m.bounds = to.bounds
}

// What can have been done since the block above.

// The block's parameters are what they'll be. This looks at what can have been done on the ways there from the block above it.
memory_enter :: proc(m: ^Memory, b: Block_Id) {
	clear(&m.pending)
	clear(&m.retained)
	if b == 0 do return
	if len(preds_of(m.shape, b)) > 1 && knows(m) && !between(m, b) do unknown(m)
	if m.hidden != 0 do keep_params(m, b, b)
}

// Whether anything is known that this could change: what's in memory, what's in a new object though no cell says so, that a room or a new object is private, or
// whether something is being unwound.
@(private = "file")
knows :: proc(m: ^Memory) -> bool {
	if u32(len(m.cells)) > m.below || m.made > m.floor || m.hidden != 0 do return true
	_, known := memory_unwinding(m)
	return known
}

// Whether a way can be gone along while a block is entered. Of one that comes from a block that hasn't been gone over nothing is known.
@(private = "file")
goes_along :: proc(m: ^Memory, way: Pred, b: Block_Id) -> bool {
	return m.shape.place[way.from] >= m.shape.place[b] || m.goes[way.from] >> way.edge & 1 != 0
}

// All that a block does that can matter to what's in memory further down. A parameter does too, but those are easily found. Until a block has been gone
// over, its instructions can take a word that turns out to be an address, or be what will be another's. So that's looked at again then.
@(private = "file")
run_of :: proc(m: ^Memory, b: Block_Id) -> Run {
	if m.runs[b].first != NO_PLACE do return m.runs[b]
	f, run := m.f, Run{first = u32(len(m.does))}
	for id in get_block(f, b).code.items {
		inst, does := get(f, id), false
		#partial switch inst.op {
		case .Store, .Swap, .Swap_Add, .Cas: does = true
		case .Load: does = .Atomic in inst.flags
		case .Call, .Call_Ptr:
			does = true
			run.heavy ||= is_heavy(get_call(f, inst))
		case: does = has(inst.op, {.Pure}) && hides_address(f, inst)
		}
		if does do append(&m.does, id)
	}
	run.last = u32(len(m.does))
	if m.goes[b] != 0 do m.runs[b] = run
	return run
}

// Adds what's done between a block and the one right above it. False if that can be anything.
@(private = "file")
between :: proc(m: ^Memory, b: Block_Id) -> bool {
	clear(&m.found)
	at := b
	for next := 0; ; next += 1 {
		for way in preds_of(m.shape, at) {
			if way.from == m.shape.above[b] || m.seen[way.from] == b || !goes_along(m, way, b) do continue
			m.seen[way.from] = b
			run := run_of(m, way.from)
			append(&m.found, Found{way.from, run})
			if m.hidden == 0 && run.heavy do return false
		}
		if len(m.found) > MOST_BETWEEN do return false
		if next == len(m.found) do break
		at = m.found[next].block
	}
	// What's kept in one of them can have been by all that's done in any other, as nobody says here which comes first.
	for one in m.found {
		if m.hidden == 0 do break
		keep_params(m, one.block, b)
		for id in m.does[one.run.first:one.run.last] do keep_all(m, get(m.f, id))
	}
	for one in m.found do for id in m.does[one.run.first:one.run.last] do write(m, id)
	return true
}

// Nothing that's known now is, from here on.
@(private = "file")
unknown :: proc(m: ^Memory) {
	append(&m.events, NONE)
	m.floor, m.writes, m.unwinds = events_now(m), events_now(m), events_now(m)
	m.below = u32(len(m.cells))
	m.hidden = 0
}

// How many events there have been.
@(private = "file")
events_now :: #force_inline proc(m: ^Memory) -> u32 {
	return u32(len(m.events))
}

@(private = "file")
write :: proc(m: ^Memory, id: Id) {
	f, inst := m.f, get(m.f, id)
	effects := Effects{.Writes_Memory} // what's atomic lets this thread see what others wrote before
	#partial switch inst.op {
	case .Load:
	case .Store: effects = is_flag(f, resolve(f, inst.a)) ? {.Unwinds} : {}
	case .Swap, .Swap_Add, .Cas: if is_flag(f, resolve(f, inst.a)) do effects += {.Unwinds}
	case .Call, .Call_Ptr:
		effects = get_call(f, inst).effects
		if effects & {.Writes_Memory, .Unwinds, .Counts, .Runtime} == {} do return
	case: return // something that's gone, or that only keeps an address
	}
	append(&m.events, id)
	if .Unwinds in effects do m.unwinds = events_now(m)
	if .Writes_Memory not_in effects do return
	m.writes = events_now(m)
	// Nobody has anything to himself, so it can have changed all there is.
	if m.hidden == 0 do m.floor, m.below = m.writes, u32(len(m.cells))
}

// Addresses.

@(private = "file")
root_of :: proc(f: ^Function, id: Id) -> Id {
	is := resolve(f, id)
	for is_address_sum(get(f, is)) do is = resolve(f, get(f, is).a)
	return is
}

@(private = "file")
place_of :: proc(f: ^Function, address: Id, at: i64) -> Place {
	is := Place{resolve(f, address), at, NONE}
	for {
		sum := get(f, is.base)
		if sum.op != .Add && sum.op != .Sub do break
		by := constant_of(f, resolve(f, sum.b)) or_break
		if is.root == NONE && !is_address_sum(sum) do is.root = is.base // a Word can be the address of anything
		is.at = sum.op == .Add ? is.at + by : is.at - by
		is.base = resolve(f, sum.a)
	}
	if is.root == NONE do is.root = root_of(f, is.base)
	return is
}

// Whether it's the address of a new object, which nothing from before it is.
@(private = "file")
is_new :: proc(f: ^Function, id: Id) -> bool {
	inst := get(f, id)
	return (inst.op == .Call || inst.op == .Call_Ptr) && .Fresh in get_call(f, inst).effects
}

@(private = "file")
is_local :: proc(m: ^Memory, id: Id) -> bool {
	return int(id) < len(m.of) && (get(m.f, id).op == .Room || is_new(m.f, id))
}

@(private = "file")
turn_of :: proc(m: ^Memory, id: Id) -> u32 {
	return has(get(m.f, id).op, {.Floating}) ? 0 : int(id) < len(m.of) ? m.of[id].turn : NO_PLACE
}

// Whether nobody but this function has the address of a room or a new object when an event happens.
@(private = "file")
is_private :: proc(m: ^Memory, root: Id, event: u32) -> bool {
	if !is_local(m, root) do return false
	is := m.of[root]
	born := get(m.f, root).op == .Room ? 0 : is.born
	return born != NO_PLACE && born >= m.floor && event < is.kept
}

// Whether a call can leave an address that it's given where somebody finds it. One that doesn't write to memory can't, but it could give it back, and what the
// runtime does with one for itself isn't said.
@(private = "file")
keeps_args :: proc(call: ^Call) -> bool {
	gives := kind_of(call.sig.result)
	return call.effects & {.Writes_Memory, .Runtime} != {} || (gives != .None && gives != .Bool)
}

@(private = "file")
keep :: proc(m: ^Memory, value: Id) {
	of, now := root_of(m.f, value), events_now(m)
	if !is_private(m, of, now) do return // which one isn't that will only be made in a loop's blocks: it's another each time round
	append(&m.kept, Kept{of, NO_PLACE, false})
	m.of[of].kept = now
	holds(m.hidden != 0)
	m.hidden -= 1
}

@(private = "file")
keep_all :: proc(m: ^Memory, inst: ^Inst) {
	#partial switch inst.op {
	case .Nothing, .Copy, .Load:
	case .Store, .Swap, .Swap_Add: keep(m, inst.b)
	case .Cas:
		keep(m, inst.b)
		keep(m, inst.c)
	case .Call, .Call_Ptr:
		call := get_call(m.f, inst)
		if keeps_args(call) do for arg in call.args[:call.sig.count] do if arg != NONE do keep(m, arg)
	case:
		if !is_address_sum(inst) do keep(m, inst.a)
		if inst.b != NONE do keep(m, inst.b)
		if inst.c != NONE do keep(m, inst.c)
	}
}

// A parameter is an address by another name.
@(private = "file")
keep_params :: proc(m: ^Memory, b, entered: Block_Id) {
	for id, k in get_block(m.f, b).params.items {
		if get(m.f, id).op != .Phi do continue
		for way in preds_of(m.shape, b) do if goes_along(m, way, entered) do keep(m, get_block(m.f, way.from).out[way.edge].args[k])
	}
}

// Whether what two roots are of isn't the same, as far as an event goes that writes by the address of one.
@(private = "file")
apart :: proc(m: ^Memory, a, b: Id, event: u32) -> bool {
	named :: proc(inst: ^Inst) -> bool {
		return inst.op == .Room || inst.op == .Text || (inst.op == .Symbol && .Weak not_in inst.flags)
	}
	if a == b do return false
	f := m.f
	if named(get(f, a)) && named(get(f, b)) do return get(f, a).op != .Symbol || get(f, b).op != .Symbol || !same_name(name_of(f, a), name_of(f, b))
	if (is_new(f, b) && turn_of(m, a) < turn_of(m, b)) || (is_new(f, a) && turn_of(m, b) < turn_of(m, a)) do return true
	return is_private(m, a, event) || is_private(m, b, event)
}

@(private = "file")
may_meet :: proc(m: ^Memory, a: Place, width: u8, b: Place, other: u8, event: u32) -> bool {
	if a.base != b.base do return !apart(m, a.root, b.root, event)
	return u64(b.at) - u64(a.at) < u64(width) || u64(a.at) - u64(b.at) < u64(other)
}

// Whether an address can be of something that the runtime has for itself: what's at a symbol, or at an address that was loaded from there, however far.
@(private = "file")
of_runtime :: proc(m: ^Memory, id: Id) -> bool {
	// Whether this one says so. If it doesn't say, what it comes from is looked at too, once.
	look :: proc(m: ^Memory, id: Id) -> bool {
		from := resolve(m.f, id)
		op := get(m.f, from).op
		if has(op, {.Floating}) do return op == .Symbol
		if int(from) >= len(m.of) do return true
		if m.of[from].asked != m.questions {
			m.of[from].asked = m.questions
			append(&m.left, from)
		}
		return false
	}
	f := m.f
	if has(get(f, id).op, {.Floating}) do return get(f, id).op == .Symbol
	if int(id) >= len(m.of) do return true
	if m.of[id].runtime != .Unasked do return m.of[id].runtime == .Yes
	m.questions += 1
	clear(&m.left)
	can := look(m, id)
	for next := 0; !can && next < len(m.left); next += 1 {
		inst := get(f, m.left[next])
		#partial switch inst.op {
		case .Call, .Call_Ptr, .Second: // nobody is given one
		case .Load, .Swap, .Swap_Add, .Cas: can = look(m, inst.a)
		case .Phi:
			it := given(f, m.shape, m.left[next])
			for from in next_given(&it) do can ||= look(m, from)
		case:
			for ids in takes(f, inst) do for from in ids do if from != NONE do can ||= look(m, from)
		}
		can ||= len(m.left) > MOST_SOURCES
	}
	if can do m.of[id].runtime = .Yes
	else do for from in m.left do m.of[from].runtime = .No
	return can
}

// Whether a call can change what's at a place, or if `reads`, whether it can tell what's there.
@(private = "file")
touches :: proc(m: ^Memory, inst: ^Inst, place: Place, event: u32, reads: bool) -> bool {
	f, call := m.f, get_call(m.f, inst)
	if is_private(m, place.root, event) { // so only one that's given it knows of it
		is_given := false
		for arg in call.args[:call.sig.count] do is_given ||= arg != NONE && root_of(f, arg) == place.root
		if !is_given do return false
	}
	if .Writes_Memory in call.effects do return true
	if reads && call.effects & {.Reads_Memory, .Stays} != {} do return true
	if .Counts in call.effects && can_be_count(f, m.shape, place.base, place.at) do return true
	if .Runtime in call.effects && of_runtime(m, place.root) do return true
	return .Unwinds in call.effects && get(f, place.root).op == .Symbol // where it says whether something is being unwound
}

@(private = "file")
changes :: proc(m: ^Memory, event: u32, place: Place, width: u8) -> bool {
	inst := get(m.f, m.events[event])
	#partial switch inst.op {
	case .Store: return may_meet(m, place, width, place_of(m.f, inst.a, inst.imm), inst.width, event)
	case .Call, .Call_Ptr: return touches(m, inst, place, event, false)
	case .Load: return !is_private(m, place.root, event)
	case .Swap, .Swap_Add, .Cas:
		return !is_private(m, place.root, event) || may_meet(m, place, width, place_of(m.f, inst.a, inst.imm), inst.width, event)
	}
	return false // one that's gone
}

@(private = "file")
is_as_it_was :: proc(m: ^Memory, place: Place, width: u8, since: u32) -> bool {
	now := events_now(m)
	if since < m.floor || now - since > MOST_EVENTS || (since < m.writes && !is_local(m, place.root)) do return false
	for event := now; event > since; event -= 1 do if changes(m, event - 1, place, width) do return false
	return true
}

// What's known.

@(private = "file")
slot_of :: proc(m: ^Memory, base: Id, at: i64) -> u32 {
	hash := (u64(base) * 0x9E3779B97F4A7C15 ~ u64(at)) * 0xff51afd7ed558ccd
	return u32(hash >> 32) & u32(len(m.table) - 1)
}

@(private = "file")
learn :: proc(m: ^Memory, place: Place, width: u8, value: Id) {
	slot := slot_of(m, place.base, place.at)
	append(&m.cells, Cell{place.base, events_now(m), place.at, value, width, slot, m.table[slot]})
	m.table[slot] = u32(len(m.cells) - 1)
}

// The value whose low bytes were put or found in some that these are of, `skip` of them before these.
@(private = "file")
find :: proc(m: ^Memory, place: Place, width: u8) -> (value: Id, skip: uint, found: bool) {
	for at in ([2]i64{place.at, place.at & ~i64(7)}) {
		skip = uint(place.at - at)
		for i := m.table[slot_of(m, place.base, at)]; i != NO_PLACE; i = m.cells[i].before {
			cell := m.cells[i]
			if cell.base != place.base || cell.at != at || skip + uint(width) > uint(cell.width) do continue
			if !is_as_it_was(m, place, width, cell.events) do break // and what one from before says is older still
			return resolve(m.f, cell.value), skip, true
		}
		if at == place.at && at & 7 == 0 do break
	}
	value, found = find_new(m, place, width)
	return value, 0, found
}

// What sl_alloc leaves in a new object: all that's in it is 0, up to the size it's asked for. What's after that, where there's room for more, can be
// anything, and so can the 2 bytes after the flags. See the effects of the two in effects.odin.
@(private = "file")
find_new :: proc(m: ^Memory, place: Place, width: u8) -> (value: Id, found: bool) {
	f := m.f
	if get(f, place.base).op != .Call || !is_new(f, place.base) do return
	call := get_call(f, get(f, place.base))
	more := same_name(call.sig.name, "sl_alloc_more")
	if (!more && !same_name(call.sig.name, "sl_alloc")) || call.sig.count != (more ? 3 : 2) do return
	size, drop := call.args[0], call.args[more ? 2 : 1]
	is: i64
	switch {
	case place.at == OBJECT_COUNT && width == 4: is = 1
	case place.at == OBJECT_DROP && width == 8 && drop != NONE: is = -1 // what it was given for that
	case place.at == OBJECT_FLAGS && width == 2:
	case place.at >= OBJECT_START && size != NONE:
		bytes := constant_of(f, resolve(f, size)) or_return
		if place.at > bytes - i64(width) do return
	case: return
	}
	born := m.of[place.base].born
	if born == NO_PLACE || !is_as_it_was(m, place, width, born) do return
	return is < 0 ? resolve(f, drop) : constant(f, is), true
}

// What a load gives, or NONE if that isn't known. It can also become an instruction that makes that of what's known, to be folded.
memory_load :: proc(m: ^Memory, inst: ^Inst) -> Id {
	f := m.f
	value, skip, found := find(m, place_of(f, inst.a, inst.imm), inst.width)
	if !found do return NONE
	if number, is := constant_of(f, value); is do value, skip = constant(f, i64(u64(number) >> (8 * skip))), 0
	if inst.width == 8 do return value
	made := Inst{kind = .Word, a = value, block = inst.block}
	if skip == 0 {
		made.op, made.width = .Extend, inst.width
		if get(f, value).kind != .Bool do made.flags = inst.flags & {.Signed}
	} else if skip + uint(inst.width) == 8 {
		made.op, made.b = .Signed in inst.flags ? .Sar : .Shr, constant(f, i64(8 * skip))
	} else {
		return NONE // it takes two instructions, and the load is one
	}
	inst^ = made
	return NONE
}

// A load that stays.
memory_loaded :: proc(m: ^Memory, id: Id, inst: ^Inst) {
	at, now, left := place_of(m.f, inst.a, inst.imm), events_now(m), 0
	for one in m.pending do if !may_meet(m, one.place, one.width, at, inst.width, now) {
		m.pending[left] = one
		left += 1
	}
	shorten(&m.pending, left)
	looks(m, at, inst.width)
	learn(m, at, inst.width, id)
}

// Whether a store does nothing, as that's there already. If it does something, one before it can have been for nothing, and is taken out.
memory_store :: proc(m: ^Memory, id: Id, inst: ^Inst) -> bool {
	f, at := m.f, place_of(m.f, inst.a, inst.imm)
	if value, skip, found := find(m, at, inst.width); found {
		if value == inst.b && skip == 0 do return true
		is, is_known := constant_of(f, inst.b)
		was, was_known := constant_of(f, value)
		if is_known && was_known && low_bytes(is, inst.width, false) == low_bytes(i64(u64(was) >> (8 * skip)), inst.width, false) do return true
	}
	// Nobody has read what one before it in the block put there, and nobody can any more.
	left := 0
	for one in m.pending {
		up := u64(one.place.at) - u64(at.at)
		if one.place.base == at.base && up <= u64(inst.width) && up + u64(one.width) <= u64(inst.width) {
			get(f, one.id).op = .Nothing
			continue
		}
		m.pending[left] = one
		left += 1
	}
	shorten(&m.pending, left)
	looks(m, at, inst.width)
	if m.hidden != 0 do keep(m, inst.b)
	write(m, id)
	learn(m, at, inst.width, inst.b)
	if len(m.pending) == MOST_PENDING do ordered_remove(&m.pending, 0)
	append(&m.pending, Pending{id, at, inst.width})
	return false
}

// A call, or anything that's atomic.
memory_other :: proc(m: ^Memory, id: Id, inst: ^Inst) {
	if minds_counts(m.f, m.shape, inst) do clear(&m.retained)
	done(m, id, inst)
}

@(private = "file")
done :: proc(m: ^Memory, id: Id, inst: ^Inst) {
	if m.hidden != 0 do keep_all(m, inst)
	now, left := events_now(m), 0
	for one in m.pending {
		reads: bool
		if inst.op == .Call || inst.op == .Call_Ptr do reads = touches(m, inst, one.place, now, true)
		else do reads = !is_private(m, one.place.root, now) || may_meet(m, one.place, one.width, place_of(m.f, inst.a, inst.imm), inst.width, now)
		if reads do continue
		m.pending[left] = one
		left += 1
	}
	shorten(&m.pending, left)
	write(m, id)
	if !is_new(m.f, id) do return
	// What was made here the last time round is another object.
	of := &m.of[id]
	append(&m.kept, Kept{id, of.kept, true})
	of.kept, of.born = NO_PLACE, events_now(m)
	m.made = of.born + 1
	m.hidden += 1
}

// A call that counts an object once more, which `memory_other` isn't told of.
//
// Retaining an object and releasing it after does nothing but count it once more in between, if nothing lets go of it there. It's there when it's
// retained, so somebody has a count of it, and still has that at the release. So this isn't the release that it goes with, and without the two it goes
// where it did. And nobody can tell that it was counted if nothing from one to the other minds counts, as `minds_counts` says. Of a load or a store that
// can be of one, `looks` says whether it can be of this one.
//
// All of a block is done once it's started, so there's no way out in between, and none in.
memory_retain :: proc(m: ^Memory, id: Id, inst: ^Inst) {
	done(m, id, inst)
	if len(m.retained) == MOST_PENDING do ordered_remove(&m.retained, 0)
	append(&m.retained, Retained{id, get_call(m.f, inst).args[0]})
}

// Whether a release does nothing, as nobody can have noticed that the object was retained before it in its block. That's taken out then.
memory_release :: proc(m: ^Memory, object: Id) -> bool {
	#reverse for one, i in m.retained {
		if one.object != object do continue
		get(m.f, one.id).op = .Nothing
		ordered_remove(&m.retained, i)
		return true
	}
	return false
}

@(private = "file")
looks :: proc(m: ^Memory, at: Place, width: u8) {
	if len(m.retained) == 0 || !can_be_count(m.f, m.shape, at.base, at.at) do return
	now, left := events_now(m), 0
	for one in m.retained do if !may_meet(m, place_of(m.f, one.object, OBJECT_COUNT), 4, at, width, now) {
		m.retained[left] = one
		left += 1
	}
	shorten(&m.retained, left)
}

// A Pure one that was made, and stays as it is.
memory_pure :: proc(m: ^Memory, inst: ^Inst) {
	if m.hidden != 0 && hides_address(m.f, inst) do keep_all(m, inst)
}

// Whether something is being unwound. `known` is false if nobody can say.
memory_unwinding :: proc(m: ^Memory) -> (so, known: bool) {
	if len(m.raised) == 0 do return
	is := slice.last(m.raised[:])
	return is.so, is.events >= m.unwinds
}

// It's so on the ways to a block, but for a loop's jumps back. To be told before the block is entered, as that's where the loop's calls count.
memory_unwinding_is :: proc(m: ^Memory, so: bool) {
	append(&m.raised, Raised{events_now(m), so})
}
