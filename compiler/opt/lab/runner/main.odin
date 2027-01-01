#+build linux
// Runs the functions of the objects that a writer made of a random module, with everything around them as world.odin has it, for whoever asks: see ask.odin.
//
// They aren't linked. They're loaded here, so that thousands can be run in a second, and so that each function outside of them is a stub that looks at how it
// was called: every register that C leaves to whoever is called has something else in it after, and what C leaves open in a register that has less than its
// size does too.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"
import lab "../"
import opt "../../"

ENOUGH :: 16 // runs that crashed
MOST_RUNS :: 1 << 22 // of one ask

// What the parent and the child that runs the functions both see. The parent can tell from it how far a child came that crashed.
Between :: struct {
	at, bad:               u32,
	error_size, said_size: u32,
	error:                 [1 << 12]u8,
	said:                  [1 << 20]u8,
}

main :: proc() {
	begin()
	os.exit(answer(0, 1) ? 0 : 2)
}

// Gets ready all that's the same for every question. This thread is the one that answers, as the module's thread-locals are its own.
begin :: proc() {
	if !lab.map_shared() do fail("can't have the memory at %x and %x", lab.SHARED_BASE, lab.BLOCKS_BASE)
	if code.enter == nil && !make_code() do fail("can't have memory for code")
	world = lab.new_world(&tls_data.bytes, &sl_unwinding)
	world.back = called_back
	called_back_name = lab.read_name("lab_fn_0_iw_i") or_else panic("that's a name")
}

fail :: proc(format: string, args: ..any) -> ! {
	fmt.eprint("lab-runner: ")
	fmt.eprintfln(format, ..args)
	os.exit(1)
}

// Answers what it's asked until there's no more. False if that was no question, or the machine has no room for it.
answer :: proc(from, to: posix.FD) -> bool {
	between := &(shared(Between, 1) or_return)[0]
	defer linux.munmap(between, size_of(Between))
	runs: []lab.Ran
	defer if runs != nil do linux.munmap(raw_data(runs), uint(len(runs) * size_of(lab.Ran)))
	scratch: opt.Arena
	defer opt.arena_clear(&scratch)
	context.allocator = opt.arena_allocator(&scratch)
	for {
		opt.arena_empty(&scratch)
		ask: lab.Ask
		if !take(from, mem.ptr_to_bytes(&ask)) do return true
		if ask.magic != lab.RUNNER_MAGIC || u64(ask.functions) * u64(ask.seeds) > MOST_RUNS do return false
		count := int(ask.functions * ask.seeds)
		paths, lines, skip := make([]u8, ask.paths_size), make([]u8, ask.names_size), make([]u8, count)
		if !take(from, paths) || !take(from, lines) || !take(from, skip) do return false
		names: [dynamic]string
		rest := string(lines)
		for name in strings.split_by_byte_iterator(&rest, '\n') do append(&names, name)
		if len(names) != int(ask.functions) do return false
		if count > len(runs) {
			more := shared(lab.Ran, count * 2) or_return
			if runs != nil do linux.munmap(raw_data(runs), uint(len(runs) * size_of(lab.Ran)))
			runs = more
		}
		ran := runs[:count]
		mem.zero_slice(ran)
		between.at, between.bad, between.error_size, between.said_size = 0, 0, 0, 0
		for int(between.at) < count && between.error_size == 0 && between.bad < ENOUGH {
			pid := posix.fork()
			if pid < 0 do return false
			if pid == 0 {
				PR_SET_PDEATHSIG :: 1
				linux.prctl(PR_SET_PDEATHSIG, uint(posix.Signal.SIGKILL), 0, 0, 0)
				posix.alarm(60)
				run_from(between, &ask, string(paths), names[:], skip, ran)
			}
			status: i32
			for posix.waitpid(pid, &status, {}) < 0 do if posix.errno() != .EINTR do return false
			if posix.WIFEXITED(status) && (posix.WEXITSTATUS(status) == 0 || posix.WEXITSTATUS(status) == AGAIN) do continue
			if int(between.at) == count do break // after the last one, by something that one of them did to it
			// It was killed in the middle of one.
			ran[between.at].end = posix.WIFSIGNALED(status) && posix.WTERMSIG(status) == .SIGALRM ? .Long : .Crashed
			between.bad += 1
			between.at += 1
		}
		head := lab.Answer{lab.RUNNER_MAGIC, between.error_size, between.said_size, u32(count)}
		if !give(to, mem.ptr_to_bytes(&head)) || !give(to, between.error[:between.error_size]) || !give(to, between.said[:between.said_size]) do return false
		if !give(to, mem.slice_to_bytes(ran)) do return false
	}
}

// Memory that a child has too.
shared :: proc($T: typeid, count: int) -> (made: []T, fine: bool) {
	at, err := linux.mmap(0, uint(count * size_of(T)), {.READ, .WRITE}, {.SHARED, .ANONYMOUS})
	return slice.from_ptr((^T)(at), count), err == nil
}

take :: proc(from: posix.FD, into: []u8) -> bool {
	for left := into; len(left) > 0; {
		got := posix.read(from, raw_data(left), len(left))
		if got < 0 && posix.errno() == .EINTR do continue
		if got <= 0 do return false
		left = left[got:]
	}
	return true
}

give :: proc(to: posix.FD, what: []u8) -> bool {
	for left := what; len(left) > 0; {
		put := posix.write(to, raw_data(left), len(left))
		if put < 0 && posix.errno() == .EINTR do continue
		if put <= 0 do return false
		left = left[put:]
	}
	return true
}

AGAIN :: 4 // what a child ends with that another one is to go on after

// What a child does: loads the objects, and runs what hasn't been run.
run_from :: proc(between: ^Between, ask: ^lab.Ask, paths: string, names: []string, skip: []u8, ran: []lab.Ran) -> ! {
	catch_signals()
	talk: strings.Builder
	if ask.talk != 0 do world.said = &talk
	fails :: proc(between: ^Between, why: string) -> ! {
		between.error_size = u32(copy(between.error[:], why))
		posix._exit(0)
	}
	program: Program
	if why, wrong := load(&program, paths).?; wrong do fails(between, why)
	our_context = context
	every := posix.itimerval{{0, 5000}, {0, 5000}}
	posix.setitimer(.PROF, &every, nil)
	for ; int(between.at) < len(ran); between.at += 1 {
		if skip[between.at] != 0 do continue
		text := names[between.at / ask.seeds]
		function, there := program.functions[text]
		name, named := lab.read_name(text)
		if !there || !named do fails(between, fmt.aprintf("it has no function %s", text))
		is := run(name, function, ask.seed + u64(between.at % ask.seeds), ask.ticks)
		ran[between.at] = is
		if ask.talk != 0 do between.said_size = u32(copy(between.said[:], talk.buf[:]))
		#partial switch is.end {
		case .Crashed, .Broken, .Long:
			// It may have written anywhere before, so the next one starts afresh.
			between.bad += is.end == .Long ? ENOUGH : 1
			between.at += 1
			posix._exit(AGAIN)
		}
	}
	posix._exit(0)
}

run :: proc(name: lab.Name, function, seed: u64, ticks: u32) -> lab.Ran {
	@(static) room: struct #align (16) {
		words: [4]u64,
		_:     [lab.APART]u8,
	}
	room.words = 0x5a5a5a5a5a5a5a5a
	lab.world_begin(&world, seed)
	free_blocks = {}
	args: [opt.LAB_MAX_PARAMS]u64 = ---
	for i in 0 ..< len(name.params) do args[i] = lab.world_input(&world, name.params[i], u32(i), lab.address_of(&room))
	ticks_left = ticks
	how = .Back
	current = nil
	now_doing(.Outside)
	result, kept := invoke(&first, name, function, args[:])
	now_doing(.Nothing)
	if how == .Back && !kept do how = .Broken
	return {lab.world_seen(&world, name, how == .Back, result, room.words), how}
}
