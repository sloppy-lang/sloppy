package opt

import "core:strconv"
import "core:strings"

// The usual way through some of the runtime's functions: an object off the free list of its size, text that fits in what a builder has, a count of what's never
// counted. They're most of what a program calls there, and each does less than the call and what the function has to find out first.
//
// Each does what the runtime's function of that name does, in rt/core, for as long as nothing special is needed. If something is, it's the runtime's own function that's
// called, which starts over, so nothing has been changed by then. tests/writers has a test that does the same things in both ways and compares all of what they
// leave.
//
// To compare two strings needs nothing special. Most are compared with a literal, and then how long that is and what's in it is known here.
//
// A new object is made by a function of the program's own for each kind there is: a size class and the words that have to be cleared. There are about a hundred
// in a large program, and what's left to give is what drops it, so calling one takes less code than calling the runtime.

// The usual way through some of the runtime's functions, as bodies to put where they're called. What's made of it is in the arena, and stays there. `bodies` has
// one for each of the program's functions, and goes on having that.
Quick_Ways :: struct {
	program:     ^Program,
	bodies:      ^[dynamic]Body,
	arena:       ^Arena,

	// Which function or body there is by now for what, as `by_name` in the program has them.
	objects:     map[Object_Kind]u32,
	ways:        map[Way_Kind]u32,
	comparisons: map[Comparison_Kind]u32,
}

@(private = "file")
Object_Kind :: struct {
	size_class: i64,
	cleared:    u64, // the words after its head that have to be cleared, a bit for each
}

@(private = "file")
Way_Kind :: struct {
	name:   string, // of the runtime's function
	number: i64, // how large what it makes is, or how many times it does something
}

@(private = "file")
Comparison_Kind :: struct {
	asked:   Asked,
	literal: string, // the name of the literal that one of the strings is, or ""
	second:  bool, // whether that's the second one
}

// Has the calls that there's a quicker way for go to it. A function of the program's own makes a new object then, or retains one several times at once. For
// another it's a body without a function, so once what's to be inlined is, `settle_quick` leaves the calls to the runtime.
point_quick :: proc(quick: ^Quick_Ways, f: ^Function) -> Problem {
	if quick.program.runtime {
		for b in f.order.items do join_retains(quick, f, get_block(f, b))
	}
	for b in f.order.items {
		code := get_block(f, b).code.items
		for id, i in code do if get(f, id).op == .Call do point_call(quick, f, code, i) or_return
	}
	return nil
}

settle_quick :: proc(quick: ^Quick_Ways, f: ^Function) {
	for &call in f.calls.items {
		if call.to != NO_FUNCTION && quick.program.functions[call.to] == nil do call.to = NO_FUNCTION
	}
}

// The runtime's functions that there's a way through, and those that one calls.
@(private = "file", rodata)
ALLOC := Lab_Sig{name = "sl_alloc", result = .Obj, count = 2, params = {0 = .I64, 1 = .Obj}}
@(private = "file", rodata)
ALLOC_MORE := Lab_Sig{name = "sl_alloc_more", result = .Obj, count = 3, params = {0 = .I64, 1 = .I64, 2 = .Obj}}
@(private = "file", rodata)
RETAIN_SLOW := Lab_Sig{name = "sl_retain_slow", result = .Void, count = 1, params = {0 = .Obj}}
@(private = "file", rodata)
RELEASE_SLOW := Lab_Sig{name = "sl_release_slow", result = .Void, count = 1, params = {0 = .Obj}}
@(private = "file", rodata)
BUILDER_INIT := Lab_Sig{name = "sl_b_init", result = .Void, count = 1, params = {0 = .Obj}}
@(private = "file", rodata)
BUILDER_STRING := Lab_Sig{name = "sl_b_string", result = .Void, count = 2, params = {0 = .Obj, 1 = .Obj}}
@(private = "file", rodata)
COPY := Lab_Sig{name = "memcpy", result = .Obj, count = 3, params = {0 = .Obj, 1 = .Obj, 2 = .I64}}
@(private = "file", rodata)
COMPARE := Lab_Sig{name = "memcmp", result = .I64, count = 3, params = {0 = .Obj, 1 = .Obj, 2 = .I64}}

// What's asked of two strings: whether the first one is the second, or starts or ends with it.
@(private = "file")
Asked :: enum u8 {Equal, Starts, Ends}
@(private = "file", rodata)
ASKING := [Asked]Lab_Sig {
	.Equal  = {name = "sl_string_eq", result = .Bool, count = 2, params = {0 = .Str, 1 = .Str}},
	.Starts = {name = "sl_string_starts_with", result = .Bool, count = 2, params = {0 = .Str, 1 = .Str}},
	.Ends   = {name = "sl_string_ends_with", result = .Bool, count = 2, params = {0 = .Str, 1 = .Str}},
}

// Has one call go to a quicker way, if there's one.
@(private = "file")
point_call :: proc(quick: ^Quick_Ways, f: ^Function, code: []Id, at: int) -> Problem {
	calls :: proc(call: ^Call, sig: ^Lab_Sig) -> bool {
		return same_name(call.sig.name, sig.name) && misfit(call, sig) == ""
	}
	call := get_call(f, get(f, code[at]))
	if call.to != NO_FUNCTION || !strings.has_prefix(string(call.sig.name), "sl_") do return nil
	for &sig, asked in ASKING do if calls(call, &sig) do call.to = comparison(quick, f, call, asked)
	if !quick.program.runtime do return nil // which may count and allocate in another way
	larger := calls(call, &ALLOC_MORE)
	switch {
	case larger, calls(call, &ALLOC):
		size, known := constant_of(f, call.args[0])
		if !known || size < OBJECT_START || size % 8 != 0 || size > (SIZE_CLASSES - 1) * SIZE_STEP do return nil
		more: i64
		if larger {
			more, known = constant_of(f, call.args[1])
			if !known {
				call.to = way(quick, &ALLOC_MORE, size, make_larger)
				return nil
			}
		}
		if more < 0 || more > (SIZE_CLASSES - 1) * SIZE_STEP - size do return nil
		cleared := words_before(size) &~ written_after(f, code, at, size)
		call.to = object(quick, (size + more + SIZE_STEP - 1) / SIZE_STEP, cleared) or_return
		// What drops it is all that's left to give. A module can have declared what this gives as a word, and then it goes on being one.
		drop := larger ? 2 : 1
		sig := arena_new(f.arena, Lab_Sig)
		sig^ = {name = quick.program.functions[call.to].sig.name, result = call.sig.result, count = 1}
		sig.params[0] = call.sig.params[drop]
		call.args[0] = call.args[drop]
		call.sig = sig
	case calls(call, &RETAIN_SLOW): call.to = way(quick, &RETAIN_SLOW, 0, count_slow)
	case calls(call, &RELEASE_SLOW): call.to = way(quick, &RELEASE_SLOW, 0, count_slow)
	case calls(call, &BUILDER_INIT): call.to = way(quick, &BUILDER_INIT, 0, start_builder)
	case calls(call, &BUILDER_STRING): call.to = way(quick, &BUILDER_STRING, 0, add_string)
	}
	return nil
}

// A bit for each word after the head of an object that's this large.
@(private = "file")
words_before :: proc(size: i64) -> u64 {
	return (u64(1) << uint((size - OBJECT_START) / 8)) - 1
}

// Several counts of an object in one block become one, where the first of them is. That looks once whether it's null and what its flags are, and changes the
// count once.
//
// So the others come sooner than they did. The first one looks at the object anyway, so nothing is read that wasn't. And nobody can tell, as nothing that minds
// counts may be between: it could see that the object is counted more often already, or let go of it.
@(private = "file")
join_retains :: proc(quick: ^Quick_Ways, f: ^Function, block: ^Block) {
	MOST :: 4 // hardly any program has five, and each number is a function
	KEPT :: 16 // objects, so that a block of thousands isn't gone through again for each
	Group :: struct {
		object: Id,
		call:   Id, // which of the function's calls the first of them is
		times:  i64,
	}
	groups: [dynamic; KEPT]Group
	stay := 0
	each_inst: for id in block.code.items {
		inst := get(f, id)
		if inst.op == .Call && string(get_call(f, inst).sig.name) == COUNTING[0] {
			counted := get_call(f, inst).args[0]
			for &group, i in groups {
				if group.object != counted do continue
				if group.times < MOST {
					group.times += 1
					first := &f.calls.items[group.call]
					first.to = retains(quick, group.times)
					first.sig = &quick.program.functions[first.to].sig
					inst.op = .Nothing
					continue each_inst
				}
				ordered_remove(&groups, i)
				break
			}
			if len(groups) == KEPT do ordered_remove(&groups, 0)
			append(&groups, Group{counted, inst.c, 1})
		} else if len(groups) > 0 && minds_counts(f, inst) do clear(&groups)
		block.code.items[stay] = id
		stay += 1
	}
	block.code.items = block.code.items[:stay]
}

// What a call can go to.

// Another function of the program's, or a body without one.
@(private = "file")
add_way :: proc(quick: ^Quick_Ways, f: ^Function, body: Body) -> u32 {
	at := u32(len(quick.program.functions))
	append(&quick.program.functions, f)
	if f != nil && string(f.sig.name) not_in quick.program.by_name do quick.program.by_name[string(f.sig.name)] = at
	resize(quick.bodies, int(at))
	append(quick.bodies, body)
	return at
}

// The function that makes an object of this kind.
@(private = "file")
object :: proc(quick: ^Quick_Ways, size_class: i64, cleared: u64) -> (at: u32, problem: Problem) {
	kind := Object_Kind{size_class, cleared}
	if made, there := quick.objects[kind]; there do return made, nil
	digits: [2][20]u8
	name := strings.concatenate({"lab_object_", strconv.write_int(digits[0][:], size_class, 10), "_", strconv.write_uint(digits[1][:], cleared, 16)})
	sig := Lab_Sig{name = arena_text(quick.arena, name), result = .Obj, count = 1, params = {0 = .Obj}}
	is, goes_in := new_function(quick.arena, sig), new_function(quick.arena, sig)
	is.effects, goes_in.effects = {.Runtime, .Fresh}, {.Runtime, .Fresh}
	is.kept = false
	make_object(is, size_class, cleared, nil)
	make_object(goes_in, size_class, cleared, &is.sig)
	tidy(is) or_return
	at = add_way(quick, is, body_of(goes_in, false))
	quick.objects[kind] = at
	return at, nil
}

// The body for one of the runtime's functions, which `write_way` makes.
@(private = "file")
way :: proc(quick: ^Quick_Ways, sig: ^Lab_Sig, number: i64, write_way: proc(f: ^Function, number: i64)) -> u32 {
	kind := Way_Kind{string(sig.name), number}
	if made, there := quick.ways[kind]; there do return made
	is := new_function(quick.arena, sig^)
	write_way(is, number)
	at := add_way(quick, nil, body_of(is, false))
	quick.ways[kind] = at
	return at
}

// The body that compares two strings, where one can be a literal.
@(private = "file")
comparison :: proc(quick: ^Quick_Ways, f: ^Function, call: ^Call, asked: Asked) -> u32 {
	text, second := literal_text(f, call.args[1])
	known := second
	if !known && asked == .Equal do text, known = literal_text(f, call.args[0])
	kind := Comparison_Kind{asked, known ? string(name_of(f, call.args[second ? 1 : 0])) : "", second}
	if made, there := quick.comparisons[kind]; there do return made
	is := new_function(quick.arena, ASKING[asked])
	if known do compare_to_text(is, asked, second, text)
	else do compare_strings(is, asked)
	body := body_of(is, false)
	// With a text it's about 20 bytes longer than the call, and mostly over once the length is looked at. So it's worth that wherever it isn't cold, and this is
	// what the largest of them needs. With two strings that nobody knows it's for the rules to say.
	if known do body.spare = 8
	at := add_way(quick, nil, body)
	quick.comparisons[kind] = at
	return at
}

// The function that counts an object so many times.
@(private = "file")
retains :: proc(quick: ^Quick_Ways, times: i64) -> u32 {
	kind := Way_Kind{COUNTING[0], times}
	if made, there := quick.ways[kind]; there do return made
	digits: [20]u8
	name := arena_text(quick.arena, strings.concatenate({COUNTING[0], "_", strconv.write_int(digits[:], times, 10)}))
	is := new_function(quick.arena, {name = name, result = .Void, count = 1, params = {0 = .Obj}})
	is.effects = effects_of(&Lab_Sig{name = "lab_retain", result = .Void, count = 1, params = {0 = .Obj}})
	is.kept = false
	retain_often(is, times)
	body := body_of(is, false)
	body.any_loop = true // as that of a single one
	at := add_way(quick, is, body)
	quick.ways[kind] = at
	return at
}

// The ways themselves.

// A function that's made here, a block at a time.
@(private = "file")
Maker :: struct {
	f:  ^Function,
	at: Block_Id,
}

@(private = "file")
param :: proc(m: ^Maker, i: int) -> Id {
	return floating(m.f, {op = .Param, kind = kind_of(m.f.sig.params[i]), imm = i64(i)})
}

@(private = "file")
word :: proc(m: ^Maker, v: i64) -> Id {
	return constant(m.f, v)
}

// One of the runtime's variables, of this thread. What's static in its source has this name in the kit.
@(private = "file")
variable :: proc(m: ^Maker, name: cstring) -> Id {
	return floating(m.f, {op = .Symbol, kind = .Address, flags = {.Thread}}, name)
}

@(private = "file")
combine :: proc(m: ^Maker, op: Op, a, b: Id) -> Id {
	inst := Inst{op = op, kind = has(op, {.Compares}) ? .Bool : op == .Add ? get(m.f, a).kind : .Word, a = a, b = b}
	is := fold(m.f, &inst)
	return is != NONE ? is : add_inst(m.f, m.at, inst)
}

@(private = "file")
load :: proc(m: ^Maker, from: Id, imm: i64, width: u8 = 8, kind := Kind.Word) -> Id {
	inst := Inst{op = .Load, kind = kind, width = width, a = from, imm = imm}
	fold(m.f, &inst)
	return add_inst(m.f, m.at, inst)
}

@(private = "file")
store :: proc(m: ^Maker, to: Id, imm: i64, value: Id, width: u8 = 8) {
	inst := Inst{op = .Store, width = width, a = to, b = value, imm = imm}
	fold(m.f, &inst)
	add_inst(m.f, m.at, inst)
}

// Adds this to what's there.
@(private = "file")
count :: proc(m: ^Maker, place: Id, change: i64, width: u8) {
	by := word(m, change)
	store(m, place, 0, combine(m, .Add, load(m, place, 0, width), by), width)
}

@(private = "file")
next_block :: proc(m: ^Maker, cold := false) -> Block_Id {
	b := new_block(m.f)
	get_block(m.f, b).cold = cold
	push(m.f.arena, &m.f.order, b)
	return b
}

@(private = "file")
branch :: proc(m: ^Maker, on: Id, yes, no: Block_Id) {
	add_inst(m.f, m.at, {op = .Branch, a = on})
	get_block(m.f, m.at).out = {{to = yes}, {to = no}}
}

@(private = "file")
give :: proc(m: ^Maker, value: Id = NONE) {
	add_inst(m.f, m.at, {op = .Return, a = value})
}

@(private = "file")
call_runtime :: proc(m: ^Maker, sig: ^Lab_Sig, effects: Effects, args: ..Id) -> Id {
	given := arena_some(m.f.arena, Id, len(args))
	copy(given, args)
	call := new_call(sig, raw_data(given))
	call.effects = effects
	push(m.f.arena, &m.f.calls, call)
	return add_inst(m.f, m.at, {op = .Call, kind = kind_of(sig.result), c = Id(len(m.f.calls.items) - 1)})
}

// The first block on the list of its size class becomes an object, with the words cleared after its head that have a bit in `cleared`. What's left then is where
// there's no block, or the class has no list, and for that there has to be another way to one.
@(private = "file")
take_block :: proc(m: ^Maker, size_class, drop: Id, cleared: u64) {
	known := get(m.f, size_class).op == .Const
	look := known ? m.at : next_block(m)
	take, none_there := next_block(m), next_block(m, cold = true)
	if !known do branch(m, combine(m, .Ult, size_class, word(m, SIZE_CLASSES)), look, none_there)

	m.at = look
	by := combine(m, .Shl, size_class, word(m, 3))
	list := combine(m, .Add, variable(m, "sl_free_lists.sloppy"), by)
	object := load(m, list, 0, 8, .Address)
	branch(m, combine(m, .Ne, object, constant(m.f, 0, .Address)), take, none_there)

	m.at = take
	count(m, variable(m, "sl_alloc_count.sloppy"), 1, 8)
	store(m, list, 0, load(m, object, 0, 8, .Address)) // a free block starts with where the next one is
	by = combine(m, .Shl, size_class, word(m, 2))
	count(m, combine(m, .Add, variable(m, "sl_free_counts.sloppy"), by), -1, 4)
	one := word(m, 1)
	store(m, object, 0, combine(m, .Or, combine(m, .Shl, size_class, word(m, 8 * OBJECT_CLASS)), one)) // and a count of 1, and no flags
	store(m, object, OBJECT_DROP, drop)
	for i in 0 ..< i64(64) do if cleared >> uint(i) & 1 != 0 do store(m, object, OBJECT_START + 8 * i, word(m, 0))
	give(m, object)

	m.at = none_there
}

// An object of a kind, whose size class is known. A copy that goes where one is made has the function itself to ask, which is shorter.
@(private = "file")
make_object :: proc(f: ^Function, size_class: i64, cleared: u64, itself: ^Lab_Sig) {
	m := Maker{f = f}
	drop := param(&m, 0)
	take_block(&m, word(&m, size_class), drop, cleared)
	if itself != nil {
		give(&m, call_runtime(&m, itself, {.Runtime, .Fresh}, drop))
		return
	}
	size: i64 = OBJECT_START // up to the last word that's cleared
	for left := cleared; left != 0; left >>= 1 do size += 8
	first, more := word(&m, size), word(&m, size_class * SIZE_STEP - size)
	give(&m, call_runtime(&m, &ALLOC_MORE, {.Runtime, .Fresh}, first, more, drop))
}

// sl_alloc_more where how much more it is isn't known.
@(private = "file")
make_larger :: proc(f: ^Function, size: i64) {
	m := Maker{f = f}
	more, drop := param(&m, 1), param(&m, 2)
	by := word(&m, SIZE_SHIFT)
	size_class := combine(&m, .Shr, combine(&m, .Add, more, word(&m, size + SIZE_STEP - 1)), by)
	take_block(&m, size_class, drop, words_before(size))
	give(&m, call_runtime(&m, &ALLOC_MORE, {.Runtime, .Fresh}, word(&m, size), more, drop))
}

// Both slow paths leave an immortal object alone. Leave every other case,
// including a last release, to the runtime.
@(private = "file")
count_slow :: proc(f: ^Function, _: i64) {
	m := Maker{f = f}
	counted, done := next_block(&m, cold = true), next_block(&m)
	none, immortal := word(&m, 0), word(&m, OBJECT_IMMORTAL)
	branch(&m, combine(&m, .Ne, combine(&m, .And, load(&m, param(&m, 0), OBJECT_FLAGS, 2), immortal), none), done, counted)
	m.at = counted
	call_runtime(&m, &f.sig, effects_of(&f.sig), param(&m, 0))
	give(&m)
	m.at = done
	give(&m)
}

// So many counts of an object, as that many `sl_retain` in runtime/sloppy.h: none of null, and none of one that's never let go of. One that's shared with other
// threads is counted by the runtime, once for each.
@(private = "file")
retain_often :: proc(f: ^Function, times: i64) {
	m := Maker{f = f}
	object := param(&m, 0)
	there, plain, flagged, counted, done := next_block(&m), next_block(&m), next_block(&m), next_block(&m, cold = true), next_block(&m)
	branch(&m, combine(&m, .Ne, object, constant(f, 0, .Address)), there, done)
	m.at = there
	flags := load(&m, object, OBJECT_FLAGS, 2)
	branch(&m, combine(&m, .Eq, flags, word(&m, 0)), plain, flagged)
	m.at = plain
	count(&m, object, times, 4)
	give(&m)
	m.at = flagged
	none := word(&m, 0)
	branch(&m, combine(&m, .Eq, combine(&m, .And, flags, word(&m, OBJECT_IMMORTAL)), none), counted, done)
	m.at = counted
	for _ in 0 ..< times do call_runtime(&m, &RETAIN_SLOW, effects_of(&RETAIN_SLOW), object)
	give(&m)
	m.at = done
	give(&m)
}

@(private = "file")
start_builder :: proc(f: ^Function, _: i64) {
	m := Maker{f = f}
	builder := param(&m, 0)
	store(&m, builder, BUILDER_TEXT, combine(&m, .Add, builder, word(&m, BUILDER_SMALL)))
	store(&m, builder, BUILDER_END, word(&m, 0))
	store(&m, builder, BUILDER_ROOM, word(&m, BUILDER_SMALL_SIZE))
	store(&m, builder, BUILDER_SHOWING, word(&m, 0))
	give(&m)
}

// A string's text at the end of a builder's, where there's room for it and for one byte more.
@(private = "file")
add_string :: proc(f: ^Function, _: i64) {
	m := Maker{f = f}
	builder, added := param(&m, 0), param(&m, 1)
	length := load(&m, added, STRING_LENGTH)
	end := load(&m, builder, BUILDER_END)
	now := combine(&m, .Add, end, length)
	fits, ask := next_block(&m), next_block(&m, cold = true)
	branch(&m, combine(&m, .Lt, now, load(&m, builder, BUILDER_ROOM)), fits, ask)
	m.at = fits
	to := combine(&m, .Add, load(&m, builder, BUILDER_TEXT, 8, .Address), end)
	from := load(&m, added, STRING_BYTES, 8, .Address)
	call_runtime(&m, &COPY, effects_of(&COPY), to, from, length)
	store(&m, builder, BUILDER_END, now)
	give(&m)
	m.at = ask
	call_runtime(&m, &BUILDER_STRING, effects_of(&BUILDER_STRING), builder, added)
	give(&m)
}

// Whether so many bytes are the same at two places. Of none they are, and nothing is read there, so it doesn't matter that an empty string can have no place: the
// C asks for that first as memcmp may only be given one.
@(private = "file")
same_bytes :: proc(m: ^Maker, a, b, length: Id) -> Id {
	compared := call_runtime(m, &COMPARE, effects_of(&COMPARE), a, b, length)
	none := word(m, 0)
	low := add_inst(m.f, m.at, {op = .Extend, kind = .Word, width = 4, a = compared}) // it gives an int
	return combine(m, .Eq, low, none)
}

@(private = "file")
compare_strings :: proc(f: ^Function, asked: Asked) {
	m := Maker{f = f}
	whole, part := param(&m, 0), param(&m, 1)
	two := asked == .Equal ? next_block(&m) : m.at
	fits, differ := next_block(&m), next_block(&m)
	if asked == .Equal { // which a string is to itself, and that's soon said
		one := next_block(&m)
		branch(&m, combine(&m, .Eq, whole, part), one, two)
		m.at = one
		give(&m, constant(f, 1, .Bool))
	}
	m.at = two
	length, all := load(&m, part, STRING_LENGTH), load(&m, whole, STRING_LENGTH)
	branch(&m, combine(&m, asked == .Equal ? .Eq : .Le, length, all), fits, differ)
	m.at = differ
	give(&m, constant(f, 0, .Bool))
	m.at = fits
	from := load(&m, whole, STRING_BYTES, 8, .Address)
	if asked == .Ends do from = combine(&m, .Add, from, combine(&m, .Sub, all, length))
	give(&m, same_bytes(&m, from, load(&m, part, STRING_BYTES, 8, .Address), length))
}

// The same where one of them is a literal whose text is known: the second, or the first where it doesn't matter which.
@(private = "file")
compare_to_text :: proc(f: ^Function, asked: Asked, second: bool, text: string) {
	m := Maker{f = f}
	size := i64(len(text))
	given, literal := param(&m, second ? 0 : 1), param(&m, second ? 1 : 0)
	length := word(&m, size)
	if asked != .Equal && size == 0 {
		give(&m, constant(f, 1, .Bool))
		return
	}
	all := load(&m, given, STRING_LENGTH)
	fits := combine(&m, asked == .Equal ? .Eq : .Le, length, all)
	if size == 0 {
		give(&m, fits)
		return
	}
	look, differ := next_block(&m), next_block(&m)
	branch(&m, fits, look, differ)
	m.at = differ
	give(&m, constant(f, 0, .Bool))
	m.at = look
	from := load(&m, given, STRING_BYTES, 8, .Address)
	if asked == .Ends do from = combine(&m, .Add, from, all)
	at := asked == .Ends ? -size : 0
	if size > 16 {
		if at != 0 do from = combine(&m, .Add, from, word(&m, at))
		give(&m, same_bytes(&m, from, load(&m, literal, STRING_BYTES, 8, .Address), length))
		return
	}
	// Whether the bytes of the text from `first` on are those of the string.
	same :: proc(m: ^Maker, from: Id, at: i64, text: string, first: int, width: int) -> Id {
		is: i64
		for i in 0 ..< width do is |= i64(text[first + i]) << uint(8 * i)
		there := word(m, is)
		return combine(m, .Eq, load(m, from, at + i64(first), u8(width)), there)
	}
	// One read if it takes in all of the text, or two of the widest that aren't longer than it. The second ends where the text does, so some of the bytes can be in
	// both.
	width := len(text) >= 8 ? 8 : len(text) >= 4 ? 4 : len(text) >= 2 ? 2 : 1
	if len(text) > width {
		rest := next_block(&m)
		branch(&m, same(&m, from, at, text, 0, width), rest, differ)
		m.at = rest
	}
	give(&m, same(&m, from, at, text, len(text) - width, width))
}

// Which words of a new object the program writes itself before anybody can look at them, a bit for each after its head. They're found by going on from the call
// that makes the object, up to the end of its block at most.
//
// Nobody else has the object's address when the call comes back. So until it's put somewhere, in the object itself or anywhere else, a load can only come to the
// object by an address that's made of it, and a call only if it's given one.
@(private = "file")
written_after :: proc(f: ^Function, code: []Id, at: int, size: i64) -> u64 {
	FAR :: 200 // a block can be long, and have many of these
	w := Written{f = f, size = size}
	append(&w.places, Place_In{code[at], 0})
	for i := at + 1; i + 1 < len(code) && i <= at + FAR && (w.written | w.read) != words_before(size); i += 1 {
		if !look_at(&w, code[i]) do break
	}
	return w.written
}

@(private = "file")
Written :: struct {
	f:             ^Function,
	size:          i64,
	places:        [dynamic]Place_In,
	written, read: u64,
	elsewhere:     bool, // it's been put somewhere, so what's loaded or given from here on can be its address
}

// What can be an address in the object, and where in it that is, or -1 if that isn't known.
@(private = "file")
Place_In :: struct {
	address: Id,
	at:      i64,
}

@(private = "file")
place_in :: proc(w: ^Written, id: Id) -> (at: i64, is: bool) {
	for place in w.places do if place.address == id do return place.at, true
	return -1, false
}

// The words after the head that so many bytes there are in.
@(private = "file")
words_at :: proc(w: ^Written, at: i64, width: u8) -> (some: u64) {
	for word := at / 8; word <= (at + i64(width) - 1) / 8; word += 1 {
		if word >= OBJECT_START / 8 && word < w.size / 8 do some |= u64(1) << uint(word - OBJECT_START / 8)
	}
	return some
}

// Whether what comes after this one is to be looked at too.
@(private = "file")
look_at :: proc(w: ^Written, id: Id) -> bool {
	inst := get(w.f, id)
	from, is_place := place_in(w, inst.a)
	at := from >= 0 ? from + inst.imm : -1
	#partial switch inst.op {
	case .Load:
		if is_place && at < 0 do return false
		if is_place do w.read |= words_at(w, at, inst.width) &~ w.written
		if w.elsewhere do append(&w.places, Place_In{id, -1})
	case .Store:
		_, kept := place_in(w, inst.b)
		w.elsewhere ||= kept
		if is_place && at >= 0 && at % 8 == 0 && inst.width == 8 do w.written |= words_at(w, at, 8) &~ w.read
	case .Call, .Call_Ptr:
		call := get_call(w.f, inst)
		told := is_place
		for arg in call.args[:call.sig.count] {
			_, given := place_in(w, arg)
			told ||= given
		}
		if told || w.elsewhere && call.effects & ANYTHING != {} do return false
		if w.elsewhere do append(&w.places, Place_In{id, -1})
	case .Swap, .Swap_Add, .Cas: return false
	case:
		if inst.op == .Add && from >= 0 {
			if by, known := constant_of(w.f, inst.b); known && by >= 0 && by < 1 << 20 {
				append(&w.places, Place_In{id, from + by})
				return true
			}
		}
		taken := false
		for ids in takes(w.f, inst) do for used in ids do if used != NONE {
			_, is := place_in(w, used)
			taken ||= is
		}
		if taken && !has(inst.op, {.Compares}) do append(&w.places, Place_In{id, -1})
	}
	return true
}
