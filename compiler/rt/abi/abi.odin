// What a program's own code, the runtime's parts and a package's C agree on: how objects lie in memory, and the numbers that mean something to more than one of
// them. C sees the same in runtime/sloppy.h and runtime/tasks.h, and check.sh holds the two to each other. There's nothing here that runs.
package abi

// What every counted object starts with.
Object :: struct {
	using _: struct #raw_union {
		using counted: struct {
			refs:       u32,
			flags:      Flags,
			size_class: u16, // which free list it goes back on, in units of SIZE_STEP, or 0 if it came from malloc
		},
		next_dead: uintptr, // once `refs` is 0, this links the objects waiting to be freed
	},
	drop: Drop,
}

Drop :: proc "c" (^Object)

SIZE_STEP :: 16 // every block is at a multiple of this
SIZE_CLASSES :: 16 // how many free lists there are, with one for 0 that has nothing on it

Flag :: enum u16 {
	Shared, // other threads may hold it, so counts are atomic
	Immortal, // a literal or a singleton: never counted, never freed
	Gray, White, // the cycle collector's, while it runs
	Weak, // a `Weak` refers to it
	Waited_On, // a channel no other thread has, with tasks waiting on it, which the tasks' code counts if it goes to another core
	Leaf, // an `Atom.leaf`'s cell
}
Flags :: bit_set[Flag; u16]

String :: struct {
	using object: Object,
	len:          i64,
	bytes:        [^]u8,
}

// A string and `Bytes` in C that a package has of its own.
Bytes :: struct {
	data: [^]u8,
	len:  i64,
}

// A program compiled for wasm32 reads and writes these pointers as 8 bytes, where an address has 4: the address in the low half and 0 above it.
Word :: struct($Pointer: typeid) #raw_union {
	value: Pointer,
	word:  u64,
}

// Every closure starts like this. `fn` is called with the closure as its first argument.
Closure :: struct {
	using object: Object,
	fn:           Word(rawptr),
}

// The value of `void`, so generics need no special cases.
Unit :: u8

// An `extern` type that `drops`: a counted object around C's pointer. Its last release closes the pointer, unless dropping it by hand did already and left nil.
Handle :: struct {
	using object: Object,
	handle:       rawptr,
}

// A mutable value being shown and the one it's inside, on the stack of the functions showing them, so a cycle through one ends.
Showing :: struct {
	value: Word(rawptr),
	outer: Word(^Showing),
}

// Builds strings. Most are short, so they start in the builder and end up as one allocation. `bytes` can point into the builder, which therefore can't be copied
// or returned.
Builder :: struct {
	bytes:    [^]u8,
	len, cap: i64,
	showing:  Word(^Showing), // all of its word is 0 where it's nil
	small:    [112]u8,
}

// What a `List<string>` is.
String_List :: struct {
	using object: Object,
	length, cap:  i64,
	items:        [^]Word(^String),
}

File_Result :: struct {
	text:  ^String, // nil if it failed
	error: ^String,
}

// Cycles. Only something that can change after it's made can close one: a `mutable` object, a captured `var`'s box, or an `Atom`'s cell. The compiler registers the
// live ones whose contents could lead back to them, and trial deletion starts from those. A program with none has no table, and links none of this.
Visit :: proc "c" (child: ^Object, label: cstring)
Cycle_Type :: struct {
	drop:  Drop,
	trace: proc "c" (^Object, Visit), // calls it with each counted reference an object holds that could be on a cycle, and a label for reports
	name:  cstring,
	root:  bool, // registered, with its place in the list of roots right after the header
}

// What can go to another core is marked, with everything it reaches, by a walk. Only a program that runs something on another core has a table of these.
Share_Type :: struct {
	drop:   Drop,
	trace:  proc "c" (^Object), // tells the walk what an object holds
	refuse: cstring, // or a type that's only safe on one thread
}

// What the walk has marked and is still to look inside, in order, on this thread.
Share_Work :: struct {
	items:    [^]^Object,
	len, cap: uint,
}

LIST_INSIDE :: 192 // the room for a short list's items, right after it in the same allocation

Sort_Key :: enum i32 { Int, Float, String }

// In a map's or a set's entry, in place of its hash: it was removed, and walks over the entries skip it. A real hash has this bit cleared.
ENTRY_DEAD :: u64(1) << 63

// A map counts the taken places in each TABLE_BLOCK of its index. When a put fills one, or a rebuild finds one full, and the run of taken places through it is
// longer than TABLE_RUN, the map takes its keys to have been chosen to collide, and turns to its hash keyed for this run. A run with no full block in it is at
// most 126 long, and one with a single full block 190, so no lookup or put in a map with the hash every run shares walks further than that. With random hashes a
// map of 8 million has no run much past 60, and rarely fills a block.
TABLE_BLOCK :: 64
TABLE_RUN :: 100
TABLE_SMALL :: 128 // an index this small holds at most 64 keys, so no run in it can be longer, and it keeps no counts
TABLE_KEYED :: transmute(i32)u32(0xfefefefe) // an empty place in a keyed map's index

// What makes a file system call: nil to make it here, or what has a task wait while the blocking pool makes it. What runs there gets plain C strings and buffers,
// held by the task while it waits, since counts aren't atomic. Given no function, it's asked whether it would go to the pool, and answers in the `bool` at `arg`.
Blocking :: proc "c" (fn: proc "c" (rawptr), arg: rawptr)
Write_How :: enum i32 { Over, Create, Append } // writes over what's there, only if nothing is, or after it
Stdin_Read :: proc "c" (into: [^]u8, room: uint) -> i64 // what `read` returns, or -2 if the task was stopped
Run_Elsewhere :: proc "c" (f: proc "c" (rawptr), arg: rawptr) -> bool // has `f` run soon, where it can wait for something. False if it can't

// Tasks.

Unwinding :: enum u8 { None, Cancel, Panic } // whether the current task is on its way out, which a program checks after anything that can fail or wait

Defer :: struct {
	unwinding: Unwinding,
	panic:     ^String,
}

// What a task is, and a few more things these point at, only rt/tasks knows. So it says what they are, and anyone else can do without.
Scope :: struct($Task, $Remote, $On_End: typeid) {
	using object:                        Object,
	owner, first:                        ^Task,
	active:                              i64,
	cancelled, ended, interrupted_owner: bool,
	left:                                bool, // its body has been left, so nothing more can be given to `onEnd`
	panic:                               ^String, // the first among its tasks
	remotes:                             ^Remote, // those of its tasks that are on other cores
	on_end:                              ^On_End, // what `onEnd` was given, last first. Made by the first
}
Scope_End :: enum i32 { Ended, Late, Task_Panicked } // at any time, while the test had what the scope provided or as it ended

Channel :: struct($Task: typeid) {
	using object:                                           Object,
	items:                                                  [^]u8,
	capacity, count, head, item_size:                       i64,
	closed:                                                 bool,
	// How many of `count` belong to receivers that have been woken for them and haven't run yet. Whoever comes along meanwhile doesn't see those, or a busy
	// channel would feed its newcomers and leave whoever waited longest at the back each time.
	promised:                                               i64,
	senders, senders_tail, receivers, receivers_tail:       ^Task,
}

Cancel_State :: enum u8 { Live, Cancelled, Timed_Out }
Cancel :: struct($Run: typeid) {
	using object: Object,
	deadline:     u64, // in nanoseconds on `sl_now_ns`'s clock, or 0 for none
	state:        Cancel_State,
	runs:         ^Run, // those going on now, on any task. Under a lock once it's shared with another core
}

Fd_Wait :: enum i32 { Ready, Timeout, Cancelled }

// What `sl_wait_fd` waits for, and whether it does so in a cancelled task too.
Fd_For :: enum u8 { Read, Write, Anyway }
Fd_Fors :: bit_set[Fd_For; i32]
