package main

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import lab "../"
import opt "../../"

// Which operation's value goes to which other one, as `read.1:i64 -> eq 0`. That is what a writer or a pass makes one operation of, or takes to be something else
// than it would be alone. So where real modules have two of them often and random ones (make.odin) hardly ever do, a mistake in that isn't found.

@(private = "file")
Times :: struct {
	all, only: int, // the second counts those where nothing else takes the value
}

@(private = "file")
Pairs :: struct {
	times:            map[string]Times,
	functions, pairs: int,
	then:             bool, // tells them apart by what the second one's value goes to as well, as `read.1:i64 -> eq 0 -> branch`
}

pairs :: proc(args: []string) {
	how := opt.Optimize{threads = 4}
	then, all, rows, from, to := false, false, 40, u64(0), u64(2000)
	modules: [dynamic]string
	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "--opt": how.passes = passes_after(args, &i)
		case "--then": then = true
		case "--all": all = true
		case "--rows": rows = number_after(args, &i)
		case "--random":
			first, _, last := strings.partition(after(args, &i), "-")
			fine, fine_too: bool
			from, fine = strconv.parse_u64(first, 10)
			to, fine_too = strconv.parse_u64(last, 10)
			if !fine || !fine_too || to <= from do fail("--random FROM-TO, two numbers")
		case: append(&modules, args[i])
		}
	}
	if len(modules) == 0 do fail("pairs [--opt PASS,...] [--then] [--random FROM-TO] [--rows N] [--all] MODULE...")
	real, random := Pairs{then = then}, Pairs{then = then}
	for path in modules {
		file: opt.Module_File
		read_module(path, &file)
		defer opt.arena_clear(&file.arena)
		count_pairs(&real, &file.module, how, strings.has_prefix(file.called.target, "aarch64"))
	}
	for seed in from ..< to {
		memory: opt.Arena
		defer opt.arena_clear(&memory)
		module := lab.make_module(seed, lab.MAKING, &memory)
		count_pairs(&random, &module, how, false)
	}

	Row :: struct {
		pair:  string,
		times: Times,
		often: f64, // in 1,000 random modules
	}
	order: [dynamic]Row
	kinds, missing := 0, 0
	for pair, times in real.times {
		// Fewer than one in a hundred modules, and those of the pair in it mostly don't show what's wrong with it.
		row := Row{pair, times, f64(random.times[pair].all) * 1000 / f64(to - from)}
		made := row.often >= 10
		if !made do kinds, missing = kinds + 1, missing + times.all
		if !made || all do append(&order, row)
	}
	slice.sort_by(order[:], proc(a, b: Row) -> bool {return a.times.all != b.times.all ? a.times.all > b.times.all : a.pair < b.pair})
	fmt.printfln("%d functions have %d pairs of %d kinds. Random modules have %d of those kinds less than once in 100 modules, which are %.2f%% of the pairs.", real.functions,
		real.pairs, len(real.times), kinds, 100 * f64(missing) / f64(max(real.pairs, 1)))
	fmt.printfln("\n%10s %10s %12s\n%10s %10s %12s", "here", "only use", "in 1,000", "", "", "random ones")
	for row in order[:min(len(order), rows)] do fmt.printfln("% 10d % 10d % 12.1f   %s", row.times.all, row.times.only, row.often, row.pair)
}

// Counts those of a module as it is, or as the passes leave it.
@(private = "file")
count_pairs :: proc(pairs: ^Pairs, module: ^opt.Lab_Module, how: opt.Optimize, arm64: bool) {
	if len(how.passes) == 0 {
		for &f in module.functions do count_function(pairs, &f)
		return
	}
	how := how
	how.arm64 = arm64
	without_lines(module)
	made: opt.Optimized
	defer opt.optimized_clear(&made)
	if why, wrong := opt.optimize(module, how, &made).?; wrong do fail("%s", why)
	for &f in made.module.functions do count_function(pairs, &f)
}

// A value that an instruction takes, and how: as its `a`, as its `b` with a 0 beside it, as a `str`.
@(private = "file")
Operand :: struct {
	id:     u16,
	how:    string,
	beside: bool, // it's one of two, and `how` says what number the other one is, if it's one
}

@(private = "file")
count_function :: proc(pairs: ^Pairs, f: ^opt.Lab_Fn) {
	uses := make([]int, len(f.code))
	defer delete(uses)
	goes_to := make([]string, len(f.code)) // what kind of thing takes each value, or "more" for a few kinds
	defer delete(goes_to)
	operands: [dynamic]Operand
	defer delete(operands)
	for &ins in f.code {
		find_operands(f, &ins, &operands)
		by := purpose(&ins)
		for operand in operands {
			uses[operand.id] += 1
			goes_to[operand.id] = uses[operand.id] > 1 && goes_to[operand.id] != by ? "more" : by
		}
	}
	for &ins, i in f.code {
		find_operands(f, &ins, &operands)
		for operand in operands {
			if operand.beside && f.code[operand.id].op == .Const do continue // the other one of the two says it
			then := pairs.then && ins.kind != .Void ? fmt.tprintf(" -> %s", goes_to[i] != "" ? goes_to[i] : "nothing") : ""
			pair := fmt.tprintf("%s -> %s%s%s", made_by(&f.code[operand.id]), operation(&ins), operand.how, then)
			if pair not_in pairs.times do pairs.times[strings.clone(pair)] = {}
			times := &pairs.times[pair]
			times.all += 1
			if uses[operand.id] == 1 do times.only += 1
			pairs.pairs += 1
		}
		free_all(context.temp_allocator)
	}
	pairs.functions += 1
}

@(private = "file")
find_operands :: proc(f: ^opt.Lab_Fn, ins: ^opt.Lab_Inst, found: ^[dynamic]Operand) {
	beside :: proc(f: ^opt.Lab_Fn, other: u16, place: string) -> string {
		ins := &f.code[other]
		return ins.op == .Const ? fmt.tprintf("%s, %s", place, number(ins.value)) : place
	}
	clear(found)
	#partial switch ins.op {
	case .Arg, .Const, .Literal, .Symbol, .Text, .Room, .Loop, .Jump, .Guard, .Unwind, .None, .Trap, .Defer_Push, .Load, .Payload:
	case .Store: append(found, Operand{id = ins.b})
	case .Return: if f.sig.result != .Void do append(found, Operand{id = ins.a})
	case .Slot, .When, .Unless, .Some, .Read, .At, .Extend, .Convert: append(found, Operand{id = ins.a})
	case .Cas: append(found, Operand{id = ins.few[1], how = " c"}, Operand{id = ins.a, how = " a"}, Operand{id = ins.b, how = " b"})
	case .Pair, .Write, .Swap: append(found, Operand{id = ins.a, how = " a"}, Operand{id = ins.b, how = " b"})
	case .Call, .Call_Ptr, .Byte_At, .Panic:
		if ins.op == .Call_Ptr do append(found, Operand{id = ins.a, how = "'s address"})
		for kind, i in ins.callee.params[:ins.callee.count] {
			if kind != .Addr do append(found, Operand{id = ins.args[i], how = fmt.tprintf(" as %s", opt.lab_kind_name(kind))})
		}
	case: append(found, Operand{ins.a, beside(f, ins.b, " a"), true}, Operand{ins.b, beside(f, ins.a, " b"), true})
	}
}

// What kind of number a constant is: the few that something is made of, a power of two, or any.
@(private = "file")
number :: proc(n: i64) -> string {
	if n >= -2 && n <= 2 || n == 0xff || n == 0xffff || n == 0xffffffff do return fmt.tprint(n)
	if n > 0 && n & (n - 1) == 0 do return "2^n"
	return n > 0 ? "n" : "-n"
}

// An operation with its width, whether that has a sign, and what else makes it do something else.
@(private = "file")
operation :: proc(ins: ^opt.Lab_Inst) -> string {
	name, few := opt.lab_op_name(ins.op), ins.few[0]
	if few != 0 do #partial switch ins.op {
	case .Read, .Extend, .Div, .Rem, .Add, .Sub, .Mul:
		sign := ins.op == .Extend ? ins.value != 0 : ins.few[1] != 0 && few < 8
		name = fmt.tprintf("%s.%d%s", name, few, sign ? "s" : "")
	case .Write, .Swap, .Cas, .Shr, .Sar, .Float, .Convert: name = fmt.tprintf("%s.%d", name, few)
	case: if opt.low_bytes_made(ins) != 0 do name = fmt.tprintf("%s.%d", name, few)
	}
	@(static, rodata)
	FLOATS := [?]string{"+", "-", "*", "/", "<", "<=", "==", "!="}
	@(static, rodata)
	CONVERTS := [?]string{" to float", " to integer", " to other float"}
	#partial switch ins.op {
	case .Float: return fmt.tprintf("%s%s", name, FLOATS[ins.value])
	case .Convert: return fmt.tprintf("%s%s", name, CONVERTS[ins.value])
	case .Offset: if ins.value != 1 do return fmt.tprintf("%s*%s", name, number(ins.value))
	}
	return name
}

@(private = "file")
made_by :: proc(ins: ^opt.Lab_Inst) -> string {
	return fmt.tprintf("%s:%s", ins.op == .Const ? number(ins.value) : operation(ins), opt.lab_kind_name(ins.kind))
}

@(private = "file")
purpose :: proc(ins: ^opt.Lab_Inst) -> string {
	#partial switch ins.op {
	case .When, .Unless: return "branch"
	case .Return, .Pair: return "return"
	case .Store, .Slot: return "slot"
	case .Write, .Swap, .Cas: return "write"
	case .Call, .Call_Ptr, .Byte_At, .Panic: return "call"
	}
	return "operation"
}
