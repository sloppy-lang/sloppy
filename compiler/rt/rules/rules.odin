// What a program runs with that answers questions while another is compiled: the checks of literals, and the functions that make a package from a file. Its
// `main`, which the compiler writes, calls these, and has the checked functions and the arguments they take.
package rules

import "../abi"
import "../core"
import "../libc"

// For a program that makes a package, and that prints and reads as any program does. It comes before the program's first value, so none of it runs without
// limits, and gives 0 where there can't be any.
@(export)
sl_ir_limited_start :: proc "c" () -> i64 {
	tell_reads()
	why := limit()
	if why == nil do return 1
	libc.fprintf(libc.stderr, "sloppy: --limited can't keep this program from the network and from changing files. %s\n", why)
	return 0
}

// The same for a program that's asked questions, a line for each. They and the answers get descriptors of their own, apart from what the program prints or
// tries to read.
@(export)
sl_ir_rules_start :: proc "c" () -> i64 {
	tell_reads()
	if limit() != nil {
		libc.fputs("\x1e!\n", libc.stdout)
		libc.fflush(libc.stdout)
		return 0
	}
	when ODIN_OS == .WASI {
		// A page has no descriptors to copy. The questions are all of standard input, and an answer is told from what the program prints by the mark it starts
		// with, as the page reads it (site/src/compiler.ts).
		questions, answers = libc.stdin, libc.stdout
	} else {
		questions, answers = libc.fdopen(libc.dup(0), "r"), libc.fdopen(libc.dup(1), "w")
		nothing := libc.open("/dev/null", {})
		if questions == nil || answers == nil || nothing < 0 || libc.dup2(2, 1) < 0 || libc.dup2(nothing, 0) < 0 do return 0
		libc.close(nothing)
	}
	return 1
}

@(private)
questions, answers: ^libc.FILE
@(private)
line: cstring
@(private)
line_room: uint
@(private)
parts: []string // has room for the longest question so far
@(private)
count: int // of the question's parts

// Reads the next question, and gives the number of the function it's for, which is its first part, or -1 when there are no more. A tab is between two parts. In
// a part, a tab, a line break, a carriage return and a backslash are written with a backslash in front, and anything else is as it was, a 0 too.
@(export)
sl_ir_rules_next :: proc "c" () -> i64 {
	length := libc.getline(&line, &line_room, questions)
	if length <= 0 do return -1
	rest := ([^]u8)(line)[:length + 1]
	if rest[length - 1] == '\n' do rest = rest[:length]
	rest[len(rest) - 1] = '\t' // so each part ends with one
	count = 0
	for char in rest do count += int(char == '\t')
	if count > len(parts) {
		more := ([^]string)(libc.realloc(raw_data(parts), uint(count * size_of(parts[0]))))
		if more == nil do return -1
		parts = more[:count]
	}
	for &part in parts[:count] {
		length, next := unescape(rest)
		part = string(rest[:length])
		rest = rest[next:]
	}
	return libc.strtoll(cstring(raw_data(parts[0])), nil, 10)
}

// Writes a part back as it was before it was escaped, with a 0 after it for who reads it as a number, and gives its length and where the next one starts.
@(private)
unescape :: proc "contextless" (text: []u8) -> (to, next: int) {
	for ; text[next] != '\t'; next += 1 {
		char := text[next]
		if char == '\\' && text[next + 1] != '\t' {
			next += 1
			char = text[next]
			switch char {
			case 'n': char = '\n'
			case 'r': char = '\r'
			case 't': char = '\t'
			}
		}
		text[to] = char
		to += 1
	}
	text[to] = 0
	return to, next + 1
}

@(export)
sl_ir_rules_count :: proc "c" () -> i64 {return i64(count)}

// One of the question's parts, as a string of the program's own.
@(export)
sl_ir_rules_part :: proc "c" (i: i64) -> ^abi.String {
	return core.sl_string_copy_valid(raw_data(parts[i]), i64(len(parts[i])))
}

@(export)
sl_ir_rules_answer :: proc "c" (said: ^abi.String) {
	libc.fflush(libc.stdout)
	libc.fputc(0x1e, answers)
	libc.fwrite(said.bytes, 1, uint(said.len), answers)
	libc.fputc('\n', answers)
	libc.fflush(answers)
}
