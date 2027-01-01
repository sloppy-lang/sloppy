#+build !wasi
package opt

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"

// How a module goes through the passes. What the compiler does before that is tested there: which variables ask for it, and what's done with a module that has
// lines for a debugger.

// What the passes by these names make of a module, where nothing goes wrong. Each step is checked.
@(private = "file")
optimized :: proc(module: ^Lab_Module, passes: string, how: Optimize, loc := #caller_location) -> (made: Optimized) {
	how := how
	how.passes, how.checked = must(passes_named(passes), loc), true
	must(optimize(module, how, &made), loc)
	return
}

@(private = "file")
module_of :: proc(functions: []Lab_Fn) -> Lab_Module {
	return {version = LAB_VERSION, inst_size = size_of(Lab_Inst), functions = functions}
}

@(private = "file")
names_of :: proc(module: Lab_Module) -> string {
	b := strings.builder_make()
	for &f, i in module.functions do fmt.sbprintf(&b, "%s%s", i > 0 ? " " : "", f.sig.name)
	return strings.to_string(b)
}

@(private = "file")
are_same :: proc(a, b: ^Lab_Module) -> bool {
	return slice.equal(pack_module(a, {}), pack_module(b, {}))
}

// A program's functions, `f0` and so on, each of which can call those before it: arithmetic, ways that meet, loops and new objects. They're enough code for eight
// threads.
@(private = "file")
some_functions :: proc(arena: ^Arena) -> []Lab_Fn {
	operations := [?]string{"add", "sub", "mul", "and", "or", "xor"}
	r := random_from(1)
	b := strings.builder_make()
	for i in 0 ..< 1600 {
		fmt.sbprintfln(&b, "fn f%d(i64) i64 {{\nb0:\nv0 = add p0, %d", i, i)
		is, v, to := 0, 1, 1 // the last value, and the numbers of the next one and of the next block
		for _ in 0 ..< 1 + below(&r, 100) {
			n := below(&r, 100)
			switch below(&r, 7) {
			case 0, 1:
				fmt.sbprintfln(&b, "v%d = %s v%d, %d", v, operations[below(&r, len(operations))], is, n)
				is, v = v, v + 1
			case 2:
				fmt.sbprintfln(&b, "v%d = lt v%d, %d\nbranch v%d, b%d, b%d(v%d)", v, is, n, v, to, to + 1, is)
				fmt.sbprintfln(&b, "b%d:\nv%d = xor v%d, %d\njump b%d(v%d)\nb%d(v%d):", to, v + 1, is, n, to + 1, v + 1, to + 1, v + 2)
				is, v, to = v + 2, v + 3, to + 2
			case 3:
				fmt.sbprintfln(&b, "jump b%d(0, v%d)\nb%d(v%d, v%d) head:\nv%d = lt v%d, %d", to, is, to, v, v + 1, v + 2, v, n)
				fmt.sbprintfln(&b, "branch v%d, b%d, b%d\nb%d:\nv%d = add v%d, v%d", v + 2, to + 1, to + 2, to + 1, v + 3, v + 1, v)
				fmt.sbprintfln(&b, "v%d = add v%d, 1\njump b%d(v%d, v%d)\nb%d:", v + 4, v, to, v + 4, v + 3, to + 2)
				is, v, to = v + 1, v + 5, to + 3
			case 4:
				if i == 0 do continue
				fmt.sbprintfln(&b, "v%d = call f%d(i64 v%d) i64", v, below(&r, i), is)
				is, v = v, v + 1
			case 5: fmt.sbprintfln(&b, "call outside(i64 v%d) void", is)
			case 6:
				fmt.sbprintfln(&b, "v%d = call sl_alloc(i64 %d, obj null) obj\nstore8 v%d + 16, v%d", v, 24 + n / 10 * 8, v, is)
				fmt.sbprintfln(&b, "call keeps(obj v%d) void", v)
				v += 1
			}
		}
		fmt.sbprintfln(&b, "return v%d\n}}", is)
	}
	functions := must(parse(strings.to_string(b), arena))
	made := make([]Lab_Fn, len(functions))
	for f, i in functions do made[i] = must(write(f, arena))
	return made
}

@(test)
what_is_made_is_the_same_on_any_number_of_threads :: proc(t: ^testing.T) {
	memory, arena: Arena
	defer arena_clear(&memory)
	defer arena_clear(&arena)
	context.allocator = arena_allocator(&memory)
	module := module_of(some_functions(&arena))
	alone := make([]Lab_Fn, len(module.functions))
	for &f, i in module.functions do alone[i] = must(write(must(read(&f, &arena)), &arena))
	wanted := module_of(alone)
	for threads in ([]int{1, 2, 7}) {
		made := optimized(&module, "read", {threads = threads})
		defer optimized_clear(&made)
		testing.expect_value(t, len(made.arenas), threads)
		testing.expectf(t, are_same(&made.module, &wanted), "with %d threads it's not what `read` and `write` make of each", threads)
	}
}

@(test)
so_is_what_goes_over_the_whole_program :: proc(t: ^testing.T) {
	memory, arena: Arena
	defer arena_clear(&memory)
	defer arena_clear(&arena)
	context.allocator = arena_allocator(&memory)
	module := module_of(some_functions(&arena))
	needed :: proc(_: rawptr, name: cstring) -> bool {return string(name)[len(name) - 1] == '0'} // of the others some have to go
	for passes in ([]string{"inline", "simplify,inline,lower"}) {
		on_one := optimized(&module, passes, {runtime = true, threads = 1, needed = needed})
		defer optimized_clear(&on_one)
		on_more := optimized(&module, passes, {runtime = true, threads = 7, needed = needed})
		defer optimized_clear(&on_more)
		testing.expect_value(t, len(on_more.arenas), 7)
		testing.expectf(t, are_same(&on_more.module, &on_one.module), "`%s` makes something else on more threads", passes)
		own, added := 0, 0
		for &f in on_one.module.functions do if strings.has_prefix(string(f.sig.name), "f") do own += 1
		else do added += 1
		testing.expect(t, own < len(module.functions), "nothing is gone")
		testing.expect(t, (added > 0) == strings.contains(passes, "lower"), passes)
	}
}

@(test)
passes_are_asked_for_by_name :: proc(t: ^testing.T) {
	memory: Arena
	defer arena_clear(&memory)
	context.allocator = arena_allocator(&memory)
	tidy_pass, inline_pass := find_pass("tidy"), find_pass("inline")
	Case :: struct {
		names:  string,
		passes: []^Pass,
		wrong:  Problem,
	}
	cases := []Case {
		{"", {}, nil},
		{"read", {}, nil}, // which is done anyway
		{"read,tidy", {tidy_pass}, nil},
		{"tidy", {tidy_pass}, nil},
		{"tidy,inline,tidy", {tidy_pass, inline_pass, tidy_pass}, nil},
		{"raed", {}, "there's no pass `raed`"},
		{"tidy,read", {}, "there's no pass `read`"},
		{"tidy,,tidy", {}, "there's no pass ``"},
	}
	for c in cases {
		passes, problem := passes_named(c.names)
		testing.expect_value(t, problem, c.wrong)
		testing.expect_value(t, len(passes), len(c.passes))
		for pass, i in passes do testing.expect(t, pass == c.passes[i], c.names)
	}
}

@(test)
the_first_function_that_is_wrong_is_told_whatever_the_threads_do :: proc(t: ^testing.T) {
	memory, arena: Arena
	defer arena_clear(&memory)
	defer arena_clear(&arena)
	context.allocator = arena_allocator(&memory)
	module := module_of(some_functions(&arena))
	for i in ([]int{413, 414, 415, 700, 959}) {
		code := module.functions[i].code
		code[len(code) / 2].op = Lab_Opcode(200)
	}
	for passes in ([][]^Pass{{}, {find_pass("lower")}}) { // each function on its own, and all at once
		for i in 0 ..< 16 {
			made: Optimized
			why, wrong := optimize(&module, {passes = passes, threads = 1 + i % 8}, &made).?
			testing.expectf(t, wrong && strings.has_prefix(why, "read: f413: "), "with %d threads it's this that's told: %s", 1 + i % 8, why)
			testing.expect(t, made.arenas == nil && made.module.functions == nil, "there's something left of it")
		}
	}
}

// It's checked after each pass, so it's that one which is told, and not what stumbles over it later.
@(test)
what_a_pass_does_wrong_is_told_with_its_name :: proc(t: ^testing.T) {
	memory, arena: Arena
	defer arena_clear(&memory)
	defer arena_clear(&arena)
	context.allocator = arena_allocator(&memory)
	module := module_of(must(parse_lab("f(i64) i64\n 0 arg 0: i64\n 1 wmul %0, %0: i64\n 2 xor %1, %0: i64\n 3 return %2\n", &arena)))
	spoil :: proc(f: ^Function) -> Problem {
		code := get_block(f, 0).code.items
		code[0], code[1] = code[1], code[0]
		return nil
	}
	passes := []Pass {
		{name = "spoils", function = spoil},
		{name = "spoils", program = proc(program: ^Program) -> Problem {return spoil(program.functions[0])}},
		{name = "gives up", function = proc(f: ^Function) -> Problem {return "it's too much"}},
		{name = "gives up", program = proc(program: ^Program) -> Problem {return "f: it's too much"}},
	}
	idle := Pass{name = "idle", program = proc(program: ^Program) -> Problem {return nil}}
	for &pass, i in passes {
		for asked in ([][]^Pass{{&pass}, {&idle, &pass}}) { // on its own, and where another is given all the functions
			made: Optimized
			why, _ := optimize(&module, {passes = asked, checked = true}, &made).?
			if i < 2 do testing.expectf(t, strings.has_prefix(why, "spoils: f: b0: "), "it's this that's told: %s", why)
			else do testing.expect_value(t, why, "gives up: f: it's too much")
		}
	}
}

@(test)
a_module_for_a_debugger_is_refused :: proc(t: ^testing.T) {
	memory: Arena
	defer arena_clear(&memory)
	context.allocator = arena_allocator(&memory)
	lines, names := [1]u32{3}, [1]Lab_Name{}
	plain := Lab_Fn{sig = {name = "f"}, code = {{op = .Return}}}
	functions := [3]Lab_Fn{plain, plain, plain}
	functions[0].file = "a.slop"
	functions[1].lines = raw_data(lines[:])
	functions[2].names = raw_data(names[:])
	for &f in functions {
		module := module_of({plain, f})
		made: Optimized
		testing.expect(t, optimize(&module, {}, &made) != nil, "it's taken")
		optimized_clear(&made)
	}
}

// A constant is made again in each block that takes it. So a function can get longer, and too long. Then it calls what it called, so nothing that it may need
// is gone.
@(test)
a_function_that_gets_too_long_is_left_as_it_was_given :: proc(t: ^testing.T) {
	memory: Arena
	defer arena_clear(&memory)
	context.allocator = arena_allocator(&memory)
	called := Lab_Sig{name = "outside", result = .Void, count = 1, params = {0 = .I64}}
	for count in ([]int{10000, 11000}) {
		code := make([dynamic]Lab_Inst)
		append(&code, Lab_Inst{op = .Arg, kind = .Bool}, Lab_Inst{op = .Const, kind = .I64, value = 7})
		for _ in 0 ..< count {
			append(&code, Lab_Inst{op = .When, target = u16(len(code) + 2)})
			append(&code, Lab_Inst{op = .Call, callee = &called, few = {0 = 1}})
		}
		append(&code, Lab_Inst{op = .Return})
		for &ins in code do if ins.op == .Call do ins.args = raw_data(ins.few[:])
		end := []Lab_Inst{{op = .Arg, kind = .Bool}, {op = .Return}}
		sig := Lab_Sig{result = .Void, count = 1, params = {0 = .Bool}}
		functions := []Lab_Fn{{sig = sig, code = code[:]}, {sig = sig, code = end}}
		functions[0].sig.name, functions[1].sig.name = "long", "short"
		module := module_of(functions)
		too_long := count == 11000
		{
			made := optimized(&module, "read", {threads = 4})
			defer optimized_clear(&made)
			testing.expect_value(t, raw_data(made.module.functions[0].code) == raw_data(code), too_long)
			testing.expect(t, raw_data(made.module.functions[1].code) != raw_data(end), "the short one is as it was given")
		}
		needed :: proc(_: rawptr, name: cstring) -> bool {return name == "long"}
		made := optimized(&module, "lower", {threads = 4, needed = needed})
		defer optimized_clear(&made)
		testing.expect_value(t, names_of(made.module), too_long ? "long short" : "long")
	}
}

// `main` calls `two`, which calls `one`. Another object can refer to either.
@(test)
a_function_that_nothing_needs_is_gone_once_its_calls_are :: proc(t: ^testing.T) {
	memory, arena: Arena
	defer arena_clear(&memory)
	defer arena_clear(&arena)
	context.allocator = arena_allocator(&memory)
	module := module_of(must(parse_lab(`
		main() i64
		  0  const 7: i64
		  1  call two(%0) i64: i64
		  2  return %1
		one(i64) i64
		  0  arg 0: i64
		  1  wmul %0, %0: i64
		  2  return %1
		two(i64) i64
		  0  arg 0: i64
		  1  call one(%0) i64: i64
		  2  return %1
	`, &arena)))
	Case :: struct {
		passes: string,
		needed: string, // or "" where nobody knows
		left:   string,
	}
	cases := []Case {
		{"inline", "", "main one two"},
		{"inline", "main", "main"},
		{"inline", "main one", "main one"},
		{"read,simplify", "main", "main one two"}, // no pass is given all of them
	}
	for &c in cases {
		how := Optimize{threads = 4}
		if c.needed != "" {
			how.needed_data = &c.needed
			how.needed = proc(data: rawptr, name: cstring) -> bool {
				for needed in strings.split((^string)(data)^, " ", context.temp_allocator) do if needed == string(name) do return true
				return false
			}
		}
		made := optimized(&module, c.passes, how)
		defer optimized_clear(&made)
		testing.expect_value(t, names_of(made.module), c.left)
	}
}

// `con_held` is as a lambda that captures nothing is, whose function is `one`.
@(private = "file", rodata)
HELD := [1]Datum_Address{{16, "one", 0}}

@(test)
what_is_known_of_data_gets_to_the_passes :: proc(t: ^testing.T) {
	memory, arena: Arena
	defer arena_clear(&memory)
	defer arena_clear(&arena)
	context.allocator = arena_allocator(&memory)
	module := module_of(must(parse_lab(`
		main() i64
		  0  symbol con_held: obj
		  1  read.8 %0+16: obj
		  2  symbol con_numbers: obj
		  3  read.4 %2+4: i64
		  4  call_ptr %1(%3) i64: i64
		  5  return %4
		one(i64) i64
		  0  arg 0: i64
		  1  wmul %0, %0: i64
		  2  return %1
	`, &arena)))
	data := Data_At{ask = proc(_: rawptr, symbol: cstring) -> (is: Datum, known: bool) {
		switch symbol {
		case "con_held": return {bytes = transmute([]u8)string("\x01\x00\x00\x00\x02\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00--------"), addresses = HELD[:]}, true
		case "con_numbers": return {bytes = transmute([]u8)string("\x05\x00\x00\x00\x07\x00\x00\x00")}, true
		}
		return
	}}
	main_after :: proc(module: ^Lab_Module, passes: string, data: Data_At) -> string {
		made := optimized(module, passes, {threads = 2, data = data})
		defer optimized_clear(&made)
		return show(&made.module.functions[0])
	}
	untold := main_after(&module, "simplify", {})
	testing.expectf(t, strings.contains(untold, "read.4"), "nobody said what's there:\n%s", untold)
	told := main_after(&module, "simplify", data)
	known := !strings.contains(told, "read") && strings.contains(told, "const 7") && strings.contains(told, "symbol one")
	testing.expectf(t, known, "it's still read:\n%s", told)
	called := main_after(&module, "simplify,inline,simplify", data)
	testing.expectf(t, strings.contains(called, "const 49"), "it's still called:\n%s", called)
}

// `lower` adds a function for each kind of new object, where the runtime is the kit's.
@(test)
functions_that_a_pass_adds_come_after_the_modules :: proc(t: ^testing.T) {
	memory, arena: Arena
	defer arena_clear(&memory)
	defer arena_clear(&arena)
	context.allocator = arena_allocator(&memory)
	b := strings.builder_make()
	Maker :: struct {
		name: string,
		size: int,
	}
	for maker in ([]Maker{{"small", 40}, {"large", 72}, {"again", 40}}) {
		fmt.sbprintf(&b, "%s(obj) obj\n 0 arg 0: obj\n 1 const %d: i64\n 2 call sl_alloc(%%1, %%0) obj: obj\n 3 return %%2\n", maker.name, maker.size)
	}
	module := module_of(must(parse_lab(strings.to_string(b), &arena)))
	with := optimized(&module, "lower", {runtime = true})
	defer optimized_clear(&with)
	testing.expect_value(t, names_of(with.module), "small large again lab_object_3_7 lab_object_5_7f")
	without := optimized(&module, "lower", {})
	defer optimized_clear(&without)
	testing.expect_value(t, names_of(without.module), "small large again")
}

@(test)
a_writer_can_take_the_program_before_its_packed :: proc(t: ^testing.T) {
	memory, arena: Arena
	defer arena_clear(&memory)
	defer arena_clear(&arena)
	context.allocator = arena_allocator(&memory)
	module := module_of(must(parse_lab(`
		make(obj) obj
		  0  arg 0: obj
		  1  const 40: i64
		  2  call sl_alloc(%1, %0) obj: obj
		  3  return %2
		unused() void
		  0  return
	`, &arena)))
	how := Optimize{passes = must(passes_named("inline,lower")), runtime = true, threads = 2, checked = true}
	how.needed = proc(_: rawptr, name: cstring) -> bool {return name == "make"}
	packed: Optimized
	must(optimize(&module, how, &packed))
	defer optimized_clear(&packed)
	Output :: struct {
		t:      ^testing.T,
		wanted: ^Lab_Module,
		visits: int,
	}
	out := Output{t = t, wanted = &packed.module}
	must(optimize_for(&module, how, &out, proc(out: ^Output, p: ^Program) -> Problem {
		out.visits += 1
		testing.expect(out.t, len(p.functions) > 2 && p.functions[1] == nil)
		// Repack here while all the function arenas are still live.
		made: [dynamic]Lab_Fn
		for f in p.functions do if f != nil do append(&made, write(f, f.arena) or_return)
		module := module_of(made[:])
		testing.expect(out.t, are_same(&module, out.wanted))
		return nil
	}))
	testing.expect_value(t, out.visits, 1)
	// An error can borrow from the program's temporary memory or any
	// function arena. In either case it must outlive the program.
	stop :: proc(out: ^Output, p: ^Program) -> Problem {
		out.visits += 1
		if out.visits == 3 do return string(arena_text(p.functions[0].arena, "couldn't write its body"))
		return fmt.aprintf("couldn't write %s", p.functions[0].sig.name)
	}
	testing.expect_value(t, optimize_for(&module, how, &out, stop), "couldn't write make")
	testing.expect_value(t, optimize_for(&module, how, &out, stop), "couldn't write its body")
	module.functions[0].file = "make.slop"
	testing.expect(t, optimize_for(&module, how, &out, stop) != nil)
	testing.expect_value(t, out.visits, 3)
}
