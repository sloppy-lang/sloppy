package lab

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"
import opt ".."

// Random functions are read, given to a pass and written back, and then each has to do what it did. The interpreter says what that is. Every pass in
// opt/passes.odin is tried like this, with functions as `read` gives them and with ones that scramble_test.odin went over.
//
//	SLOPPY_OPT_MODULES=5000    tries that many modules each time, of 32 functions, instead of 50
//	SLOPPY_OPT_FROM=1234       and starts with that one. What fails says which it was

@(test)
write_on_random_functions :: proc(t: ^testing.T) {try(t, "", false)}
@(test)
write_on_scrambled_functions :: proc(t: ^testing.T) {try(t, "", true)}
@(test)
tidy_on_random_functions :: proc(t: ^testing.T) {try(t, "tidy", false)}
@(test)
tidy_on_scrambled_functions :: proc(t: ^testing.T) {try(t, "tidy", true)}
@(test)
simplify_on_random_functions :: proc(t: ^testing.T) {try(t, "simplify", false)}
@(test)
simplify_on_scrambled_functions :: proc(t: ^testing.T) {try(t, "simplify", true)}
@(test)
inline_on_random_functions :: proc(t: ^testing.T) {try(t, "inline", false)}
@(test)
inline_on_scrambled_functions :: proc(t: ^testing.T) {try(t, "inline", true)}
@(test)
lower_on_random_functions :: proc(t: ^testing.T) {try(t, "lower", false)}
@(test)
lower_on_scrambled_functions :: proc(t: ^testing.T) {try(t, "lower", true)}
@(test)
choose_on_random_functions :: proc(t: ^testing.T) {try(t, "choose", false)}
@(test)
choose_on_scrambled_functions :: proc(t: ^testing.T) {try(t, "choose", true)}

@(test)
every_pass_is_tried :: proc(t: ^testing.T) {
	testing.expect(t, len(opt.PASSES) == 5, "a new pass needs two more of the tests above")
}

// After inlining, even an offset that's a word in the original function
// can be an address. The first operand must still be its base.
@(test)
scrambling_keeps_the_base_of_an_address :: proc(t: ^testing.T) {
	arena: opt.Arena
	defer opt.arena_clear(&arena)
	context.allocator = opt.arena_allocator(&arena)
	for seed in 0 ..< 64 {
		opt.arena_empty(&arena)
		fs, problem := opt.parse(`fn both(obj, obj) obj {
b0:
    v1: address = add p0, p1
    v2: address = sub v1, p1
    return v2
}`, &arena)
		if !testing.expectf(t, problem == nil, "%v", problem) do return
		rnd := random_from(u64(seed))
		scramble(fs[0], &rnd)
		if why, wrong := opt.check(fs[0]).?; wrong {
			testing.expectf(t, false, "seed %d: %s", seed, why)
			return
		}
	}
}

@(private = "file")
Trial :: struct {
	pass:      ^opt.Pass, // or nil, for nothing but reading and writing
	scrambled: bool,
	seed:      u64,
	runs:      u64, // that said something
}

@(private = "file")
try :: proc(t: ^testing.T, pass: string, scrambled: bool, loc := #caller_location) {
	setting :: proc(name: string, otherwise: u64) -> u64 {
		return strconv.parse_u64(os.get_env(name, context.temp_allocator)) or_else otherwise
	}
	count, from := setting("SLOPPY_OPT_MODULES", 50), setting("SLOPPY_OPT_FROM", 0)
	testing.set_fail_timeout(t, MOST_OF_A_TURN + time.Duration(count) * time.Second)
	opt.effects_elsewhere = effects_by_name
	trial := Trial{pass = opt.find_pass(pass), scrambled = scrambled}
	memory: opt.Arena // of one module
	defer opt.arena_clear(&memory)
	context.allocator = opt.arena_allocator(&memory)
	for trial.seed = from; trial.seed < from + count; trial.seed += 1 {
		opt.arena_empty(&memory)
		why, wrong := try_module(&trial).?
		if !testing.expectf(t, !wrong, "module %d: %s", trial.seed, why, loc = loc) do return
	}
	testing.expectf(t, trial.runs > 80 * count, "too few runs say anything: %d", trial.runs, loc = loc)
}

// What's wrong with what comes of a module, or nil.
@(private = "file")
try_module :: proc(trial: ^Trial) -> opt.Problem {
	arena: opt.Arena
	defer opt.arena_clear(&arena)
	was := make_module(trial.seed, MAKING, &arena)
	constants := constants_of(&was)
	data := constants_data(&constants)
	functions := make([]^opt.Function, len(was.functions))
	for &from, i in was.functions {
		functions[i] = function_for(trial, &from, i, &arena) or_return
		functions[i].data = &data
	}
	program := opt.program_of(functions) or_return
	if trial.pass != nil do opt.run_pass(program, trial.pass) or_return

	now := was
	now.functions = slice.clone(was.functions)
	for f, i in program.functions {
		if f == nil do continue // it was removed
		written, problem := opt.write(f, &arena)
		if problem == nil do problem = opt.wrong_with(&written)
		if why, wrong := problem.?; wrong do return with_its_text(trial, &was.functions[i], f, &written, i, why)
		now.functions[i] = written
	}
	before, after := interpreter(&was), interpreter(&now)
	after.most_steps = 256 * before.most_steps
	for f, i in program.functions do if f != nil do for input in u64(0) ..< 6 {
		wanted := run(before, i, input) or_continue
		got := interpret(after, i, input, 3)
		trial.runs += 1
		if got.end == wanted.end && got.seen == wanted.seen do continue
		why := fmt.aprintf("with input %d it does something else than it did%s%s", input, got.why == "" ? "" : ": ", got.why)
		return with_its_text(trial, &was.functions[i], f, &now.functions[i], i, why)
	}
	return nil
}

// One of the module's as the pass is to have it.
@(private = "file")
function_for :: proc(trial: ^Trial, from: ^opt.Lab_Fn, i: int, arena: ^opt.Arena) -> (f: ^opt.Function, problem: opt.Problem) {
	f = opt.read(from, arena) or_return
	if why, wrong := opt.check(f).?; wrong do return nil, fmt.aprintf("read: %s", why)
	if !trial.scrambled do return f, nil
	rnd := random_from(trial.seed << 16 | u64(i))
	scramble(f, &rnd)
	if why, wrong := opt.check(f).?; wrong do return nil, fmt.aprintf("scramble_test.odin: %s\n%s", why, opt.text_of(f))
	return f, nil
}

// What a function of the module does with its memory and arguments from `input`. That says nothing if it does something undefined, takes too long, or does
// another thing where kit/lab.h leaves something open.
@(private = "file")
run :: proc(by: ^Interpreter, function: int, input: u64) -> (is: Outcome, says: bool) {
	is = interpret(by, function, input, 1)
	if is.end == .Undefined || is.end == .Long do return
	other := interpret(by, function, input, 2)
	return is, other.end == is.end && other.seen == is.seen
}

// Why a function is wrong, and all that it was on the way there.
@(private = "file")
with_its_text :: proc(trial: ^Trial, was: ^opt.Lab_Fn, f: ^opt.Function, written: ^opt.Lab_Fn, i: int, why: string) -> opt.Problem {
	text := strings.builder_make()
	fmt.sbprintf(&text, "function %d: %s\n%s", i, why, opt.show(was))
	if trial.scrambled {
		arena: opt.Arena
		defer opt.arena_clear(&arena)
		again := function_for(trial, was, i, &arena) or_return
		fmt.sbprintf(&text, "--- scrambled\n%s", opt.text_of(again))
	}
	if trial.pass != nil do fmt.sbprintf(&text, "--- after %s\n%s", trial.pass.name, opt.text_of(f))
	fmt.sbprintf(&text, "--- written\n%s", opt.show(written))
	return strings.to_string(text)
}
