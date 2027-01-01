#+private
package lab

import "core:slice"
import "core:strings"
import opt ".."

// Makes one function of a random module, from its start to its end, as a compiler would write it down: in blocks within blocks.
//
// Every number is drawn from the function's own generator, in an order that stays the same, as a seed is to give the same module everywhere. So no two things
// that draw one, or that put an instruction down, are arguments of one call: they're lines.

Value :: u16 // an instruction, and what it makes
NOTHING :: Value(0xffff) // none
THE_TEXT :: Value(0xfffe) // stands for a text that the call itself has, as an Addr

// What's known of a value that its kind doesn't say. Make one with `of` or what's beside it, as nothing isn't 0.
Fact :: struct {
	// i: a word. b: a Bool. n: a number that has only its low bytes. f: the bits of a float.
	// d: the address of plain bytes. c: of cells, each of which is null or the address of plain bytes. q: of bools. x: of a function, as world.odin has it.
	// s: a string. o: an object. a: the address of a text. r and t: an address that only what made it knows what to do with.
	// C: constant data, as data.odin has it, from its start or from an address in it on.
	// L: a slot of a word. F: a slot of a float. R: a slot of a string or an object, which has one in it after every statement.
	is:      u8,
	low:     u8, // n and f: how many bytes it has
	align:   u8, // d: what it can be divided by
	kind:    opt.Lab_Kind, // R: Str or Obj
	maybe:   bool, // d, s, o and R: it can be null
	own:     bool, // d: it's another number in another run, as an address in the frame is, so nobody outside is told it
	fixed:   bool, // d and o: nobody may write there. R: nor to what's in it. L: only what made it stores to it
	closure: bool, // C: it's the start of one
	box:     bool, // o: at BOX_AT there's another object, or null, which it has a count of. Nothing but objects goes there
	reach:   int, // d and C: how many bytes there are. c: how many cells. o: how many bytes it has, or 0 for as many as each has
	before:  int, // d and C: and how many there are before it, at least
	most:    u64, // i and L: it's no more than this, as a number without a sign
	from:    Value, // which value it was made from that's the same in another kind, or in its low byte if one of the two is a Bool
	data:    u16, // C: which of those that the function names, or NOTHING. One that it was given can be any closure
	object:  Value, // d: the object that this is in, which has to be there still
}
NO_FACT :: Fact{align = 8, most = max(u64), from = NOTHING, data = NOTHING, object = NOTHING}
BOX_AT :: size_of(Counted)
CLOSURE_SIZE :: 32 // what an `e` has, as world.odin says

of :: proc(is: u8, most := max(u64)) -> Fact {
	fact := NO_FACT
	fact.is, fact.most = is, most
	return fact
}

of_low :: proc(is: u8, low: int) -> Fact {
	fact := of(is)
	fact.low = u8(low)
	return fact
}

of_bytes :: proc(reach: int, own := false, fixed := false) -> Fact {
	fact := of('d')
	fact.reach, fact.own, fact.fixed = reach, own, fixed
	return fact
}

// What's known of a parameter by its letter, or of what a call gives.
of_letter :: proc(letter: u8) -> Fact {
	switch letter {
	case 'b', 'q', 'x', 's', 'o', 'a': return of(letter)
	case 'n': return of('i', 7)
	case 'd': return of('i', 3)
	case 'y': return of_low('n', 1)
	case 'f': return of_low('f', 8)
	case 'p': return of_bytes(REACH)
	case 'u':
		fact := of_bytes(REACH)
		fact.maybe = true
		return fact
	case 'w':
		fact := of_bytes(LENT, own = true)
		fact.align = 1
		return fact
	case 'r': return of_bytes(LENT, own = true)
	case 'c':
		fact := of('c')
		fact.reach = CELLS_REACH
		return fact
	case 'e':
		fact := of('C')
		fact.closure, fact.reach = true, CLOSURE_SIZE
		return fact
	}
	return of('i')
}

among :: #force_inline proc(letter: u8, letters: string) -> bool {
	return strings.index_byte(letters, letter) >= 0
}

any_among :: proc(some, letters: string) -> bool {
	for letter in transmute([]u8)some do if among(letter, letters) do return true
	return false
}

// What's known of a slot that only what made it stores to.
of_own_slot :: proc(most := max(u64)) -> Fact {
	fact := of('L', most)
	fact.fixed = true
	return fact
}

// Whether that's one of those that are 0 or 1.
truth :: proc(letter: u8) -> bool {
	return letter == 'b' || letter == 'y'
}

// Whether a value can be given for a parameter.
suits :: proc(letter: u8, f: ^Fact) -> bool {
	switch letter {
	case 'b', 'q', 'x', 's', 'a': return f.is == letter && !f.maybe
	case 'o': return f.is == 'o' && !f.maybe && !f.fixed
	case 'c': return f.is == 'c' && f.reach >= CELLS_REACH
	case 'e': return f.closure
	case 'f': return f.is == 'f' && f.low == 8 || f.is == 'i'
	case 'i', 'k', 'n', 'd': return f.is == 'i' && f.most <= of_letter(letter).most
	case 'y': return f.is == 'i' && f.most <= 1
	case 'p', 'u': // which can be left in a cell, so nothing in an object
		return f.is == 'd' && !f.own && !f.fixed && f.object == NOTHING && f.align == 8 && f.reach >= REACH && (letter == 'u' || !f.maybe)
	case 'w': return f.is == 'd' && !f.maybe && !f.fixed && f.reach >= LENT
	}
	return false
}

// Whether what a call gives can't be used if it failed, as it's 0 then.
needs_success :: proc(result: u8) -> bool {
	return among(result, "psoxr")
}

// A function that can be called: one of the module's that's made already, or one outside of it.
Callee :: struct {
	name:     Name,
	text:     cstring,
	cost:     u64, // about how many steps a call of it takes
	unwinds:  bool, // it can have started unwinding when it's back
	catches:  bool, // or have ended that
	computes: bool, // and it does nothing else, but for one thing
}

is_outside :: proc(c: ^Callee) -> bool {
	return c.name.prefix != .Own
}

can_fail :: proc(c: ^Callee) -> bool {
	return c.unwinds || c.name.flags & {.Unwinds, .Calls} != {}
}

// What a function that's made has around it.
Around :: struct {
	how:       Making,
	left:      bool, // by a pass: see `left_by_a_pass`
	arena:     ^opt.Arena,
	own:       [dynamic]Callee,
	outside:   [dynamic]Callee,
	constants: [dynamic]cstring, // the names of data that never changes, which functions have in common
	other:     ^Callee, // the one that the function being made calls and is called by in turn, which is in `own` once both are made
}

Maker :: struct {
	using around:      ^Around,
	using random:      Random,
	name:              Name,
	text:              cstring,
	sig:               opt.Lab_Sig, // in the kinds that this function has its words in
	params:            []Value, // each in the kind that goes with its letter
	code:              [dynamic]opt.Lab_Inst,
	given:             [dynamic][]Value, // each call's arguments
	facts:             [dynamic]Fact,
	uses:              [dynamic]u16,
	scope:             [dynamic]Value, // what's made on every way to here, in order
	ended:             bool, // nothing comes to here
	fails:             bool, // a panic can start here, or be passed on
	lowered:           bool, // one does
	catches:           bool, // one that started before can end here
	unwinds_by_return: bool,
	cleaning:          bool, // what's made is for after something failed, where a compiler makes nothing but calls
	has_zero:          bool, // it can have a 0 among its constants, which `opt.write` takes for its own ends then
	only:              bool, // there's no other count of what `owned` gave to go by, so it can be gone once it's given to somebody
	total:             Value, // if its statements only compute, the slot that it all goes into, or NOTHING
	two_named:         Value, // an object that's found by another name too, where it's about one, or NOTHING: see `by_two_names`
	most:              int, // how many instructions it's to have, more or less
	deep:              int, // how many operations are being made to be taken by another
	nested:            int, // how many blocks it's in
	loops:             int, // and how many loops
	selves:            int, // how often it calls itself
	steps, turns:      u64, // about how many steps it takes, and how often what's being made runs
	tails:             [dynamic]Tail,
	held:              int, // which tail is for a failure here
	panics:            [dynamic]Panic,
	around_here:       [dynamic]^Loop,
	named:             [dynamic]Named_Constant, // what it names of data that never changes
	narrowed:          [dynamic]Narrowed,
	found:             [dynamic]Value, // for `pick`
	callees:           [dynamic]^Callee, // for `some_callee`
}

// A place that's gone to before it's known where it is.
Label :: struct {
	from:  [dynamic]Value,
	scope: []Value,
}

// What's done when something fails, from the innermost to the Unwind, which is tail 0. Those that fail with the same left to do share it. Each of the others
// releases what's ours, a reference or what's in a slot, and goes on to its parent, which was there before it.
Tail :: struct {
	parent: int,
	label:  Label,
	what:   Value,
}

Panic :: struct {
	label: Label,
	tail:  int,
	text:  [2]cstring,
}

Loop :: struct {
	out, next: Label,
	held:      int,
}

// What's known not to be null for the rest of the block, and what's known of it after.
Narrowed :: struct {
	id:    Value,
	after: Fact,
}

// The function that's called what `callee` says. The rest of that is filled in. It's made in `memory`, which is empty again after.
make_function :: proc(around: ^Around, seed: u64, callee: ^Callee, memory: ^opt.Arena) -> opt.Lab_Fn {
	context.allocator = opt.arena_allocator(memory)
	defer opt.arena_empty(memory)
	maker := Maker{around = around, random = random_from(seed), name = callee.name, text = callee.text, total = NOTHING, two_named = NOTHING, turns = 1}
	m := &maker
	reserve(&m.code, 256)
	reserve(&m.given, 256)
	reserve(&m.facts, 256)
	reserve(&m.uses, 256)
	append(&m.tails, Tail{})

	begin(m)
	if !chance(m, 6) || !pass_on(m) do body(m)
	clean_up(m) // where it passes on, that's after an argument that a call gave
	// One that calls itself does so for as long as a number up to 3 lasts.
	callee.cost = min(m.steps * (m.selves > 0 ? 4 : 1), 1 << 20)
	callee.unwinds, callee.catches, callee.computes = m.lowered, m.catches, m.total != NOTHING
	return finish(m)
}

// What kind of function it is, and its parameters.
@(private = "file")
begin :: proc(m: ^Maker) {
	letters, result := m.name.params, m.name.result
	// A function that gives nothing, a float or a struct has no Unwind. There cleaning up ends in a Return, as it does in some of the others.
	can := !among(result, "vfmlhr")
	m.fails = chance(m, 70) && (can || !m.how.today)
	m.has_zero = chance(m, 85)
	m.unwinds_by_return = !can || !m.how.today && chance(m, 30)
	m.sig = {name = m.text, count = u8(len(letters))}
	m.sig.result = some_kind(m, result, result_kind(result), 20)
	for i in 0 ..< len(letters) do m.sig.params[i] = some_kind(m, letters[i], kind_of(letters[i], m.how.arm64), 20)
	for i in 0 ..< len(letters) do argument(m, i)
}

// What it does with them.
@(private = "file")
body :: proc(m: ^Maker) {
	letters := m.name.params
	m.params = make([]Value, len(letters))
	for &param, i in m.params do param = settle(m, Value(i), letters[i])
	// A lot of them do little but make what they give, which shows what's wrong with it best and takes the least time.
	size := u64(m.how.size)
	switch roll := percent(m); {
	case roll < 25: m.most = 0
	case roll < 35: m.most = 6
	case roll < 82: m.most = int(4 + below(m, size * 2))
	case roll < 98: m.most = int(size + below(m, size * 3))
	case: m.most = int(size * 12)
	}
	if among('u', letters) && chance(m, 40) do unless_null(m) // which is what most that can be given null start with
	switch {
	case m.ended:
	case chance(m, 1): // that's all it does then: it never comes back
		stop(m)
		m.most = 0
	case m.most > 6 && chance(m, 10): m.two_named = one_made(m) // it's mostly about that then
	case among(m.name.result, "itjlm") && chance(m, 12): one_thing(m, 40 + int(below(m, 40)))
	}
	for len(m.code) < m.most && !m.ended do statement(m)
	if !m.ended do leave(m)
}

@(private = "file")
finish :: proc(m: ^Maker) -> opt.Lab_Fn {
	code := opt.arena_make(m.arena, opt.Lab_Inst, len(m.code))
	copy(code, m.code[:])
	for &ins, i in code do give(&ins, m.given[i], m.arena)
	return {sig = m.sig, code = code}
}

// What a call is given, in the instruction itself if there's room for it.
give :: proc(ins: ^opt.Lab_Inst, with: []u16, arena: ^opt.Arena) {
	if len(with) == 0 do return
	args := len(with) <= len(ins.few) ? ins.few[:] : opt.arena_make(arena, u16, len(with))
	copy(args, with)
	ins.args = raw_data(args)
}

// A name that ends in a number.
with_number :: proc(arena: ^opt.Arena, prefix: string, number: u64) -> cstring {
	buffer: [64]u8
	name := strings.builder_from_bytes(buffer[:])
	strings.write_string(&name, prefix)
	strings.write_u64(&name, number)
	return opt.arena_text(arena, strings.to_string(name))
}

percent :: proc(m: ^Maker) -> u64 {
	return below(m, 100)
}

// Whether it's so, this often in 100.
chance :: proc(m: ^Maker, often: u64) -> bool {
	return percent(m) < often
}

// Writing it down.

// The next instruction.
put :: proc(m: ^Maker, op: opt.Lab_Opcode, kind: opt.Lab_Kind, a: Value = 0, b: Value = 0, #any_int value: i64 = 0, few: ..int) -> Value {
	ins := opt.Lab_Inst{op = op, kind = kind, a = a, b = b, value = value}
	for n, i in few do ins.few[i] = u16(n)
	append(&m.code, ins)
	append(&m.given, nil)
	append(&m.facts, NO_FACT)
	append(&m.uses, 0)
	if int(a) < len(m.code) do m.uses[a] += 1
	if int(b) < len(m.code) do m.uses[b] += 1
	m.steps += m.turns
	return Value(len(m.code) - 1)
}

// What an instruction makes can be used from here on, as what's said of it.
value :: proc(m: ^Maker, id: Value, fact: Fact) -> Value {
	m.facts[id] = fact
	if at, is := slice.binary_search(m.scope[:], id); !is do inject_at(&m.scope, at, id)
	return id
}

in_scope :: proc(m: ^Maker, id: Value) -> bool {
	_, is := slice.binary_search(m.scope[:], id)
	return is
}

forget :: proc(m: ^Maker, id: Value) {
	if at, is := slice.binary_search(m.scope[:], id); is do ordered_remove(&m.scope, at)
}

// An object that may not be there any more, so neither is what's in it.
lose :: proc(m: ^Maker, object: Value) {
	left := 0
	for id in m.scope do if id != object && m.facts[id].object != object {
		m.scope[left] = id
		left += 1
	}
	resize(&m.scope, left)
}

set_scope :: proc(m: ^Maker, scope: []Value) {
	clear(&m.scope)
	append(&m.scope, ..scope)
}

// What's in both, which are in order, at the start of `here`.
@(private = "file")
keep_both :: proc(here, there: []Value) -> []Value {
	kept, at := 0, 0
	for id in here {
		for at < len(there) && there[at] < id do at += 1
		if at == len(there) do break
		if there[at] != id do continue
		here[kept] = id
		kept += 1
	}
	return here[:kept]
}

// The last instruction goes to a label.
to :: proc(m: ^Maker, label: ^Label) {
	if len(label.from) == 0 do label.scope = copied(m.scope[:])
	else do label.scope = keep_both(label.scope, m.scope[:])
	append(&label.from, Value(len(m.code) - 1))
}

jump :: proc(m: ^Maker, label: ^Label) {
	put(m, .Jump, .Void)
	to(m, label)
	m.ended = true
}

// The label is here.
bind :: proc(m: ^Maker, label: ^Label) {
	if len(label.from) == 0 do return
	for from in label.from do m.code[from].target = u16(len(m.code))
	if m.ended do set_scope(m, label.scope)
	else do resize(&m.scope, len(keep_both(m.scope[:], label.scope)))
	m.ended = false
}

copied :: proc(from: []Value) -> []Value {
	made := make([]Value, len(from))
	copy(made, from)
	return made
}

// What there is.

// Something in scope of which this is known, the newer the likelier, or NOTHING.
pick_a :: proc(m: ^Maker, is: u8) -> Value {
	clear(&m.found)
	for id in m.scope do if m.facts[id].is == is do append(&m.found, id)
	return one_found(m)
}

// The same by all that's known of it.
pick :: proc(m: ^Maker, $fits: proc(f: ^Fact) -> bool) -> Value {
	clear(&m.found)
	for id in m.scope do if fits(&m.facts[id]) do append(&m.found, id)
	return one_found(m)
}

// The same by which it is, and by something else.
pick_with :: proc(m: ^Maker, with: $T, $fits: proc(m: ^Maker, id: Value, with: T) -> bool) -> Value {
	clear(&m.found)
	for id in m.scope do if fits(m, id, with) do append(&m.found, id)
	return one_found(m)
}

@(private = "file")
one_found :: proc(m: ^Maker) -> Value {
	count := u64(len(m.found))
	if count == 0 do return NOTHING
	one := below(m, count)
	other := below(m, count)
	return m.found[count - 1 - min(one, other)]
}

// One that can be given for a parameter.
pick_suiting :: proc(m: ^Maker, letter: u8) -> Value {
	return pick_with(m, letter, proc(m: ^Maker, id: Value, letter: u8) -> bool {return suits(letter, &m.facts[id])})
}

// What a function does.

@(private = "file")
Statement :: struct {
	often: u64,
	say:   proc(m: ^Maker),
}

@(private = "file")
one_of :: proc(m: ^Maker, statements: []Statement) {
	all: u64
	for s in statements do all += s.often
	roll := below(m, all)
	for s in statements {
		if roll < s.often {
			s.say(m)
			return
		}
		roll -= s.often
	}
}

@(private = "file", rodata)
STATEMENTS := []Statement {
	{13, some_word_made}, {3, some_comparison}, {5, some_slot}, {9, store}, {3, swap}, {5, some_read}, {8, write_something},
	{8, branch}, {6, choose}, {7, loop}, {7, checked}, {1, guard_by_bool}, {9, call_outside}, {6, call_own}, {2, call_and_meet}, {2, call_an_address},
	{1, recurse}, {5, again}, {4, leave_early}, {4, take}, {3, reference_slot}, {5, in_reference_slot}, {4, on_string},
	{4, on_object}, {3, unless_null}, {2, left_and_looked_at}, {2, cell}, {2, bool_in_memory}, {2, some_float_made}, {2, some_float_compared},
	{2, float_slot}, {1, float_to_integer}, {1, divide_if_it_can_be}, {1, divide_or_fail}, {5, on_constant}, {1, atomic}, {1, weak},
	{5, on_made}, {5, by_two_names}, {2, made_on_one_way}, {3, where_kept}, {2, in_box}, {3, change}, {2, in_pool}, {4, read_back},
	{4, call_in_between}, {2, write_elsewhere}, {1, fail_here}, {1, catch_here}, {2, call_and_catch}, {1, nothing},
}
// Where it only computes.
@(private = "file", rodata)
COMPUTING := []Statement {
	{13, some_word_made}, {3, some_comparison}, {3, choose}, {1, branch}, {1, loop}, {2, some_float_made}, {2, some_float_compared},
	{1, float_to_integer}, {1, divide_if_it_can_be},
}
// What others can tell of such a one.
@(private = "file", rodata)
THINGS := []Statement{{2, some_read}, {2, write_something}, {3, write_elsewhere}, {2, catch_here}, {1, fail_here}, {1, atomic}}

statement :: proc(m: ^Maker) {
	switch {
	case m.total != NOTHING: one_of(m, COMPUTING)
	case m.other != nil && m.selves == 0 && chance(m, 30): recurse(m)
	case m.two_named != NOTHING && chance(m, 40): by_two_names(m)
	case: one_of(m, STATEMENTS)
	}
}

// Computes, and does one thing somewhere that others can tell. What the whole function may do comes from that alone then, and its callers go by it: as all
// that it computes is in the word it gives, it's too much to be put into them.
@(private = "file")
one_thing :: proc(m: ^Maker, size: int) {
	m.total = value(m, put(m, .Slot, .Slot, word(m)), of_own_slot())
	m.most = size
	when_done := int(below(m, u64(size)))
	for did := false; len(m.code) < size && !m.ended; {
		if did || len(m.code) < when_done do statement(m)
		else {
			one_of(m, THINGS)
			did = true
		}
		if !m.ended do add_up(m, last_word(m))
	}
	load(m, m.total)
}

add_up :: proc(m: ^Maker, what: Value) {
	sum := chance(m, 50)
	was := load(m, m.total)
	now := value(m, put(m, sum ? .Offset : .Xor, .I64, was, what, i64(sum)), of('i'))
	put(m, .Store, .Void, m.total, now)
}

@(private = "file")
some_word_made :: proc(m: ^Maker) {
	compute(m)
}

@(private = "file")
some_comparison :: proc(m: ^Maker) {
	compare(m)
}

@(private = "file")
some_slot :: proc(m: ^Maker) {
	word_slot(m, chance(m, 25) ? 7 + below(m, 50) : max(u64))
}

@(private = "file")
some_float_made :: proc(m: ^Maker) {
	compute_float(m, chance(m, 80) ? 8 : 4)
}

@(private = "file")
some_float_compared :: proc(m: ^Maker) {
	compare_floats(m)
}

@(private = "file")
nothing :: proc(m: ^Maker) {
	put(m, .Defer_Push, .Void) // which is only for who reads it
}
