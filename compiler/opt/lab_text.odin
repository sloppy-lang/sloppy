package opt

import "core:fmt"
import "core:strings"

/*
A module's functions from the text that `show` makes of them, so the cases of `read` and `write` can say what a Lab_Fn is.

    lab_fn_f(i64, obj) i64
       0  arg 0: i64
       1  arg 1: obj
       2  const 1: i64
       3  add %0, %2 -> 6: i64
       4  call lab_release(%1) void
       5  return %3
       6: panic lab_panic("a.slop:3", "integer overflow in +") void
       7  unwind

An instruction's number is any that's used once. What it's called when it's shown again is its place. A parameter of a call is of the kind that the value it's
given has, unless the kind is said after it: `call f(%1 i64) void`.
*/
parse_lab :: proc(text: string, arena: ^Arena) -> (functions: []Lab_Fn, problem: Problem) {
	p := Lab_Parser{text = text, arena = arena, line = 1}
	made := make([dynamic]Lab_Fn)
	for {
		next_line(&p)
		if p.at == len(text) do return made[:], nil
		append(&made, parse_lab_function(&p) or_return)
	}
}

@(private = "file")
Lab_Parser :: struct {
	text:   string,
	arena:  ^Arena,
	at:     int,
	line:   int,
	// Of the function that's being read:
	places: map[i64]u16, // where the instruction with a number is
	going:  [dynamic]Going,
	code:   [dynamic]Lab_Inst,
}

@(private = "file")
Going :: struct {
	from: int,
	to:   i64,
	line: int,
}

@(private = "file")
wrong :: proc(p: ^Lab_Parser, parts: ..string) -> Problem {
	return fmt.aprintf("line %d: %s", p.line, strings.concatenate(parts))
}

// Within a line.
@(private = "file")
spaces :: proc(p: ^Lab_Parser) {
	for p.at < len(p.text) && (p.text[p.at] == ' ' || p.text[p.at] == '\t') do p.at += 1
	if strings.has_prefix(p.text[p.at:], "//") do for p.at < len(p.text) && p.text[p.at] != '\n' do p.at += 1
}

@(private = "file")
line_ends :: proc(p: ^Lab_Parser) -> bool {
	spaces(p)
	return p.at == len(p.text) || p.text[p.at] == '\n'
}

// To what the next line with something on it says.
@(private = "file")
next_line :: proc(p: ^Lab_Parser) {
	for ; line_ends(p) && p.at < len(p.text); p.at += 1 do p.line += 1
}

@(private = "file")
take :: proc(p: ^Lab_Parser, what: string) -> bool {
	spaces(p)
	if !strings.has_prefix(p.text[p.at:], what) do return false
	p.at += len(what)
	return true
}

@(private = "file")
need :: proc(p: ^Lab_Parser, what: string) -> Problem {
	return take(p, what) ? nil : wrong(p, "expected `", what, "`")
}

@(private = "file")
in_word :: proc(c: u8) -> bool {
	return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || c == '.' || c == '$'
}

@(private = "file")
word :: proc(p: ^Lab_Parser) -> (is: string, problem: Problem) {
	spaces(p)
	from := p.at
	for p.at < len(p.text) && in_word(p.text[p.at]) do p.at += 1
	if p.at == from do return "", wrong(p, "expected a word")
	return p.text[from:p.at], nil
}

// The kind that comes next, if one does.
@(private = "file")
maybe_kind :: proc(p: ^Lab_Parser) -> (kind: Lab_Kind, is: bool) {
	before := p.at
	if said, none := word(p); none == nil do for name, one in LAB_KIND_NAMES do if name == said do return one, true
	p.at = before
	return
}

@(private = "file")
parse_kind :: proc(p: ^Lab_Parser) -> (kind: Lab_Kind, problem: Problem) {
	is: bool
	if kind, is = maybe_kind(p); !is do return .Void, wrong(p, "expected a kind")
	return kind, nil
}

@(private = "file")
number :: proc(p: ^Lab_Parser) -> (n: i64, problem: Problem) {
	spaces(p)
	rest := p.text[p.at:]
	minus := strings.has_prefix(rest, "-")
	if minus do rest = rest[1:]
	base := u64(10)
	if strings.has_prefix(rest, "0x") {
		rest = rest[2:]
		base = 16
	}
	digits := 0
	made: u64
	for c in transmute([]u8)rest {
		digit := strings.index_byte("0123456789abcdef", c)
		if digit < 0 || u64(digit) >= base do break
		made = made * base + u64(digit)
		digits += 1
	}
	if digits == 0 do return 0, wrong(p, "expected a number")
	p.at += len(p.text) - p.at - len(rest) + digits
	return i64(minus ? -made : made), nil
}

@(private = "file")
plus :: proc(p: ^Lab_Parser) -> (n: i64, problem: Problem) {
	if take(p, "+") do return number(p)
	if take(p, "-") {
		n = number(p) or_return
		return -n, nil
	}
	return 0, nil
}

@(private = "file")
quoted :: proc(p: ^Lab_Parser) -> (text: cstring, problem: Problem) {
	need(p, `"`) or_return
	b := strings.builder_make()
	for ; p.at < len(p.text) && p.text[p.at] != '"' && p.text[p.at] != '\n'; p.at += 1 {
		if p.text[p.at] != '\\' {
			strings.write_byte(&b, p.text[p.at])
			continue
		}
		p.at += 1
		if p.at == len(p.text) do break
		if p.text[p.at] != 'x' {
			strings.write_byte(&b, p.text[p.at])
			continue
		}
		c := 0
		for digit in transmute([]u8)p.text[p.at + 1:min(p.at + 3, len(p.text))] do c = c * 16 + max(strings.index_byte("0123456789abcdef", digit), 0)
		strings.write_byte(&b, u8(c))
		p.at += 2
	}
	need(p, `"`) or_return
	return arena_text(p.arena, strings.to_string(b)), nil
}

@(private = "file")
value :: proc(p: ^Lab_Parser) -> (place: u16, problem: Problem) {
	need(p, "%") or_return
	is: bool
	if place, is = p.places[number(p) or_return]; !is do return 0, wrong(p, "a value that isn't above")
	return place, nil
}

@(private = "file")
two :: proc(p: ^Lab_Parser, ins: ^Lab_Inst) -> (problem: Problem) {
	ins.a = value(p) or_return
	need(p, ",") or_return
	ins.b = value(p) or_return
	return
}

// A call's arguments and what it gives.
@(private = "file")
arguments :: proc(p: ^Lab_Parser, ins: ^Lab_Inst, name: string) -> (problem: Problem) {
	sig := arena_new(p.arena, Lab_Sig)
	sig.name = arena_text(p.arena, name)
	args := make([dynamic]u16)
	need(p, "(") or_return
	for !take(p, ")") {
		if sig.count > 0 do need(p, ",") or_return
		if sig.count == LAB_MAX_PARAMS do return wrong(p, "too many arguments")
		spaces(p)
		param := &sig.params[sig.count]
		if strings.has_prefix(p.text[p.at:], `"`) {
			if sig.count > 1 do return wrong(p, "only the first two arguments can be texts")
			ins.text[sig.count] = quoted(p) or_return
			param^ = .Addr
			append(&args, 0)
		} else {
			given := value(p) or_return
			append(&args, given)
			param^ = p.code[given].kind
			if said, is := maybe_kind(p); is do param^ = said
		}
		sig.count += 1
	}
	if take(p, "variadic after") do ins.value = 1 + (number(p) or_return)
	sig.result = parse_kind(p) or_return
	ins.callee = sig
	to := arena_make(p.arena, u16, len(args))
	copy(to, args[:])
	ins.args = raw_data(to)
	return
}

@(private = "file", rodata)
UNWOUND := Lab_Sig{name = "lab_unwound", result = .Bool}

@(private = "file")
parse_lab_instruction :: proc(p: ^Lab_Parser) -> (problem: Problem) {
	called := number(p) or_return
	take(p, ":")
	// `div.4s` is an operation, how many bytes, and whether they have a sign. `to_int.8.4` has two numbers of them.
	said := word(p) or_return
	sign := false
	widths: [2]u16
	for count := 0; count < 2; count += 1 {
		dot := strings.last_index_byte(said, '.')
		if dot < 0 do break
		sign ||= strings.has_suffix(said, "s")
		widths[1], widths[0] = widths[0], 0
		for c in transmute([]u8)said[dot + 1:] {
			if c < '0' || c > '9' do break
			widths[0] = widths[0] * 10 + u16(c - '0')
		}
		said = said[:dot]
	}
	ins, is := operation_of(said, widths, sign)
	if !is do return wrong(p, "no operation is called `", said, "`")
	goes := false
	#partial switch ins.op {
	case .Arg: ins.a = u16(number(p) or_return)
	case .Const, .Room: ins.value = number(p) or_return
	case .Literal: ins.text[0] = arena_text(p.arena, word(p) or_return)
	case .Symbol:
		ins.text[0] = arena_text(p.arena, word(p) or_return)
		ins.value = take(p, "weak") ? 1 : take(p, "thread") ? 2 : 0
	case .Text: ins.text[0] = quoted(p) or_return
	case .Slot, .Load, .Some, .Payload, .Extend, .Convert: ins.a = value(p) or_return
	case .Return: if !line_ends(p) do ins.a = value(p) or_return
	case .Loop, .Defer_Push, .None, .Unwind, .Trap:
	case .When, .Unless:
		ins.a = value(p) or_return
		goes = true
	case .Jump: goes = true
	case .Guard:
		ins.callee = &UNWOUND
		goes = true
	case .Call, .Byte_At, .Panic:
		arguments(p, &ins, word(p) or_return) or_return
		goes = ins.op == .Byte_At
	case .Call_Ptr:
		ins.a = value(p) or_return
		arguments(p, &ins, "") or_return
	case .Add, .Sub, .Mul:
		two(p, &ins) or_return
		goes = true
	case .Read:
		ins.few[2] = u16(take(p, "atomic"))
		ins.a = value(p) or_return
		ins.value = plus(p) or_return
	case .Write:
		ins.a = value(p) or_return
		ins.value = plus(p) or_return
		need(p, ",") or_return
		ins.b = value(p) or_return
	case .Offset:
		ins.a = value(p) or_return
		need(p, "+") or_return
		ins.b = value(p) or_return
		need(p, "*") or_return
		ins.value = number(p) or_return
	case .At:
		ins.a = value(p) or_return
		ins.value = plus(p) or_return
	case .Cas:
		ins.a = value(p) or_return
		need(p, ",") or_return
		ins.few[1] = value(p) or_return
		need(p, "to") or_return
		ins.b = value(p) or_return
	case: two(p, &ins) or_return
	}
	if goes {
		need(p, "->") or_return
		append(&p.going, Going{len(p.code), number(p) or_return, p.line})
	}
	if take(p, ":") do ins.kind = parse_kind(p) or_return
	if !line_ends(p) do return wrong(p, "expected the end of the line")
	if called in p.places do return wrong(p, "two instructions with that number")
	p.places[called] = u16(len(p.code))
	append(&p.code, ins)
	return
}

// The operation with this name, and what its name and its widths say of it.
@(private = "file")
operation_of :: proc(said: string, widths: [2]u16, sign: bool) -> (ins: Lab_Inst, is: bool) {
	ins.few[0] = widths[0]
	for name, i in LAB_FLOAT_NAMES do if name == said {
		ins.op, ins.value = .Float, i64(i)
		return ins, true
	}
	for name, i in LAB_CONVERT_NAMES do if name == said {
		ins.op, ins.value = .Convert, i64(i)
		if i == 0 do ins.few[0], ins.few[1] = 0, widths[0]
		else do ins.few[1] = widths[1]
		return ins, true
	}
	if said == "swap_add" {
		ins.op, ins.value = .Swap, 1
		return ins, true
	}
	for name, op in LAB_OP_NAMES do if name == said do ins.op, is = op, true
	#partial switch ins.op {
	case .Add, .Sub, .Mul, .Div, .Rem, .Read: ins.few[1] = u16(sign)
	case .Extend: ins.value = i64(sign)
	}
	return
}

@(private = "file")
parse_lab_function :: proc(p: ^Lab_Parser) -> (f: Lab_Fn, problem: Problem) {
	f.sig.name = arena_text(p.arena, word(p) or_return)
	need(p, "(") or_return
	for !take(p, ")") {
		if f.sig.count > 0 do need(p, ",") or_return
		if f.sig.count == LAB_MAX_PARAMS do return f, wrong(p, "too many parameters")
		f.sig.params[f.sig.count] = parse_kind(p) or_return
		f.sig.count += 1
	}
	f.sig.result = parse_kind(p) or_return
	if !line_ends(p) do return f, wrong(p, "expected the end of the line")
	clear(&p.places)
	clear(&p.going)
	clear(&p.code)
	for {
		next_line(p)
		if p.at == len(p.text) || p.text[p.at] < '0' || p.text[p.at] > '9' do break
		parse_lab_instruction(p) or_return
	}
	for going in p.going {
		to, is := p.places[going.to]
		if !is do return f, fmt.aprintf("line %d: it goes to an instruction that isn't there", going.line)
		p.code[going.from].target = to
	}
	if len(p.code) == 0 do return f, wrong(p, "a function without instructions")
	f.code = arena_make(p.arena, Lab_Inst, len(p.code))
	copy(f.code, p.code[:])
	return f, nil
}
