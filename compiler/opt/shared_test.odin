#+build !wasi
package opt

import "base:runtime"
import "base:sanitizer"
import "core:c"
import "core:c/libc"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"

// What the tests of the optimizer share. cases_test.odin runs the text cases, and says what a case is. What those can't say has a test in Odin.

// What was made, where nothing went wrong. Else the test ends here, and says what did:
//
//	functions := must(parse(text, &arena))
must :: proc {
	must_make,
	must_work,
}

must_make :: proc(made: $T, problem: Problem, loc := #caller_location) -> T {
	must_work(problem, loc)
	return made
}

must_work :: proc(problem: Problem, loc := #caller_location) {
	if why, wrong := problem.?; wrong do panic(why, loc)
}

// Numbers that are the same each time.
Random :: struct {
	state: u64,
}

random_from :: proc(#any_int seed: u64) -> Random {
	return {seed * 0x9E3779B97F4A7C15 + 1}
}

random_word :: proc(r: ^Random) -> u64 {
	r.state ~= r.state >> 12
	r.state ~= r.state << 25
	r.state ~= r.state >> 27
	return r.state * 0x2545F4914F6CDD1D
}

below :: proc(r: ^Random, #any_int n: int) -> int {
	return int((random_word(r) >> 32) * u64(n) >> 32)
}

one_in :: proc(r: ^Random, #any_int n: int) -> bool {
	return below(r, n) == 0
}

// A program of these functions, in their order, with each call to one of them saying so. What it's made of is in `context.allocator`.
program_of :: proc(functions: []^Function) -> (program: ^Program, problem: Problem) {
	program = new(Program)
	program.functions, program.by_name = make([dynamic]^Function), make(map[string]u32)
	for f, i in functions {
		name := string(f.sig.name)
		if name in program.by_name do return nil, strings.concatenate({"there are two of ", name})
		append(&program.functions, f)
		program.by_name[name] = u32(i)
	}
	return program, find_calls(program)
}

// The one function of a text that has to be right.
function_of :: proc(text: string, arena: ^Arena, loc := #caller_location) -> ^Function {
	functions := must(parse(text, arena), loc)
	if len(functions) != 1 do panic("expected one function", loc)
	must(check(functions[0]), loc)
	return functions[0]
}

program_text :: proc(program: ^Program) -> string {
	b := strings.builder_make()
	for f in program.functions {
		if f == nil do continue
		if strings.builder_len(b) > 0 do strings.write_string(&b, "\n")
		strings.write_string(&b, text_of(f))
	}
	return strings.to_string(b)
}

// A module's functions, as `parse_lab` in lab_text.odin reads them.
lab_text_of :: proc(functions: []Lab_Fn) -> string {
	b := strings.builder_make()
	for &f, i in functions {
		if i > 0 do strings.write_string(&b, "\n")
		strings.write_string(&b, show(&f))
	}
	return strings.to_string(b)
}

// Runs a pass on all of it, then `tidy`, and says what `check` finds wrong.
//
// What's in the pass's `context.allocator` is gone after each function, as it is in a build. So one that leaves something there is found by the sanitizer.
run_pass :: proc(program: ^Program, pass: ^Pass) -> Problem {
	end_at_signals()
	run :: proc(program: ^Program, pass: ^Pass, f: ^Function) -> Problem {
		outer := context.allocator
		memory: Arena
		defer arena_clear(&memory)
		context.allocator = arena_allocator(&memory)
		context.temp_allocator = context.allocator
		problem := f == nil ? pass.program(program) : pass.function(f)
		if problem == nil && f != nil && pass.function != tidy do problem = tidy(f)
		why, wrong := problem.?
		return wrong ? Problem(clone_text(why, outer)) : nil
	}
	if pass.program != nil {
		run(program, pass, nil) or_return
	} else {
		for f in program.functions do if f != nil do run(program, pass, f) or_return
	}
	return check(program)
}

// What's wrong with a function that `write` made, or nil: a writer couldn't take it, or `read` can't.
wrong_with :: proc(written: ^Lab_Fn) -> Problem {
	if written.code == nil do return "it's too long"
	invalid(written, {written = true}) or_return
	arena: Arena
	defer arena_clear(&arena)
	return check(read(written, &arena) or_return)
}

// What each of the tests is at that runs one thing after another, or "", for when it doesn't come back.
running: [32]string
@(private = "file")
running_count: int

// One of those for a test. It's the test's own, so nobody else writes there.
new_running :: proc() -> ^string {
	i := sync.atomic_add(&running_count, 1)
	assert(i < len(running))
	return &running[i]
}

@(private = "file")
say_running :: proc "c" () {
	context = runtime.default_context()
	for what in running do if what != "" do fmt.eprintfln("FAILED %s: it was running when the tests ended", what)
}

// A pass can work on threads of its own, and Odin's test runner only knows what to do with a signal on a test's thread. On another one it goes back to what
// failed, which fails again, and so on until the time is up. So this ends all the tests there, and says what was running.
@(private = "file")
end_at_signals :: proc() {
	@(static) once: sync.Once
	@(static) theirs: [32]proc "c" (signal: c.int)
	sync.once_do(&once, proc() {
		SIGTRAP :: 5
		for signal in ([]c.int{libc.SIGILL, libc.SIGFPE, libc.SIGSEGV, SIGTRAP}) {
			theirs[signal] = libc.signal(signal, proc "c" (signal: c.int) {
				theirs[signal](signal) // which only comes back on such a thread
				say_running()
				context = runtime.default_context()
				os.exit(1)
			})
		}
		sanitizer.address_set_death_callback(proc "c" (_, _, _, _: rawptr, _: i32, _: uint) {say_running()})
	})
}
