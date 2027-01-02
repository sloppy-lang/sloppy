#+build !wasi
package sloppy

// What a test reads of a program the compiler built: what a build gives a user, the program,
// and not the compiler's own IR, whose shape is its private business.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"

// A debug build with debug information, which keeps every function apart and none inlined, so what's left out of it is left out of any build.
Built_Program :: struct {
	ok:        bool,
	said:      string, // what the build said, if it failed
	bytes:     string, // the program as written to disk: its strings and its symbols' names are in it
	symbols:   map[string]Built_Symbol, // each symbol it defines, as `nm` says: the runtime's and the libraries' C functions keep their names
	functions: []Built_Function, // the program's own functions, by the names its debug information gives them, in the order they're laid out
	made:      string, // the code of all the compiler made, its functions' and the libraries' and the prelude's, which only some have names for
}

Built_Symbol :: struct {
	address, size: u64,
}

// A function's name is the one a debugger shows, `Box.area` or `closure in main`, which an instance of a generic one shares. Its code is its
// instructions, with where it is taken out of them: what it calls and jumps to is by name, or by offset within itself, and what it reads of the
// program's data is by the symbol it's in, as `<sl_where>(%rip)`. Two functions the compiler made the same have the same code. On ARM64 a call
// and a jump have x86-64's names for them, as built_arm64_instruction says.
Built_Function :: struct {
	name, code: string,
}

// Builds a program, a `.slop` file or a directory, as a user's build does.
built_program :: proc(t: ^testing.T, path: string, env: []string = nil) -> (built: Built_Program) {
	out := fmt.aprintf("build/built-%d-%s", os.get_pid(), strings.trim_right(filepath_stem(path), "/"))
	defer os.remove(out)
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "build", "--backend", "native", "-g", "-o", out, path}, env = env})
	if state.exit_code != 0 {
		built.said = strings.concatenate({string(stdout), string(stderr)})
		testing.expectf(t, false, "%s didn't build:\n%s", path, built.said)
		return
	}
	data, _ := os.read_entire_file(out, context.allocator)
	built.ok, built.bytes = len(data) > 0, string(data)
	built.symbols = make(map[string]Built_Symbol)
	names := built_read_with(t, {"nm", "-S", "--defined-only", out})
	for line in strings.split_lines(names) {
		fields := strings.fields(line)
		if len(fields) < 3 do continue
		address, _ := strconv.parse_u64(fields[0], 16)
		size: u64
		if len(fields) == 4 do size, _ = strconv.parse_u64(fields[1], 16)
		built.symbols[fields[len(fields) - 1]] = {address, size}
	}
	// Where each function is, from its debug information, then its instructions from all of the program's at once.
	Span :: struct {
		name:     string,
		low, high: u64,
	}
	spans := make([dynamic]Span)
	info := built_read_with(t, {"llvm-dwarfdump", "--debug-info", out})
	low, high: u64
	for line in strings.split_lines(info) {
		text := strings.trim_space(line)
		if strings.has_suffix(text, "DW_TAG_subprogram") do low, high = 0, 0
		value := strings.trim(text[min(len(text), strings.index_byte(text, '\t') + 1):], "()\"")
		if strings.has_prefix(text, "DW_AT_low_pc") do low, _ = strconv.parse_u64(value)
		if strings.has_prefix(text, "DW_AT_high_pc") do high, _ = strconv.parse_u64(value)
		if strings.has_prefix(text, "DW_AT_name") && high > low {
			append(&spans, Span{value, low, high})
			low, high = 0, 0
		}
	}
	listing := built_read_with(t, {"objdump", "-d", "--no-show-raw-insn", out})
	by_start := make(map[u64]int, context.temp_allocator)
	for s, i in spans do by_start[s.low] = i
	codes := make([]strings.Builder, len(spans))
	for &b in codes do b = strings.builder_make()
	made := strings.builder_make()
	symbol, at := "", -1 // the symbol whose code this is, and the function of the debug information it's in, if it's one
	seen: Built_Arm64_Seen
	for line in strings.split_lines(listing) {
		address_text, _, instruction := strings.partition(strings.trim_left_space(line), ":\t")
		address, is_address := strconv.parse_u64(address_text, 16)
		if !is_address || instruction == "" {
			if strings.has_suffix(line, ">:") {
				// `0000000000022f60 <lab_fn_yWbZrx3dfb>:` begins a symbol's code.
				start, _ := strconv.parse_u64(line[:strings.index_byte(line, ' ')], 16)
				symbol = line[strings.index_byte(line, '<') + 1:len(line) - 2]
				at = by_start[start] or_else -1
			}
			continue
		}
		when ODIN_ARCH == .arm64 do instruction = built_arm64_instruction(instruction, &seen)
		normal := built_instruction(instruction, symbol)
		if at >= 0 && address < spans[at].high {
			strings.write_string(&codes[at], normal)
			strings.write_byte(&codes[at], '\n')
		}
		if strings.has_prefix(symbol, "fn_") || strings.has_prefix(symbol, "lab_") || symbol == "main" {
			strings.write_string(&made, normal)
			strings.write_byte(&made, '\n')
		}
	}
	built.made = strings.to_string(made)
	functions := make([]Built_Function, len(spans))
	for s, i in spans do functions[i] = {s.name, strings.to_string(codes[i])}
	built.functions = functions
	return
}

// What a tool says of a program. One that isn't there is said to be missing, as what it would have found looks like nothing having been built.
built_read_with :: proc(t: ^testing.T, command: []string) -> string {
	state, stdout, stderr, err := exec_through_signals(os.Process_Desc{command = command})
	testing.expectf(t, err == nil && state.exit_code == 0, "the tests read what's built with `%s`, which has to be on the PATH: %v, exit %d: %s", command[0], err, state.exit_code, string(stderr))
	return string(stdout)
}

// A symbol's name with the numbers made from a function's name and place taken out, as they differ from one build to the next when the program
// does: `lab_fn_2XjZN7EOxm7` is `fn`, and `lab_call_fn_vtable_fn_cA96TLvEjvc_1` is `lab_call_fn_vtable_fn`. A number made from a type, as in
// `lab_call_fn_make_T88617755`, stays.
built_name :: proc(name: string) -> string {
	if strings.has_prefix(name, "fn_") || strings.has_prefix(name, "lab_fn_") do return "fn"
	b := strings.builder_make()
	rest := name
	for {
		at := strings.index(rest, "fn_")
		if at < 0 do break
		strings.write_string(&b, rest[:at + 2])
		rest = rest[at + 2:]
		run := 1
		for run < len(rest) && (rest[run] >= 'a' && rest[run] <= 'z' || rest[run] >= 'A' && rest[run] <= 'Z' || rest[run] >= '0' && rest[run] <= '9') do run += 1
		if run - 1 < 9 do continue // a word, as in `fn_make_T88617755`
		rest = rest[run:]
		for len(rest) > 1 && rest[0] == '_' && rest[1] >= '0' && rest[1] <= '9' {
			rest = rest[1:]
			for len(rest) > 0 && rest[0] >= '0' && rest[0] <= '9' do rest = rest[1:]
		}
	}
	strings.write_string(&b, rest)
	return strings.to_string(b)
}

// The last part of a path, for a file of its own name.
@(private = "file")
filepath_stem :: proc(path: string) -> string {
	trimmed := strings.trim_right(path, "/")
	return trimmed[strings.last_index_byte(trimmed, '/') + 1:]
}

// An instruction as objdump writes it, with where things are taken out: `jo 23007 <lab_fn_y+0xa7>` in that function is `jo +0xa7`, a call is to
// its target's name, a function the program has by a number being `fn`, and an address read relative to the instruction is `<name>(%rip)`,
// by the symbol it's in.
@(private = "file")
built_instruction :: proc(instruction, own: string) -> string {
	text, _, comment := strings.partition(instruction, "#")
	text = strings.trim_space(text)
	// What an address read relative to the instruction is, by the name of the symbol it's in: `# 25e90 <sl_where>`, or the nearest
	// one before it, as `<_IO_stdin_used+0x1c0>` is for a string, which then isn't told from another.
	referred := ""
	if open := strings.index(comment, "<"); open >= 0 {
		name, _, _ := strings.partition(comment[open + 1:], ">")
		name, _, _ = strings.partition(name, "+")
		referred = built_name(name)
	}
	// `call   21c00 <lab_panic>`, `jo     23007 <lab_fn_y+0xa7>`
	if open := strings.index(text, " <"); open >= 0 && strings.has_suffix(text, ">") {
		head := strings.trim_right(text[:open], "0123456789abcdef")
		name, _, offset := strings.partition(text[open + 2:len(text) - 1], "+")
		if name == own do return fmt.aprintf("%s+%s", head, offset)
		return fmt.aprintf("%s<%s>", head, built_name(name))
	}
	// `lea    -0x20304(%rip),%rdi`
	b := strings.builder_make()
	for {
		at := strings.index(text, "(%rip)")
		if at < 0 do break
		number := strings.trim_right(text[:at], "0123456789abcdefx")
		number = strings.trim_suffix(number, "-")
		strings.write_string(&b, number)
		if referred != "" do strings.write_string(&b, fmt.tprintf("<%s>", referred))
		strings.write_string(&b, "(%rip)")
		text = text[at + len("(%rip)"):]
	}
	strings.write_string(&b, text)
	return strings.to_string(b)
}

// What the instructions before this one left in a register: the page that something is in, and whether an arithmetic instruction overflowed.
@(private = "file")
Built_Arm64_Seen :: struct {
	page, overflowed: string,
}

// An ARM64 instruction as objdump writes it, with x86-64's words for what's looked for here, so a test asks the same of both: `bl` is `call`, `b` is
// `jmp`, and one that jumps on a condition starts with `j`, and is `jo` after an overflow. An address takes two instructions, one for its page and
// one for where it is in that, and what's there isn't said. Comments go, as a `#` is before a number here.
@(private = "file")
built_arm64_instruction :: proc(instruction: string, seen: ^Built_Arm64_Seen) -> string {
	text, _, _ := strings.partition(instruction, "//")
	text = strings.trim_space(text)
	name, _, rest := strings.partition(text, "\t")
	register, _, _ := strings.partition(rest, ",")
	before := seen^
	seen.overflowed = ""
	switch name {
	case "bl": return fmt.aprintf("call   %s", rest)
	case "blr": return fmt.aprintf("call   *%s", rest)
	case "b": return fmt.aprintf("jmp    %s", rest)
	case "br": return fmt.aprintf("jmp    *%s", rest)
	case "b.vs": return fmt.aprintf("jo     %s", rest)
	case "cset":
		if strings.has_suffix(rest, ", vs") do seen.overflowed = register
	case "tbnz":
		if register == before.overflowed do return fmt.aprintf("jo     %s", rest)
		return fmt.aprintf("j%s %s", name, rest)
	case "cbz", "cbnz", "tbz": return fmt.aprintf("j%s %s", name, rest)
	case "adrp":
		seen.page = register
		return fmt.aprintf("adrp   %s", register)
	case:
		if strings.has_prefix(name, "b.") do return fmt.aprintf("j%s %s", name, rest)
		if before.page == "" do break
		for use in ([]string{fmt.tprintf("%s, #", before.page), fmt.tprintf("[%s]", before.page)}) do if at := strings.index(text, use); at >= 0 {
			seen.page = ""
			end := strings.index_byte(text[at:], ']')
			return fmt.aprintf("%s, <data>%s", text[:at + len(before.page) + (use[0] == '[' ? 1 : 0)], end < 0 ? "" : text[at + end:])
		}
	}
	return text
}

// Each of the program's functions of this name, one for each instance of a generic one.
built_functions_named :: proc(built: Built_Program, name: string) -> []Built_Function {
	found := make([dynamic]Built_Function)
	for f in built.functions do if f.name == name do append(&found, f)
	return found[:]
}

// How many of a function's calls go to a symbol whose name starts with this, as `sl_alloc`, `lab_call_fn_vtable_` or `fn`, one of the program's own.
built_calls :: proc(code, symbol: string) -> int {
	count := 0
	for line in strings.split_lines(code, context.temp_allocator) {
		if !strings.has_prefix(line, "call") && !strings.has_prefix(line, "jmp") do continue
		_, _, target := strings.partition(line, "<")
		if strings.has_prefix(target, symbol) do count += 1
	}
	return count
}

// Only the calls a function makes, in order, as two that do the same work and keep their locals differently, as a debugger is given the
// parameters of a function written in the program and not those of one the prelude has, make the same calls.
built_calls_made :: proc(code: string) -> string {
	b := strings.builder_make()
	for line in strings.split_lines(code, context.temp_allocator) do if strings.has_prefix(line, "call") {
		strings.write_string(&b, line)
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b)
}

// Whether the program's own functions of one build are all in another, as many times, with the same code: what's made for the first is made
// the same way for the second, which can have more.
// A function's name isn't compared where `by_name` is false, as a method taken from an interface's default has the interface's name for it,
// and one in `except` isn't compared at all.
built_all_in :: proc(t: ^testing.T, fewer, more: Built_Program, what: string, by_name := true, except: []string = nil) {
	count := make(map[string]int, context.temp_allocator)
	key :: proc(f: Built_Function, by_name: bool) -> string {return by_name ? strings.concatenate({f.name, "\n", f.code}, context.temp_allocator) : f.code}
	for f in more.functions do count[key(f, by_name)] += 1
	for f in fewer.functions {
		skip := false
		for name in except do skip ||= f.name == name
		if skip do continue
		count[key(f, by_name)] -= 1
		testing.expectf(t, count[key(f, by_name)] >= 0, "%s: `%s` isn't made the same way:\n%s", what, f.name, f.code)
	}
}

// The bytes a symbol of the program's data has, as they are in its file, from where its ELF section headers say the section holding it is.
built_datum :: proc(built: Built_Program, name: string) -> (bytes: string, found: bool) {
	symbol, known := built.symbols[name]
	data := transmute([]u8)built.bytes
	if !known || len(data) < 64 do return
	word :: proc(data: []u8, at, size: int) -> u64 {
		value: u64
		for i in 0 ..< size do value |= u64(data[at + i]) << uint(8 * i)
		return value
	}
	headers, entry, count := int(word(data, 0x28, 8)), int(word(data, 0x3a, 2)), int(word(data, 0x3c, 2))
	for i in 0 ..< count {
		at := headers + i * entry
		if at + 64 > len(data) do break
		kind, address, offset, size := word(data, at + 4, 4), word(data, at + 0x10, 8), word(data, at + 0x18, 8), word(data, at + 0x20, 8)
		if kind == 8 || address == 0 || symbol.address < address || symbol.address + symbol.size > address + size do continue // 8: no bytes in the file
		from := int(offset + symbol.address - address)
		return built.bytes[from:from + int(symbol.size)], true
	}
	return
}

// How many of the symbols it defines start with this, as `sl_cycle` for the cycle collector's.
built_symbols_starting :: proc(built: Built_Program, prefix: string) -> int {
	count := 0
	for name in built.symbols do if strings.has_prefix(name, prefix) do count += 1
	return count
}

// Whether any of the code the compiler made calls or refers to this symbol, by name.
built_refers_to :: proc(built: Built_Program, symbol: string) -> bool {
	return strings.contains(built.made, fmt.tprintf("<%s>", symbol))
}

// Whether a function's code calls or refers to this symbol.
built_refers_to_in :: proc(code, symbol: string) -> bool {
	return strings.contains(code, fmt.tprintf("<%s>", symbol))
}

// Whether a function makes anything when it runs: an object, a list or room for one.
built_makes :: proc(code: string) -> bool {
	for line in strings.split_lines(code, context.temp_allocator) {
		if !strings.has_prefix(line, "call") do continue
		_, _, target := strings.partition(line, "<")
		for word in ([]string{"alloc", "make", "list_new", "push"}) do if strings.contains(target, word) do return true
	}
	return false
}

// Whether a function asks anything when it runs: a conditional jump, other than the one after an arithmetic instruction that overflowed.
built_branches :: proc(code: string) -> bool {
	for line in strings.split_lines(code, context.temp_allocator) do if strings.has_prefix(line, "j") && !strings.has_prefix(line, "jmp") && !strings.has_prefix(line, "jo ") do return true
	return false
}
