#+build !wasi
package opt

import "core:fmt"
import "core:math/bits"
import "core:strconv"
import "core:strings"
import "core:testing"

// Which words of a new object `lower` doesn't clear, against what blocks that are made at random do with it. Each one is followed with real addresses as it's
// made, so it's known whenever something reads the object, by whichever address, or could. Nothing may come to a word that hasn't been cleared before the block
// has written it.

@(private = "file")
Region :: enum {Object, Given, Own, Other}

// Where things are: the object, a place that others can come to, one that only this function has, and another object that's made after it.
@(private = "file", rodata)
REGION_AT := [Region]u64{.Object = 0x10000, .Given = 0x20000, .Own = 0x30000, .Other = 0x40000}

@(private = "file")
Some_Value :: struct {
	name:       string,
	is:         u64,
	is_address: bool,
}

// What's done to the object, or could be.
@(private = "file")
Event :: struct {
	what:      enum {Reads, Writes, Reads_All},
	at, width: u64,
}

// A function with one block that's made at random, in `context.allocator`.
@(private = "file")
Made :: struct {
	random: Random,
	size:   u64, // the object's, of a larger class than the other one, so its kind can be told from that one's
	values: [dynamic]Some_Value,
	memory: map[u64]u8, // what has been stored, a byte at a time. The rest is 0, as what's in the object is once it's cleared
	events: [dynamic]Event,
	text:   strings.Builder,
	next:   int, // the number of the next value
}

@(private = "file")
make_block :: proc(seed: int) -> (m: Made) {
	m.random = random_from(seed)
	m.size = 40 + 8 * u64(below(&m.random, 5))
	m.values, m.memory, m.events = make([dynamic]Some_Value), make(map[u64]u8), make([dynamic]Event)
	append(&m.values, Some_Value{"p0", 77, false}, Some_Value{"p1", REGION_AT[.Given], true})
	append(&m.values, Some_Value{"v1", REGION_AT[.Own], true}, Some_Value{"v2", REGION_AT[.Object], true})
	m.text, m.next = strings.builder_make(), 3
	fmt.sbprintf(&m.text, `fn f%d(i64, obj, bool) i64 {{
    v1 = room 64
b0:
    v2 = call sl_alloc(i64 %d, obj &lab_drop_f) obj effects(runtime, fresh)
`, seed, m.size)
	steps := 2 + below(&m.random, 14)
	for _ in 0 ..< steps do step(&m)
	strings.write_string(&m.text, "    return p0\n}\n")
	return m
}

@(private = "file")
size_in :: proc(m: ^Made, region: Region) -> u64 {
	#partial switch region {
	case .Object: return m.size
	case .Other: return 24
	}
	return 64
}

@(private = "file")
is_in :: proc(m: ^Made, region: Region, at: u64) -> bool {
	return at >= REGION_AT[region] && at < REGION_AT[region] + size_in(m, region)
}

@(private = "file")
region_of :: proc(m: ^Made, at: u64) -> (region: Region, is: bool) {
	for one in Region do if is_in(m, one, at) do return one, true
	return
}

// What an instruction makes, as its text says it.
@(private = "file")
define :: proc(m: ^Made, is: u64, is_address: bool) -> string {
	name := fmt.aprintf("v%d", m.next)
	m.next += 1
	append(&m.values, Some_Value{name, is, is_address})
	return strings.concatenate({"    ", name, is_address ? ": address" : ""})
}

@(private = "file")
any_value :: proc(m: ^Made) -> Some_Value {
	return m.values[below(&m.random, len(m.values))]
}

// One that's an address in some region, the object's more often than others, as what's done to those says nothing.
@(private = "file")
any_place :: proc(m: ^Made) -> (value: Some_Value, region: Region) {
	for tries := 0; ; tries += 1 {
		value = any_value(m)
		is: bool
		region, is = region_of(m, value.is)
		if is && (region == .Object || tries > 3) do return value, region
	}
}

// How wide something in a region is that's loaded or stored, and where.
@(private = "file")
any_bytes :: proc(m: ^Made, region: Region) -> (at, width: u64) {
	width = one_in(&m.random, 4) ? u64(1) << uint(below(&m.random, 3)) : 8
	return REGION_AT[region] + width * u64(below(&m.random, size_in(m, region) / width)), width
}

@(private = "file")
bytes_there :: proc(m: ^Made, at, width: u64) -> (is: u64) {
	for i in 0 ..< width do is |= u64(m.memory[at + i]) << (8 * i)
	return is
}

// An address by way of a value that's another.
@(private = "file")
address_from :: proc(from: Some_Value, at: u64) -> string {
	by := i64(at - from.is)
	return by == 0 ? from.name : fmt.aprintf("%s %s %d", from.name, by < 0 ? "-" : "+", abs(by))
}

// Whether somebody else can come to the object: its address is in memory that isn't only this function's, or was given to a call that kept it. What's in a room
// or in another new object counts too, as the address of those can have been given away.
@(private = "file")
is_reachable :: proc(m: ^Made) -> bool {
	for region in Region {
		for at := u64(0); at < size_in(m, region); at += 8 do if is_in(m, .Object, bytes_there(m, REGION_AT[region] + at, 8)) do return true
	}
	return false
}

@(private = "file")
step :: proc(m: ^Made) {
	switch below(&m.random, 10) {
	case 0 ..= 3: make_store(m)
	case 4, 5: make_load(m)
	case 6, 7: make_sum(m)
	case 8: make_call(m)
	case:
		if region, is := region_of(m, m.values[len(m.values) - 1].is); is && region == .Other || m.next > 40 {
			make_store(m)
			return
		}
		fmt.sbprintfln(&m.text, "%s = call sl_alloc(i64 24, obj &lab_drop_g) obj effects(runtime, fresh)", define(m, REGION_AT[.Other], true))
	}
}

@(private = "file")
make_store :: proc(m: ^Made) {
	to, region := any_place(m)
	at, width := any_bytes(m, region)
	value := one_in(&m.random, 3) ? m.values[3] : any_value(m)
	fmt.sbprintfln(&m.text, "    store%d %s, %s", width, address_from(to, at), value.name)
	for i in 0 ..< width do m.memory[at + i] = u8(value.is >> (8 * i))
	if region == .Object do append(&m.events, Event{.Writes, at, width})
}

@(private = "file")
make_load :: proc(m: ^Made) {
	from, region := any_place(m)
	at, width := any_bytes(m, region)
	is := define(m, bytes_there(m, at, width), width == 8 && one_in(&m.random, 2))
	fmt.sbprintfln(&m.text, "%s = load%d %s", is, width, address_from(from, at))
	if region == .Object do append(&m.events, Event{.Reads, at, width})
}

// An address made of another in some way, or a number made of it.
@(private = "file")
make_sum :: proc(m: ^Made) {
	from: Some_Value
	if one_in(&m.random, 3) do from = any_value(m)
	else do from, _ = any_place(m)
	with := any_value(m)
	by := 8 * u64(below(&m.random, 3))
	switch below(&m.random, 6) {
	case 0, 1: fmt.sbprintfln(&m.text, "%s = add %s, %d", define(m, from.is + by, from.is_address), from.name, by)
	case 2: fmt.sbprintfln(&m.text, "%s = and %s, -8", define(m, from.is &~ 7, false), from.name)
	case 3: fmt.sbprintfln(&m.text, "%s = sub %s, %d", define(m, from.is - by, from.is_address), from.name, by)
	case 4: fmt.sbprintfln(&m.text, "%s = add %d, %s", define(m, from.is + by, false), by, from.name)
	case: // p2 is true
		if from.is_address != with.is_address do return
		fmt.sbprintfln(&m.text, "%s = select p2, %s, %s", define(m, from.is, from.is_address), from.name, with.name)
	}
}

@(private = "file")
make_call :: proc(m: ^Made) {
	EFFECTS := [8]string {
		" effects()", " effects(reads)", " effects(reads, writes)", " effects(runtime)", " effects(counts, runtime)", " effects(unwinds)", " effects(stays)", "",
	}
	with := any_value(m)
	which := below(&m.random, 8)
	looks := which == 1 || which == 2 || which > 4
	knows := is_in(m, .Object, with.is) || is_reachable(m)
	if looks && knows do append(&m.events, Event{what = .Reads_All})
	gives := knows && one_in(&m.random, 2) ? REGION_AT[.Object] + 8 * u64(below(&m.random, 3)) : 5
	fmt.sbprintfln(&m.text, "%s = call other(i64 %s) obj%s", define(m, gives, true), with.name, EFFECTS[which])
}

// What's wrong with leaving all but these words of the object as they were, a bit for each after its head, or "".
@(private = "file")
wrong_to_leave :: proc(m: ^Made, cleared: u64) -> string {
	first_left :: proc(known: []bool, from: int) -> (at: int, any: bool) {
		for is, i in known do if !is do return from + i, true
		return
	}
	known := make([]bool, m.size)
	for &is, at in known do is = at < OBJECT_START || cleared >> uint((at - OBJECT_START) / 8) & 1 != 0
	for event in m.events {
		from, to := 0, int(m.size)
		if event.what != .Reads_All {
			from = int(event.at - REGION_AT[.Object])
			to = from + int(event.width)
		}
		if event.what == .Writes {
			for &is in known[from:to] do is = true
		} else if at, any := first_left(known[from:to], from); any {
			return fmt.aprintf("something can read what's %d bytes into it, which isn't cleared or written yet", at)
		}
	}
	if at, any := first_left(known, 0); any do return fmt.aprintf("what's %d bytes into it is never written, and isn't cleared", at)
	return ""
}

// The words of it that are cleared. A new object is made by a function for its kind, whose name says which those are.
@(private = "file")
cleared_in :: proc(f: ^Function, size: u64) -> (cleared: u64, is: bool) {
	kind := fmt.aprintf("lab_object_%d_", (size + 15) / 16)
	for b in f.order.items {
		for id in get_block(f, b).code.items {
			inst := get(f, id)
			if inst.op != .Call do continue
			name := string(get_call(f, inst).sig.name)
			if strings.has_prefix(name, kind) do return strconv.parse_u64_of_base(name[len(kind):], 16)
		}
	}
	return
}

// There's a mistake that only one in 15,000 of them shows, so there are 20,000. A hundred are one program, as `lower` starts its threads again for each.
@(private = "file")
PROGRAMS, FUNCTIONS :: 200, 100

@(private = "file")
Words :: struct {
	all, saved: [PROGRAMS]u64, // how many there are after the heads of the objects, and how many of those aren't cleared
}

@(private = "file")
lower_blocks :: proc(words: ^Words, program_at, thread: int) -> Problem {
	arena: Arena
	defer arena_clear(&arena)
	made, texts := make([]Made, FUNCTIONS), make([]string, FUNCTIONS)
	for &m, i in made {
		m = make_block(program_at * FUNCTIONS + i)
		texts[i] = strings.to_string(m.text)
	}
	program := program_of(parse(strings.concatenate(texts), &arena) or_return) or_return
	check(program) or_return
	program.runtime = true
	lower(program) or_return
	for &m, i in made {
		cleared, found := cleared_in(program.functions[i], m.size)
		if !found do return fmt.aprintf("the object isn't made by a function for its kind\n%s", texts[i])
		if wrong := wrong_to_leave(&m, cleared); wrong != "" do return fmt.aprintf("%s\n%s", wrong, texts[i])
		all := (m.size - OBJECT_START) / 8
		words.all[program_at] += all
		words.saved[program_at] += all - bits.count_ones(cleared)
	}
	return nil
}

@(test)
a_word_that_isnt_cleared_is_written_before_anything_can_read_it :: proc(t: ^testing.T) {
	memory: Arena
	defer arena_clear(&memory)
	context.allocator = arena_allocator(&memory)
	words := new(Words)
	wrong, is := each(PROGRAMS, 4, words, lower_blocks).?
	if !testing.expectf(t, !is, "%s", wrong) do return
	all, saved: u64
	for i in 0 ..< PROGRAMS do all, saved = all + words.all[i], saved + words.saved[i]
	testing.expectf(t, saved > all / 20, "only %d of %d words aren't cleared, so this shows little", saved, all)
}

// Of a long block it only looks at so much, or one with many new objects would be gone through to its end for each of them.
@(test)
what_is_written_too_far_on_is_cleared :: proc(t: ^testing.T) {
	memory: Arena
	defer arena_clear(&memory)
	context.allocator = arena_allocator(&memory)
	// Whether the object's only word is cleared where it's stored to after this many other stores.
	is_cleared_after :: proc(others: int, arena: ^Arena) -> bool {
		b := strings.builder_make()
		strings.write_string(&b, "fn f(obj, i64) obj {\nb0:\n    v1 = call sl_alloc(i64 24, obj &lab_drop_f) obj effects(runtime, fresh)\n")
		for i in 0 ..< others do fmt.sbprintfln(&b, "    store8 p0 + %d, p1", 8 * i)
		strings.write_string(&b, "    store8 v1 + 16, p1\n    return v1\n}\n")
		program := must(program_of({function_of(strings.to_string(b), arena)}))
		program.runtime = true
		must(lower(program))
		cleared, found := cleared_in(program.functions[0], 24)
		if !found do panic("the object isn't made by a function for its kind")
		return cleared != 0
	}
	for others in ([]int{0, 100, 198, 199}) do testing.expectf(t, !is_cleared_after(others, &memory), "it's cleared with %d others before the store to it", others)
	for others in ([]int{200, 201, 300}) do testing.expectf(t, is_cleared_after(others, &memory), "it isn't cleared with %d others before the store to it", others)
}
