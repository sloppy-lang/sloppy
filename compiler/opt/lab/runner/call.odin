#+build linux
package main

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:sys/linux"
import "core:sys/posix"
import lab "../"
import opt "../../"

/*
How a function of an object is called, how it calls what's outside of it, and how a run ends that doesn't come back.

Between this program and an object there's some machine code, which code_amd64.odin and code_arm64.odin write:

  enter  calls a function, with what an Invoke says in every register and on the stack
  stub   is where the calls of outside functions come to, and calls `outside`
  leave  ends a run from wherever that is, as C's longjmp does, and has `enter` return

C's own won't do for that: setjmp returns twice, which a compiler has to know of, and Odin's doesn't. `enter` only ever returns once, as any call does: after
the function did, or because of `leave`.

The code is written when the program starts, by the assembler in Odin's library. Odin's `asm` can't say this. It follows what's in each register, so it
doesn't let code save one that it never saw a value go into. And assembly in a file would take an assembler to build, and a linker that's told of it.

To an object `outside` is a function of C, so there's no `context` in it. The world needs one, for its allocator, and for what happens when a check of ours
fails. So `outside` takes the one that there was before the runs.

A signal comes between any two instructions. Its handler has no `context` either, and needs none: it looks at a few of the variables below, writes to others,
and returns or leaves. It has a stack of its own, as a function that calls itself without end leaves nothing of the other.
*/

ARM64 :: ODIN_ARCH == .arm64

// What C passes in registers. The floats are their bits.
Registers :: struct {
	ints, floats: [8]u64, // x86-64 has only six of the first
	sret:         u64, // for ARM64: where a result goes that's larger than two words
}

// A call into an object.
Invoke :: struct {
	using registers:      Registers,
	function:             u64,
	stack:                [opt.LAB_MAX_PARAMS]u64,
	stack_size:           u64, // how much of that there is, in bytes
	kept:                 [KEPT_COUNT]u64, // the registers that a function has to leave as they were, and after it, what it left in them
	out, floats_out:      [2]u64,
	// What this program has in those registers and in ARM64's frame pointer, where its stack is, and where it goes on, for `leave`. When a function returns,
	// that's taken from the stack, as in any program. There it's right above the function's own words, so one that writes too far has changed it.
	our_kept:                        [KEPT_COUNT]u64,
	our_frame, our_stack, our_place: u64,
}

// A call out of one, to the symbol of that number.
Outside :: struct {
	using registers: Registers,
	symbol:          u64,
	floats_used:     u64, // for x86-64: in its low byte, how many registers a variadic function is told have floats
	stack:           [^]u64,
	out, floats_out: [2]u64,
}
#assert(size_of(Outside) % 16 == 0)

Code :: struct {
	enter:          proc "c" (call: ^Invoke),
	leave:          proc "c" (call: ^Invoke) -> !,
	stub:           rawptr,
	thread_pointer: proc "c" () -> u64, // what the address of a thread's variable is counted from
}
code: Code

// Makes it, in memory of its own. Nobody can write there after, as a function that does would spoil it for all the others.
make_code :: proc() -> bool {
	memory := executable_memory(1 << 14) or_return
	made: [4]rawptr
	used := 0
	for write, i in ([4]proc(to: ^Piece){write_enter, write_leave, write_stub, write_thread_pointer}) {
		piece: Piece
		write(&piece)
		defer delete(piece)
		made[i] = &memory[used]
		used = mem.align_forward_int(used + assemble(piece[:], memory[used:]), 16)
	}
	code = transmute(Code)made
	clear_cache(memory)
	return linux.mprotect(raw_data(memory), len(memory), {.READ, .EXEC}) == nil
}

// This thread's variables that an object names. They're in this program's own block of them, which is at a place that's known from the thread's pointer, as an
// object that's linked into a program has them.
@(thread_local)
tls_data: struct #align (16) {
	bytes: [lab.THREAD_SIZE]u8,
}
@(thread_local)
sl_unwinding: u8
// What the runtime has for blocks that are free, by size class: the lists of them, how many are on each, and how many it gave out. There are none, as in
// `lab.Shared`, so who looks there has to ask for one after all. They can't be in that, as it's further from the thread's pointer than an object can say.
@(thread_local)
free_blocks: struct {
	lists:  [16]u64,
	counts: [16]u32,
	given:  u64,
}

// What an object names that it hasn't got, by the number of its stub.
Symbol :: struct {
	text:  string,
	name:  lab.Name,
	named: bool, // or it's one of those that the compiler knows
}
symbols: [dynamic]Symbol

world: lab.World
our_context: runtime.Context
called_back_name: lab.Name

first: Invoke // the call that a run is
current: ^Invoke // and the last one that isn't over, which the machine code keeps
how: lab.End
ticks_left: u32

// What's going on, for a signal handler to know whose doing it is.
Doing :: enum u8 {
	Nothing, // no run is going on
	Running, // in an object's code
	Outside, // in this program's, in the middle of a run
}
doing: Doing

now_doing :: #force_inline proc "contextless" (what: Doing) {
	intrinsics.volatile_store(&doing, what)
}

// Ends it from wherever it is. Whatever goes wrong after that is this program's.
end_run :: proc "contextless" (end: lab.End) -> ! {
	how = end
	now_doing(.Nothing)
	code.leave(&first)
}

catch_signals :: proc() {
	@(static) stack: [1 << 16]u8
	on := posix.stack_t{ss_sp = &stack, ss_size = size_of(stack)}
	posix.sigaltstack(&on, nil)
	action := posix.sigaction_t{sa_handler = on_signal, sa_flags = {.ONSTACK, .SA_NODEFER}}
	for signal in ([]posix.Signal{.SIGILL, .SIGTRAP, .SIGSEGV, .SIGBUS, .SIGFPE, .SIGPROF}) do posix.sigaction(signal, &action, nil)
}

@(private = "file")
on_signal :: proc "c" (signal: posix.Signal) {
	what := intrinsics.volatile_load(&doing)
	if signal == .SIGPROF {
		if what == .Nothing do return
		ticks_left -= 1
		if ticks_left == 0 do end_run(.Long)
		return
	}
	// A check of ours that fails traps too, and nobody is to take that for the function's own.
	trapped := signal == .SIGILL || signal == .SIGTRAP
	if what == .Nothing || trapped && what == .Outside do posix._exit(3)
	end_run(trapped ? .Trapped : .Crashed)
}

// Where each word of a call goes, by the letters of its name.
Place :: struct {
	in_: enum u8 {
		Int,
		Float,
		Sret,
		Stack,
	},
	i:   u8,
}
Places :: [opt.LAB_MAX_PARAMS]Place

place :: proc(name: lab.Name, to: ^Places) -> (on_stack: int) {
	ints, floats := 0, 0
	for i in 0 ..< len(name.params) {
		letter := name.params[i]
		switch {
		case letter == 'r' && ARM64: to[i] = {.Sret, 0}
		case letter == 'f' && floats < 8:
			to[i] = {.Float, u8(floats)}
			floats += 1
		case letter != 'f' && letter != 'k' && ints < INT_REGISTERS:
			to[i] = {.Int, u8(ints)}
			ints += 1
		case:
			to[i] = {.Stack, u8(on_stack)}
			on_stack += 1
		}
	}
	return
}

word_at :: proc(place: Place, registers: ^Registers, stack: [^]u64) -> ^u64 {
	switch place.in_ {
	case .Int: return &registers.ints[place.i]
	case .Float: return &registers.floats[place.i]
	case .Sret: return &registers.sret
	case .Stack:
	}
	return &stack[place.i]
}

// The words of a result. What has only one is in the first of them.
result_at :: proc(letter: u8, out, floats_out: ^[2]u64) -> [2]^u64 {
	switch letter {
	case 'f', 'h': return {&floats_out[0], &floats_out[1]}
	case 'm': return {&out[0], &floats_out[0]}
	case 'l': return {&floats_out[0], &out[0]}
	}
	return {&out[0], &out[1]}
}

// Calls a function of the object with its words, and says if it left the registers as it has to. Or the run is over, and `how` says why.
invoke :: proc(call: ^Invoke, name: lab.Name, function: u64, words: []u64) -> (result: [2]u64, kept: bool) {
	for i in 0 ..< 8 do call.ints[i], call.floats[i] = 0xa1a1a1a1a1a1a1a1 + u64(i), 0xb1b1b1b1b1b1b1b1 + u64(i)
	call.sret = 0xa9a9a9a9a9a9a9a9
	call.kept = KEPT_FILL
	call.function = function
	at: Places = ---
	call.stack_size = u64(place(name, &at) + 1) / 2 * 16 // the stack is at a multiple of 16 bytes at a call
	for i in 0 ..< len(name.params) {
		word := words[i]
		// What a register has above a BOOL's low 4 bytes, or on ARM64 above its low one, is anything.
		if letter := name.params[i]; letter == 'b' || letter == 'y' do word |= ARM64 ? 0xd2d2d2d2d2d2d200 : 0xd2d2d2d200000000
		word_at(at[i], call, raw_data(&call.stack))^ = word
	}
	now_doing(.Running)
	code.enter(call)
	if how != .Back do return // that was `leave`
	now_doing(.Outside)
	at_result := result_at(name.result, &call.out, &call.floats_out)
	return {at_result[0]^, at_result[1]^}, call.kept == KEPT_FILL
}

// What `world_call` has for an outside function that calls one of the module's.
called_back :: proc(_: ^lab.World, function, word, address: u64) -> (result: u64, back: bool) {
	call: Invoke = ---
	gives, kept := invoke(&call, called_back_name, function, {word, address})
	if !kept do end_run(.Broken)
	return gives[0], true // or the run is over
}

// What `stub` calls.
outside :: proc "c" (call: ^Outside) {
	now_doing(.Outside)
	context = our_context
	call.out = {0xc5c5c5c5c5c5c5c5, 0xc7c7c7c7c7c7c7c7}
	call.floats_out = call.out
	// The stack is aligned to 16 bytes at a call, so an SSE instruction there can rely on it.
	if uintptr(call.stack) % 16 != 0 do end_run(.Broken)
	if call.symbol >= u64(len(symbols)) do end_run(.Crashed) // it came into the middle of a stub
	to := &symbols[call.symbol]
	if !to.named {
		// One that the compiler knows, all of whose words go in registers, as what it gives does: a word, or two.
		result, known := lab.world_known(&world, to.text, raw_data(&call.ints))
		if !known || world.wrong != "" do end_run(.Crashed)
		if world.stopped do end_run(.Stopped)
		call.out = result
		now_doing(.Running)
		return
	}
	name := to.name
	args: [opt.LAB_MAX_PARAMS]u64 = ---
	at: Places = ---
	place(name, &at)
	floats := u8(0)
	for i in 0 ..< len(name.params) {
		word := word_at(at[i], call, call.stack)^
		args[i] = word
		// clang takes a bool in a register for one of 4 bytes on x86-64, and of 1 on ARM64.
		if name.params[i] == 'b' && (ARM64 || at[i].in_ == .Stack ? u64(u8(word)) : u64(u32(word))) > 1 do end_run(.Broken)
		if at[i].in_ == .Float do floats += 1
	}
	// A variadic function is told in %al how many registers have floats, or any more than that up to 8.
	if !ARM64 && name.prefix == .Var && (u8(call.floats_used) < floats || u8(call.floats_used) > 8) do end_run(.Broken)
	result := lab.world_call(&world, name, to.text, raw_data(&args))
	if world.wrong != "" do end_run(.Crashed)
	if world.stopped do end_run(.Stopped)
	at_result := result_at(name.result, &call.out, &call.floats_out)
	// On ARM64 there's nothing in x0 after a result that's larger than two words.
	if name.result != 'v' && !(ARM64 && name.result == 'r') do at_result[0]^ = result[0]
	if opt.two_words(lab.result_kind(name.result)) do at_result[1]^ = result[1]
	now_doing(.Running)
}
