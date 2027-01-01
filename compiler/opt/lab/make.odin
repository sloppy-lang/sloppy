package lab

import "core:strings"
import opt ".."

// Makes a module of random functions that follow the rules in valid.odin, with names that say what each is called with, as world.odin has it. It's the same
// for a seed on every machine.
//
// How they're made keeps most of what's undefined out: an address has as much there as is read or written, a division comes after a check, and a loop ends.
// The interpreter sees the rest.

Making :: struct {
	functions: int,
	size:      int, // about how many instructions a function has: most have fewer, and some a lot more
	arm64:     bool, // for a target that's told by a Sret where a result of 32 bytes goes
	today:     bool, // only what the compiler makes today, see `opt.Valid_Rules`
	cas:       bool, // or a Swap in place of each Cas
	beyond:    bool, // it reads what comes after constant data (data.odin) too, and gets at one thing by an address that's counted from another's in the
	// frame. LLVM takes both for what can't be
}
MAKING :: Making{functions = 32, size = 60, cas = true, beyond = true} // unless somebody asks for something else

// Whether the module of a seed is as a pass can leave one, which is what another pass is given then: where something failed there can be a branch, and a way
// back to where nothing did. The compiler never writes that, so it's only right by `opt.Valid_Rules.written`. One of four is.
left_by_a_pass :: proc(seed: u64, how: Making) -> bool {
	return !how.today && seed % 4 == 3
}

// The module is in the arena, and `context.allocator` is for what's forgotten once it's made.
make_module :: proc(seed: u64, how: Making, arena: ^opt.Arena) -> opt.Lab_Module {
	rnd := random_from(seed)
	around := Around{how = how, left = left_by_a_pass(seed, how), arena = arena}
	around.own = make([dynamic]Callee, 0, how.functions)
	around.outside = make([dynamic]Callee, 0, 16)
	around.constants = make([dynamic]cstring, 0, 64)
	append(&around.outside, new_callee(arena, "out_0_sin_b_ug"))
	for i in 1 ..< 16 do append(&around.outside, new_callee(arena, some_name(&rnd, i < 15 ? "out_" : "var_", i, how)))
	for &one in around.outside do one.cost = 1

	made := make([dynamic]opt.Lab_Fn, 0, how.functions + 16)
	add_helpers(&made, &rnd, arena)
	memory: opt.Arena
	defer opt.arena_clear(&memory)
	for i := 0; i < how.functions; i += 1 {
		// Two that call each other. How deep that goes says a number up to 3, whichever of them it starts with.
		if i + 1 < how.functions && one_in(&rnd, 16) {
			two: [2]Callee
			for &one, which in two do one = new_callee(arena, some_name(&rnd, "lab_fn_", i + which, how, true))
			for &one, which in two {
				around.other = &two[1 - which]
				append(&made, make_function(&around, next_random(&rnd), &one, &memory))
			}
			around.other = nil
			cost := min(4 * (two[0].cost + two[1].cost), 1 << 20)
			unwinds, catches := two[0].unwinds || two[1].unwinds, two[0].catches || two[1].catches
			for &one in two do one.cost, one.unwinds, one.catches = cost, unwinds, catches
			append(&around.own, ..two[:])
			i += 1
			continue
		}
		of: ^Callee
		if len(around.own) > 0 && one_in(&rnd, 16) do of = &around.own[below(&rnd, u64(len(around.own)))]
		if of != nil && !any_among(of.name.params, "ar") && !among(of.name.result, "frso") && !opt.two_words(result_kind(of.name.result)) {
			one := new_callee(arena, name_of("lab_fn_", i, of.name.params, 'v'))
			one.cost, one.unwinds = of.cost + 8, true
			append(&made, deferring(one.text, of, arena))
			append(&around.own, one)
			continue
		}
		one := new_callee(arena, some_name(&rnd, "lab_fn_", i, how))
		append(&made, make_function(&around, next_random(&rnd), &one, &memory))
		append(&around.own, one)
	}
	// In any order, so a call goes to one that comes later too.
	for i := len(made); i > 1; i -= 1 {
		with := below(&rnd, u64(i))
		made[i - 1], made[with] = made[with], made[i - 1]
	}
	functions := opt.arena_make(arena, opt.Lab_Fn, len(made))
	copy(functions, made[:])
	return {version = opt.LAB_VERSION, inst_size = size_of(opt.Lab_Inst), functions = functions}
}

@(private = "file")
new_callee :: proc(arena: ^opt.Arena, text: string) -> Callee {
	made := Callee{text = opt.arena_text(arena, text)}
	is: bool
	made.name, is = read_name(string(made.text))
	assert(is)
	return made
}

// A name for a function, of random parameters. One that's to go `deep` has one that says how deep it still may.
@(private = "file")
some_name :: proc(rnd: ^Random, prefix: string, number: int, how: Making, deep := false) -> string {
	one_of :: proc(rnd: ^Random, letters: string) -> u8 {return letters[below(rnd, u64(len(letters)))]}
	Seldom :: struct {
		flag: u8,
		one:  u64, // of so many
	}
	outside, variadic := prefix == "out_", prefix == "var_"
	results, letters: string
	switch {
	case outside: results, letters = "iiiiiiivvvvbbbpusssoootjmfrxylh", "iiiiiiiiibbbppwwuussooofckxqyne"
	case variadic: results, letters = "iiv", "iiifp"
	case: results, letters = "iiiiiiivvvvbbbbppussooottjmfrxylh", "iiiiiiiinnbbbpppwwdduussooofckxqyee"
	}
	result := one_of(rnd, results)
	if !outside && how.today && (result == 'l' || result == 'h') do result = 'm'
	params := make([dynamic]u8)
	if result == 'r' do append(&params, 'r')
	else if !variadic && one_in(rnd, 8) do append(&params, one_in(rnd, 2) ? "a" : "aa")
	count := one_in(rnd, 40) ? 14 + below(rnd, 15) : one_in(rnd, 8) ? 6 + below(rnd, 8) : below(rnd, 6)
	if one_in(rnd, 16) && !variadic do letters = "ffffi" // enough of them to fill the registers they go in
	for _ in 0 ..< count do append(&params, one_of(rnd, letters))
	if variadic && len(params) == 0 do append(&params, 'i')
	if !outside && !variadic && !deep && one_in(rnd, 12) { // one that others can call by its address
		clear(&params)
		append(&params, "iw")
		result = 'i'
	}
	if deep && !among('d', string(params[:])) do append(&params, 'd')
	flags := make([dynamic]u8)
	if outside {
		fresh := result == 'o' && one_in(rnd, 2)
		if result != 'r' && result != 'v' && one_in(rnd, 4) {
			append(&flags, one_in(rnd, 3) ? 'n' : 'r')
			if fresh do append(&flags, 'f')
		} else {
			if fresh do append(&flags, 'f')
			for one in ([?]Seldom{{'u', 3}, {'w', 2}, {'z', 12}, {'e', 2}}) do if one_in(rnd, one.one) do append(&flags, one.flag)
		}
	}
	return name_of(prefix, number, string(params[:]), result, string(flags[:]))
}

// As `read_name` reads it.
@(private = "file")
name_of :: proc(prefix: string, number: int, params: string, result: u8, flags := "") -> string {
	name := strings.builder_make()
	strings.write_string(&name, prefix)
	strings.write_int(&name, number)
	strings.write_byte(&name, '_')
	strings.write_string(&name, params == "" ? "0" : params)
	strings.write_byte(&name, '_')
	strings.write_byte(&name, result)
	if flags != "" {
		strings.write_byte(&name, '_')
		strings.write_string(&name, flags)
	}
	return strings.to_string(name)
}
