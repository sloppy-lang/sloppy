// How a mistake in the optimizer or in a writer of machine code is found: random modules, an interpreter that says what each of their functions is to do, and a
// program that runs what a writer made of them. Nothing a compiler ships is made of it.
package lab

import "base:intrinsics"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import opt ".."

/*
What's around the functions of a random module: the memory they share with everyone, what they're called with, and what the functions they call do. The
interpreter and the runner both have this very code, so what differs between two runs is what the functions did.

What something is, is in its name, so a module is all there is to know of a case: PREFIX_NUMBER_PARAMS_RESULT[_FLAGS], as lab_fn_3_iwf_i or
out_12_ip_b_uw, with a letter for each parameter and the result, and a 0 for no parameters:

  i  a word, anything             n  a word from 0 to 7             d  a word from 0 to 3, for how deep something may still call itself
  y  a word that's 0 or 1 in its low byte, and anything above that, as what one side of a call says is a Bool is on the other
  b  the same as a Bool           f  a float of 8 bytes, in a float register. A NaN is any NaN
  k  a word in memory (Stack)     p  the address of data in the shared memory, 8-aligned, with REACH bytes there
  u  the same, or null            w  the address of LENT bytes, in the shared memory or a frame. Nobody keeps it
  c  the address of CELLS_REACH cells         q  the address of the bools
  s  a string (Str)               o  a counted object
  x  the address of a function of a word and a `w` that gives a word, which calls nothing that comes back here
  e  the address of a closure: an object that's never counted and nobody may write to, with an `x` right after what it starts with, and then a word
  a  the address of a text, as an Addr is. It's another in each run, so it's only passed on
  r  where a result of 32 bytes goes (Sret, and an Obj where the target has none), and as a result that address
  v  nothing                      t  two words, the first of which is 0 or 1 (Optional)       j  two words, anything (Optional)
  m  a word and a float           l  a float and a word             h  two floats

The kind that goes with a letter (kind_of) is what most say it is. A function and those who call it can each say another: any of a word, a string and an
object is the same to a call, and a Bool is a word in its low byte.
*/
Name :: struct {
	prefix: Name_Prefix,
	number: u32,
	params: string, // the letters, in the text that it was read from
	result: u8,
	flags:  Name_Flags,
	hash:   u64, // of all of it
}

Name_Prefix :: enum u8 {
	None,
	Own, // lab_fn_, of the module's own
	Out, // out_, outside of it
	Var, // var_, the same with a `...`
}

// What an outside function does.
Name_Flag :: enum u8 {
	Unwinds, // u: it can start unwinding
	Writes, // w: it writes where a `w` says
	Stops, // z: it can stop the program
	Calls, // e: it calls its `x` or what's in its `e`
	Tells, // g: its result, a `b`, is whether something's unwinding, as the compiler's own helpers have it
	// Or it has one of these and none of the others. It only reads, so what it gives is made of what it's given and of what's in memory, and nobody can tell that
	// it was called.
	Only_Reads, // r
	Does_Nothing, // n: the same, but it doesn't read either
	// With any of these: the `o` it gives is always a new object that nobody else has, so an allocation can be seen of an r or an n.
	Fresh, // f
}
Name_Flags :: distinct bit_set[Name_Flag;u8]

REACH, LENT, CELLS_REACH :: 64, 32, 4

DATA_SIZE, CELL_COUNT, BOOL_COUNT, LITERAL_COUNT, STRING_COUNT, OBJECT_COUNT, TWIN_COUNT, TEXT_SIZE :: 256, 16, 32, 8, 8, 4, 4, 192
KEPT_COUNT, TURN_COUNT, BLOCK_COUNT, BLOCK_SIZE :: 4, 3, 24, 96
THREAD_SIZE :: 32 // the bytes of this thread's `tls_data`

// As the runtime's SlObj, and what comes after it in a string, or in the result of something that can fail.
Counted :: struct {
	count:             u32,
	flags, size_class: u16,
	drop:              u64,
	first, second:     u64, // a string's length and bytes. A result's tag, in the low byte, and what it holds
}
CROSSING, IMMORTAL :: 1, 2 // of its flags: SL_SHARED and SL_IMMORTAL

// The memory everyone shares, at the same address in every run, so an address in it is the same number too.
SHARED_BASE :: 0x2B3C4D5E0000
Shared :: struct {
	data:       [DATA_SIZE]u8, // read and written in any width, at any place
	cells:      [CELL_COUNT]u64, // each null, or a `p`
	bools:      [BOOL_COUNT]u8, // each 0 or 1
	weak:       [4]u64, // what's at `weak_here`, which no other address is of: a writer can take two symbols for two places
	literals:   [LITERAL_COUNT]Counted, // they're immortal, and nothing changes them
	strings:    [STRING_COUNT]Counted,
	objects:    [OBJECT_COUNT]Counted,
	twins:      [TWIN_COUNT]Counted, // more objects, at `mut_0` and so on. A writer sees symbols of the same shape in data that never changes: see data.odin
	kept:       [KEPT_COUNT]u64, // at `kept`: each null, or an object that this has a count of. An outside function can move them about
	// At `run_pool`, what the runtime has for itself, and what an allocation changes of that: how many there were, and the address of one of the turns, which then
	// has another number and gives way to the next.
	pool:       Pool,
	turns:      [TURN_COUNT]Turn,
	text:       [TEXT_SIZE]u8, // the strings' bytes
	free_lists: [16]u64, // the runtime's lists of free blocks, by size class. They're always empty, so who looks there has to ask for one after all
}
Pool :: struct {
	made, turn: u64,
}
Turn :: struct {
	next, number: u64,
}

// The objects that are made while a function runs, with the caller's only count. One that was let go of isn't there, and the next can be there again. They're
// far from the rest, so no arithmetic on another address comes to one. Whoever has the address of one was given it, as in a real program.
BLOCKS_BASE :: 0x5A18E7420000
Blocks :: struct {
	at: [BLOCK_COUNT][BLOCK_SIZE / 8]u64,
}
Block_Set :: distinct bit_set[0 ..< BLOCK_COUNT;u32]

// The functions of a module go by where these are.
#assert(size_of(Counted) == 32 && offset_of(Counted, flags) == 4 && offset_of(Counted, size_class) == 6 && offset_of(Counted, drop) == 8)
#assert(offset_of(Counted, first) == 16 && offset_of(Counted, second) == 24 && size_of(Turn) == 16 && size_of(Blocks) == 2304 && size_of(Shared) == 1632)
#assert(offset_of(Shared, data) == 0 && offset_of(Shared, cells) == 256 && offset_of(Shared, bools) == 384 && offset_of(Shared, weak) == 416)
#assert(offset_of(Shared, literals) == 448 && offset_of(Shared, strings) == 704 && offset_of(Shared, objects) == 960 && offset_of(Shared, twins) == 1088)
#assert(offset_of(Shared, kept) == 1216 && offset_of(Shared, pool) == 1248 && offset_of(Shared, turns) == 1264 && offset_of(Shared, text) == 1312)
#assert(offset_of(Shared, free_lists) == 1504)

@(private = "file")
PARAM_LETTERS, RESULT_LETTERS :: "inydbfkpuwcqsoxear", "iybfpusoxvtjmlhr"
@(private = "file", rodata)
LITERAL_TEXTS := [LITERAL_COUNT]string{"", "a", "sloppy", "floppy", "a longer piece of text, for more", "søt", "slo", "a sloppy text"}
// Some are one of those, or differ from one in a single byte, or have one at an end. And one has a byte of 0.
@(private = "file", rodata)
STRING_TEXTS := [STRING_COUNT]string{"a", "sloppy", "slippy", "", "it's sloppy", "a sloppy test", "sl\x00w", "a longer piece of test, for more"}

// What a name says, and whether it's one of the above.
read_name :: proc(text: string) -> (name: Name, is: bool) {
	name.hash = more_hash(14695981039346656037, text)
	rest := text
	switch {
	case strings.has_prefix(text, "lab_fn_"): name.prefix, rest = .Own, text[7:]
	case strings.has_prefix(text, "out_"): name.prefix, rest = .Out, text[4:]
	case strings.has_prefix(text, "var_"): name.prefix, rest = .Var, text[4:]
	case: return
	}
	number := strings.split_by_byte_iterator(&rest, '_') or_else ""
	if number == "" || len(number) > 9 do return
	for c in transmute([]u8)number {
		if c < '0' || c > '9' do return
		name.number = name.number * 10 + u32(c - '0')
	}
	name.params = strings.split_by_byte_iterator(&rest, '_') or_else ""
	if name.params == "0" do name.params = ""
	if len(name.params) > opt.LAB_MAX_PARAMS do return
	for c in transmute([]u8)name.params do if strings.index_byte(PARAM_LETTERS, c) < 0 do return
	result := strings.split_by_byte_iterator(&rest, '_') or_else ""
	if len(result) != 1 || strings.index_byte(RESULT_LETTERS, result[0]) < 0 do return
	name.result = result[0]
	for c in transmute([]u8)rest {
		switch c {
		case 'u': name.flags += {.Unwinds}
		case 'w': name.flags += {.Writes}
		case 'z': name.flags += {.Stops}
		case 'e': name.flags += {.Calls}
		case 'g': name.flags += {.Tells}
		case 'r': name.flags += {.Only_Reads}
		case 'n': name.flags += {.Does_Nothing}
		case 'f': name.flags += {.Fresh}
		case: return
		}
	}
	return name, true
}

// Whether nobody can tell that it was called.
is_quiet :: proc(name: Name) -> bool {
	return name.flags & {.Only_Reads, .Does_Nothing} != {}
}

@(private = "file")
more_hash :: proc(hash: u64, text: string) -> u64 {
	more := hash
	for c in transmute([]u8)text do more = (more ~ u64(c)) * 1099511628211
	return more
}

// The kind a parameter travels as.
kind_of :: proc(letter: u8, arm64: bool) -> opt.Lab_Kind {
	switch letter {
	case 'i', 'n', 'd', 'y': return .I64
	case 'b': return .Bool
	case 'f': return .F64
	case 'k': return .Stack
	case 's': return .Str
	case 'a': return .Addr
	case 'r': return arm64 ? .Sret : .Obj
	}
	return .Obj
}

// And a result. Of a struct that's a word: where it was written, which the compiler has given it already.
result_kind :: proc(letter: u8) -> opt.Lab_Kind {
	switch letter {
	case 'r': return .I64
	case 'v': return .Void
	case 't', 'j': return .Optional
	case 'm': return .Pair_F64
	case 'l': return .F64_I64
	case 'h': return .F64_F64
	}
	return kind_of(letter, false)
}

// Numbers that are the same wherever they're made.
mixed :: proc(n: u64) -> u64 {
	m := (n ~ n >> 30) * 0xbf58476d1ce4e5b9
	m = (m ~ m >> 27) * 0x94d049bb133111eb
	return m ~ m >> 31
}

// Where one number is to come before another, they're drawn in two lines: what's made of a seed goes by the order.
Random :: struct {
	state: u64,
}

random_from :: proc(seed: u64) -> Random {
	return {mixed(seed + 0x9E3779B97F4A7C15)}
}

next_random :: proc(from: ^Random) -> u64 {
	from.state += 0x9E3779B97F4A7C15
	return mixed(from.state)
}

below :: proc(from: ^Random, n: u64) -> u64 {
	return next_random(from) % n
}

one_in :: proc(from: ^Random, n: u64) -> bool {
	return next_random(from) % n == 0
}

NAN8 :: 0x7ff8000000000000
NAN4 :: 0x7fc00000

// With every NaN the same.
plain_float :: proc(bits: u64) -> u64 {
	return bits & 0x7fffffffffffffff > 0x7ff0000000000000 ? NAN8 : bits
}

// The values that break things, and others.
some_word :: proc(from: ^Random) -> u64 {
	switch below(from, 8) {
	case 0, 1, 2: return edge(from)
	case 3, 4: return below(from, 17) - 8
	case 5: return next_random(from)
	case 6:
		n := next_random(from)
		return n >> below(from, 64)
	}
	return one_in(from, 2) ? plain_float(some_float(from)) : u64(some_float4(from))
}

// A number of 1, 2, 4 or 8 bytes that's at the edge of what fits in them, extended one way or the other.
@(private = "file")
edge :: proc(from: ^Random) -> u64 {
	bits := u64(8) << below(from, 4)
	n: u64
	switch below(from, 5) {
	case 0: n = 0
	case 1: n = u64(1) << (bits - 1) // the least with a sign
	case 2: n = (u64(1) << (bits - 1)) - 1 // the greatest with one
	case 3: n = max(u64) >> (64 - bits)
	case: n = u64(1) << below(from, bits)
	}
	n += below(from, 3) - 1
	if bits == 64 do return n
	up := 64 - bits
	return one_in(from, 2) ? n << up >> up : u64(i64(n << up) >> up)
}

some_float :: proc(from: ^Random) -> u64 {
	@(static, rodata)
	BITS := [?]u64 {
		0, 0x8000000000000000, // zeros
		0x7ff0000000000000, 0xfff0000000000000, // infinities
		NAN8, 0xfff8000000000000, 0x7ff0000000000001, 0xffffffffffffffff, // numbers that aren't, quiet and not
		1, 0x8000000000000001, 0x000fffffffffffff, // the least and the greatest that are subnormal
		0x0010000000000000, 0x7fefffffffffffff, 0xffefffffffffffff,
		0x3ca0000000000000, 0x3cb0000000000000, // half of and all of the last place of 1
	}
	@(static, rodata)
	PLAIN := [?]f64 {
		1, -1, 0.5, -0.5, 1.5, 2.5, 2, 3, 0.1, -0.1, 1e300, 1e-300, 1e10, 2147483647, 2147483648, -2147483648, -2147483649.0,
		4294967295, 4294967296, 9007199254740991, 9007199254740992, 4503599627370497.5, -9223372036854775808.0, 9223372036854774784.0, 18446744073709551616.0,
	}
	switch below(from, 5) {
	case 0, 1: return BITS[below(from, len(BITS))]
	case 2, 3: return transmute(u64)PLAIN[below(from, len(PLAIN))]
	}
	return one_in(from, 2) ? next_random(from) : transmute(u64)f64(i64(below(from, 2001)) - 1000)
}

some_float4 :: proc(from: ^Random) -> u32 {
	@(static, rodata)
	BITS := [?]u32 {
		0, 0x80000000, 0x7f800000, 0xff800000, NAN4, 0xffc00000, 0x7f800001, 0xffffffff, 1, 0x80000001, 0x007fffff,
		0x00800000, 0x7f7fffff, 0xff7fffff, 0x33800000, 0x34000000,
	}
	@(static, rodata)
	PLAIN := [?]f32{1, -1, 0.5, 1.5, 2.5, 3, 0.1, 1e30, 1e-30, 16777215, 16777216, 2147483648.0, -2147483648.0, 9223372036854775808.0}
	switch below(from, 5) {
	case 0, 1: return BITS[below(from, len(BITS))]
	case 2, 3: return transmute(u32)PLAIN[below(from, len(PLAIN))]
	}
	return one_in(from, 2) ? u32(next_random(from)) : transmute(u32)f32(i64(below(from, 2001)) - 1000)
}

// How a run of a function ended.
End :: enum u8 {
	None, // it wasn't run
	Back, // it came back
	Trapped, // at a Trap
	Stopped, // in a call that doesn't come back
	Long, // it took too many steps, or too long
	Crashed, // it read or wrote where there's nothing, or something else no function here does
	Broken, // it came back, but didn't keep to how a call is made
	Undefined, // only the interpreter sees this: what it did can be anything
}
@(rodata)
END_NAMES := [End]string {
	.None      = "wasn't run",
	.Back      = "came back",
	.Trapped   = "trapped",
	.Stopped   = "stopped in a call",
	.Long      = "took too long",
	.Crashed   = "crashed",
	.Broken    = "broke how a call is made",
	.Undefined = "did something undefined",
}

World :: struct {
	shared:     ^Shared,
	blocks:     ^Blocks,
	thread:     ^[THREAD_SIZE]u8, // tls_data
	unwinding:  ^u8, // sl_unwinding
	// Calls a function of the module by its address, as an outside one does. False if it didn't come back.
	back:       proc(world: ^World, function, word, address: u64) -> (result: u64, back: bool),
	can_read:   proc(world: ^World, address: u64, size: int) -> bool, // for the interpreter, which knows. With a size of 0: if a text starts there
	user:       rawptr, // for those two
	seed, log:  u64,
	stopped:    bool, // by a call that doesn't come back
	deferring:  u32, // how many deferred calls are going on
	wrong:      string, // what a call was given that it can't have been, or ""
	said:       ^strings.Builder, // where each call is written, for a person, or nil
	constants:  []Placed_Object, // where the objects are among the data that never changes, in order
	// Of the blocks, which are there, and which of those somebody outside knows of. The others can't be seen, or changed, by a call.
	live, told: Block_Set,
	free:       [BLOCK_COUNT]u8, // those that aren't there, so many of them. The last that was let go of is the next to be made
	free_count: int,
}

Placed_Object :: struct {
	address: u64,
	closure: bool,
}

// Held by whoever is using the memory below, as it's one for a process and there can be more than one thread, as in the tests.
world_lock: sync.Mutex

// One with the memory that everyone shares, which has to be there.
new_world :: proc(thread: ^[THREAD_SIZE]u8, unwinding: ^u8) -> World {
	return {shared = (^Shared)(uintptr(SHARED_BASE)), blocks = (^Blocks)(uintptr(BLOCKS_BASE)), thread = thread, unwinding = unwinding}
}

// Has that memory be where it has to, and says whether it could.
map_shared :: proc() -> bool {
	@(static) once: sync.Once
	@(static) there: bool
	sync.once_do(&once, proc() {
		there = true
		for base in ([]uintptr{SHARED_BASE, BLOCKS_BASE}) {
			// As much as the largest page that a machine has which this runs on.
			at, _ := linux.mmap(base, 1 << 16, {.READ, .WRITE}, {.PRIVATE, .ANONYMOUS, .FIXED_NOREPLACE})
			there &&= at == rawptr(base)
		}
	})
	return there
}

// The symbols that a module names, but for its functions.

TABLE_COUNT :: 4
@(rodata)
TABLE_NAMES := [TABLE_COUNT]cstring{"out_900_iw_i", "out_901_iw_i_w", "out_902_iw_i_u", "out_903_iw_i"} // the functions `tab_x` has the addresses of
// What's around something that functions can get at, which is more than anything here is long. The interpreter finds out one that runs off it by that, and in the
// runner such a one doesn't come to what the others need.
APART :: 1 << 16
tables: struct #align (32) {
	x:        [TABLE_COUNT]u64, // where they are
	_:        [APART]u8,
	closures: [TABLE_COUNT][4]u64, // what an `e` is given that's called from outside
	_:        [APART]u8,
}
@(rodata)
TABLE_WORDS := [8]u64{0, 1, max(u64), 0x8000000000000000, 0x7fffffffffffffff, 0xff, 0x0123456789abcdef, 42}
@(rodata)
INPUT_TEXTS := [3]cstring{"", "input.slop:1", "b"} // what an `a` is given that's called from outside

// Whoever runs this says where the functions are.
put_table :: proc(i: int, function: u64) {
	tables.x[i] = function
	tables.closures[i] = {1 | IMMORTAL << 32, 0, function, TABLE_WORDS[(i + 5) % 8]}
}

// Of one of the literals that a module can name.
literal_text :: proc(name: string) -> (text: string, is: bool) {
	i := numbered(name, "lab_str_", LITERAL_COUNT) or_return
	return LITERAL_TEXTS[i], true
}

// Whether a name is this one and then a digit, for a number below `count`.
@(private = "file")
numbered :: proc(name, prefix: string, count: int) -> (i: int, is: bool) {
	if len(name) != len(prefix) + 1 || !strings.has_prefix(name, prefix) do return
	i = int(name[len(prefix)]) - '0'
	return i, i >= 0 && i < count
}

// The address of a symbol the module names: a literal's variable, a table or a weak one. Functions are somebody else's.
data_symbol :: proc(world: ^World, name: string) -> (address: u64, there: bool) {
	@(static) variables: [LITERAL_COUNT]u64
	s := world.shared
	if i, is := numbered(name, "lab_str_", LITERAL_COUNT); is {
		variables[i] = address_of(&s.literals[i])
		return address_of(&variables[i]), true
	}
	if i, is := numbered(name, "mut_", TWIN_COUNT); is do return address_of(&s.twins[i]), true
	switch name {
	case "tab_x": return address_of(&tables.x), true
	case "tab_words": return address_of(&TABLE_WORDS), true
	case "tab_shared": return address_of(s), true
	case "weak_here": return address_of(&s.weak), true
	case "kept": return address_of(&s.kept), true
	case "run_pool": return address_of(&s.pool), true
	case "sl_free_lists.sloppy": return address_of(&s.free_lists), true
	case "sl_free_counts.sloppy", "sl_alloc_count.sloppy": return 0, true // which only change with a block of those
	case "tls_data": return address_of(world.thread), true
	case "sl_unwinding": return address_of(world.unwinding), true
	}
	return 0, false
}

address_of :: #force_inline proc(at: ^$T) -> u64 {
	return u64(uintptr(at))
}

// Everything as it is before a function runs.
world_begin :: proc(world: ^World, seed: u64) {
	world.seed = mixed(seed)
	world.log = world.seed
	world.stopped = false
	world.deferring = 0
	world.wrong = ""
	world.unwinding^ = 0
	rnd := random_from(seed)
	s := world.shared
	for &word in words_of(&s.data) do word = some_word(&rnd)
	for &cell in s.cells do cell = one_in(&rnd, 4) ? 0 : some_place(&rnd)
	for &b in s.bools do b = u8(below(&rnd, 2))
	for &word in s.weak do word = some_word(&rnd)
	s.text = {}
	top := 0
	of_text :: proc(s: ^Shared, top: ^int, text: string, flags: u16) -> Counted {
		s.text[top^] = '!' // which isn't part of it, and shows who reads what's before it
		at := top^ + 1
		copy(s.text[at:], text)
		top^ = at + len(text) + 1
		return {1000, flags, 2, 0, u64(len(text)), address_of(&s.text[at])}
	}
	for &to, i in s.literals do to = of_text(s, &top, LITERAL_TEXTS[i], IMMORTAL)
	for &to, i in s.strings do to = of_text(s, &top, STRING_TEXTS[i], 0)
	for &to, i in s.objects do to = {1000, i == 3 ? IMMORTAL : i == 2 ? CROSSING : 0, 2, 0, u64(i & 1), some_word(&rnd)}
	for &to, i in s.twins do to = {1000, i == 3 ? CROSSING : 0, 2, 0, u64(i & 1), some_word(&rnd)}
	for &one in s.kept do one = one_in(&rnd, 3) ? 0 : address_of(&s.objects[below(&rnd, OBJECT_COUNT)])
	s.pool = {below(&rnd, 100), address_of(&s.turns[0])}
	for &turn, i in s.turns do turn = {address_of(&s.turns[(i + 1) % TURN_COUNT]), some_word(&rnd)}
	s.free_lists = {}
	world.live, world.told = {}, {}
	world.free_count = BLOCK_COUNT
	for i in 0 ..< BLOCK_COUNT {
		world.blocks.at[i][0] = 0
		world.free[BLOCK_COUNT - 1 - i] = u8(i)
	}
	for &word in words_of(world.thread) do word = some_word(&rnd)
}

// The same bytes as words.
@(private = "file")
words_of :: proc(bytes: ^[$N]u8) -> []u64 {
	return ([^]u64)(bytes)[:N / 8]
}

// Where a `p` can be.
@(private = "file")
some_place :: proc(rnd: ^Random) -> u64 {
	return SHARED_BASE + 8 * below(rnd, (DATA_SIZE - REACH) / 8 + 1)
}

// What a function is called with.
world_input :: proc(world: ^World, letter: u8, place: u32, room: u64) -> u64 {
	rnd := random_from(world.seed ~ mixed(u64(place + 77)))
	s := world.shared
	switch letter {
	case 'n': return below(&rnd, 8)
	case 'd': return below(&rnd, 4)
	case 'y', 'b': return below(&rnd, 2)
	case 'f': return some_float(&rnd)
	case 'p': return some_place(&rnd)
	case 'u': return one_in(&rnd, 3) ? 0 : some_place(&rnd)
	case 'w': return SHARED_BASE + 8 * below(&rnd, (DATA_SIZE - LENT) / 8 + 1)
	case 'c': return address_of(&s.cells[below(&rnd, CELL_COUNT - CELLS_REACH + 1)])
	case 'q': return address_of(&s.bools)
	case 's': return one_in(&rnd, 2) ? address_of(&s.literals[below(&rnd, LITERAL_COUNT)]) : address_of(&s.strings[below(&rnd, STRING_COUNT)])
	case 'o': return address_of(&s.objects) + size_of(Counted) * below(&rnd, OBJECT_COUNT + TWIN_COUNT) // the twins come right after them
	case 'x': return tables.x[below(&rnd, TABLE_COUNT)]
	case 'e': return address_of(&tables.closures[below(&rnd, TABLE_COUNT)])
	case 'a': return u64(uintptr(rawptr(INPUT_TEXTS[below(&rnd, len(INPUT_TEXTS))])))
	case 'r': return room
	}
	return some_word(&rnd)
}

// What there is to see at a call, or at the end.
world_memory :: proc(world: ^World) -> u64 {
	mix :: proc(hash: ^u64, words: []u64) {
		for word in words {
			hash^ = (hash^ ~ word) * 0xff51afd7ed558ccd
			hash^ ~= hash^ >> 29
		}
	}
	#assert(offset_of(Shared, text) % 8 == 0)
	hash := u64(0x452821e638d01377)
	mix(&hash, ([^]u64)(world.shared)[:offset_of(Shared, text) / 8])
	mix(&hash, words_of(world.thread))
	for &words, i in world.blocks.at {
		if i not_in world.told do continue
		mix(&hash, {u64(i), words[0], words[1] != 0 ? 1 : 0}) // where its drop is isn't the same in every run
		mix(&hash, words[2:])
	}
	return hash
}

// Which of the blocks it's in, if it's in one.
@(private = "file")
block_of :: proc(address: u64) -> (i: int, is: bool) {
	at := address - BLOCKS_BASE
	return int(at / BLOCK_SIZE), at < size_of(Blocks)
}

// Whether that's in an object which isn't there, as it was never made or has been let go of, or reaches past one.
world_gone :: proc(world: ^World, address: u64, size: int) -> bool {
	i := block_of(address) or_return
	last, is := block_of(address + u64(size) - 1)
	return i not_in world.live || !is || last != i
}

// Whether that's an object which never changes, or a closure if it has to be one.
world_constant :: proc(world: ^World, address: u64, closure := false) -> bool {
	at := address - address_of(&tables.closures)
	if at < size_of(tables.closures) do return at % size_of(tables.closures[0]) == 0
	i, _ := slice.binary_search_by(world.constants, Placed_Object{address, closure}, by_address)
	return i < len(world.constants) && world.constants[i].address == address
}

// The order of `constants`. Of two at one address the closure comes last.
by_address :: proc(a, b: Placed_Object) -> slice.Ordering {
	return a.address != b.address ? slice.cmp(a.address, b.address) : slice.cmp(int(a.closure), int(b.closure))
}

@(private = "file")
add :: proc(world: ^World, what: u64) {
	world.log = mixed(world.log ~ what) + 0x632be59bd9b4e019
}

// Somebody outside knows of what's at an address, or finds it where everyone looks, and so of all that's in there.
@(private = "file")
tell :: proc(world: ^World, address: u64) {
	found :: proc(world: ^World, left: ^Block_Set, at: u64) {
		if i, is := block_of(at); is && i in world.live && i not_in world.told {
			world.told += {i}
			left^ += {i}
		}
	}
	left: Block_Set
	found(world, &left, address)
	for at in world.shared.kept do found(world, &left, at)
	// What was told before can have something new in it by now.
	left += world.told
	for left != {} {
		i := int(intrinsics.count_trailing_zeros(transmute(u32)left))
		left -= {i}
		for at in world.blocks.at[i][2:] do found(world, &left, at)
	}
}

// A new object: 0 after what it starts with up to `size`, and from there on whatever was there before. The runtime's own variables change with it.
@(private = "file")
allocate :: proc(world: ^World, size, more, drop: u64) -> u64 {
	if size < 16 || size > BLOCK_SIZE || more > BLOCK_SIZE - size {
		world.wrong = "an object is made of a size that none has"
		return 0
	}
	if world.free_count == 0 {
		world.stopped = true // as when there's no memory
		return 0
	}
	world.free_count -= 1
	i := int(world.free[world.free_count])
	world.live += {i}
	words := &world.blocks.at[i]
	for &word, k in words do word = mixed(world.seed ~ mixed(u64(i * 64 + k)))
	mem.zero(words, int(size))
	starts := (^Counted)(words)
	starts.count, starts.size_class, starts.drop = 1, u16(1 + i % 15), drop
	pool := &world.shared.pool
	turn := (^Turn)(uintptr(pool.turn))
	pool.made += 1
	turn.number = mixed(turn.number ~ pool.made)
	pool.turn = turn.next
	return address_of(words)
}

// All that a run of a function did, as one number: the calls it made and, if it came back, what it gave and left in memory and in its room.
world_seen :: proc(world: ^World, name: Name, back: bool, result: [2]u64, room: [4]u64) -> u64 {
	if !back do return world.log
	tell(world, name.result == 'o' ? result[0] : 0)
	two := opt.two_words(result_kind(name.result))
	if said := world.said; said != nil {
		switch name.result {
		case 'b', 'y': fmt.sbprintf(said, "  gives %d", u8(result[0]))
		case 'v', 'r', 'x': strings.write_string(said, "  gives nothing to compare")
		case: say_hex(said, "  gives ", result[0])
		}
		if two do say_hex(said, " and ", result[1])
		fmt.sbprintf(said, ", with memory %x%s\n", world_memory(world), world.unwinding^ != 0 ? ", unwinding" : "")
	}
	switch name.result {
	case 'v', 'r':
	case 'b', 'y': add(world, u64(u8(result[0])))
	case 'x': add(world, result[0] != 0 ? 1 : 0) // where a function is isn't the same in every run
	case 'f', 'l', 'h': add(world, plain_float(result[0]))
	case: add(world, result[0])
	}
	if two do add(world, name.result == 'm' || name.result == 'h' ? plain_float(result[1]) : result[1])
	for word in room do add(world, word)
	add(world, u64(world.unwinding^))
	add(world, world_memory(world))
	add(world, u64(card(world.live))) // how many objects nobody let go of
	return world.log
}

say_hex :: proc(said: ^strings.Builder, before: string, n: u64) {
	fmt.sbprintf(said, n == 0 ? "%s%x" : "%s0x%x", before, n)
}

// What an outside function does to memory.
@(private = "file")
changes :: proc(world: ^World, rnd: ^Random) {
	s := world.shared
	if !one_in(rnd, 3) {
		word := some_word(rnd)
		intrinsics.unaligned_store((^u64)(&s.data[below(rnd, DATA_SIZE - 7)]), word)
	}
	if one_in(rnd, 4) {
		cell := one_in(rnd, 4) ? 0 : some_place(rnd)
		s.cells[below(rnd, CELL_COUNT)] = cell
	}
	if one_in(rnd, 4) {
		b := u8(below(rnd, 2))
		s.bools[below(rnd, BOOL_COUNT)] = b
	}
	if one_in(rnd, 4) {
		word := some_word(rnd)
		s.weak[below(rnd, 4)] = word
	}
	if one_in(rnd, 4) {
		word := some_word(rnd)
		s.objects[below(rnd, OBJECT_COUNT)].second = word
	}
	if one_in(rnd, 4) {
		word := some_word(rnd)
		s.twins[below(rnd, TWIN_COUNT)].second = word
	}
	if one_in(rnd, 4) {
		one := below(rnd, KEPT_COUNT)
		other := below(rnd, KEPT_COUNT)
		s.kept[one], s.kept[other] = s.kept[other], s.kept[one]
	}
	if world.told != {} && !one_in(rnd, 3) {
		// One of the objects that it knows of.
		i := int(below(rnd, BLOCK_COUNT))
		for !(i in world.told) do i = (i + 1) % BLOCK_COUNT
		word := some_word(rnd)
		world.blocks.at[i][one_in(rnd, 4) ? 2 : 3] = word
	}
	if one_in(rnd, 4) {
		b := u8(next_random(rnd))
		world.thread[below(rnd, THREAD_SIZE)] = b
	}
}

// A call of an outside function, with its words as they are in registers and memory: a `b` or `y` can have anything above its low byte.
world_call :: proc(world: ^World, name: Name, text: string, args: [^]u64) -> (result: [2]u64) {
	said, quiet := world.said, is_quiet(name)
	if said != nil do fmt.sbprintf(said, "  %s(", text)
	// One that nobody can tell was called gives the same whatever was called before it.
	log_before := world.log
	if quiet do world.log = mixed(world.seed)
	add(world, name.hash)
	has_called := false
	for i in 0 ..< len(name.params) {
		letter, arg := name.params[i], args[i]
		seen, given := arg, arg
		if said != nil && i > 0 do strings.write_string(said, ", ")
		switch letter {
		case 'b', 'y':
			seen = u64(u8(arg)) // what the register has above that can be left from an address
			given = seen
		case 'f': seen = plain_float(arg)
		case 'w':
			// Of a frame's, what's there is all that's the same in every run.
			here := arg >= SHARED_BASE && arg < SHARED_BASE + size_of(Shared)
			if .Does_Nothing not_in name.flags {
				if world.can_read != nil && !world.can_read(world, arg, LENT) {
					world.wrong = "a call is given an address with less there than its name says, or with something never written"
					return
				}
				if said != nil do strings.write_string(said, here ? "shared:" : "a frame's:")
				for word in intrinsics.unaligned_load((^[LENT / 8]u64)(uintptr(arg))) {
					add(world, word)
					if said != nil do fmt.sbprintf(said, " %x", word)
				}
			}
			if !here do seen = 1
		case 'a':
			told := text_at(world, arg, "a call is given an address where no text is")
			if world.wrong != "" do return
			if said != nil do strings.write_string(said, told)
			seen = more_hash(0, told)
		case 'e', 'x':
			seen = 2 // where a function is isn't the same in every run, and what it does is
			function := arg
			if letter == 'e' {
				if !world_constant(world, arg, true) {
					world.wrong = "a call is given what's no closure for one"
					return
				}
				closure := object_at(arg)
				function = closure.first
				add(world, closure.second)
			}
			if .Calls not_in name.flags || world.back == nil do break
			address := SHARED_BASE + 8 * (mixed(world.log ~ 5) % ((DATA_SIZE - LENT) / 8 + 1))
			called, back := world.back(world, function, mixed(world.log), address)
			if !back do return
			if !has_called do seen = called
			has_called = true
		case 'r': seen = 3
		}
		if _, is := block_of(given); is && !quiet do tell(world, given)
		add(world, seen)
		if said != nil && letter != 'a' && !(letter == 'w' && seen == 1) do say_hex(said, "", seen)
	}
	if !quiet do tell(world, 0)
	before := .Does_Nothing in name.flags ? 0 : world_memory(world)
	add(world, before)

	// What it does is made of all that was given to it so far, and so is what it gives back.
	rnd := random_from(world.log ~ world.seed)
	if said != nil do fmt.sbprintf(said, ") with memory %x", before)
	if .Stops in name.flags && one_in(&rnd, 6) {
		world.stopped = true
		if said != nil do strings.write_string(said, ", and it stops\n")
		return
	}
	if !quiet do changes(world, &rnd)
	for i in 0 ..< len(name.params) {
		to := ([^]u64)(uintptr(args[i]))
		if name.params[i] == 'w' && .Writes in name.flags && !one_in(&rnd, 3) {
			word := some_word(&rnd)
			intrinsics.unaligned_store(&to[below(&rnd, LENT / 8)], word)
		}
		if name.params[i] == 'r' do for j in 0 ..< 4 do intrinsics.unaligned_store(&to[j], some_word(&rnd))
	}
	if .Unwinds in name.flags && one_in(&rnd, 5) do world.unwinding^ = 1

	result[0] = next_random(&rnd)
	result[1] = next_random(&rnd)
	switch name.result {
	case 'i': result[0] = some_word(&rnd)
	case 'y', 'b': result[0] = result[0] &~ 0xff | (.Tells in name.flags ? u64(world.unwinding^) : below(&rnd, 2))
	case 'f': result[0] = some_float(&rnd)
	case 'p': result[0] = some_place(&rnd)
	case 'u': result[0] = one_in(&rnd, 3) ? 0 : some_place(&rnd)
	case 's': result[0] = world_input(world, 's', u32(next_random(&rnd)), 0)
	case 'o':
		result[0] = world_input(world, 'o', u32(next_random(&rnd)), 0)
		if .Fresh not_in name.flags && (world.unwinding^ != 0 || quiet || one_in(&rnd, 2)) do break
		made := allocate(world, size_of(Counted), 0, one_in(&rnd, 3) ? 0 : tables.x[0])
		if world.stopped {
			if said != nil do strings.write_string(said, ", and there's no memory\n")
			return
		}
		result[0] = made
		one := object_at(made)
		one.flags = one_in(&rnd, 4) ? CROSSING : 0
		one.first = below(&rnd, 2)
		one.second = some_word(&rnd)
		if .Fresh not_in name.flags do tell(world, made)
	case 'x': result[0] = tables.x[below(&rnd, TABLE_COUNT)]
	case 't':
		result[0] = below(&rnd, 2)
		result[1] = some_word(&rnd)
	case 'j':
		result[0] = some_word(&rnd)
		result[1] = some_word(&rnd)
	case 'm':
		result[0] = some_word(&rnd)
		result[1] = some_float(&rnd)
	case 'l':
		result[0] = some_float(&rnd)
		result[1] = some_word(&rnd)
	case 'h':
		result[0] = some_float(&rnd)
		result[1] = some_float(&rnd)
	case 'r': for i in 0 ..< len(name.params) do if name.params[i] == 'r' do result[0] = args[i]
	}
	if said != nil {
		switch name.result {
		case 'x', 'r': strings.write_string(said, " gives an address")
		case 'b', 'y': fmt.sbprintf(said, " gives %d", result[0] & 1)
		case 'v':
		case: say_hex(said, " gives ", result[0])
		}
		if opt.two_words(result_kind(name.result)) do say_hex(said, " and ", result[1])
		strings.write_string(said, world.unwinding^ != 0 ? ", unwinding\n" : "\n")
	}
	if quiet do world.log = log_before
	return result
}

// Something that's seen like a call of an outside function, and does to memory what one does.
@(private = "file")
happens :: proc(world: ^World, what, with, said_as: string) {
	name, _ := read_name("out_0_0_v")
	name.hash = more_hash(more_hash(name.hash, with), what)
	world_call(world, name, said_as, nil)
}

// What a failure says, which is all that's seen of it. It starts unwinding.
@(private = "file")
fails :: proc(world: ^World, location: u64, what: string) {
	at := text_at(world, location)
	happens(world, what, at, world.said == nil ? "" : fmt.aprintf("failure at %s, %s", at, what))
	world.unwinding^ = 1
}

// The text at an address. Where there's none something went wrong before, and only the interpreter can tell. Otherwise it's a crash, also where it's null, which
// Odin takes for no text.
@(private = "file")
text_at :: proc(world: ^World, at: u64, wrong := "a panic is given an address where no text is") -> string {
	if world.can_read == nil {
		_ = intrinsics.volatile_load((^u8)(uintptr(at)))
	} else if !world.can_read(world, at, 0) {
		world.wrong = wrong
		return ""
	}
	return string(cstring(rawptr(uintptr(at))))
}

@(private = "file")
object_at :: proc(at: u64) -> ^Counted {
	return (^Counted)(uintptr(at))
}

@(private = "file")
string_at :: proc(at: u64) -> string {
	is := object_at(at)
	return string(([^]u8)(uintptr(is.second))[:is.first])
}

// An object that nobody has a count of goes. A package can have a function of its own that's called then, so that can do anything but unwind, and what was in the
// object isn't there any more.
@(private = "file")
goes :: proc(world: ^World, at: u64) {
	object := object_at(at)
	i, in_block := block_of(at)
	// One without a drop goes without a sound.
	if !in_block || object.drop != 0 {
		if in_block do tell(world, at)
		happens(world, "an object goes", "", "an object goes")
	}
	rnd := random_from(world.log)
	object.first = next_random(&rnd)
	object.second = next_random(&rnd)
	if !in_block do return
	if world.free_count == BLOCK_COUNT {
		// None is there any more, so this one or another went twice. While some are still there nobody notices that.
		world.wrong = GONE
		return
	}
	for &word in world.blocks.at[i][4:] do word = next_random(&rnd)
	world.live -= {i}
	world.told -= {i}
	world.free[world.free_count] = u8(i)
	world.free_count += 1
}

// What a function takes that's given objects: from args[at] on, so many of them.
@(private = "file")
Takes :: struct {
	name:      string,
	at, count: int,
	of:        u64, // each is one of the first so many that are counted: the strings, or all of them and those that were made since
	null:      bool, // or null
	constant:  bool, // or one that's never counted, as nothing changes it
}
@(private = "file")
STRINGS, ALL :: LITERAL_COUNT + STRING_COUNT, LITERAL_COUNT + STRING_COUNT + OBJECT_COUNT + TWIN_COUNT
@(private = "file", rodata)
TAKES := [?]Takes {
	{"lab_retain", 0, 1, ALL, true, true},
	{"lab_release", 0, 1, ALL, true, true},
	{"lab_length", 0, 1, STRINGS, false, false},
	{"sl_string_eq", 0, 2, STRINGS, false, false},
	{"sl_string_starts_with", 0, 2, STRINGS, false, false},
	{"sl_string_ends_with", 0, 2, STRINGS, false, false},
	{"lab_byte_at", 1, 1, STRINGS, false, false},
	{"lab_result_is_ok", 0, 1, ALL, false, false},
	{"lab_result_is_err", 0, 1, ALL, false, false},
	{"lab_result_get_i64", 0, 1, ALL, false, false},
	{"lab_ref_get_obj", 0, 1, ALL, false, true},
	{"lab_ref_get_str", 0, 1, STRINGS, false, false},
	{"lab_ref_cast", 0, 1, ALL, true, true},
	{"sl_retain_slow", 0, 1, ALL, false, true},
	{"sl_release_slow", 0, 1, ALL, false, true},
	{"sl_free", 0, 1, ALL, false, false},
	{"lab_con_unique", 0, 1, ALL, false, true},
}

@(private = "file")
NO_OBJECT, GONE :: "a function is given what's no string, or no object", "a function is given an object that's gone"

// Why a function can't be given that, or "".
@(private = "file")
cant_take :: proc(world: ^World, takes: Takes, at: u64) -> string {
	if at == 0 do return takes.null ? "" : NO_OBJECT
	s, is := world.shared, false
	if i, in_block := block_of(at); in_block {
		is = takes.of == ALL && at == address_of(&world.blocks.at[i])
	} else {
		from := at - address_of(&s.literals)
		is = at >= address_of(&s.literals) && from % size_of(Counted) == 0 && from / size_of(Counted) < takes.of
	}
	if !is && !(takes.constant && world_constant(world, at)) do return NO_OBJECT
	object := object_at(at)
	if takes.name == "sl_free" {
		if object.count != 0 do return "an object goes that's still counted"
	} else if object.count == 0 {
		return GONE
	}
	// One that has gone has anything for its text, and something can have counted it again since.
	if takes.of == STRINGS && !is_text(world, object.second, object.first) do return "a function is given a string that has lost its text"
	return ""
}

// Whether so many bytes from there on are among the strings'.
@(private = "file")
is_text :: proc(world: ^World, at, size: u64) -> bool {
	first := address_of(&world.shared.text)
	return at >= first && at <= first + TEXT_SIZE && size <= first + TEXT_SIZE - at
}

// The functions a writer or the compiler knows by name, where the module has none of that name. False for one there isn't.
world_known :: proc(world: ^World, name: string, args: [^]u64) -> (result: [2]u64, is: bool) {
	for takes in TAKES {
		if name != takes.name do continue
		for at in args[takes.at:][:takes.count] {
			if why := cant_take(world, takes, at); why != "" {
				world.wrong = why
				return {}, true
			}
		}
		break
	}
	OPEN :: u64(0xD5D5D5D5D5D5D5D5)
	// A register that has a Bool in its low byte has anything above that.
	in_low_byte :: proc(is: bool) -> [2]u64 {return {OPEN &~ 0xff | (is ? 1 : 0), OPEN}}
	result = OPEN
	switch name {
	case "lab_unwound": result[0] = OPEN &~ 0xff | u64(world.unwinding^)
	case "lab_release", "sl_release_slow":
		if args[0] == 0 do break
		object := object_at(args[0])
		if object.flags & IMMORTAL != 0 do break
		object.count -= 1
		if object.count == 0 do goes(world, args[0])
	case "sl_free": goes(world, args[0])
	case "sl_defer_begin":
		world.deferring += 1
		result = {u64(world.unwinding^), u64(world.deferring)}
		world.unwinding^ = 0
	case "sl_defer_end":
		if world.deferring == 0 || args[1] != u64(world.deferring) do world.wrong = "a deferred call ends that isn't the last to have begun"
		if world.deferring != 0 do world.deferring -= 1
		// What failed in a deferred call goes on only if nothing did before it: this has one kind of failure where the runtime has more.
		if args[0] != 0 do world.unwinding^ = 1
	case "lab_retain", "sl_retain_slow", "lab_ref_get_obj", "lab_ref_get_str", "lab_ref_cast":
		if args[0] != 0 && object_at(args[0]).flags & IMMORTAL == 0 do object_at(args[0]).count += 1
		if strings.has_prefix(name, "lab_ref") do result[0] = args[0] // the three that give it back
	case "lab_length": result[0] = object_at(args[0]).first
	case "sl_string_eq": result = in_low_byte(string_at(args[0]) == string_at(args[1]))
	case "sl_string_starts_with": result = in_low_byte(strings.has_prefix(string_at(args[0]), string_at(args[1])))
	case "sl_string_ends_with": result = in_low_byte(strings.has_suffix(string_at(args[0]), string_at(args[1])))
	case "memcmp":
		size, order := args[2], 0
		if size != 0 {
			if !is_text(world, args[0], size) || !is_text(world, args[1], size) {
				world.wrong = "bytes are compared that are no text"
				break
			}
			order = mem.compare_ptrs(rawptr(uintptr(args[0])), rawptr(uintptr(args[1])), int(size))
		}
		// It's less or more than 0, and nobody says by how much. The rest of the register is whatever was there.
		result[0] = OPEN &~ 0xffffffff | (order < 0 ? 0x80000000 : order > 0 ? 0x10000 : 0)
	case "sl_alloc": result[0] = allocate(world, args[0], 0, args[1])
	case "sl_alloc_more": result[0] = allocate(world, args[0], args[1], args[2])
	case "lab_con_unique": result = in_low_byte(object_at(args[0]).flags == 0 && object_at(args[0]).count == 1)
	case "lab_ref_none": result[0] = 0
	case "lab_ref_present": result = in_low_byte(args[0] != 0)
	case "lab_ref_some_obj", "lab_ref_some_str": result[0] = args[0]
	case "lab_result_is_ok": result = in_low_byte(u8(object_at(args[0]).first) == 0)
	case "lab_result_is_err": result = in_low_byte(u8(object_at(args[0]).first) == 1)
	case "lab_result_get_i64": result[0] = object_at(args[0]).second
	case "sl_panic":
		at, why := text_at(world, args[0]), text_at(world, args[1])
		happens(world, why, at, world.said == nil ? "" : fmt.aprintf("the end at %s, %s", at, why))
		world.stopped = true
	case "lab_panic": fails(world, args[0], text_at(world, args[1]))
	case "lab_byte_at":
		if text := string_at(args[1]); args[2] < u64(len(text)) {
			result[0] = u64(text[args[2]])
		} else {
			fails(world, args[0], "out of range")
			result[0] = max(u64)
		}
	case "sl_out_div", "sl_out_rem":
		a, b := i64(args[0]), i64(args[1])
		if b == 0 || b == -1 do world.wrong = "a number is divided by what nobody ruled out"
		else do result[0] = u64(name == "sl_out_div" ? a / b : a % b)
	case "lab_div", "lab_rem":
		a, b, divides := i64(args[1]), i64(args[2]), name == "lab_div"
		result[0] = 0
		if b == 0 do fails(world, args[0], "division by zero")
		else if b != -1 do result[0] = u64(divides ? a / b : a % b)
		else if divides && a == min(i64) do fails(world, args[0], "integer overflow in /")
		else if divides do result[0] = u64(-a)
	case: return result, false
	}
	return result, true
}
