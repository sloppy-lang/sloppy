package lab

import "base:intrinsics"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import opt ".."

// Runs a module's functions as kit/lab.h says what each operation does. What that leaves open is made up from `garbage`: the bytes above a narrow number, a room
// before it's written, which NaN an operation makes. So a function whose outcome is another with other garbage isn't one that a writer can be held to.

Outcome :: struct {
	end:   End,
	seen:  u64, // see world_seen
	steps: u32,
	why:   string, // what's undefined, and where
}

Interpreter :: struct {
	module:     ^opt.Lab_Module,
	most_steps: u32, // after which a run takes too long
	world:      World,
	callees:    [dynamic]Callee, // every name in the module, functions first
	ids:        map[string]u32, // of a name, in `callees`
	called:     [][]u32, // for each function, and each instruction of it that names one: which
	outside_x:  [TABLE_COUNT]u32, // and those that `tab_x` has
	texts:      map[u64]struct{}, // where each text is that somebody can have the address of
	placed:     []Placed, // the data that never changes, in order
	using run:  Run,
}

// What's of one run, and begins anew with the next.
@(private = "file")
Run :: struct {
	steps:     u32,
	depth:     int, // how many functions are called and not back
	room_top:  int, // how much of `memory.frames` they have
	value_top: int, // and of `memory.values`
	garbage:   u64,
	end:       End,
	why:       string,
}

@(private = "file")
Callee :: struct {
	text:  string,
	own:   int, // which of the module's functions it is, or -1
	named: bool, // `name` is what it is. Otherwise it's one that the compiler knows, or nobody does
	name:  Name,
	data:  u64, // or it's no function but data that never changes, which is there
}

@(private = "file")
Placed :: struct {
	at: u64,
	is: ^Constant,
}

FUNCTION_BASE, FUNCTION_STEP :: 0x7E0000000000, 16 // where functions are said to be

@(private = "file")
VALUE_COUNT, FRAMES_SIZE, DEEPEST :: 1 << 17, 1 << 18, 200

// What functions get at, besides what world.odin has, and what the interpreter knows of it. There's one for a process, as there is of the memory that everyone
// shares, and it's only used by who holds `world_lock`.
@(private = "file")
memory: struct #align (16) {
	frames:    [FRAMES_SIZE / 8]u64,
	_:         [APART]u8,
	thread:    [THREAD_SIZE / 8]u64, // tls_data
	_:         [APART]u8,
	room:      [4]u64, // where a result of 32 bytes goes
	_:         [APART]u8,
	unwinding: u8,
	_:         [APART]u8,
	written:   [FRAMES_SIZE]bool, // which bytes of the frames were. Another writer may take each read of one that wasn't for another number
	values:    [VALUE_COUNT]u64,
}

// Ready to run each of them, as often as wanted. It's in `context.allocator`, and the module has to stay where it is.
interpreter :: proc(module: ^opt.Lab_Module) -> ^Interpreter {
	if !map_shared() do panic("the memory that everyone shares can't be where it has to")
	by := new(Interpreter)
	by.module, by.most_steps = module, 1 << 15
	by.world = new_world((^[THREAD_SIZE]u8)(&memory.thread), &memory.unwinding)
	by.world.user = by
	by.world.back = proc(world: ^World, function, word, address: u64) -> (result: u64, back: bool) {
		@(static, rodata)
		SIG := opt.Lab_Sig{name = "", result = .I64, count = 2, params = {0 = .I64, 1 = .Obj}}
		given := [?]u64{word, address}
		gives: [2]u64
		back = call_address((^Interpreter)(world.user), function, &SIG, &given[0], &gives)
		return gives[0], back
	}
	by.world.can_read = proc(world: ^World, address: u64, size: int) -> bool {
		by := (^Interpreter)(world.user)
		return size != 0 ? readable(by, address, size) : address in by.texts
	}

	for text in INPUT_TEXTS do by.texts[text_address(text)] = {}
	for &f, i in module.functions {
		id := id_of(by, f.sig.name)
		by.callees[id].own = i
	}
	by.called = make([][]u32, len(module.functions))
	for &f, i in module.functions {
		of := make([]u32, len(f.code))
		for &ins, pc in f.code {
			if ins.op == .Text do by.texts[text_address(ins.text[0])] = {}
			if ins.callee != nil {
				for kind, at in ins.callee.params[:min(ins.callee.count, 2)] do if kind == .Addr do by.texts[text_address(ins.text[at])] = {}
			}
			if ins.op == .Symbol do of[pc] = id_of(by, ins.text[0])
			else if ins.callee != nil && ins.op != .Call_Ptr && ins.callee.name != nil do of[pc] = id_of(by, ins.callee.name)
		}
		by.called[i] = of
	}
	for name, i in TABLE_NAMES do by.outside_x[i] = id_of(by, name)
	place_constants(by)
	return by
}

// Runs one of the functions, by its place in the module, with what its name says and the seed makes of that. Each call is written to `said`, if that's given.
interpret :: proc(by: ^Interpreter, #any_int function: int, seed, garbage: u64, said: ^strings.Builder = nil) -> Outcome {
	sync.guard(&world_lock)
	for id, i in by.outside_x do put_table(i, function_address(id))
	by.world.said = said
	world_begin(&by.world, seed)
	by.run = {garbage = mixed(garbage) | 1}
	memory.room = 0x5a5a5a5a5a5a5a5a

	f := &by.module.functions[function]
	name, is := read_name(string(f.sig.name))
	if !is || len(name.params) != int(f.sig.count) {
		return {end = .Undefined, why = fmt.aprintf("%s doesn't say what it's to be called with", f.sig.name)}
	}
	args: [opt.LAB_MAX_PARAMS]u64
	for letter, i in transmute([]u8)name.params {
		args[i] = world_input(&by.world, letter, u32(i), address_of(&memory.room))
		if letter == 'b' || letter == 'y' do cross(by, &args[i], .Bool, f.sig.params[i])
	}
	result: [2]u64
	back := run_function(by, function, &args[0], &result)
	return {back ? .Back : by.end, world_seen(&by.world, name, back, result, memory.room), by.steps, by.why}
}

@(private = "file")
text_address :: proc(text: cstring) -> u64 {
	return u64(uintptr(rawptr(text)))
}

@(private = "file")
function_address :: proc(id: u32) -> u64 {
	return FUNCTION_BASE + u64(id) * FUNCTION_STEP
}

// Which of the callees has this name. There's one from now on.
@(private = "file")
id_of :: proc(by: ^Interpreter, text: cstring) -> u32 {
	if id, had := by.ids[string(text)]; had do return id
	id := u32(len(by.callees))
	by.ids[string(text)] = id
	name, named := read_name(string(text))
	append(&by.callees, Callee{text = string(text), own = -1, named = named, name = name})
	return id
}

// Puts the data that never changes somewhere, with nothing right before or after each.
@(private = "file")
place_constants :: proc(by: ^Interpreter) {
	constants := constants_of(by.module)
	words := 0
	for &c in constants.all do words += len(c.bytes) / 8 + 2
	at := raw_data(make([]u64, words))
	by.placed = make([]Placed, len(constants.all))
	objects: [dynamic]Placed_Object
	for &c, i in constants.all {
		id := id_of(by, c.name)
		by.callees[id].data = address_of(at)
		by.placed[i] = {address_of(at), &c.is}
		if c.object do append(&objects, Placed_Object{address_of(at), c.closure})
		copy(([^]u8)(at)[:len(c.bytes)], c.bytes[:])
		at = at[len(c.bytes) / 8 + 2:]
	}
	by.world.constants = objects[:]
	// Each has the addresses of others, so they're all somewhere before those are written.
	for placed in by.placed {
		for address in placed.is.addresses[:] {
			to, data := data_symbol(&by.world, string(address.to))
			if !data {
				other := id_of(by, address.to)
				to = by.callees[other].data
				if to == 0 do to = function_address(other)
			}
			(^u64)(uintptr(placed.at + u64(address.at)))^ = to + u64(address.add)
		}
	}
}

// Which of them these bytes are in, and where in it, or nil.
@(private = "file")
constant_at :: proc(by: ^Interpreter, address: u64, size: int) -> (is: ^Constant, at: u32) {
	first, last := 0, len(by.placed) // of those that start after it
	for first < last {
		middle := (first + last) / 2
		if address < by.placed[middle].at do last = middle
		else do first = middle + 1
	}
	if first == 0 do return
	from := by.placed[first - 1]
	if address - from.at + u64(size) > u64(len(from.is.bytes)) do return
	return from.is, u32(address - from.at)
}

// What's made up where nothing says what it is.
@(private = "file")
anything :: proc(by: ^Interpreter) -> u64 {
	by.garbage ~= by.garbage << 13
	by.garbage ~= by.garbage >> 7
	by.garbage ~= by.garbage << 17
	return by.garbage
}

// The run is over, unless it already was. Gives false, as what's being done isn't.
@(private = "file")
ends :: proc(by: ^Interpreter, how: End, why := "") -> bool {
	if by.end == .None do by.end, by.why = how, why
	return false
}

@(private = "file")
undefined :: proc(by: ^Interpreter, f: ^opt.Lab_Fn, pc: int, why: string) -> bool {
	return ends(by, .Undefined, fmt.aprintf("%s:%d: %s in `%s`", f.sig.name, pc, why, opt.show(f, pc)))
}

@(private = "file")
within :: #force_inline proc(address: u64, size: int, from: u64, bytes: int) -> bool {
	return address >= from && size <= bytes && address - from <= u64(bytes - size)
}

// Whether there's something at all of these bytes that a function may get at.
@(private = "file")
there :: proc(by: ^Interpreter, address: u64, size: int) -> bool {
	if world_gone(&by.world, address, size) do return false
	return within(address, size, SHARED_BASE, size_of(Shared)) ||
		within(address, size, BLOCKS_BASE, size_of(Blocks)) ||
		within(address, size, address_of(&memory.frames), by.room_top) ||
		within(address, size, address_of(&memory.thread), THREAD_SIZE) ||
		within(address, size, address_of(&memory.unwinding), 1) ||
		within(address, size, address_of(&tables.x), size_of(tables.x)) ||
		within(address, size, address_of(&TABLE_WORDS), size_of(TABLE_WORDS)) ||
		within(address, size, address_of(&memory.room), size_of(memory.room)) ||
		never_changes(by, address, size)
}

@(private = "file")
never_changes :: proc(by: ^Interpreter, address: u64, size: int) -> bool {
	if within(address, size, address_of(&tables.closures), size_of(tables.closures)) do return true
	is, _ := constant_at(by, address, size)
	return is != nil
}

// Of bytes that are in a frame, whether each was written, and otherwise nil.
@(private = "file")
written_at :: proc(by: ^Interpreter, address: u64, size: int) -> []bool {
	at := address - address_of(&memory.frames)
	return at < u64(by.room_top) ? memory.written[at:][:size] : nil
}

@(private = "file")
readable :: proc(by: ^Interpreter, address: u64, size: int) -> bool {
	if !there(by, address, size) do return false
	for written in written_at(by, address, size) do if !written do return false
	return true
}

@(private = "file")
writable :: proc(by: ^Interpreter, address: u64, size: int) -> bool {
	return there(by, address, size) &&
		!within(address, 1, address_of(&tables.x), size_of(tables.x)) &&
		!within(address, 1, address_of(&TABLE_WORDS), size_of(TABLE_WORDS)) &&
		!never_changes(by, address, size)
}

@(private = "file")
get_bytes :: proc(address: u64, size: int) -> (word: u64) {
	mem.copy_non_overlapping(&word, rawptr(uintptr(address)), size)
	return word
}

@(private = "file")
put_bytes :: proc(by: ^Interpreter, address, word: u64, size: int) {
	from := word
	mem.copy_non_overlapping(rawptr(uintptr(address)), &from, size)
	for &written in written_at(by, address, size) do written = true
}

// The low bytes of a number, with or without a sign.
@(private = "file")
extended :: proc(n: u64, #any_int width: uint, sign: bool) -> u64 {
	if width == 8 do return n
	up := 64 - 8 * width
	return sign ? u64(i64(n << up) >> up) : n << up >> up
}

// What one side of a call says is a Bool and the other a word is 0 or 1 in its low byte, and anything above that. False if it isn't.
@(private = "file")
cross :: proc(by: ^Interpreter, word: ^u64, from, to: opt.Lab_Kind) -> bool {
	if (from == .Bool) == (to == .Bool) do return true
	if u8(word^) > 1 do return false
	word^ = to == .Bool ? u64(u8(word^)) : anything(by) &~ 0xff | u64(u8(word^))
	return true
}

NO_BOOL, BOOL_GIVEN :: "it's no BOOL", "a word that's no BOOL is given for one"

// Calls a function by what's in `callees`, with its words, by its name or by an address. False if the run is over.
@(private = "file")
call :: proc(by: ^Interpreter, to: u32, sig: ^opt.Lab_Sig, given: [^]u64, result: ^[2]u64, named: bool) -> bool {
	callee := &by.callees[to]
	count := int(sig.count)
	args: [opt.LAB_MAX_PARAMS]u64 = ---
	copy(args[:count], given[:count])
	if callee.own >= 0 {
		f := &by.module.functions[callee.own]
		if sig.count != f.sig.count do return other_count(by, callee)
		for &arg, i in args[:count] {
			// Who calls by an address can't know that a Bool is wanted, and a function that takes one relies on more than its low byte.
			whole := named || sig.params[i] == .Bool || f.sig.params[i] != .Bool || arg <= 1
			if !whole || !cross(by, &arg, sig.params[i], f.sig.params[i]) do return ends(by, .Undefined, BOOL_GIVEN)
		}
		run_function(by, callee.own, &args[0], result) or_return
		if sig.result != .Void && !cross(by, &result[0], f.sig.result, sig.result) do return ends(by, .Undefined, "a word that's no BOOL is taken for one")
		return true
	}

	if callee.named {
		if count != len(callee.name.params) do return other_count(by, callee)
		for letter, i in transmute([]u8)callee.name.params {
			if letter == 'b' && args[i] > 1 || letter == 'y' && u8(args[i]) > 1 do return ends(by, .Undefined, BOOL_GIVEN)
			if letter != 'r' do continue
			if !writable(by, args[i], size_of(memory.room)) do return ends(by, .Undefined, "a call is given an address with less there than a result takes")
			for &written in written_at(by, args[i], size_of(memory.room)) do written = true // it writes all of it
		}
		result^ = world_call(&by.world, callee.name, callee.text, &args[0])
		if by.end != .None do return false // in what it called
	} else {
		is: bool
		if result^, is = world_known(&by.world, callee.text, &args[0]); !is do return ends(by, .Undefined, fmt.aprintf("nobody knows %s", callee.text))
	}
	if by.world.wrong != "" do return ends(by, .Undefined, by.world.wrong)
	if by.world.stopped do return ends(by, .Stopped)
	// What's a Bool is one in its low byte only, whatever the caller takes it for.
	gives := callee.named ? result_kind(callee.name.result) : sig.result
	if gives == .Bool && sig.result != .Bool do result[0] = anything(by) &~ 0xff | u64(u8(result[0]))
	else if sig.result == .Bool do result[0] = u64(u8(result[0]))
	if gives == .Void do result[0] = anything(by)
	return true
}

@(private = "file")
other_count :: proc(by: ^Interpreter, callee: ^Callee) -> bool {
	return ends(by, .Undefined, fmt.aprintf("another number of arguments than has %s", callee.text))
}

@(private = "file")
call_address :: proc(by: ^Interpreter, function: u64, sig: ^opt.Lab_Sig, given: [^]u64, result: ^[2]u64) -> bool {
	id := (function - FUNCTION_BASE) / FUNCTION_STEP
	is := function >= FUNCTION_BASE && (function - FUNCTION_BASE) % FUNCTION_STEP == 0 && id < u64(len(by.callees))
	if is do is = by.callees[id].data == 0 && (by.callees[id].own >= 0 || by.callees[id].named)
	if !is do return ends(by, .Undefined, "a call of what's no function")
	return call(by, u32(id), sig, given, result, false)
}

@(private = "file")
run_function :: proc(by: ^Interpreter, function: int, args: [^]u64, result: ^[2]u64) -> bool {
	f := &by.module.functions[function]
	if by.depth >= DEEPEST || by.value_top + len(f.code) > VALUE_COUNT do return ends(by, .Long)
	size := 0
	for &ins in f.code do if ins.op == .Room do size += int(ins.value)
	if by.room_top + size > FRAMES_SIZE do return ends(by, .Long)
	for i := 0; i < size; i += 8 do memory.frames[(by.room_top + i) / 8] = anything(by)
	mem.zero_slice(memory.written[by.room_top:][:size])

	v, rooms := memory.values[by.value_top:][:len(f.code)], address_of(&memory.frames) + u64(by.room_top)
	by.room_top += size
	by.value_top += len(f.code)
	by.depth += 1
	result^ = {}
	back := run_code(by, f, by.called[function], v, rooms, args, result)
	by.depth -= 1
	by.value_top -= len(f.code)
	by.room_top -= size
	return back
}

// `named` has which function or symbol an instruction names, and `v` is for what each makes.
@(private = "file")
run_code :: proc(by: ^Interpreter, f: ^opt.Lab_Fn, named: []u32, v: []u64, rooms: u64, args: [^]u64, result: ^[2]u64) -> bool {
	room := rooms
	for &ins, pc in f.code {
		if ins.op != .Room do continue
		v[pc] = room
		room += u64(ins.value)
	}
	pc := 0
	for {
		ins := &f.code[pc]
		by.steps += 1
		if by.steps > by.most_steps do return ends(by, .Long)
		a := int(ins.a) < len(v) ? v[ins.a] : 0
		b := int(ins.b) < len(v) ? v[ins.b] : 0
		then, goes := pc + 1, false // goes is whether it goes to its target instead
		made: u64
		why: string
		switch ins.op {
		case .Arg: made = args[ins.a]
		case .Const: made = u64(ins.value)
		case .Literal:
			at, is := data_symbol(&by.world, string(ins.text[0]))
			if is do made = (^u64)(uintptr(at))^
			else do why = "no such literal"
		case .Text: made = text_address(ins.text[0])
		case .Symbol: made, why = symbol_made(by, ins, named[pc])
		case .Room, .Payload: made = v[pc] // it's there already, and a call put the other there
		case .Slot, .Load: made = a
		case .Store: v[ins.a] = b
		case .Loop, .Defer_Push:
		case .Jump: goes = true
		case .When: goes = a != 0
		case .Unless: goes = a == 0
		case .Guard: goes = memory.unwinding != 0
		case .Lt: made = u64(i64(a) < i64(b))
		case .Le: made = u64(i64(a) <= i64(b))
		case .Gt: made = u64(i64(a) > i64(b))
		case .Ge: made = u64(i64(a) >= i64(b))
		case .Eq: made = u64(a == b)
		case .Ne: made = u64(a != b)
		case .Ult: made = u64(a < b)
		case .Ule: made = u64(a <= b)
		case .Add, .Sub, .Mul: made, goes, why = sum_made(ins, a, b)
		case .And: made = narrow(by, ins, a & b)
		case .Or: made = narrow(by, ins, a | b)
		case .Xor: made = narrow(by, ins, a ~ b)
		case .Wmul: made = narrow(by, ins, a * b)
		case .Offset: made = narrow(by, ins, a + b * u64(ins.value))
		case .Shl, .Shr, .Sar: made, why = shifted(by, ins, a, b)
		case .Div, .Rem, .Udiv, .Urem: made, why = divided(ins, a, b)
		case .At: made = a + u64(ins.value)
		case .Extend: made = extended(a, ins.few[0], ins.value == 1)
		case .Float: made, why = float_made(by, ins, a, b)
		case .Convert: made, why = converted(by, ins, a)
		case .Trap: return ends(by, .Trapped)
		case .Read: made, why = read_made(by, ins, a + u64(ins.value))
		case .Write:
			at := a + u64(ins.value)
			if writable(by, at, int(ins.few[0])) do put_bytes(by, at, b, int(ins.few[0]))
			else do why = NOTHING_THERE
		case .Swap, .Cas: made, why = swapped(by, ins, a, b, v)
		case .Call, .Call_Ptr, .Panic, .Byte_At:
			gives := call_from(by, f, pc, a, named[pc], v) or_return
			made = gives[0]
			if opt.two_words(ins.callee.result) do v[pc + 1] = gives[1]
			goes = ins.op == .Byte_At && i64(made) < 0
		case .Return:
			if f.sig.result != .Void do result[0] = a
			return true
		case .Pair:
			result^ = {a, b}
			return true
		case .Some:
			result^ = {0, a}
			return true
		case .None:
			result^ = {1, 0}
			return true
		case .Unwind: return true
		case: why = NO_OPERATION
		}
		if why != "" do return undefined(by, f, pc, why)
		if ins.kind != .Void do v[pc] = made
		pc = goes ? int(ins.target) : then
	}
}

@(private = "file")
NOTHING_THERE, NO_OPERATION :: "nothing's there", "no such operation"
@(private = "file")
NOT_EXTENDED, ABOVE_FLOAT :: "a number that isn't extended", "a float with something above it"

@(private = "file")
symbol_made :: proc(by: ^Interpreter, ins: ^opt.Lab_Inst, id: u32) -> (made: u64, why: string) {
	is := &by.callees[id]
	if is.data != 0 do return is.data, ""
	at, data := data_symbol(&by.world, string(ins.text[0]))
	if data do return at, ""
	if is.own >= 0 || is.named do return function_address(id), ""
	return 0, ins.value == 1 ? "" : "no such symbol" // one that's weak can be nowhere
}

// With anything above the low bytes, where only those are what an operation makes.
@(private = "file")
narrow :: #force_inline proc(by: ^Interpreter, ins: ^opt.Lab_Inst, n: u64) -> u64 {
	low := opt.low_bytes_made(ins)
	return low == 0 ? n : anything(by) << (8 * low) | extended(n, low, false)
}

@(private = "file")
sum_made :: proc(ins: ^opt.Lab_Inst, a, b: u64) -> (made: u64, over: bool, why: string) {
	whole: i64
	#partial switch ins.op {
	case .Add: whole, over = intrinsics.overflow_add(i64(a), i64(b))
	case .Sub: whole, over = intrinsics.overflow_sub(i64(a), i64(b))
	case: whole, over = intrinsics.overflow_mul(i64(a), i64(b))
	}
	if ins.few[0] == 4 {
		// What's made of two that fit in 4 bytes fits in a word. But a product of two without a sign can take the word's top bit, and then it's below 0 here.
		sign := ins.few[1] != 0
		if extended(a, 4, sign) != a || extended(b, 4, sign) != b do return 0, false, NOT_EXTENDED
		over = sign ? whole != i64(i32(whole)) : whole < 0 || whole > i64(max(u32))
	}
	return u64(whole), over, ""
}

@(private = "file")
shifted :: proc(by: ^Interpreter, ins: ^opt.Lab_Inst, a, b: u64) -> (made: u64, why: string) {
	width := ins.few[0]
	if b >= 8 * u64(width == 0 ? 8 : width) do return 0, "a shift by too much"
	if ins.op == .Shl do return narrow(by, ins, a << b), ""
	if width != 0 && extended(a, width, ins.op == .Sar) != a do return 0, NOT_EXTENDED
	return ins.op == .Shr ? a >> b : u64(i64(a) >> b), ""
}

@(private = "file")
divided :: proc(ins: ^opt.Lab_Inst, a, b: u64) -> (made: u64, why: string) {
	width := ins.few[0]
	sign := width != 0 ? ins.few[1] == 1 : ins.op == .Div || ins.op == .Rem
	if width != 0 && (extended(a, width, sign) != a || extended(b, width, sign) != b) do return 0, NOT_EXTENDED
	if width == 0 do width = 8
	if b == 0 do return 0, "a division by 0"
	if sign && b == max(u64) && a == extended(1 << (8 * uint(width) - 1), width, true) do return 0, "a division that overflows"
	divides := ins.op == .Div || ins.op == .Udiv
	if sign do return u64(divides ? i64(a) / i64(b) : i64(a) % i64(b)), ""
	return divides ? a / b : a % b, ""
}

@(private = "file")
float_made :: proc(by: ^Interpreter, ins: ^opt.Lab_Inst, a, b: u64) -> (made: u64, why: string) {
	// What it makes of two, and if that's a Bool whether it holds.
	of_two :: proc(operation: i64, x, y: $F) -> (n: F, holds, compares, is: bool) {
		switch operation {
		case 0: return x + y, false, false, true
		case 1: return x - y, false, false, true
		case 2: return x * y, false, false, true
		case 3: return x / y, false, false, true
		case 4: return 0, x < y, true, true
		case 5: return 0, x <= y, true, true
		case 6: return 0, x == y, true, true
		case 7: return 0, x != y, true, true
		}
		return
	}
	holds, compares, is: bool
	if ins.few[0] == 4 {
		if a >> 32 != 0 || b >> 32 != 0 do return 0, ABOVE_FLOAT
		n: f32
		n, holds, compares, is = of_two(ins.value, transmute(f32)u32(a), transmute(f32)u32(b))
		if is && !compares do made = float4_bits(by, n)
	} else {
		n: f64
		n, holds, compares, is = of_two(ins.value, transmute(f64)a, transmute(f64)b)
		if is && !compares do made = float_bits(by, n)
	}
	if !is do return 0, NO_OPERATION
	return compares ? u64(holds) : made, ""
}

// What an operation makes, which is any NaN there is where it makes one.
@(private = "file")
float_bits :: proc(by: ^Interpreter, n: f64) -> u64 {
	return n == n ? transmute(u64)n : NAN8 | anything(by) & 0x8007ffffffffffff
}

@(private = "file")
float4_bits :: proc(by: ^Interpreter, n: f32) -> u64 {
	return u64(n == n ? transmute(u32)n : NAN4 | u32(anything(by)) & 0x803fffff)
}

@(private = "file")
converted :: proc(by: ^Interpreter, ins: ^opt.Lab_Inst, a: u64) -> (made: u64, why: string) {
	takes, gives := ins.few[0], ins.few[1]
	if ins.value == 0 do return gives == 4 ? u64(transmute(u32)f32(i64(a))) : transmute(u64)f64(i64(a)), ""
	if takes == 4 && a >> 32 != 0 do return 0, ABOVE_FLOAT
	n := takes == 4 ? f64(transmute(f32)u32(a)) : transmute(f64)a
	if ins.value == 2 {
		if gives == takes && n == n do return a, ""
		return gives == 4 ? float4_bits(by, f32(n)) : float_bits(by, n), ""
	}
	// A NaN is neither more nor less than anything, so it never fits.
	fits := gives == 4 ? n > -2147483649.0 && n < 2147483648.0 : n >= -9223372036854775808.0 && n < 9223372036854775808.0
	if !fits do return 0, "a float that doesn't fit"
	return gives == 4 ? u64(u32(i32(n))) : u64(i64(n)), ""
}

@(private = "file")
read_made :: proc(by: ^Interpreter, ins: ^opt.Lab_Inst, at: u64) -> (made: u64, why: string) {
	width := int(ins.few[0])
	if !readable(by, at, width) || ins.few[2] != 0 && at % u64(width) != 0 do return 0, NOTHING_THERE
	if constant, from := constant_at(by, at, width); constant != nil {
		part := address_within(constant, from, u32(width))
		if part != nil && !part.fixed && (part.at != from || width != 8) do return 0, "it's part of an address, which is another in each run"
	}
	made = get_bytes(at, width)
	if ins.kind == .Bool && made > 1 do return 0, NO_BOOL
	return extended(made, width, ins.kind == .I64 && ins.few[1] != 0), ""
}

@(private = "file")
swapped :: proc(by: ^Interpreter, ins: ^opt.Lab_Inst, a, b: u64, v: []u64) -> (made: u64, why: string) {
	width := int(ins.few[0])
	if !writable(by, a, width) || !readable(by, a, width) || a % u64(width) != 0 do return 0, NOTHING_THERE
	made = get_bytes(a, width)
	becomes := b
	if ins.op == .Cas && made != extended(v[ins.few[1]], width, false) do becomes = made
	if ins.op == .Swap && ins.value != 0 do becomes = made + b
	put_bytes(by, a, becomes, width)
	return made, ""
}

// What a call gives. `a` is where the function is, if it's called by that, and `to` which it is otherwise.
@(private = "file")
call_from :: proc(by: ^Interpreter, f: ^opt.Lab_Fn, pc: int, a: u64, to: u32, v: []u64) -> (gives: [2]u64, back: bool) {
	ins := &f.code[pc]
	sig := ins.callee
	given: [opt.LAB_MAX_PARAMS]u64 = ---
	for kind, i in sig.params[:sig.count] {
		given[i] = kind == .Addr ? text_address(ins.text[i]) : v[ins.args[i]]
		if kind == .Bool && given[i] > 1 do return {}, undefined(by, f, pc, NO_BOOL)
	}
	back = ins.op == .Call_Ptr ? call_address(by, a, sig, &given[0], &gives) : call(by, to, sig, &given[0], &gives, true)
	if !back && by.end == .Undefined && !strings.contains(by.why, "`") {
		// It doesn't say yet where that was.
		by.end = .None
		undefined(by, f, pc, by.why)
	}
	return gives, back
}
