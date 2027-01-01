#+build linux amd64
package main

import "base:intrinsics"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:sys/posix"
import "core:testing"
import "core:time"
import lab "../"
import opt "../../"

// A function of an object, and what's right for it.
@(private = "file")
Function :: struct {
	does:  string, // the same as the lab writes it, for the interpreter. Or only its name, and then the next two say how it ends
	ends:  lab.End,
	after: bool, // something was called before that, so there's something to say of what was seen
	code:  []Part,
}
// Some code, and a symbol that the 4 bytes after it lead to. What the address in those is counted from goes by the kind of relocation.
@(private = "file")
Part :: struct {
	code, to: string,
	kind:     u32, // CALL if it's 0
}
@(private = "file")
CALL, TABLE, THREAD :: 4, 9, 23 // R_X86_64_PLT32, GOTPCREL and TPOFF32

@(private = "file")
name_of :: proc(f: Function) -> string {
	name, _, _ := strings.partition(f.does, "(")
	return name
}

// An object with these in it.
@(private = "file")
object_of :: proc(functions: []Function, align: u64 = 1) -> []u8 {
	code: [dynamic]u8
	texts := make([dynamic]u8, 1)
	symbols := make([dynamic]opt.Elf_Symbol, 1)
	relocations: [dynamic]opt.Elf_Relocation
	numbers: map[string]u32
	symbol :: proc(name: string, numbers: ^map[string]u32, symbols: ^[dynamic]opt.Elf_Symbol, texts: ^[dynamic]u8) -> u32 {
		if number, there := numbers[name]; there do return number
		number := u32(len(symbols))
		numbers[name] = number
		// Others see it, and here it's not defined yet. Or one that may be missing isn't anywhere.
		append(symbols, opt.Elf_Symbol{name = u32(len(texts)), info = strings.has_prefix(name, "weak_") ? 2 << 4 : 1 << 4})
		append(texts, name)
		append(texts, 0)
		return number
	}
	for f in functions {
		number := symbol(name_of(f), &numbers, &symbols, &texts)
		is := &symbols[number]
		is.section, is.value, is.info = 1, u64(len(code)), is.info | 2 // a function
		for part in f.code {
			append(&code, part.code)
			if part.to == "" do continue
			kind := part.kind != 0 ? part.kind : CALL
			to := symbol(part.to, &numbers, &symbols, &texts)
			append(&relocations, opt.Elf_Relocation{u64(len(code)), kind, to, kind == THREAD ? 0 : -4})
			append(&code, 0, 0, 0, 0)
		}
	}
	// What a C compiler writes for whoever unwinds the stack isn't loaded. So nobody minds that it wants an address of a kind that there isn't.
	unwinding := []opt.Elf_Relocation{{0, 200, 0, 0}}
	unwinding_name := u32(len(texts))
	append(&texts, ".eh_frame\x00")

	object := make([dynamic]u8, size_of(opt.Elf_Header))
	sections: [8]opt.Elf_Section
	for bytes, i in ([][]u8{code[:], slice.to_bytes(symbols[:]), texts[:], slice.to_bytes(relocations[:]), slice.to_bytes(unwinding)}) {
		sections[i + 1] = {at = u64(len(object)), size = u64(len(bytes)), align = 1}
		append(&object, ..bytes)
	}
	RUNS :: 4
	sections[1].kind, sections[1].flags, sections[1].align = .Program_Bits, opt.ELF_LOADED | RUNS, align
	sections[2].kind, sections[2].link = .Symbols, 3
	sections[3].kind = .Strings
	sections[4].kind, sections[4].link, sections[4].info = .Relocations_With_Add, 2, 1
	sections[5].kind, sections[5].link, sections[5].info = .Relocations_With_Add, 2, 6
	sections[6] = {name = unwinding_name, kind = .Program_Bits, flags = opt.ELF_LOADED, align = 1}
	sections[7] = {kind = .No_Bits, flags = opt.ELF_WRITTEN | opt.ELF_LOADED, size = 1 << 16, align = 1}
	header := opt.Elf_Header {
		magic         = {0x7f, 'E', 'L', 'F'},
		kind          = 1,
		machine       = MACHINE,
		sections      = u64(len(object)),
		section_size  = size_of(opt.Elf_Section),
		section_count = len(sections),
		section_names = 3, // which are beside the symbols'
	}
	append(&object, ..slice.to_bytes(sections[:]))
	copy(object[:], mem.ptr_to_bytes(&header))
	return object[:]
}

// A question, as it goes to the runner. The objects are in files, which are there until `files` are removed.
@(private = "file")
Question :: struct {
	objects: [][]u8,
	names:   []string,
	seeds:   int,
	skip:    []u8, // none if it's empty
	talk:    bool,
}
@(private = "file")
Answered :: struct {
	ran:           []lab.Ran,
	problem, said: string,
}

@(private = "file")
pose :: proc(t: ^testing.T, to: posix.FD, is: Question, paths: string, loc := #caller_location) {
	lines := strings.join(is.names, "\n")
	skip := is.skip != nil ? is.skip : make([]u8, len(is.names) * is.seeds)
	head := lab.Ask {
		magic      = lab.RUNNER_MAGIC,
		paths_size = u32(len(paths)),
		names_size = u32(len(lines)),
		functions  = u32(len(is.names)),
		seeds      = u32(is.seeds),
		talk       = is.talk ? 1 : 0,
		ticks      = 10,
	}
	for bytes in ([][]u8{mem.ptr_to_bytes(&head), transmute([]u8)paths, transmute([]u8)lines, skip}) do testing.expect(t, give(to, bytes), loc = loc)
}

// Has the runner answer these, one after the other.
@(private = "file")
ask :: proc(t: ^testing.T, questions: ..Question, path := "", loc := #caller_location) -> []Answered {
	to, from: [2]posix.FD
	testing.expect(t, posix.pipe(&to) == .OK && posix.pipe(&from) == .OK, loc = loc)
	files: [dynamic]string
	defer for file in files do os.remove(file)
	// It all fits into a pipe, so nobody has to wait for the other side.
	for question in questions {
		paths: [dynamic]string
		if path != "" do append(&paths, path)
		for object in question.objects {
			file, unmade := os.create_temp_file("", "runner-test-*.o")
			testing.expect_value(t, unmade, nil, loc)
			append(&paths, strings.clone(os.name(file)))
			os.write(file, object)
			os.close(file)
		}
		append(&files, ..paths[:])
		pose(t, to[1], question, strings.join(paths[:], "\n"), loc)
	}
	posix.close(to[1])
	testing.expect(t, answer(to[0], from[1]), "it takes that for no question", loc = loc)
	posix.close(to[0])
	posix.close(from[1])
	defer posix.close(from[0])
	answers := make([]Answered, len(questions))
	for &is, i in answers {
		count := len(questions[i].names) * questions[i].seeds
		head: lab.Answer
		testing.expect(t, take(from[0], mem.ptr_to_bytes(&head)) && head.magic == lab.RUNNER_MAGIC && int(head.count) == count, loc = loc)
		problem, said := make([]u8, head.error_size), make([]u8, head.said_size)
		is = {make([]lab.Ran, head.count), string(problem), string(said)}
		testing.expect(t, take(from[0], problem) && take(from[0], said) && take(from[0], slice.to_bytes(is.ran)), loc = loc)
	}
	return answers
}

// The thread-locals belong to one thread, and all the rest there's one of. So these go one after the other.
@(private = "file")
alone: sync.Mutex
@(private = "file", deferred_none = let_go)
get_ready :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 5 * time.Minute) // with its wait for the others, and for one that crashed and never lets go
	sync.lock(&alone)
	begin()
}
@(private = "file")
let_go :: proc() {
	sync.unlock(&alone)
}

// Runs these, each so many times, and holds them to what the interpreter does, or to how they say that they end.
@(private = "file")
hold :: proc(t: ^testing.T, functions: []Function, seeds := 1, loc := #caller_location) {
	names, texts: [dynamic]string
	for f in functions {
		append(&names, name_of(f))
		if f.does != name_of(f) do append(&texts, f.does)
	}
	arena: opt.Arena
	defer opt.arena_clear(&arena)
	parsed, problem := opt.parse_lab(strings.join(texts[:], "\n"), &arena)
	testing.expect_value(t, problem, nil, loc)
	module := opt.Lab_Module{version = opt.LAB_VERSION, inst_size = size_of(opt.Lab_Inst), functions = parsed}
	by := lab.interpreter(&module)
	constants := lab.constants_of(&module)
	objects := [][]u8{object_of(functions), lab.constants_object(&constants, nil, false)}
	all := ask(t, Question{objects = objects, names = names[:], seeds = seeds}, loc = loc)[0]
	testing.expect_value(t, all.problem, "", loc)
	at := 0
	for f, i in functions {
		name := names[i]
		if f.does == name {
			is := all.ran[i * seeds]
			testing.expectf(t, is.end == f.ends && (is.seen != 0) == f.after, "%s: %v", name, is, loc = loc)
			continue
		}
		for seed in 0 ..< seeds {
			is := all.ran[i * seeds + seed]
			said := strings.builder_make()
			right := lab.interpret(by, at, u64(seed), 1, &said)
			testing.expectf(t, is == {right.seen, right.end}, "%s with %d: %v, and the interpreter has %v. %s", f.does, seed, is, right, right.why, loc = loc)
			if seed != 0 do continue
			// Alone it's the same, and it says the same calls.
			alone := ask(t, Question{objects = objects, names = {name}, seeds = 1, talk = true}, loc = loc)[0]
			calls := strings.to_string(said)
			testing.expectf(t, alone.ran[0] == is && alone.said == calls, "%s says\n%sand the interpreter\n%s", f.does, alone.said, calls, loc = loc)
		}
		at += 1
	}
}

// How a function starts that only has its arguments so far, and how many there are.
@(private = "file")
with_arguments :: proc(b: ^strings.Builder, number: int, letters: string) -> (count: int, result: opt.Lab_Kind) {
	params, _, rest := strings.partition(letters, "_")
	if params == "0" do params = ""
	result = lab.result_kind(rest[0])
	fmt.sbprintf(b, "lab_fn_%d_%s(", number, letters)
	for letter, i in params do fmt.sbprintf(b, "%s%s", i > 0 ? ", " : "", opt.LAB_KIND_NAMES[lab.kind_of(u8(letter), false)])
	fmt.sbprintf(b, ") %s\n", opt.LAB_KIND_NAMES[result])
	for letter, i in params {
		kind := lab.kind_of(u8(letter), false)
		if kind == .F64 || kind == .Stack do kind = .I64
		fmt.sbprintf(b, " %d arg %d: %s\n", i, i, opt.LAB_KIND_NAMES[kind])
	}
	return len(params), result
}

// A function that only has one outside do it, with the same words in and out. So that one sees them as the runner gave them, and the runner gets them as they
// came from there.
@(private = "file")
passes_on :: proc(number: int, letters: string, prefix := "out") -> Function {
	to := fmt.aprintf("%s_%d_%s", prefix, number, letters)
	b := strings.builder_make()
	n, kind := with_arguments(&b, number, letters)
	fmt.sbprintf(&b, " %d call %s(", n, to)
	for i in 0 ..< n do fmt.sbprintf(&b, "%s%%%d", i > 0 ? ", " : "", i)
	fmt.sbprintf(&b, ") %s", opt.LAB_KIND_NAMES[kind])
	switch {
	case kind == .Void: fmt.sbprintf(&b, "\n %d return\n", n + 1)
	case opt.two_words(kind): fmt.sbprintf(&b, ": i64\n %d payload %%%d: i64\n %d pair %%%d, %%%d\n", n + 1, n, n + 2, n, n + 1)
	case: fmt.sbprintf(&b, ": %s\n %d return %%%d\n", opt.LAB_KIND_NAMES[kind], n + 1, n)
	}
	return {does = strings.to_string(b), code = slice.clone([]Part{{code = "\xe9", to = to}})} // jmp
}

// And one that gives its own words back: one of them, or two.
@(private = "file")
gives_back :: proc(number: int, letters, code: string, which: [2]int) -> Function {
	b := strings.builder_make()
	n, kind := with_arguments(&b, number, letters)
	if opt.two_words(kind) do fmt.sbprintf(&b, " %d pair %%%d, %%%d\n", n, which[0], which[1])
	else do fmt.sbprintf(&b, " %d return %%%d\n", n, which[0])
	return {does = strings.to_string(b), code = slice.clone([]Part{{code = code}})}
}

// Words in registers and on the stack, both ways.
@(test)
what_goes_in_and_out_is_what_the_interpreter_says :: proc(t: ^testing.T) {
	get_ready(t)
	context.allocator = context.temp_allocator
	functions: [dynamic]Function
	for letters, i in ([]string {
			"iiiiiii_i", // the last on the stack
			"ffffffffff_f", // and two
			"ifbsopuiydbf_i",
			"fiiiiiibfffffffff_b",
			"be_s",
			"wcqx_u",
			"ri_r",
			"0_v",
			"0_y",
			"0_p",
			"0_o",
			"0_x",
			"0_t",
			"0_j",
			"0_m",
			"0_l",
			"0_h",
			"i_v_z", // that stops now and then
			"i_b_ug", // and that starts unwinding
		}) {
		append(&functions, passes_on(i, letters))
	}
	hold(t, functions[:], 6)
}

@(test)
each_word_is_where_c_has_it :: proc(t: ^testing.T) {
	get_ready(t)
	context.allocator = context.temp_allocator
	functions: [dynamic]Function
	for is, i in ([]struct {
			letters, code: string,
			which:         [2]int,
		} {
			{"iiiiii_i", "\x4c\x89\xc8\xc3", {5, 0}}, // mov rax, r9; ret
			{"iiiiiiii_i", "\x48\x8b\x44\x24\x10\xc3", {7, 0}}, // mov rax, [rsp + 16]; ret
			{"ffffffff_f", "\xf2\x0f\x10\xc7\xc3", {7, 0}}, // movsd xmm0, xmm7; ret
			{"fffffffff_f", "\xf2\x0f\x10\x44\x24\x08\xc3", {8, 0}}, // movsd xmm0, [rsp + 8]; ret
			{"ki_i", "\x48\x8b\x44\x24\x08\xc3", {0, 0}}, // mov rax, [rsp + 8]; ret
			{"ki_i", "\x48\x89\xf8\xc3", {1, 0}}, // mov rax, rdi; ret
			{"ii_j", "\x48\x89\xf8\x48\x89\xf2\xc3", {0, 1}}, // mov rax, rdi; mov rdx, rsi; ret
			{"if_m", "\x48\x89\xf8\xc3", {0, 1}}, // mov rax, rdi; ret
			{"fi_l", "\x48\x89\xf8\xc3", {0, 1}}, // the same
			{"ff_h", "\xc3", {0, 1}}, // ret
		}) {
		append(&functions, gives_back(i, is.letters, is.code, is.which))
	}
	hold(t, functions[:], 3)
}

// Where C leaves open what's in a register, it has a number that nobody expects. So a writer that counts on a 0 there, or on what was in it before a call, is
// found each time. These give back what they find.
@(test)
what_nobody_promised_is_always_the_same :: proc(t: ^testing.T) {
	get_ready(t)
	context.allocator = context.temp_allocator
	functions: [dynamic]Function
	for is, i in ([]struct {
			letters: string,
			call:    bool, // of something outside that gives nothing back, before the code
			code:    string,
			finds:   u64,
		} {
			{"0_i", false, "", 0x7b7b7b7b7b7b7b7b}, // only ret, with what's in rax
			{"0_i", false, "\x48\x89\xf8", 0xa1a1a1a1a1a1a1a1}, // mov rax, rdi
			{"i_i", false, "\x4c\x89\xc8", 0xa1a1a1a1a1a1a1a6}, // mov rax, r9
			{"f_i", false, "\x66\x48\x0f\x7e\xf8", 0xb1b1b1b1b1b1b1b8}, // movq rax, xmm7
			{"b_i", false, "\x48\x89\xf8\x48\xc1\xe8\x20", 0xd2d2d2d2}, // mov rax, rdi; shr rax, 32
			{"0_i", true, "", 0xc5c5c5c5c5c5c5c5},
			{"0_i", true, "\x48\x89\xd0", 0xc7c7c7c7c7c7c7c7}, // mov rax, rdx
			{"0_i", true, "\x66\x48\x0f\x7e\xc8", 0xc7c7c7c7c7c7c7c7}, // movq rax, xmm1
			{"0_i", true, "\x48\x89\xc8", 0xc3c3c3c3c3c3c3c3}, // mov rax, rcx
			{"0_i", true, "\x4c\x89\xd8", 0xc3c3c3c3c3c3c3c3}, // mov rax, r11
			{"0_i", true, "\x66\x4c\x0f\x7e\xf8", 0xc3c3c3c3c3c3c3c3}, // movq rax, xmm15
		}) {
		b := strings.builder_make()
		n, _ := with_arguments(&b, i, is.letters)
		code := make([dynamic]Part)
		if is.call {
			fmt.sbprintf(&b, " %d call out_5_0_v() void\n", n)
			n += 1
			append(&code, Part{code = "\x48\x83\xec\x08\xe8", to = "out_5_0_v"}) // sub rsp, 8; call
		}
		fmt.sbprintf(&b, " %d const %d: i64\n %d return %%%d\n", n, i64(is.finds), n + 1, n)
		append(&code, Part{code = is.code}, Part{code = is.call ? "\x48\x83\xc4\x08\xc3" : "\xc3"}) // add rsp, 8; ret
		append(&functions, Function{does = strings.to_string(b), code = code[:]})
	}
	hold(t, functions[:], 2)
}

// What else an object has to lead to, and the ways that a run can end which the interpreter knows too.
@(test)
what_an_object_names_is_where_the_interpreter_has_it :: proc(t: ^testing.T) {
	get_ready(t)
	context.allocator = context.temp_allocator
	FOUR, NULL :: "() i64\n 0 const 4: i64\n 1 return %0\n", "() i64\n 0 const 0: i64\n 1 return %0\n"
	WRITES :: "(obj) void\n 0 arg 0: obj\n 1 const 0x6563616c70207469: i64\n 2 write.8 %0, %1\n 3 return\n"
	hold(
		t,
		{
			{
				does = "lab_fn_0_ii_i(i64, i64) i64\n 0 arg 0: i64\n 1 arg 1: i64\n 2 wmul %0, %1: i64\n 3 return %2\n",
				code = {{code = "\x48\x89\xf8\x48\x0f\xaf\xc6\xc3"}}, // mov rax, rdi; imul rax, rsi; ret
			},
			// One of its own, with its words in the other order.
			{
				does = "lab_fn_1_ii_i(i64, i64) i64\n 0 arg 0: i64\n 1 arg 1: i64\n 2 call lab_fn_2_ii_i(%1, %0) i64: i64\n 3 return %2\n",
				code = {{code = "\x48\x87\xfe\xe9", to = "lab_fn_2_ii_i"}}, // xchg rdi, rsi; jmp
			},
			{
				does = "lab_fn_2_ii_i(i64, i64) i64\n 0 arg 0: i64\n 1 arg 1: i64\n 2 offset %0 + %1 * 2: i64\n 3 return %2\n",
				code = {{code = "\x48\x8d\x04\x77\xc3"}}, // lea rax, [rdi + 2 * rsi]; ret
			},
			// An outside function that it gives one of its own, which is called from there.
			{
				does = "lab_fn_3_0_i() i64\n 0 symbol lab_fn_4_iw_i: obj\n 1 call out_3_x_i_e(%0) i64: i64\n 2 return %1\n",
				code = {{code = "\x48\x8d\x3d", to = "lab_fn_4_iw_i"}, {code = "\xe9", to = "out_3_x_i_e"}}, // lea rdi, [rip + ]; jmp
			},
			{
				does = "lab_fn_4_iw_i(i64, obj) i64\n 0 arg 0: i64\n 1 arg 1: obj\n 2 write.8 %1, %0\n 3 call out_3_x_i(%1) i64: i64\n 4 return %3\n",
				code = {{code = "\x48\x89\x3e\x48\x89\xf7\xe9", to = "out_3_x_i"}}, // mov [rsi], rdi; mov rdi, rsi; jmp
			},
			// By the table, as an object that's linked with others has its addresses. What's missing is a 0 there, if it may be.
			{
				does = "lab_fn_5_0_i() i64\n 0 symbol tab_shared: obj\n 1 read.8 %0 + 8: i64\n 2 return %1\n",
				code = {{"\x48\x8b\x05", "tab_shared", TABLE}, {code = "\x48\x8b\x40\x08\xc3"}}, // mov rax, [rip + ]; mov rax, [rax + 8]; ret
			},
			{
				does = "lab_fn_6_0_i() i64\n 0 symbol weak_gone weak: i64\n 1 return %0\n",
				code = {{"\x48\x8b\x05", "weak_gone", TABLE}, {code = "\xc3"}}, // mov rax, [rip + ]; ret
			},
			// One of the functions outside that no object names, whose addresses are at `tab_x`.
			{
				does = "lab_fn_7_0_i() i64\n 0 symbol tab_x: obj\n 1 read.8 %0 + 8: obj\n 2 call out_7_x_i_e(%1) i64: i64\n 3 return %2\n",
				code = {{"\x48\x8b\x05", "tab_x", TABLE}, {code = "\x48\x8b\x78\x08\xe9", to = "out_7_x_i_e"}}, // mov rax, [rip + ]; mov rdi, [rax + 8]; jmp
			},
			{
				does = "lab_fn_8_0_i() i64\n 0 symbol tls_data thread: obj\n 1 read.8 %0: i64\n 2 return %1\n",
				code = {{"\x64\x48\x8b\x04\x25", "tls_data", THREAD}, {code = "\xc3"}}, // mov rax, fs:[]; ret
			},
			// The C library's, which a writer calls for what's large, or where it finds that code does the same.
			{does = "lab_fn_9_0_i" + FOUR, code = {{code = "\x48\x8d\x3d\x05\x00\x00\x00\xe9", to = "strlen"}, {code = "here\x00"}}}, // lea rdi, [rip + 5]; jmp
			{
				does = "lab_fn_10_0_i" + NULL,
				code = {{code = "\x48\x8d\x3d\x0d\x00\x00\x00\x48\x89\xfe\xba\x04\x00\x00\x00\xe9", to = "memcmp"}, {code = "here"}}, // and mov rsi, rdi; mov edx, 4
			},
			{
				does = "lab_fn_11_w_v" + WRITES,
				code = {{code = "\x48\x8d\x35\x0a\x00\x00\x00\xba\x08\x00\x00\x00\xe9", to = "memcpy"}, {code = "it place"}}, // lea rsi, [rip + 10]; mov edx, 8; jmp
			},
			{
				does = "lab_fn_12_w_v" + WRITES,
				code = {{code = "\x48\x8d\x35\x0a\x00\x00\x00\xba\x08\x00\x00\x00\xe9", to = "memmove"}, {code = "it place"}},
			},
			{
				does = "lab_fn_13_w_v(obj) void\n 0 arg 0: obj\n 1 const 0: i64\n 2 write.8 %0, %1\n 3 return\n",
				code = {{code = "\x31\xf6\xba\x08\x00\x00\x00\xe9", to = "memset"}}, // xor esi, esi; mov edx, 8; jmp
			},
			{does = "lab_fn_14_i_i(i64) i64\n 0 trap\n", code = {{code = "\x0f\x0b"}}}, // ud2
			{
				does = "lab_fn_15_0_i() i64\n 0 call sl_panic(\"here\", \"here\") void\n 1 trap\n",
				code = {{code = "\x48\x8d\x3d\x08\x00\x00\x00\x48\x89\xfe\xe9", to = "sl_panic"}, {code = "here\x00"}}, // lea rdi, [rip + 8]; mov rsi, rdi; jmp
			},
			// The runtime's lists of free blocks, and its counts, which nobody gets to as there are none: mov rax, fs:[]; ret, and two more after that.
			{
				does = "lab_fn_16_0_i() i64\n 0 symbol sl_free_lists.sloppy thread: obj\n 1 read.8 %0: i64\n 2 return %1\n",
				code = {
					{"\x64\x48\x8b\x04\x25", "sl_free_lists.sloppy", THREAD},
					{"\xc3\x64\x48\x8b\x04\x25", "sl_free_counts.sloppy", THREAD},
					{"\x64\x48\x8b\x04\x25", "sl_alloc_count.sloppy", THREAD},
				},
			},
		},
		6,
	)
}

// The objects that never change are beside the functions, in an object of their own. Each of them is known to be one, wherever it is among them. Some have
// addresses in them, and are in a section after the others', so they don't come in the order of where they are.
@(test)
constants_are_known_by_their_addresses :: proc(t: ^testing.T) {
	get_ready(t)
	context.allocator = context.temp_allocator
	functions: [dynamic]Function
	left := [2]int{6, 6}
	for i := 0; left != {}; i += 1 {
		name := fmt.caprintf("con_%d", i)
		is, _ := lab.constant(name)
		kind := len(is.addresses) == 0 ? 0 : 1
		if !is.object || left[kind] == 0 do continue
		left[kind] -= 1
		append(&functions, Function {
			does = fmt.aprintf("lab_fn_%d_0_v() void\n 0 symbol %s: obj\n 1 call lab_retain(%%0) void\n 2 return\n", i, name),
			code = slice.clone([]Part{{code = "\x48\x8d\x3d", to = string(name)}, {code = "\xe9", to = "lab_retain"}}), // lea rdi, [rip + ]; jmp
		})
	}
	hold(t, functions[:])
}

// The rest is what only a writer can get wrong. One of these after the other, each in a process of its own.
@(test)
what_a_writer_gets_wrong_is_found :: proc(t: ^testing.T) {
	get_ready(t)
	context.allocator = context.temp_allocator
	fine := Function{does = "lab_fn_99_i_i(i64) i64\n 0 arg 0: i64\n 1 return %0\n", code = {{code = "\x48\x89\xf8\xc3"}}} // mov rax, rdi; ret
	// It isn't as C has it.
	hold(
		t,
		{
			{does = "lab_fn_0_0_v", ends = .Broken, code = {{code = "\x31\xdb\xc3"}}}, // xor ebx, ebx; ret
			{does = "lab_fn_1_0_v", ends = .Broken, code = {{code = "\x31\xed\xc3"}}}, // and with ebp
			{does = "lab_fn_2_0_v", ends = .Broken, code = {{code = "\x45\x31\xe4\xc3"}}}, // r12d
			{does = "lab_fn_3_0_v", ends = .Broken, code = {{code = "\x45\x31\xed\xc3"}}}, // r13d
			{does = "lab_fn_4_0_v", ends = .Broken, code = {{code = "\x45\x31\xf6\xc3"}}}, // r14d
			{does = "lab_fn_5_0_v", ends = .Broken, code = {{code = "\x45\x31\xff\xc3"}}}, // r15d
			{does = "lab_fn_6_0_v", ends = .Broken, code = {{code = "\xe8", to = "out_1_0_v"}, {code = "\xc3"}}}, // call, with the stack 8 bytes off; ret
			{does = "lab_fn_7_0_v", ends = .Broken, code = {{code = "\xbf\x00\x01\x00\x00\xe9", to = "out_1_b_v"}}}, // mov edi, 256; jmp
			{does = "lab_fn_8_0_v", ends = .Broken, code = {{code = "\x31\xc0\xe9", to = "var_1_f_v"}}}, // xor eax, eax; jmp, though there's a float
			{does = "lab_fn_9_0_v", ends = .Broken, code = {{code = "\xb0\x09\xe9", to = "var_1_f_v"}}}, // mov al, 9; jmp, and there are 8 such registers
			{does = "lab_fn_10_0_v", ends = .Back, after = true, code = {{code = "\xb0\x01\xe9", to = "var_1_f_v"}}}, // mov al, 1; jmp
			// The first again, called from outside: lea rdi, [rip + ]; jmp.
			{does = "lab_fn_11_0_v", ends = .Broken, after = true, code = {{code = "\x48\x8d\x3d", to = "lab_fn_0_0_v"}, {code = "\xe9", to = "out_1_x_v_e"}}},
			fine,
		},
	)
	// Or it goes astray.
	hold(
		t,
		{
			{does = "lab_fn_0_0_v", ends = .Crashed, code = {{code = "\x8b\x04\x25\x08\x00\x00\x00"}}}, // mov eax, [8]
			{does = "lab_fn_1_0_v", ends = .Crashed, code = {{code = "\xe8\xfb\xff\xff\xff"}}}, // a call of itself, until there's no stack left
			// The same after a call of something outside, which is still known then: push rax; call; call.
			{does = "lab_fn_12_0_v", ends = .Crashed, after = true, code = {{code = "\x50\xe8", to = "out_1_0_v"}, {code = "\xe8", to = "lab_fn_1_0_v"}}},
			{does = "lab_fn_2_0_v", ends = .Crashed, code = {{code = "\x31\xf6\xe9", to = "lab_panic"}}}, // xor esi, esi; jmp, and there's no text
			{does = "lab_fn_3_0_v", ends = .Crashed, code = {{code = "\xbf\x40\x00\x00\x00\xe9", to = "sl_free"}}}, // mov edi, 64; jmp, and there's no object
			// mov byte ptr [rsp], 0; ret, so it doesn't go back to where it came from.
			{does = "lab_fn_4_0_v", ends = .Crashed, code = {{code = "\xc6\x04\x24\x00\xc3"}}},
			// mov rax, [rsp]; mov cl, [rax]; mov [rax], cl; ret, which writes over this program's own code, and nobody may, also if it's what's there.
			{does = "lab_fn_5_0_v", ends = .Crashed, code = {{code = "\x48\x8b\x04\x24\x8a\x08\x88\x08\xc3"}}},
			// push rax; call; pop rax; lea rax, [rip + ]; add rax, 6; jmp rax, so it comes into the middle of a stub, with any number.
			{
				does = "lab_fn_6_0_v",
				ends = .Crashed,
				after = true,
				code = {{code = "\x50\xe8", to = "out_1_0_v"}, {code = "\x58\x48\x8d\x05", to = "out_1_0_v"}, {code = "\x48\x83\xc0\x06\xff\xe0"}},
			},
			// The first again, and one that traps, called from outside.
			{does = "lab_fn_7_0_v", ends = .Crashed, after = true, code = {{code = "\x48\x8d\x3d", to = "lab_fn_0_0_v"}, {code = "\xe9", to = "out_1_x_v_e"}}},
			{does = "lab_fn_8_0_v", ends = .Trapped, after = true, code = {{code = "\x48\x8d\x3d", to = "lab_fn_9_0_v"}, {code = "\xe9", to = "out_1_x_v_e"}}},
			{does = "lab_fn_9_0_v", ends = .Trapped, code = {{code = "\xcc"}}}, // int3
			fine,
			{does = "lab_fn_10_0_v", ends = .Long, code = {{code = "\xeb\xfe"}}}, // jmp to itself
			{does = "lab_fn_11_0_v", ends = .None, code = {{code = "\xc3"}}}, // after which there's no time for any more
		},
	)
	// Nor are any more run after a few that crashed, by whatever ends the process: hlt isn't ours to use, and the others end it themselves, as
	// mov eax, 231; mov edi, 5; syscall.
	for code in ([]string{"\xf4", "\xb8\xe7\x00\x00\x00\xbf\x05\x00\x00\x00\x0f\x05"}) {
		many: [ENOUGH + 3]Function
		for &f, i in many do f = {does = fmt.aprintf("lab_fn_%d_0_v", i), ends = i < ENOUGH ? .Crashed : .None, code = {{code = code}}}
		hold(t, many[:])
	}
}

// A check of ours that fails traps as well. That isn't said of the function, and neither is what was seen up to there.
@(test)
what_this_program_gets_wrong_is_its_own :: proc(t: ^testing.T) {
	get_ready(t)
	context.allocator = context.temp_allocator
	world.back = proc(_: ^lab.World, _, _, _: u64) -> (u64, bool) {intrinsics.trap()}
	// lea rdi, [rip + ]; jmp
	object := object_of({{does = "lab_fn_0_0_v", code = {{code = "\x48\x8d\x3d", to = "lab_fn_0_0_v"}, {code = "\xe9", to = "out_1_x_v_e"}}}})
	is := ask(t, Question{objects = {object}, names = {"lab_fn_0_0_v"}, seeds = 1})[0]
	testing.expect_value(t, is.ran[0], lab.Ran{end = .Crashed})
}

@(test)
objects_are_loaded_as_one_program :: proc(t: ^testing.T) {
	get_ready(t)
	context.allocator = context.temp_allocator
	names := []string{"lab_fn_0_0_i", "lab_fn_1_0_i", "lab_fn_2_0_i"}
	GIVES_0, GIVES_1, GIVES_2 :: "\x31\xc0\xc3", "\xb8\x01\x00\x00\x00\xc3", "\xb8\x02\x00\x00\x00\xc3" // xor eax, eax; ret, and mov eax, 1; ret
	// It reads an address from the table more often than there are symbols, and that's in there once: mov rax, [rip + ], many times, sub rax, [rip + ]; ret.
	again: [40]Part
	for &part in again do part = {"\x48\x8b\x05", "tab_shared", TABLE}
	again[len(again) - 2].code = "\x48\x2b\x05"
	again[len(again) - 1] = {code = "\xc3"}
	// Of two with one name it's the first, and a section starts where it says it has to: lea rax, [rip - 7]; and eax, 63; ret.
	AT_A_64TH :: "\x48\x8d\x05\xf9\xff\xff\xff\x83\xe0\x3f\xc3"
	two := [][]u8 {
		object_of({{does = names[0], code = {{code = GIVES_1}}}, {does = names[1], code = again[:]}}),
		object_of({{does = names[2], code = {{code = AT_A_64TH}}}, {does = names[0], code = {{code = GIVES_2}}}}, align = 64),
	}
	right := object_of({{does = names[0], code = {{code = GIVES_1}}}, {does = names[1], code = {{code = GIVES_0}}}, {does = names[2], code = {{code = GIVES_0}}}})
	is := ask(t, Question{objects = two, names = names, seeds = 1}, Question{objects = {right}, names = names, seeds = 1})
	for answered in is do testing.expect_value(t, answered.problem, "")
	for name, i in names do testing.expectf(t, is[0].ran[i] == is[1].ran[i] && is[0].ran[i].end == .Back, "%s: %v, %v", name, is[0].ran[i], is[1].ran[i])
}

@(test)
what_is_wrong_with_an_object_is_said :: proc(t: ^testing.T) {
	get_ready(t)
	context.allocator = context.temp_allocator
	NAME :: "lab_fn_0_0_v"
	one :: proc(to: string, kind: u32 = CALL) -> []u8 {return object_of({{does = NAME, code = {{"\xe9", to, kind}}}})}
	wrong :: proc(t: ^testing.T, object: []u8, why: string, name := NAME, loc := #caller_location) {
		is := ask(t, Question{objects = {object}, names = {name}, seeds = 1}, loc = loc)[0]
		testing.expectf(t, strings.has_suffix(is.problem, why), "it says `%s`", is.problem, loc = loc)
	}
	NO_OBJECT :: " isn't an object for this machine"
	testing.expect_value(t, ask(t, Question{names = {NAME}, seeds = 1}, path = "/no/such.o")[0].problem, "can't open /no/such.o")
	wrong(t, one("out_1_0_v"), "it has no function lab_fn_1_0_v", "lab_fn_1_0_v")
	// Of a kind that nobody has a use for, and two that go too far: the shared memory is nowhere near the code, nor near the thread's own.
	wrong(t, one("out_1_0_v", 3), "a relocation of type 3 to out_1_0_v that can't be made")
	wrong(t, one("tab_shared"), "a relocation of type 4 to tab_shared that can't be made")
	wrong(t, one("tab_shared", THREAD), "a relocation of type 23 to tab_shared that can't be made")

	object := one("out_1_0_v")
	wrong(t, object[:size_of(opt.Elf_Header) - 1], NO_OBJECT)
	header := (^opt.Elf_Header)(raw_data(object))
	was := header^
	header.magic[3] = 'f'
	wrong(t, object, NO_OBJECT)
	header^ = was
	header.machine += 1
	wrong(t, object, NO_OBJECT)
	header^ = was
	header.kind += 1 // one that's linked
	wrong(t, object, NO_OBJECT)
	header^ = was
	relocations := &mem.slice_data_cast([]opt.Elf_Section, object[header.sections:])[4]
	(^opt.Elf_Relocation)(&object[relocations.at]).symbol = 3
	wrong(t, object, "a relocation of no symbol")
	relocations.kind = .Relocations
	wrong(t, object, "relocations of another kind")
}

// One process answers all of them, and what's left of one doesn't get into the next.
@(test)
questions_are_answered_one_after_the_other :: proc(t: ^testing.T) {
	get_ready(t)
	context.allocator = context.temp_allocator
	names := []string{"lab_fn_0_0_v", "lab_fn_1_0_v"}
	objects := [][]u8{object_of({{does = names[0], code = {{code = "\xc3"}}}, {does = names[1], code = {{code = "\x0f\x0b"}}}})} // ret; ud2
	all := Question{objects = objects, names = names, seeds = 2}
	some, missing := all, all
	some.skip = {0, 1, 1, 0}
	missing.names = {"lab_fn_0_0_v", "lab_fn_2_0_v"}
	is := ask(t, all, missing, some, Question{})
	testing.expect_value(t, is[0].ran[0].end, lab.End.Back)
	testing.expect_value(t, is[0].ran[2].end, lab.End.Trapped)
	testing.expect(t, is[0].ran[0].seen != is[0].ran[1].seen)
	testing.expect_value(t, is[1].problem, "it has no function lab_fn_2_0_v")
	testing.expect_value(t, is[2].problem, "")
	for ran, i in is[2].ran do testing.expect_value(t, ran, some.skip[i] != 0 ? lab.Ran{} : is[0].ran[i])
}

// What a function did to its process can end that after the last run as well, and then it's nobody's run that crashed. This one allows itself nothing but to
// read and write, so the kernel kills it when it wants to exit.
@(test)
a_process_can_end_after_its_last_run :: proc(t: ^testing.T) {
	// A process that inherited a filter (as in Docker) can't switch
	// to strict mode. Both calls would return without testing the runner.
	PR_GET_SECCOMP :: 21
	if linux.prctl(PR_GET_SECCOMP, 0, 0, 0, 0) != nil {
		fmt.println("SKIPPED: this process can't enter strict seccomp mode")
		return
	}
	get_ready(t)
	context.allocator = context.temp_allocator
	// prctl(PR_SET_SECCOMP, SECCOMP_MODE_STRICT): mov eax, 157; mov edi, 22; mov esi, 1; syscall; ret
	code := "\xb8\x9d\x00\x00\x00\xbf\x16\x00\x00\x00\xbe\x01\x00\x00\x00\x0f\x05\xc3"
	question := Question{objects = {object_of({{does = "lab_fn_0_0_v", code = {{code = code}}}})}, names = {"lab_fn_0_0_v"}, seeds = 1}
	is := ask(t, question, question)
	for one in is do testing.expect_value(t, one.ran[0].end, lab.End.Back)
	question.seeds = 2 // and before a run is over, it's that one's: it asks the kernel again
	twice := ask(t, question)
	testing.expect_value(t, twice[0].ran[0].end, lab.End.Back)
	testing.expect_value(t, twice[0].ran[1].end, lab.End.Crashed)
}

@(test)
what_is_no_question_ends_it :: proc(t: ^testing.T) {
	get_ready(t)
	context.allocator = context.temp_allocator
	says :: proc(t: ^testing.T, question: []u8) -> bool {
		to, from: [2]posix.FD
		testing.expect(t, posix.pipe(&to) == .OK && posix.pipe(&from) == .OK)
		defer for file in ([]posix.FD{to[0], from[0], from[1]}) do posix.close(file)
		give(to[1], question)
		posix.close(to[1])
		return answer(to[0], from[1])
	}
	question := lab.Ask{magic = lab.RUNNER_MAGIC}
	testing.expect(t, says(t, nil)) // there are no more
	testing.expect(t, says(t, mem.ptr_to_bytes(&question)))
	question.functions = 1 // whose name isn't there
	testing.expect(t, !says(t, mem.ptr_to_bytes(&question)))
	question = {magic = lab.RUNNER_MAGIC + 1}
	testing.expect(t, !says(t, mem.ptr_to_bytes(&question)))
	question = {magic = lab.RUNNER_MAGIC, functions = 1 << 16, seeds = 1 << 16} // none at all, if the number of them has only 32 bits
	testing.expect(t, !says(t, mem.ptr_to_bytes(&question)))
}
