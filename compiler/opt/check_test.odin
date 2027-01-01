#+build !wasi
package opt

import "core:fmt"
import "core:strings"
import "core:testing"

@(test)
floating_values_are_unique_until_replaced :: proc(t: ^testing.T) {
	a: Arena
	defer arena_clear(&a)
	f := new_function(&a, {})
	text := Inst{op = .Text, kind = .Address}
	id := floating(f, text, arena_text(&a, "hello"))
	zero := constant(f, 0)
	testing.expect_value(t, zero, floating(f, {op = .Const, kind = .Word}))
	testing.expect(t, constant(f, 0, .Address) != zero && constant(f, 0, .Bool) != zero)
	replace(f, zero, constant(f, 1))
	testing.expect_value(t, find_floating(f, {op = .Const, kind = .Word}), NONE)
	again := constant(f, 0)
	testing.expect(t, again != zero && get(f, again).op == .Const)
	for n in 2 ..< 100 do constant(f, i64(n)) // grow the table
	testing.expect_value(t, constant(f, 0), again)
	testing.expect_value(t, find_floating(f, {op = .Const, kind = .Word}), again)
	testing.expect_value(t, floating(f, text, "hello"), id)
}

// What `check` has to find that a text can't say: see tests/opt/check.txt for the rest.

@(private = "file")
A_LOOP :: `
fn lab_fn_f(i64, obj) i64 {
    v9 = room 8
b0:
    v1 = lt p0, 5
    v2 = call lab_fn_g(i64 p0) i64
    branch v1, b1(v2), b2(0)
b1(v3) head:
    v4 = load8 p1 + 8
    v5 = add v3, v4
    call lab_fn_h(i64 v5) void
    store8 v9, v5
    v6 = lt v5, 100
    branch v6, b1(v5), b2(v5)
b2(v7):
    v8 = load8 &sl_table
    return v7
}
`

// The first instruction that does this.
@(private = "file")
first :: proc(f: ^Function, op: Op) -> Id {
	for inst, id in f.insts.items do if id > 0 && inst.op == op do return Id(id)
	panic("there's none")
}

// The one at this place in a block's code.
@(private = "file")
in_code :: proc(f: ^Function, b: Block_Id, i: int) -> ^Inst {
	return get(f, get_block(f, b).code.items[i])
}

// Whether `check` says this, in some part of it, or nothing where that's "".
@(private = "file")
says :: proc(t: ^testing.T, problem: Problem, want, what: string, loc := #caller_location) {
	said := problem.? or_else ""
	testing.expectf(t, want == "" ? said == "" : strings.contains(said, want), "%s: `check` says `%s`, and not `%s`", what, said, want, loc = loc)
}

@(test)
check_finds_what_a_text_cannot_say :: proc(t: ^testing.T) {
	// Breaks the function above in one way, and looks that `check` says so.
	breaks :: proc(t: ^testing.T, what: string, how: proc(f: ^Function), want: string, loc := #caller_location) {
		memory: Arena
		defer arena_clear(&memory)
		context.allocator = arena_allocator(&memory)
		f := function_of(A_LOOP, &memory)
		how(f)
		says(t, check(f), want, what, loc)
	}
	breaks(t, "nothing is wrong", proc(f: ^Function) {}, "")
	breaks(t, "the first instruction", proc(f: ^Function) {get(f, NONE).op = .Add}, "insts[0] is an instruction")
	breaks(t, "where it starts", proc(f: ^Function) {
		f.order.items[0], f.order.items[1] = f.order.items[1], f.order.items[0]
	}, "it doesn't start with blocks[0]")
	breaks(t, "a block twice", proc(f: ^Function) {push(f.arena, &f.order, 1)}, "b1: it's in the order twice")
	breaks(t, "a block there isn't", proc(f: ^Function) {push(f.arena, &f.order, 7)}, "a block that isn't there")
	breaks(t, "a removed block", proc(f: ^Function) {get_block(f, 1).gone = true}, "b1: it was removed, and is still in the order")
	breaks(t, "a block nowhere", proc(f: ^Function) {new_block(f)}, "it's neither in the order nor removed")
	breaks(t, "an instruction there isn't", proc(f: ^Function) {get_block(f, 1).code.items[0] = 1000}, "b1: an instruction that isn't there")
	breaks(t, "an instruction that's none", proc(f: ^Function) {get_block(f, 1).code.items[0] = NONE}, "b1: an instruction that isn't there")
	breaks(t, "an operation that isn't one", proc(f: ^Function) {in_code(f, 1, 0).op = transmute(Op)u8(len(Op))}, "it isn't an operation")
	breaks(t, "an instruction twice", proc(f: ^Function) {
		code := get_block(f, 1).code.items
		code[1] = code[0]
	}, "it's in a block twice, or in two")
	breaks(t, "an instruction's block", proc(f: ^Function) {in_code(f, 1, 0).block = 0}, "it says it's in another block")
	breaks(t, "a parameter that isn't one", proc(f: ^Function) {get(f, get_block(f, 1).params.items[0]).op = .Add}, "a parameter that isn't a Phi")
	breaks(t, "a Phi among instructions", proc(f: ^Function) {in_code(f, 1, 0).op = .Phi}, "a Phi among a block's instructions")
	breaks(t, "a removed instruction", proc(f: ^Function) {in_code(f, 1, 0).op = .Nothing}, "it was removed, and is still in the block")
	breaks(t, "a replaced instruction", proc(f: ^Function) {
		replace(f, first(f, .Load), constant(f, 5))
	}, "it was removed, and is still in the block")
	breaks(t, "a floating value in a block", proc(f: ^Function) {in_code(f, 1, 0).op = .Const}, "it belongs in no block")
	breaks(t, "a parameter with an imm", proc(f: ^Function) {get(f, get_block(f, 1).params.items[0]).imm = 1}, "a parameter has only its kind")
	breaks(t, "a parameter of no kind", proc(f: ^Function) {get(f, get_block(f, 1).params.items[0]).kind = .None}, "a parameter that's no value")
	breaks(t, "an edge to nowhere", proc(f: ^Function) {get_block(f, 0).out[0].to = NOWHERE}, "it goes to a block that isn't there")
	breaks(t, "an edge that isn't used", proc(f: ^Function) {
		get_block(f, 2).out[0].to = 1
	}, "the block has an edge that its end doesn't go along")
	breaks(t, "a value that's in no block", proc(f: ^Function) {
		made := make_inst(f, get(f, first(f, .Load))^)
		get(f, first(f, .Add)).b = made
	}, "is in no block, and is still used")
	breaks(t, "a value there isn't", proc(f: ^Function) {get(f, first(f, .Add)).b = 1000}, "it takes a value that isn't there")
	breaks(t, "a value that was removed", proc(f: ^Function) {
		made := make_inst(f, {block = NOWHERE})
		get(f, first(f, .Add)).b = made
	}, "was removed, and is still used")
	breaks(t, "a use of what makes nothing", proc(f: ^Function) {
		in_code(f, 1, 4).a = get_block(f, 1).code.items[3]
	}, "is no value")
	breaks(t, "two of one constant", proc(f: ^Function) {
		made := make_inst(f, get(f, constant(f, 100))^)
		get(f, first(f, .Add)).b = made
	}, "is there twice, or `floating` didn't make it")
	breaks(t, "a floating value that says it's in a block", proc(f: ^Function) {
		get(f, constant(f, 100)).block = 1
	}, "floats, and says it's in a block")
	breaks(t, "a constant with a width", proc(f: ^Function) {get(f, constant(f, 100)).width = 8}, "has more than it has a use for")
	breaks(t, "a constant that's no value", proc(f: ^Function) {get(f, constant(f, 100)).kind = .None}, "is of a kind it can't be")
	breaks(t, "a symbol without a name", proc(f: ^Function) {f.names.items[get(f, first(f, .Symbol)).c] = nil}, "has no name")
	breaks(t, "a symbol with an empty name", proc(f: ^Function) {f.names.items[get(f, first(f, .Symbol)).c] = ""}, "has no name")
	breaks(t, "a symbol with a name there isn't", proc(f: ^Function) {get(f, first(f, .Symbol)).c = 9}, "has no name")
	breaks(t, "a symbol that's weak and a thread's", proc(f: ^Function) {
		get(f, first(f, .Symbol)).flags = {.Weak, .Thread}
	}, "is both weak and a thread's own")
	breaks(t, "a call there isn't", proc(f: ^Function) {get(f, first(f, .Call)).c = 9}, "it's of a call that isn't there")
	breaks(t, "a Call that two have", proc(f: ^Function) {in_code(f, 1, 2).c = in_code(f, 0, 1).c}, "another instruction has the same Call")
	breaks(t, "a call without a signature", proc(f: ^Function) {f.calls.items[0].sig = nil}, "it has no signature")
	breaks(t, "a call without arguments", proc(f: ^Function) {f.calls.items[0].args = nil}, "it has no arguments")
	breaks(t, "a call with an argument that's none", proc(f: ^Function) {f.calls.items[0].args[0] = NONE}, "it takes a value that's none")
	breaks(t, "a call with an effect there isn't", proc(f: ^Function) {
		f.calls.items[0].effects = transmute(Effects)u8(0x80)
	}, "it has an effect that's none")
	breaks(t, "a call with a `...` past its end", proc(f: ^Function) {
		f.calls.items[0].variadic = 3
	}, "its `...` comes after more parameters than there are")
	breaks(t, "a call with a text for a value", proc(f: ^Function) {f.calls.items[0].text[0] = "a"}, "it has a text for what's a value")
	breaks(t, "a call with a text for nothing", proc(f: ^Function) {f.calls.items[0].text[1] = "a"}, "it has a text for no parameter")
}

@(test)
check_finds_what_is_wrong_with_a_programs_calls_and_names :: proc(t: ^testing.T) {
	breaks :: proc(t: ^testing.T, what: string, how: proc(p: ^Program), want: string, loc := #caller_location) {
		TWO :: "fn f(i64) i64 {\nb0:\n return p0\n}\nfn g() i64 {\nb0:\n v1 = call f(i64 1) i64\n return v1\n}\n"
		memory: Arena
		defer arena_clear(&memory)
		context.allocator = arena_allocator(&memory)
		program := must(program_of(must(parse(TWO, &memory))))
		how(program)
		says(t, check(program), want, what, loc)
	}
	call_of_f :: proc(p: ^Program) -> ^Call {
		return &p.functions[1].calls.items[0]
	}
	breaks(t, "nothing is wrong", proc(p: ^Program) {}, "")
	breaks(t, "a call may say nothing", proc(p: ^Program) {call_of_f(p).to = NO_FUNCTION}, "")
	breaks(t, "a call of another function", proc(p: ^Program) {call_of_f(p).to = 1}, "it goes to g")
	breaks(t, "a call of a function past the last", proc(p: ^Program) {call_of_f(p).to = 2}, "it goes to a function that isn't there")
	breaks(t, "a call of one that was removed", proc(p: ^Program) {p.functions[0] = nil}, "it goes to a function that isn't there")
	breaks(t, "a function that's wrong", proc(p: ^Program) {
		p.functions[0].sig.params[0] = .Obj
		get_block(p.functions[0], 0).code.items[0] = NONE
	}, "an instruction that isn't there")
	breaks(t, "no name", proc(p: ^Program) {delete_key(&p.by_name, "g")}, "g: Program.by_name doesn't have it")
	breaks(t, "another function's name", proc(p: ^Program) {p.by_name["g"] = 0}, "g: Program.by_name doesn't have it, or another by its name")
	breaks(t, "a name of nothing", proc(p: ^Program) {p.by_name["h"] = 2}, "Program.by_name has a function that isn't there")
}

@(test)
what_a_program_still_refers_to_cannot_have_been_removed :: proc(t: ^testing.T) {
	expect :: proc(t: ^testing.T, code, want: string, loc := #caller_location) {
		memory: Arena
		defer arena_clear(&memory)
		context.allocator = arena_allocator(&memory)
		OTHERS :: "fn g(i64) i64 {\nb0:\n return p0\n}\nfn lab_unwound() i64 {\nb0:\n return 1\n}\n"
		text := strings.concatenate({OTHERS, "fn f(i64) i64 {\n", code, "}\n"})
		program := must(program_of(must(parse(text, &memory))))
		says(t, check(program), "", "before anything is removed", loc)
		program.functions[0], program.functions[1] = nil, nil
		for &call in program.functions[2].calls.items do call.to = NO_FUNCTION // so that only its name says it
		says(t, check(program), want, code, loc)
	}
	expect(t, "b0:\n return p0\n", "")
	expect(t, "b0:\n v1 = call g(i64 p0) i64\n return v1\n", "b0: `v1 = call g(i64 p0) i64`: g was removed")
	expect(t, "b0:\n store8 &tab_x, &g\n return p0\n", "g was removed")
	expect(t, "b0:\n v1 = call_ptr &g(i64 p0) i64\n return v1\n", "g was removed")
	expect(
		t,
		"b0:\n v1 = lt p0, 0\n branch v1, b1, b2(&g)\nb1:\n jump b2(&other)\nb2(v2):\n v3 = load8 v2\n return v3\n",
		"b0: it goes on with the address of g, which was removed",
	)
	expect(t, "b0:\n call out_f() void\n v1 = unwound\n branch v1, b1, b2\nb1:\n return 0\nb2:\n return 1\n", "lab_unwound was removed")
}

// Each function here is `f`, with one parameter or none, and what calls it says something else than it does.
@(test)
which_signatures_a_call_may_have_that_goes_to_a_function :: proc(t: ^testing.T) {
	expect :: proc(t: ^testing.T, function, caller, want: string, loc := #caller_location) {
		memory: Arena
		defer arena_clear(&memory)
		context.allocator = arena_allocator(&memory)
		functions := must(parse(strings.concatenate({function, "\n", caller}), &memory), loc)
		program := must(program_of(functions), loc)
		call := &functions[1].calls.items[0]
		testing.expectf(t, (call.to == 0) == (want == ""), "whether it's the function's: %s", caller, loc = loc)
		call.to = 0
		says(t, check(program), want, caller, loc)
	}
	takes :: proc(t: ^testing.T, kind, given, want: string, loc := #caller_location) {
		function := fmt.tprintf("fn f(%s) void {{\nb0:\n return\n}}", kind)
		expect(t, function, fmt.tprintf("fn g(i64, bool) void {{\nb0:\n call f(%s) void\n return\n}}", given), want, loc)
	}
	gives :: proc(t: ^testing.T, kind, value, taken, want: string, loc := #caller_location) {
		back := kind == "void" ? "return" : fmt.tprintf("return %s", value)
		if kind == "optional" || strings.contains(kind, "_") do back = fmt.tprintf("return_two %s, 0", value)
		function := fmt.tprintf("fn f() %s {{\nb0:\n %s\n}}", kind, back)
		expect(t, function, fmt.tprintf("fn g() void {{\nb0:\n %scall f() %s\n return\n}}", taken == "void" ? "" : "v1 = ", taken), want, loc)
	}
	PASSED :: "a parameter that's passed in another way"
	GIVEN :: "gives its result in another way, or none"

	// The words stand for each other, and for a Bool.
	for kind in ([]string{"i64", "str", "obj", "bool"}) {
		for word in ([]string{"i64 p0", "str p0", "obj p0", `addr "a"`, "bool p1"}) do takes(t, kind, word, "")
		for other in ([]string{"f64 p0", "stack p0", "sret p0"}) do takes(t, kind, other, PASSED)
	}
	// What's passed in another way only stands for itself.
	for kind in ([]string{"f64", "stack"}) {
		takes(t, kind, fmt.tprintf("%s p0", kind), "")
		for word in ([]string{"i64 p0", "str p0", "obj p0", `addr "a"`, "bool p1", "sret p0"}) do takes(t, kind, word, PASSED)
	}
	takes(t, "f64", "stack p0", PASSED)
	takes(t, "stack", "f64 p0", PASSED)
	WRITTEN :: "fn f(sret) obj {\nb0:\n return p0\n}"
	expect(t, WRITTEN, "fn g(obj) void {\nb0:\n v1 = call f(sret p0) obj\n return\n}", "")
	expect(t, WRITTEN, "fn g(obj) void {\nb0:\n v1 = call f(obj p0) obj\n return\n}", PASSED)
	takes(t, "i64", "i64 p0, i64 p0", "another number of parameters")
	takes(t, "i64", "", "another number of parameters")
	takes(t, "i64", "i64 p0, ...", "it's variadic")
	takes(t, "i64", "..., i64 p0", "it's variadic")

	words := [?][2]string{{"i64", "0"}, {"str", "null"}, {"obj", "null"}, {"bool", "false"}}
	others := [?]string{"f64", "optional", "pair_f64", "f64_i64", "f64_f64"}
	for kind in words {
		for taken in words do gives(t, kind[0], kind[1], taken[0], "")
		gives(t, kind[0], kind[1], "void", "") // it's dropped
		for taken in others do gives(t, kind[0], kind[1], taken, GIVEN)
		gives(t, "void", "", kind[0], GIVEN) // there's nothing to take
	}
	gives(t, "void", "", "void", "")
	for kind in others {
		for taken in words do gives(t, kind, "0", taken[0], GIVEN)
		for taken in others do gives(t, kind, "0", taken, kind == taken ? "" : GIVEN)
		gives(t, kind, "0", "void", GIVEN)
		gives(t, "void", "", kind, GIVEN)
	}
}
