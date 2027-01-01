package main

import "core:fmt"
import "core:math/bits"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import opt "../../"
import lab "../"

// The module that opt/lab/quick_run is about, of functions that `lower` puts the quick ways of opt/quick.odin into, and what each of them does, so that it can
// do the same by the runtime's own functions.
//
// Each one is a call of a function of the runtime's, and for a new object some stores after it, which leave that much less to clear. The ones that compare
// strings do that with a literal of each length, or with a string that isn't known, and so do those that add one to a builder's text.
@(private = "file")
Quick :: struct {
	text:                 strings.Builder, // of the module
	declared:             strings.Builder, // its functions, for the table
	made, compared:       strings.Builder, // and the table's rows
	objects, comparisons: int, // how many there are so far
	literals:             [dynamic]string, // the text of lab_str_t0 and so on
	too_large:            [dynamic]string, // for the lists, so those are calls
}

quick :: proc(args: []string) {
	if len(args) != 2 do fail("quick MODULE PROGRAM.odin")
	q: Quick
	random := lab.random_from(1)
	for size := 16; size <= 240; size += 8 {
		all := u64(1) << uint((size - 16) / 8) - 1
		add_new(&q, size, 0, 0)
		add_new(&q, size, 0, all)
		for _ in 0 ..< 2 do add_new(&q, size, 0, all & lab.next_random(&random))
		for more in ([]int{1, 8, 100, 240 - size, 241 - size, 256 - size, 600}) do if more > 0 do add_new(&q, size, more, all & lab.next_random(&random))
		if size <= 80 do add_new(&q, size, -1, all & lab.next_random(&random)) // with more to clear it's not worth a copy, and there's no function for these
	}
	strings.write_string(&q.text, OTHERS)
	for times in 2 ..= 4 { // which become one of so many
		fmt.sbprintfln(&q.text, "retain_%d(obj) void\n  0 arg 0: obj", times)
		for i in 1 ..= times do fmt.sbprintfln(&q.text, "  %d call lab_retain(%%0) void", i)
		fmt.sbprintfln(&q.text, "  %d return\n", times + 1)
	}
	add_literals(&q, &random)
	for asks in ([]string{"sl_string_eq", "sl_string_starts_with", "sl_string_ends_with"}) {
		add_comparison(&q, asks, -1, true)
		for second in ([]bool{true, false}) do for literal in 0 ..< len(q.literals) do add_comparison(&q, asks, literal, second)
	}
	for literal in 0 ..< len(q.literals) do add_addition(&q, literal)

	made: opt.Optimized
	if why, wrong := lower(&q, &made).?; wrong do fail("%s", why)
	if why, wrong := note_objects(&q, &made.module).?; wrong do fail("%s", why)
	if wrong := os.write_entire_file(args[1], table_of(&q)); wrong != nil do fail("%s: %s", args[1], os.error_string(wrong))
	if why, wrong := opt.save_module(&made.module, {}, args[0]).?; wrong do fail("%s", why)
}

// The ones that there's one of each of. The last four are for quick_run, which gives the runtime its memory where the C library would: they're in the module as
// Odin declares those names itself, so a program in Odin can't have functions with them.
@(private = "file")
OTHERS :: `retain_quickly(obj) void
  0 arg 0: obj
  1 call sl_retain_slow(%0) void
  2 return

release_quickly(obj) void
  0 arg 0: obj
  1 call sl_release_slow(%0) void
  2 return

start_quickly(obj) void
  0 arg 0: obj
  1 call sl_b_init(%0) void
  2 return

add_quickly(obj, obj) void
  0 arg 0: obj
  1 arg 1: obj
  2 call sl_b_string(%0, %1) void
  3 return

malloc(i64) obj
  0 arg 0: i64
  1 call quick_malloc(%0) obj: obj
  2 return %1

calloc(i64, i64) obj
  0 arg 0: i64
  1 arg 1: i64
  2 call quick_calloc(%0, %1) obj: obj
  3 return %2

realloc(obj, i64) obj
  0 arg 0: obj
  1 arg 1: i64
  2 call quick_realloc(%0, %1) obj: obj
  3 return %2

free(obj) void
  0 arg 0: obj
  1 call quick_free(%0) void
  2 return

`

// An object of `size` bytes, with `more` after them, or as many more as the third argument says if that's -1. Each word after the head with a bit in `written`
// is stored to right after it's made.
@(private = "file")
add_new :: proc(q: ^Quick, size, more: int, written: u64) {
	name := fmt.aprintf("new_%d", q.objects)
	q.objects += 1
	if size + more > 240 do append(&q.too_large, name)
	// An instruction can have any number, so a word that isn't written to just leaves one out.
	fmt.sbprintfln(&q.text, "%s(obj, i64, i64) obj\n  0 arg 0: obj\n  1 arg 1: i64\n  2 arg 2: i64\n  3 const %d: i64\n  4 const %d: i64", name, size, more)
	if more == 0 do fmt.sbprintln(&q.text, "  5 call sl_alloc(%3, %0) obj: obj")
	else do fmt.sbprintfln(&q.text, "  5 call sl_alloc_more(%%3, %%%d, %%0) obj: obj", more < 0 ? 2 : 4)
	for word in 0 ..< (size - 16) / 8 do if written >> uint(word) & 1 != 0 do fmt.sbprintfln(&q.text, "  %d write.8 %%5 + %d, %%1", 6 + word, 16 + word * 8)
	fmt.sbprintfln(&q.text, "  %d return %%5\n", 6 + size / 8)
	note_new(q, name, size, more, written, true)
}

@(private = "file")
note_new :: proc(q: ^Quick, name: string, size, more: int, written: u64, itself: bool) {
	fmt.sbprintfln(&q.declared, "\t%s :: proc(drop: rawptr, value, more: u64) -> rawptr ---", name)
	fmt.sbprintfln(&q.made, "\t{{\"%s\", %s, %d, %d, 0x%x, %v}},", name, name, size, more, written, itself)
}

// Whether a string is another, or starts or ends with it. Both are given, and where one is a literal's that's what is asked about.
@(private = "file")
add_comparison :: proc(q: ^Quick, asks: string, literal: int, second: bool) {
	name := fmt.aprintf("compare_%d", q.comparisons)
	q.comparisons += 1
	fmt.sbprintfln(&q.text, "%s(str, str) bool\n  0 arg 0: str\n  1 arg 1: str", name)
	if literal >= 0 do fmt.sbprintfln(&q.text, "  2 literal lab_str_t%d: str", literal)
	a, b := literal >= 0 && !second ? 2 : 0, literal >= 0 && second ? 2 : 1
	fmt.sbprintfln(&q.text, "  3 call %s(%%%d, %%%d) bool: bool\n  4 return %%3\n", asks, a, b)
	fmt.sbprintfln(&q.declared, "\t%s :: proc(a, b: ^quick_run.String) -> bool ---", name)
	fmt.sbprintfln(&q.compared, "\t{{\"%s\", %s, quick_run.%s, %s, %v}},", asks, name, asks, literal >= 0 ? fmt.aprintf("&text_%d", literal) : "nil", second)
}

@(private = "file")
add_literals :: proc(q: ^Quick, random: ^lab.Random) {
	add :: proc(q: ^Quick, random: ^lab.Random, size: int) {
		text := make([]u8, size)
		// Any byte can be in a string, and a 0 ends one that's C's.
		for &c in text do c = lab.one_in(random, 4) ? 0 : u8(lab.next_random(random))
		append(&q.literals, string(text))
	}
	for size in 0 ..= 20 do add(q, random, size)
	add(q, random, 33)
	add(q, random, 100)
}

// A literal to the end of a builder's text.
@(private = "file")
add_addition :: proc(q: ^Quick, literal: int) {
	fmt.sbprintfln(&q.text, "add_%d(obj) void\n  0 arg 0: obj\n  1 literal lab_str_t%d: str\n  2 call sl_b_string(%%0, %%1) void\n  3 return\n", literal, literal)
	fmt.sbprintfln(&q.declared, "\tadd_%d :: proc(builder: ^quick_run.Builder) ---", literal)
}

@(private = "file")
lower :: proc(q: ^Quick, made: ^opt.Optimized) -> opt.Problem {
	memory := new(opt.Arena) // what's made of the functions refers to them
	module := opt.Lab_Module{version = opt.LAB_VERSION, inst_size = size_of(opt.Lab_Inst), functions = opt.parse_lab(strings.to_string(q.text), memory) or_return}
	how := opt.Optimize{passes = opt.passes_named("lower") or_return, checked = true, threads = 1, runtime = true, data = {literal_at, q}}
	how.needed = proc(data: rawptr, name: cstring) -> bool {return !strings.has_prefix(string(name), "lab_object_")}
	return opt.optimize(&module, how, made)
}

@(private = "file")
literal_at :: proc(data: rawptr, symbol: cstring) -> (is: opt.Datum, known: bool) {
	PREFIX :: "lab_str_t"
	if !strings.has_prefix(string(symbol), PREFIX) do return
	literal, _ := strconv.parse_int(string(symbol)[len(PREFIX):], 10)
	return {literal = true, text = (^Quick)(data).literals[literal]}, true
}

// Puts the functions that `lower` has added into the table too, and says what's wrong if they or the others aren't what this is about: a quick way does
// something before it calls the runtime.
@(private = "file")
note_objects :: proc(q: ^Quick, module: ^opt.Lab_Module) -> opt.Problem {
	objects := 0
	for f in module.functions {
		name := string(f.sig.name)
		if strings.has_prefix(name, "lab_object_") {
			note_object(q, name) or_return
			objects += 1
		}
		first := f.code[0]
		for inst in f.code {
			first = inst
			#partial switch inst.op {
			case .Call, .When, .Unless, .Return:
			case: continue
			}
			break
		}
		asks := first.op == .Call && strings.has_prefix(string(first.callee.name), "sl_")
		if asks == slice.contains(q.too_large[:], name) do continue
		return strings.concatenate({name, asks ? " starts with a call" : " has a quick way, and is too large for one"})
	}
	if objects < 100 do return fmt.aprintf("there are only %d functions for a kind of new object", objects)
	return nil
}

// The function for a kind of new object, by its name. What it doesn't clear is for whoever calls it to write.
@(private = "file")
note_object :: proc(q: ^Quick, name: string) -> opt.Problem {
	parts := strings.split(name, "_")
	if len(parts) != 4 do return strings.concatenate({name, " isn't the name of a kind of new object"})
	size_class, is := strconv.parse_int(parts[2], 10)
	cleared, too := strconv.parse_u64_of_base(parts[3], 16)
	if !is || !too do return strings.concatenate({name, " isn't the name of a kind of new object"})
	words := 64 - int(bits.leading_zeros(cleared))
	size := 16 + words * 8
	note_new(q, name, size, size_class * 16 - size, (u64(1) << uint(words) - 1) &~ cleared, false)
	return nil
}

@(private = "file")
table_of :: proc(q: ^Quick) -> string {
	b := strings.builder_make()
	fmt.sbprintln(&b, TABLE_START)
	fmt.sbprintfln(&b, "%s}}\n\nMADE := []quick_run.New {{\n%s}}\n", strings.to_string(q.declared), strings.to_string(q.made))
	for text, i in q.literals {
		fmt.sbprintf(&b, "text_%d := quick_run.String{{{{count = 1, flags = quick_run.IMMORTAL}}, %d, raw_data(string(\"", i, len(text))
		for c in transmute([]u8)text do fmt.sbprintf(&b, "\\x%02x", c)
		fmt.sbprintfln(&b, "\\x00\"))}}\n@(export)\nlab_str_t%d := &text_%d", i, i)
	}
	fmt.sbprintln(&b, "\nLITERALS := []quick_run.Literal {")
	for _, i in q.literals do fmt.sbprintfln(&b, "\t{{&text_%d, add_%d}},", i, i)
	fmt.sbprintfln(&b, "}}\n\nCOMPARISONS := []quick_run.Comparison {{\n%s}}", strings.to_string(q.compared))
	return strings.to_string(b)
}

@(private = "file")
TABLE_START :: `package main

import "opt:lab/quick_run"

main :: proc() {
	quick_run.run(MADE, COMPARISONS, LITERALS)
}

@(default_calling_convention = "c")
foreign {`
