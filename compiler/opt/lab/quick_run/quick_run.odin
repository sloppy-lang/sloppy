// Does the same things by the quick ways that `lower` puts into a program and by the runtime they stand for, from the same state, and compares all of what each
// leaves: the free lists and their counts, the chunk, how many objects were made, and every byte of the memory they're in.
//
// The program is the table that `lab quick` writes, which says what's in the module that it saves and calls `run`. It's linked with what a writer made of that
// module and with the kit's release runtime. In the compiler's folder:
//
//	lab quick quick.lab quick_run.odin
//	odin build quick_run.odin -file -collection:opt=opt -build-mode:obj -use-single-module -out:quick_run.o        with -target:linux_arm64 for that
//	lab write quick.lab WRITER quick.o
//	cc quick_run.o quick.o KIT/runtime/runtime-release.o -lm -pthread -o quick_run
//
// All memory comes from here, so that both ways are given the same.
//
// To compare two strings leaves nothing. So there it's what comes out that's compared, for strings that are nearly the same, and each is next to memory
// that can't be read.
package quick_run

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"

// A function that makes an object.
New :: struct {
	name:       string,
	make:       proc "c" (drop: rawptr, value, more: u64) -> rawptr,
	size, more: int, // `more` is -1 where the function is told
	written:    u64, // which words after the head it writes the value to
	itself:     bool, // or whoever calls it does
}

Comparison :: struct {
	name:        string,
	quick, by_runtime: proc "c" (a, b: ^String) -> bool,
	literal:     ^String, // the one it's with, or nil for any string
	second:      bool, // whether that's the second one
}

// A literal, and the function that adds it to the end of a builder's text.
Literal :: struct {
	is:  ^String,
	add: proc "c" (builder: ^Builder),
}

// How the runtime has these.
Head :: struct {
	count:      u32,
	flags:      u16,
	size_class: u16,
	drop:       rawptr,
}
String :: struct {
	head:   Head,
	length: int,
	bytes:  [^]u8,
}
Builder :: struct {
	text:      [^]u8,
	end, room: int,
	showing:   rawptr,
	small:     [112]u8,
}
IMMORTAL :: 2 // of the flags
SIZE_CLASSES :: 16

@(default_calling_convention = "c")
foreign {
	// What a writer made.
	retain_quickly :: proc(object: rawptr) ---
	release_quickly :: proc(object: rawptr) ---
	retain_2 :: proc(object: rawptr) ---
	retain_3 :: proc(object: rawptr) ---
	retain_4 :: proc(object: rawptr) ---
	start_quickly :: proc(builder: ^Builder) ---
	add_quickly :: proc(builder: ^Builder, added: ^String) ---

	// The runtime. What's static in its source has these names in the kit.
	sl_alloc :: proc(size: uint, drop: rawptr) -> rawptr ---
	sl_alloc_more :: proc(size, more: uint, drop: rawptr) -> rawptr ---
	sl_retain_slow :: proc(object: rawptr) ---
	sl_release_slow :: proc(object: rawptr) ---
	sl_b_init :: proc(builder: ^Builder) ---
	sl_b_string :: proc(builder: ^Builder, added: ^String) ---
	sl_string_eq :: proc(a, b: ^String) -> bool ---
	sl_string_starts_with :: proc(whole, part: ^String) -> bool ---
	sl_string_ends_with :: proc(whole, part: ^String) -> bool ---
	@(thread_local, link_name = "sl_free_lists.sloppy")
	lists: [SIZE_CLASSES]rawptr
	@(thread_local, link_name = "sl_free_counts.sloppy")
	counts: [SIZE_CLASSES]u32
	@(thread_local, link_name = "sl_alloc_count.sloppy")
	made_so_far: u64
	@(thread_local, link_name = "sl_chunk_at.sloppy")
	chunk_at: uintptr
	@(thread_local, link_name = "sl_chunk_end.sloppy")
	chunk_end: uintptr
}

// Where memory comes from: one place for what's tried, and another for Odin, which asks the C library for some of its own.
Place :: struct($SIZE: int) #align (16) {
	bytes: [SIZE]u8,
	used:  int,
}
place: Place(256 << 10)
others: Place(1 << 20)
trying: bool

take :: proc "contextless" (place: ^Place($SIZE), size: uint) -> rawptr {
	needed := 16 + int(size + 15) &~ 15
	if needed > SIZE - place.used do panic_contextless("there's no more memory to give")
	block := place.bytes[place.used:][:needed]
	place.used += needed
	(^uint)(raw_data(block))^ = size
	return mem.set(raw_data(block[16:]), 0xDB, needed - 16) // whatever was there before isn't 0, as a program can't count on that
}

size_of_block :: proc "contextless" (block: rawptr) -> uint {
	return (^uint)(uintptr(block) - 16)^
}

// The module has the C library's functions for it, which come here.
@(export)
quick_malloc :: proc "c" (size: uint) -> rawptr {
	return trying ? take(&place, size) : take(&others, size)
}

@(export)
quick_calloc :: proc "c" (count, size: uint) -> rawptr {
	return mem.set(quick_malloc(count * size), 0, int(count * size))
}

@(export)
quick_realloc :: proc "c" (block: rawptr, size: uint) -> rawptr {
	is := quick_malloc(size)
	if block != nil do mem.copy_non_overlapping(is, block, int(min(size_of_block(block), size)))
	return is
}

@(export)
quick_free :: proc "c" (block: rawptr) {
}

@(export)
malloc_usable_size :: proc "c" (block: rawptr) -> uint {
	return block != nil ? size_of_block(block) : 0
}

State :: struct {
	lists:               [SIZE_CLASSES]rawptr,
	counts:              [SIZE_CLASSES]u32,
	made_so_far:         u64,
	chunk_at, chunk_end: uintptr,
	place:               Place(256 << 10),
}
before, by_runtime, quickly: State

keep :: proc(state: ^State) {
	state.lists, state.counts, state.made_so_far, state.chunk_at, state.chunk_end = lists, counts, made_so_far, chunk_at, chunk_end
	state.place.used = place.used
	copy(state.place.bytes[:place.used], place.bytes[:])
}

put_back :: proc(state: ^State) {
	lists, counts, made_so_far, chunk_at, chunk_end = state.lists, state.counts, state.made_so_far, state.chunk_at, state.chunk_end
	place.used = state.place.used
	copy(place.bytes[:place.used], state.place.bytes[:])
}

// What's between these two is done by the runtime, and what's between the second one and `compare` quickly, from the same state. Then it goes on from there.
begin :: proc() {
	keep(&before)
	trying = true
}

again :: proc() {
	keep(&by_runtime)
	put_back(&before)
}

checked: int

// Ends the program if the two ways gave or left something else. It was done by `what`, and `told` says with what.
compare :: proc(one, other: rawptr, what: string, told: ..u64) {
	checked += 1
	keep(&quickly)
	trying = false
	differs: string
	switch {
	case one != other: differs = "what it gives"
	case by_runtime.lists != quickly.lists: differs = "a list"
	case by_runtime.counts != quickly.counts: differs = "a list's count"
	case by_runtime.made_so_far != quickly.made_so_far: differs = "how many were made"
	case by_runtime.chunk_at != quickly.chunk_at || by_runtime.chunk_end != quickly.chunk_end: differs = "the chunk"
	case by_runtime.place.used != quickly.place.used: differs = "how much memory it took"
	case:
		used := by_runtime.place.used
		at := slice.prefix_length(by_runtime.place.bytes[:used], quickly.place.bytes[:used])
		if at == used do return
		into := at - int(uintptr(one) - uintptr(&place.bytes))
		differs = fmt.aprintf("the byte at %d, %d into what it gives: %d by the runtime, and %d", at, into, by_runtime.place.bytes[at], quickly.place.bytes[at])
	}
	fail("%s%v differs from the runtime in %s", what, told, differs)
}

fail :: proc(format: string, args: ..any) -> ! {
	fmt.printfln(format, ..args)
	os.exit(1)
}

state_of_numbers: u64 = 88172645463325252

next :: proc() -> u64 {
	state_of_numbers ~= state_of_numbers << 13
	state_of_numbers ~= state_of_numbers >> 7
	state_of_numbers ~= state_of_numbers << 17
	return state_of_numbers
}

below :: proc(n: int) -> int {
	return int((next() >> 32) * u64(n) >> 32)
}

// Some free blocks of each size, and what's left of a chunk: nothing, as much as one block needs or a little less, or plenty.
start :: proc() {
	START :: 6 << 10
	lists, counts = {}, {}
	for &b in place.bytes[:START] do b = u8(next())
	used := 0
	for size_class in 1 ..< SIZE_CLASSES {
		left := below(4)
		for _ in 0 ..< left {
			block := &place.bytes[used]
			(^rawptr)(block)^ = lists[size_class]
			lists[size_class] = block
			counts[size_class] += 1
			used += size_class * 16
		}
	}
	chunk_at = uintptr(&place.bytes[used])
	chunk_end = chunk_at + uintptr(below(2) != 0 ? 1024 : below(16) * 16)
	place.used = START
	made_so_far = u64(below(1000))
	object_count = 0
}

// How often something happened that has to, or this shows less than it seems to.
Happened :: enum {
	Off_List, From_Chunk, Last_Of_Chunk, New_Chunk, Too_Large, Kept, Not_Kept, Started, Fits, Just_Fits, Just_Not, Grows, Has_Grown, No_Text, Is_So, Not_So,
	Known_Fits, Known_Just_Fits, Known_Just_Not, Known_Zero, Several, Several_Flagged, Several_Of_None, Last, Shared_Last,
}
happened: [Happened]int
@(rodata)
HAPPENED := [Happened]string {
	.Off_List        = "an object off its list",
	.From_Chunk      = "one from the chunk, as its list was empty",
	.Last_Of_Chunk   = "the last block of a chunk",
	.New_Chunk       = "one from a new chunk",
	.Too_Large       = "one too large for the lists",
	.Kept            = "a count that's kept",
	.Not_Kept        = "one that isn't",
	.Started         = "a builder's start",
	.Fits            = "text that fits in a builder",
	.Just_Fits       = "text that just fits",
	.Just_Not        = "text that just doesn't",
	.Grows           = "text a builder has to grow for",
	.Has_Grown       = "text for one that has grown",
	.No_Text         = "no text",
	.Is_So           = "a string that's so",
	.Not_So          = "one that isn't",
	.Known_Fits      = "a literal that fits",
	.Known_Just_Fits = "a literal that just fits",
	.Known_Just_Not  = "a literal that just doesn't",
	.Known_Zero      = "a literal with a 0 in it",
	.Several         = "several counts of an object",
	.Several_Flagged = "several of one with flags",
	.Several_Of_None = "several of none",
	.Last            = "the last release",
	.Shared_Last     = "the last release of a shared object",
}

objects: [64]^Head // some of those that were made, to give back
object_count: int

give_back :: proc() {
	if object_count == 0 do return
	which := below(object_count)
	object := objects[which]
	object_count -= 1
	objects[which] = objects[object_count]
	size_class := object.size_class
	if size_class == 0 do return
	// Leave just one reference, and remove the made-up drop address before
	// anything can call it. The runtime has to put this block back itself.
	flags := u16(which & 1)
	object.count, object.flags, object.drop = 1, flags, nil
	happened[flags == 0 ? .Last : .Shared_Last] += 1
	begin()
	sl_release_slow(object)
	again()
	release_quickly(object)
	compare(object, object, "last sl_release_slow", u64(flags), u64(size_class))
}

make_one :: proc(is: New) {
	drop := rawptr(uintptr(next()))
	value := next()
	more := is.more < 0 ? below(300) : is.more
	size_class := (is.size + more + 15) / 16
	room := int(chunk_end - chunk_at)
	what: Happened
	switch {
	case size_class >= SIZE_CLASSES: what = .Too_Large
	case lists[size_class] != nil: what = .Off_List
	case room < size_class * 16: what = .New_Chunk
	case: what = room == size_class * 16 ? .Last_Of_Chunk : .From_Chunk
	}
	happened[what] += 1
	write :: proc(object: rawptr, is: New, value: u64) {
		words := ([^]u64)(uintptr(object) + size_of(Head))
		for word := 0; is.written >> uint(word) != 0; word += 1 do if is.written >> uint(word) & 1 != 0 do words[word] = value
	}
	begin()
	one := is.more != 0 ? sl_alloc_more(uint(is.size), uint(more), drop) : sl_alloc(uint(is.size), drop)
	write(one, is, value)
	again()
	other := is.make(drop, value, u64(more))
	if !is.itself do write(other, is, value)
	compare(one, other, is.name, u64(uintptr(drop)), value, u64(more))
	if object_count < len(objects) {
		objects[object_count] = (^Head)(other)
		object_count += 1
	}
}

count_one :: proc() {
	if object_count == 0 do return
	object := objects[below(object_count)]
	object.flags = u16(below(16))
	happened[object.flags & IMMORTAL != 0 ? .Not_Kept : .Kept] += 1
	begin()
	sl_retain_slow(object)
	again()
	retain_quickly(object)
	compare(object, object, "sl_retain_slow", u64(object.flags))
	begin()
	sl_release_slow(object)
	again()
	release_quickly(object)
	compare(object, object, "sl_release_slow", u64(object.flags))
	object.flags = 0
}

// As `sl_retain` in runtime/sloppy.h, which is what `lab_retain` is in a release.
retain :: proc(object: ^Head) {
	if object == nil do return
	if object.flags != 0 do sl_retain_slow(object)
	else do object.count += 1
}

count_several :: proc() {
	if object_count == 0 do return
	several := [?]proc "c" (object: rawptr){retain_2, retain_3, retain_4}
	some := objects[below(object_count)]
	object := below(4) != 0 ? some : nil
	times := 2 + below(3)
	some.flags = below(2) != 0 ? u16(below(16)) : 0
	happened[object == nil ? .Several_Of_None : some.flags != 0 ? .Several_Flagged : .Several] += 1
	begin()
	for _ in 0 ..< times do retain(object)
	again()
	several[times - 2](object)
	compare(object, object, "lab_retain", u64(some.flags), u64(times), object != nil ? 1 : 0)
	some.flags = 0
}

// What a builder has when it has grown.
GROWN :: 8192

build :: proc() {
	builder, added := (^Builder)(take(&place, size_of(Builder))), (^String)(take(&place, size_of(String)))
	text := ([^]u8)(take(&place, 10000))
	happened[.Started] += 1
	begin()
	sl_b_init(builder)
	again()
	start_quickly(builder)
	compare(builder, builder, "sl_b_init")
	if below(4) == 0 { // as one is that has grown before
		builder.text, builder.room = ([^]u8)(take(&place, GROWN)), GROWN
		builder.end = below(GROWN)
	}
	for grown := false; !grown; {
		large := builder.room == GROWN
		left := builder.room - builder.end - 1 // with room for the byte that ends it
		way := below(large ? 5 : 8)
		added.bytes = text[below(16):]
		switch way {
		case 0: added.length = 0
		case 1: added.length = left
		case 2: added.length = left + 1
		case 3: added.length = left + 1 + below(300)
		case: added.length = left > 0 ? below(left + 1) : 0
		}
		for &b in text[16:][:added.length] do b = u8(next())
		grown = added.length > left
		what: Happened
		switch {
		case added.length == 0: what = .No_Text
		case added.length == left: what = .Just_Fits
		case added.length == left + 1: what = .Just_Not
		case grown: what = .Grows
		case: what = large ? .Has_Grown : .Fits
		}
		happened[what] += 1
		told := [?]u64{u64(added.length), u64(builder.end), u64(builder.room)}
		begin()
		sl_b_string(builder, added)
		again()
		add_quickly(builder, added)
		compare(builder, builder, "sl_b_string", ..told[:])
	}
}

// A literal to the end of a builder's text by the function that knows it: where there's plenty of room, just enough, and a byte too little. The builder has its
// own small text or one that it has grown to.
add_literal :: proc(literal: Literal) {
	for room in ([]int{len(Builder{}.small), GROWN}) {
		for way in Happened.Known_Fits ..= Happened.Known_Just_Not {
			start()
			builder := (^Builder)(take(&place, size_of(Builder)))
			sl_b_init(builder)
			if room == GROWN do builder.text, builder.room = ([^]u8)(take(&place, GROWN)), GROWN
			last := room - 1 - literal.is.length // with room for the byte that ends it
			#partial switch way {
			case .Known_Fits: builder.end = below(last)
			case .Known_Just_Fits: builder.end = last
			case: builder.end = last + 1
			}
			happened[way] += 1
			if slice.contains(literal.is.bytes[:literal.is.length], 0) do happened[.Known_Zero] += 1
			told := [?]u64{u64(literal.is.length), u64(builder.end), u64(room)}
			begin()
			sl_b_string(builder, literal.is)
			again()
			literal.add(builder)
			compare(builder, builder, "sl_b_string of a literal", ..told[:])
		}
	}
}

// Memory that can be read and written, between some that can't.
readable: []u8

make_readable :: proc() {
	SIZE :: 64 << 10 // whole pages, however large one is
	all, wrong := virtual.reserve(3 * SIZE)
	if wrong == nil do wrong = virtual.commit(raw_data(all[SIZE:]), SIZE)
	if wrong != nil do fail("there's no memory to put strings in: %v", wrong)
	readable = all[SIZE:][:SIZE]
}

// Asks both ways about a string with this text and a literal, or the other way round. Its text starts where memory does that can be read, and then it ends
// where that does, so whoever reads any more than the text doesn't come back.
ask :: proc(is: Comparison, literal: ^String, text: string) {
	for at in ([]int{0, len(readable) - len(text)}) {
		copy(readable[at:], text)
		one := String{{count = 1}, len(text), raw_data(readable)[at:]}
		a, b := &one, literal
		if !is.second do a, b = b, a
		so := is.by_runtime(a, b)
		happened[so ? .Is_So : .Not_So] += 1
		checked += 1
		if is.quick(a, b) == so do continue
		fail("%s says %v by the runtime and %v quickly, of a string of %d bytes and %s literal of %d that's the %s one", is.name, so, !so, len(text),
			is.literal == nil ? "any" : "a known", literal.length, is.second ? "second" : "first")
	}
}

ask_all :: proc(is: Comparison, literal: ^String) {
	defer free_all()
	join :: proc(parts: ..string) -> string {return strings.concatenate(parts)}
	text := string(literal.bytes[:literal.length])
	front := strings.repeat("x", 1 + below(12))
	back := strings.repeat("y", 1 + below(12))
	for one in ([]string{text, join(front, text), join(text, back), join(front, text, back), join(text, text), front, ""}) {
		ask(is, literal, one)
		// And with any of its bytes another, by a bit.
		other := transmute([]u8)join(one)
		for &b in other {
			was := b
			b ~= 1 << uint(below(8))
			ask(is, literal, string(other))
			b = was
		}
	}
	for i in 0 ..< len(text) {
		ask(is, literal, text[:i])
		ask(is, literal, text[i:])
	}
	checked += 1
	if is.quick(literal, literal) != is.by_runtime(literal, literal) do fail("%s of a string and itself differs from the runtime", is.name)
}

run :: proc(made: []New, comparisons: []Comparison, literals: []Literal) {
	@(static) texts: [64 << 10]u8
	arena: mem.Arena
	mem.arena_init(&arena, texts[:])
	context.allocator = mem.arena_allocator(&arena)
	for _ in 0 ..< 60 {
		start()
		for is in made {
			if place.used > len(place.bytes) - (100 << 10) || below(40) == 0 do start()
			make_one(is)
			if below(3) == 0 do count_one()
			if below(3) == 0 do count_several()
			if below(3) == 0 do give_back()
		}
		for _ in 0 ..< 10 {
			start()
			build()
		}
	}
	for literal in literals do add_literal(literal)
	make_readable()
	for is in comparisons {
		if is.literal != nil do ask_all(is, is.literal)
		else do for literal in literals do ask_all(is, literal.is)
	}
	for times, what in happened {
		if times < 20 do fail("there was only %d times: %s", times, HAPPENED[what])
	}
	DONE :: "%d comparisons, by %d functions that make objects, %d that compare strings, %d that add a literal and seven others"
	fmt.printfln(DONE, checked, len(made), len(comparisons), len(literals))
}
