/*
A function as text, for a test and to look at, and back.

    // How many of a list's items there are, as a comment goes on to the end of its line.
    fn lab_fn_count(obj, i64) i64 effects(reads) {
        v1 = room 16
    b0:
        v2 = load8 p0 + 16
        jump b1(0, v2)
    b1(v3, v4: address) head:
        v5 = lt v3, p1
        branch v5, b2, b3
    b2:
        v6 = add v3, 1
        v7: address = load8 v4 + 8
        jump b1(v6, v7)
    b3 cold:
        call lab_panic(addr "list.slop:3", obj &lab_table) void
        return v3
    }

Each statement has a line of its own, which only parentheses let go on to the next. A function's blocks are in the order it has them in, and the first is
where it starts.

**A function** says its signature with Lab_Kind's names in lower case (`void`, `bool`, `i64`, `str`, `obj`, `optional`, `addr`, `f64`, `stack`, `pair_f64`,
`f64_i64`, `f64_f64`, `sret`), then what's so of it: `unkept` where Function.kept is false, `taken`, and in `effects()` what a call of it may do, of `reads`,
`writes`, `unwinds`, `stays`, `fresh`, `counts` and `runtime`. One that doesn't say may do ANYTHING.

**A value** is `v` and a number, each of which is any that's used once. What an instruction makes is a `word`, or what its operation always makes. Where it's
another kind that's said after the number, as in `v7: address`. A name is only needed for a value that's used.

**A floating value** is written where it's used, each time, and it's the same one each time:

    p0                              Param 0
    5, -1, 0xff                     Const, a word
    true, false, null               Const, the two Bools and the address 0
    *lab_str_1                      Literal, the word at that symbol
    &sl_drop                        Symbol, its address. `&weak sl_drop` can be null, and `&thread sl_task` is this thread's
    "text"                          Text, with \n, \t, \", \\ and \x00 as C has them

A Room is a place of its own, so it has a number, and a line before the first block.

**An instruction** has its operation's name from OP_INFOS with its width right after it, if it has one, then its flags, then what it takes:

    add v1, 5                       and the others that take two words, `extend4 signed v1`, `div4 v1, v2`, `add_over8 signed v1, v2`
    load8 v1 + 16                   an address and what's added to it. `load4 signed v1`, `load8 atomic v1 - 8`
    store4 v1 + 8, v2               and what goes there. `swap8 v1, v2` and `swap_add8 v1, v2`
    cas8 v1, v2 if v3               v2 goes there if v3 was there
    to_int8 v1 as 4                 and `to_float8 v1 as 4`: what it's made into
    call name(i64 v1, obj p0) i64   the callee's signature with each argument after its kind, and what it gives. An `addr` has its text, as in
                                    `addr "a.slop:3"`. A variadic call has `...` among them, where the callee's is. `effects()` may follow, as
                                    for a function. A symbol with a name like no other is in quotes
    call_ptr v1(i64 v2) void        the same, of an address
    second v1                       the second word of the call right before it
    jump b1(v1, 0)                  the block and what its parameters get. Without any there are no parentheses
    branch v1, b1, b2(v2)           to the first if v1 is true
    return v1, return, trap

**A block** has its parameters after its name, then `head` if it's a loop's, `cold` if it is, and a colon.

Which of the program's functions a call goes to isn't here, as its name says that. The numbers are given as the text is written, so two functions that are
the same have the same text, whatever their instructions are called.
*/
package opt

import "core:fmt"
import "core:strings"

// As text, for a test and to look at, and back. The text of what `parse` makes is what it was given, but for spaces, comments and the numbers.
text_of :: proc(f: ^Function) -> string {
	p := printer_of(f)
	put_function(&p)
	return strings.to_string(p.out)
}

// One instruction of it, and what a value and a block are called there: for a message.
inst_text :: proc(f: ^Function, id: Id) -> string {
	p := printer_of(f)
	op := is_inst(f, id) ? get(f, id).op : .Nothing
	if op == .Phi || (is_written_where_used(op) && get(f, id).block == NOWHERE) do put_value(&p, id)
	else do put_instruction(&p, id)
	return strings.to_string(p.out)
}

value_name :: proc(f: ^Function, id: Id) -> string {
	p := printer_of(f)
	put_value(&p, id)
	return strings.to_string(p.out)
}

block_name :: proc(f: ^Function, b: Block_Id) -> string {
	p := printer_of(f)
	put_block_name(&p, b)
	return strings.to_string(p.out)
}

// Reads any number of functions. They're in the arena, and the list of them in `context.allocator`. What's wrong with the text is in the problem, with its
// line.
parse :: proc(text: string, arena: ^Arena) -> (functions: []^Function, problem: Problem) {
	p := Parser{arena = arena, lexer = {from = text, line = 1}}
	next(&p) or_return
	made := make([dynamic]^Function)
	for {
		skip_lines(&p) or_return
		if p.at.what == .End do return made[:], nil
		append(&made, parse_function(&p) or_return)
	}
}

// Whether there is such an instruction, block or operation. Only what `check` has passed is sure to name none that isn't there.
is_inst :: #force_inline proc(f: ^Function, id: Id) -> bool {
	return int(id) < len(f.insts.items)
}

is_block :: #force_inline proc(f: ^Function, b: Block_Id) -> bool {
	return int(b) < len(f.blocks.items)
}

is_op :: #force_inline proc(op: Op) -> bool {
	return int(op) < len(Op)
}

@(private = "file", rodata)
KINDS := [Kind]string{.None = "none", .Bool = "bool", .Word = "word", .Address = "address"}

@(private = "file", rodata)
FLAGS := [Flag]string{.Signed = "signed", .Atomic = "atomic", .Weak = "weak", .Thread = "thread"}

@(private = "file", rodata)
EFFECTS := [Effect]string {
	.Reads_Memory  = "reads",
	.Writes_Memory = "writes",
	.Unwinds       = "unwinds",
	.Stays         = "stays",
	.Fresh         = "fresh",
	.Counts        = "counts",
	.Runtime       = "runtime",
}

// The kind of what an instruction makes that the text says nothing of.
@(private = "file")
usual_kind :: proc(f: ^Function, inst: ^Inst) -> Kind {
	#partial switch inst.op {
	case .Nothing, .Store, .Jump, .Branch, .Return, .Return_Two, .Trap: return .None
	case .Add_Over, .Sub_Over, .Mul_Over, .Unwound: return .Bool
	case .Literal, .Symbol, .Text, .Room: return .Address
	case .Call, .Call_Ptr:
		there := int(inst.c) < len(f.calls.items) && get_call(f, inst).sig != nil
		return there ? kind_of(get_call(f, inst).sig.result) : .None
	}
	return has(inst.op, {.Compares}) ? .Bool : .Word
}

// Whether it's a floating one that's written where it's used.
@(private = "file")
is_written_where_used :: proc(op: Op) -> bool {
	return is_op(op) && has(op, {.Floating}) && op != .Room
}

@(private = "file")
is_letter :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || c == '$'
}

@(private = "file")
is_digit :: proc(c: u8) -> bool {
	return c >= '0' && c <= '9'
}

// Writes a function whatever is wrong with it, as `check` says what is with this: what isn't there is written with a `?`, which can't be read back.
@(private = "file")
Printer :: struct {
	f:      ^Function,
	out:    strings.Builder,
	values: []u32, // what each is called, or 0
	blocks: []u32, // 1 + what each is called, or 0
	named:  u32, // how many values are called something
	rooms:  [dynamic]Id,
}

@(private = "file")
printer_of :: proc(f: ^Function) -> Printer {
	p := Printer{f = f, values = make([]u32, len(f.insts.items)), blocks = make([]u32, len(f.blocks.items))}
	p.out, p.rooms = strings.builder_make(), make([dynamic]Id)
	for b, i in f.order.items {
		if !is_block(f, b) do continue
		if p.blocks[b] == 0 do p.blocks[b] = u32(i) + 1
		for id in get_block(f, b).code.items do if is_inst(f, id) do name_rooms(&p, b, get(f, id))
	}
	for b in f.order.items {
		if !is_block(f, b) do continue
		for id in get_block(f, b).params.items do name_value(&p, id)
		for id in get_block(f, b).code.items do if is_inst(f, id) && get(f, id).kind != .None do name_value(&p, id)
	}
	return p
}

@(private = "file")
name_value :: proc(p: ^Printer, id: Id) {
	if !is_inst(p.f, id) || p.values[id] != 0 do return
	p.named += 1
	p.values[id] = p.named
}

// The rooms that an instruction takes, as each has a line before the first block.
@(private = "file")
name_rooms :: proc(p: ^Printer, b: Block_Id, inst: ^Inst) {
	look :: proc(p: ^Printer, taken: Id) {
		id := shown(p.f, taken)
		if !is_inst(p.f, id) || get(p.f, id).op != .Room || p.values[id] != 0 do return
		name_value(p, id)
		append(&p.rooms, id)
	}
	if !is_op(inst.op) do return
	count := OP_INFOS[inst.op].takes
	if count > 0 do look(p, inst.a)
	if count > 1 do look(p, inst.b)
	if count > 2 do look(p, inst.c)
	if call := call_of(p.f, inst); call != nil && call.args != nil do for id in call.args[:call.sig.count] do look(p, id)
	edges := inst.op == .Branch ? 2 : inst.op == .Jump ? 1 : 0
	for edge in get_block(p.f, b).out[:edges] do for id in edge.args do look(p, id)
}

// One in no block that another took the place of has no line to say so, and what's shown is the other.
@(private = "file")
shown :: proc(f: ^Function, id: Id) -> Id {
	is := id
	for steps := 0; steps < 100 && is_inst(f, is) && get(f, is).op == .Copy && get(f, is).block == NOWHERE; steps += 1 do is = get(f, is).a
	return is
}

@(private = "file")
call_of :: proc(f: ^Function, inst: ^Inst) -> ^Call {
	if (inst.op != .Call && inst.op != .Call_Ptr) || int(inst.c) >= len(f.calls.items) do return nil
	call := get_call(f, inst)
	return call.sig != nil && call.sig.count <= LAB_MAX_PARAMS ? call : nil
}

@(private = "file")
put :: proc(p: ^Printer, text: string) {
	strings.write_string(&p.out, text)
}

@(private = "file")
putf :: proc(p: ^Printer, format: string, args: ..any) {
	fmt.sbprintf(&p.out, format, ..args)
}

// Small numbers as they are, and what's more likely a mask or a float's bits in hexadecimal.
@(private = "file")
put_number :: proc(p: ^Printer, n: i64) {
	if n > -(1 << 32) && n < 1 << 32 do putf(p, "%d", n)
	else do putf(p, "0x%x", u64(n))
}

@(private = "file")
put_quoted :: proc(p: ^Printer, text: cstring) {
	put(p, `"`)
	for c in transmute([]u8)string(text) {
		switch c {
		case '"': put(p, `\"`)
		case '\\': put(p, `\\`)
		case '\n': put(p, `\n`)
		case '\t': put(p, `\t`)
		case:
			if c < 0x20 || c == 0x7f do putf(p, `\x%02x`, c)
			else do strings.write_byte(&p.out, c)
		}
	}
	put(p, `"`)
}

@(private = "file")
put_symbol :: proc(p: ^Printer, name: cstring) {
	text := string(name)
	plain := text != "" && is_letter(text[0])
	for c in transmute([]u8)text do plain &&= is_letter(c) || is_digit(c) || c == '.'
	if plain do put(p, text)
	else do put_quoted(p, name)
}

@(private = "file")
put_value :: proc(p: ^Printer, taken: Id) {
	id := shown(p.f, taken)
	if id == NONE do put(p, "none")
	else if is_inst(p.f, id) && p.values[id] != 0 do putf(p, "v%d", p.values[id])
	else if is_inst(p.f, id) && is_written_where_used(get(p.f, id).op) do put_floating(p, get(p.f, id))
	else do putf(p, "?%d", id)
}

@(private = "file")
put_floating :: proc(p: ^Printer, inst: ^Inst) {
	name := int(inst.c) < len(p.f.names.items) ? p.f.names.items[inst.c] : nil
	#partial switch inst.op {
	case .Param: putf(p, "p%d", inst.imm)
	case .Const:
		if inst.kind == .Bool && u64(inst.imm) < 2 {
			put(p, inst.imm != 0 ? "true" : "false")
		} else if inst.kind == .Address && inst.imm == 0 {
			put(p, "null")
		} else {
			if inst.kind != .Word do putf(p, "%s:", kind_name(inst.kind))
			put_number(p, inst.imm)
		}
	case .Literal:
		put(p, "*")
		put_symbol(p, name)
	case .Symbol:
		put(p, "&")
		for flag in Flag do if flag in inst.flags do putf(p, "%s ", FLAGS[flag])
		put_symbol(p, name)
	case: put_quoted(p, name)
	}
}

@(private = "file")
kind_name :: proc(kind: Kind) -> string {
	return int(kind) < len(Kind) ? KINDS[kind] : "?"
}

@(private = "file")
put_block_name :: proc(p: ^Printer, b: Block_Id) {
	if is_block(p.f, b) && p.blocks[b] != 0 do putf(p, "b%d", p.blocks[b] - 1)
	else if b == NOWHERE do put(p, "b?")
	else do putf(p, "b?%d", b)
}

@(private = "file")
put_edge :: proc(p: ^Printer, edge: Edge) {
	put_block_name(p, edge.to)
	for id, i in edge.args {
		put(p, i == 0 ? "(" : ", ")
		put_value(p, id)
	}
	if len(edge.args) > 0 do put(p, ")")
}

@(private = "file")
put_effects :: proc(p: ^Printer, effects: Effects) {
	if effects == ANYTHING do return
	put(p, " effects(")
	between := ""
	for effect in Effect do if effect in effects {
		putf(p, "%s%s", between, EFFECTS[effect])
		between = ", "
	}
	put(p, ")")
}

@(private = "file")
put_call :: proc(p: ^Printer, inst: ^Inst) {
	call := call_of(p.f, inst)
	if call == nil {
		put(p, " ?")
		return
	}
	put(p, " ")
	if inst.op == .Call_Ptr do put_value(p, inst.a)
	else do put_symbol(p, call.sig.name)
	put(p, "(")
	between := ""
	for i in 0 ..= int(call.sig.count) {
		if int(call.variadic) == i + 1 {
			putf(p, "%s...", between)
			between = ", "
		}
		if i == int(call.sig.count) do break
		kind := call.sig.params[i]
		putf(p, "%s%s ", between, lab_kind_name(kind))
		between = ", "
		if kind != .Addr && call.args != nil do put_value(p, call.args[i])
		else if kind == .Addr && i < 2 && call.text[i] != nil do put_quoted(p, call.text[i])
		else do put(p, "?")
	}
	putf(p, ") %s", lab_kind_name(call.sig.result))
	put_effects(p, call.effects)
}

@(private = "file")
put_instruction :: proc(p: ^Printer, id: Id) {
	if !is_inst(p.f, id) {
		putf(p, "?%d", id)
		return
	}
	inst := get(p.f, id)
	if !is_op(inst.op) {
		put(p, "?")
		return
	}
	if inst.kind != .None {
		if p.values[id] != 0 do putf(p, "v%d", p.values[id])
		else do putf(p, "?%d", id)
		if inst.kind != usual_kind(p.f, inst) do putf(p, ": %s", kind_name(inst.kind))
		put(p, " = ")
	}
	put(p, OP_INFOS[inst.op].name)
	if inst.width != 0 do putf(p, "%d", inst.width)
	if !has(inst.op, {.Floating}) do for flag in Flag do if flag in inst.flags do putf(p, " %s", FLAGS[flag])
	#partial switch inst.op {
	case .Room:
		put(p, " ")
		put_number(p, inst.imm)
	case .Param, .Const, .Literal, .Symbol, .Text: // which belong in no block
		put(p, " ")
		put_floating(p, inst)
	case .Load, .Store, .Swap, .Swap_Add, .Cas:
		put(p, " ")
		put_value(p, inst.a)
		if inst.imm != 0 {
			put(p, inst.imm < 0 ? " - " : " + ")
			if inst.imm != min(i64) do put_number(p, abs(inst.imm))
			else do put(p, "0x8000000000000000")
		}
		if inst.op != .Load {
			put(p, ", ")
			put_value(p, inst.b)
		}
		if inst.op == .Cas {
			put(p, " if ")
			put_value(p, inst.c)
		}
	case .To_Int, .To_Float:
		put(p, " ")
		put_value(p, inst.a)
		put(p, " as ")
		put_number(p, inst.imm)
	case .Call, .Call_Ptr: put_call(p, inst)
	case .Jump, .Branch:
		put(p, " ")
		if inst.op == .Branch {
			put_value(p, inst.a)
			put(p, ", ")
		}
		if !is_block(p.f, inst.block) {
			put(p, "?")
			return
		}
		edges := get_block(p.f, inst.block).out
		put_edge(p, edges[0])
		if inst.op == .Branch {
			put(p, ", ")
			put_edge(p, edges[1])
		}
	case:
		taken := [3]Id{inst.a, inst.b, inst.c}
		count := 3
		for count > 0 && taken[count - 1] == NONE do count -= 1 // one too many is wrong, and shown
		if inst.op != .Return do count = max(count, int(OP_INFOS[inst.op].takes))
		for value, i in taken[:count] {
			put(p, i == 0 ? " " : ", ")
			put_value(p, value)
		}
		if inst.imm != 0 {
			put(p, " imm ")
			put_number(p, inst.imm)
		}
	}
}

@(private = "file")
put_function :: proc(p: ^Printer) {
	f := p.f
	put(p, "fn ")
	put_symbol(p, f.sig.name)
	put(p, "(")
	for i in 0 ..< min(int(f.sig.count), LAB_MAX_PARAMS) do putf(p, "%s%s", i == 0 ? "" : ", ", lab_kind_name(f.sig.params[i]))
	putf(p, ") %s", lab_kind_name(f.sig.result))
	if !f.kept do put(p, " unkept")
	if f.taken do put(p, " taken")
	put_effects(p, f.effects)
	put(p, " {\n")
	for id in p.rooms do put_line(p, id)
	for b in f.order.items {
		put_block_name(p, b)
		if !is_block(f, b) {
			put(p, ":\n")
			continue
		}
		block := get_block(f, b)
		for id, i in block.params.items {
			put(p, i == 0 ? "(" : ", ")
			put_parameter(p, id)
		}
		if len(block.params.items) > 0 do put(p, ")")
		if block.head do put(p, " head")
		if block.cold do put(p, " cold")
		put(p, ":\n")
		for id in block.code.items do put_line(p, id)
	}
	put(p, "}\n")
}

@(private = "file")
put_line :: proc(p: ^Printer, id: Id) {
	put(p, "    ")
	put_instruction(p, id)
	put(p, "\n")
}

@(private = "file")
put_parameter :: proc(p: ^Printer, id: Id) {
	put_value(p, id)
	if !is_inst(p.f, id) do return
	inst := get(p.f, id)
	if inst.op == .Copy { // `tidy` hasn't been here
		put(p, " = copy ")
		put_value(p, inst.a)
	} else if inst.op != .Phi {
		put(p, "?")
	} else if inst.kind != .Word {
		putf(p, ": %s", kind_name(inst.kind))
	}
}

@(private = "file")
Token :: struct {
	what:   enum u8 {End, Line, Word, Number, Text, Mark},
	mark:   u8, // of a Mark, what it is. `...` is a dot
	line:   int,
	number: u64,
	text:   string, // a Word as it's written, and what a Text says
}

@(private = "file")
Lexer :: struct {
	from: string,
	at:   int,
	line: int,
	open: int, // parentheses, in which a line's end is nothing
}

@(private = "file")
wrong_at :: proc(line: int, parts: ..string) -> Problem {
	return fmt.aprintf("line %d: %s", line, strings.concatenate(parts))
}

@(private = "file")
peek :: proc(l: ^Lexer, ahead := 0) -> u8 {
	return l.at + ahead < len(l.from) ? l.from[l.at + ahead] : 0
}

@(private = "file")
next_token :: proc(l: ^Lexer) -> (token: Token, problem: Problem) {
	token.line = l.line
	ended := false
	for ; l.at < len(l.from); l.at += 1 {
		c := peek(l)
		if c == '\n' {
			l.line += 1
			ended = true
		} else if c == '/' && peek(l, 1) == '/' {
			for l.at + 1 < len(l.from) && peek(l, 1) != '\n' do l.at += 1
		} else if c != ' ' && c != '\t' && c != '\r' {
			break
		}
	}
	if ended && l.open == 0 {
		token.what = .Line // and the line is the one that ended
		return
	}
	token.line = l.line
	if l.at >= len(l.from) do return
	c, start := peek(l), l.at
	switch {
	case is_letter(c):
		for is_letter(peek(l)) || is_digit(peek(l)) || (peek(l) == '.' && peek(l, 1) != '.') do l.at += 1
		token.what, token.text = .Word, l.from[start:l.at]
	case is_digit(c):
		token.what = .Number
		token.number = read_number(l) or_return
	case c == '"':
		token.what = .Text
		token.text = read_quoted(l) or_return
	case:
		token.what, token.mark = .Mark, c
		if c == '.' {
			if peek(l, 1) != '.' || peek(l, 2) != '.' do return token, wrong_at(l.line, "a lone `.`")
			l.at += 2
		} else if strings.index_byte("(){},:=+-&*", c) < 0 {
			return token, wrong_at(l.line, "nothing starts with `", l.from[start:start + 1], "`")
		}
		if c == '(' do l.open += 1
		if c == ')' && l.open > 0 do l.open -= 1
		l.at += 1
	}
	return
}

// What a digit of a number in hexadecimal is, or -1.
@(private = "file")
hex :: proc(c: u8) -> int {
	switch c {
	case '0' ..= '9': return int(c - '0')
	case 'a' ..= 'f': return int(c - 'a') + 10
	case 'A' ..= 'F': return int(c - 'A') + 10
	}
	return -1
}

@(private = "file")
read_number :: proc(l: ^Lexer) -> (number: u64, problem: Problem) {
	base := 10
	if peek(l) == '0' && (peek(l, 1) == 'x' || peek(l, 1) == 'X') {
		base = 16
		l.at += 2
	}
	start := l.at
	for d := hex(peek(l)); d >= 0 && d < base; d = hex(peek(l)) {
		if number > (max(u64) - u64(d)) / u64(base) do return 0, wrong_at(l.line, "a number of more than 64 bits")
		number = number * u64(base) + u64(d)
		l.at += 1
	}
	if l.at == start || is_letter(peek(l)) do return 0, wrong_at(l.line, "a number that isn't one")
	return
}

@(private = "file")
read_quoted :: proc(l: ^Lexer) -> (text: string, problem: Problem) {
	out := strings.builder_make()
	for l.at += 1; peek(l) != '"'; l.at += 1 {
		c := peek(l)
		if l.at >= len(l.from) || c == '\n' do return "", wrong_at(l.line, "text without an end")
		if c == '\\' {
			l.at += 1
			c = peek(l)
			switch c {
			case '"', '\\':
			case 'n': c = '\n'
			case 't': c = '\t'
			case 'x':
				high := hex(peek(l, 1))
				low := high < 0 ? -1 : hex(peek(l, 2))
				if low < 0 || high | low == 0 do return "", wrong_at(l.line, "`\\x` takes two digits, which aren't both 0")
				c = u8(high << 4 | low)
				l.at += 2
			case: return "", wrong_at(l.line, "there's no `\\", l.from[l.at:min(l.at + 1, len(l.from))], "`")
			}
		}
		strings.write_byte(&out, c)
	}
	l.at += 1
	return strings.to_string(out), nil
}

// A value by its number in the text, which can come to it before what makes it.
@(private = "file")
Named :: struct {
	number: u32,
	line:   int, // where it first is
	id:     Id,
	made:   bool,
}

@(private = "file")
Way :: struct {
	from: Block_Id,
	edge: int,
	line: int,
}

@(private = "file")
Parser :: struct {
	arena:  ^Arena,
	lexer:  Lexer,
	at:     Token,
	// Of the function that's being read:
	f:      ^Function,
	named:  [dynamic]Named, // in the order they come in
	values: map[u32]int, // where in there each number is
	blocks: map[u32]Block_Id,
	ways:   [dynamic]Way, // whose Edge.to is still what the text calls it
}

@(private = "file")
next :: proc(p: ^Parser) -> (problem: Problem) {
	p.at = next_token(&p.lexer) or_return
	return
}

@(private = "file")
wrong :: proc(p: ^Parser, parts: ..string) -> Problem {
	return wrong_at(p.at.line, ..parts)
}

// That it should have been something else than what it is.
@(private = "file")
expected :: proc(p: ^Parser, what: string) -> Problem {
	return wrong(p, "expected ", what, ", not ", found(p))
}

@(private = "file")
found :: proc(p: ^Parser) -> string {
	switch p.at.what {
	case .End: return "the end"
	case .Line: return "the end of the line"
	case .Word: return fmt.aprintf("`%s`", p.at.text)
	case .Number: return "a number"
	case .Text: return "a text"
	case .Mark:
	}
	return p.at.mark == '.' ? "`...`" : fmt.aprintf("`%c`", p.at.mark)
}

@(private = "file")
is_mark :: proc(p: ^Parser, mark: u8) -> bool {
	return p.at.what == .Mark && p.at.mark == mark
}

@(private = "file")
is_word :: proc(p: ^Parser, word: string) -> bool {
	return p.at.what == .Word && p.at.text == word
}

@(private = "file")
take :: proc(p: ^Parser, mark: u8) -> (taken: bool, problem: Problem) {
	if !is_mark(p, mark) do return
	return true, next(p)
}

@(private = "file")
take_word :: proc(p: ^Parser, word: string) -> (taken: bool, problem: Problem) {
	if !is_word(p, word) do return
	return true, next(p)
}

@(private = "file")
expect :: proc(p: ^Parser, mark: u8) -> Problem {
	if !is_mark(p, mark) do return expected(p, fmt.aprintf("`%c`", mark))
	return next(p)
}

@(private = "file")
line_end :: proc(p: ^Parser) -> Problem {
	if p.at.what == .End do return nil
	if p.at.what != .Line do return expected(p, "the end of the line")
	return next(p)
}

@(private = "file")
skip_lines :: proc(p: ^Parser) -> Problem {
	for p.at.what == .Line do next(p) or_return
	return nil
}

// A `v`, `b` or `p` and its number.
@(private = "file")
numbered :: proc(p: ^Parser, kind: u8) -> (n: u32, is: bool) {
	text := p.at.text
	if p.at.what != .Word || len(text) < 2 || len(text) > 9 || text[0] != kind do return
	for c in transmute([]u8)text[1:] {
		if !is_digit(c) do return 0, false
		n = n * 10 + u32(c - '0')
	}
	return n, true
}

@(private = "file")
parse_number :: proc(p: ^Parser, minus := false) -> (n: i64, problem: Problem) {
	if p.at.what != .Number do return 0, expected(p, "a number")
	n = i64(minus ? -p.at.number : p.at.number)
	if minus && n > 0 do return 0, wrong(p, "a number of more than 64 bits")
	return n, next(p)
}

@(private = "file")
parse_symbol :: proc(p: ^Parser, what: string) -> (name: cstring, problem: Problem) {
	if p.at.what != .Word && p.at.what != .Text do return nil, expected(p, strings.concatenate({"the name of a ", what}))
	name = arena_text(p.arena, p.at.text)
	return name, next(p)
}

@(private = "file")
parse_lab_kind :: proc(p: ^Parser) -> (kind: Lab_Kind, problem: Problem) {
	for name, is in LAB_KIND_NAMES do if is_word(p, name) do return is, next(p)
	return .Void, expected(p, "a kind of a signature's, as `i64`")
}

@(private = "file")
parse_kind :: proc(p: ^Parser) -> (kind: Kind, problem: Problem) {
	for name, is in KINDS do if is != .None && is_word(p, name) do return is, next(p)
	return .None, expected(p, "`word`, `address` or `bool`")
}

@(private = "file")
parse_effects :: proc(p: ^Parser) -> (effects: Effects, problem: Problem) {
	if !(take_word(p, "effects") or_return) do return ANYTHING, nil
	expect(p, '(') or_return
	for !is_mark(p, ')') {
		effects += {parse_effect(p) or_return}
		if !(take(p, ',') or_return) do break
	}
	return effects, expect(p, ')')
}

@(private = "file")
parse_effect :: proc(p: ^Parser) -> (effect: Effect, problem: Problem) {
	for name, is in EFFECTS do if is_word(p, name) do return is, next(p)
	return {}, expected(p, "something a call can do, as `reads`")
}

// The value with this number, which may still have to be made.
@(private = "file")
value_called :: proc(p: ^Parser, n: u32) -> ^Named {
	at, known := p.values[n]
	if !known {
		at = len(p.named)
		p.values[n] = at
		append(&p.named, Named{number = n, line = p.at.line, id = make_inst(p.f, {block = NOWHERE})})
	}
	return &p.named[at]
}

// The same, where it's made.
@(private = "file")
value_made :: proc(p: ^Parser, n: u32) -> (id: Id, problem: Problem) {
	value := value_called(p, n)
	if value.made do return NONE, wrong(p, fmt.aprintf("v%d is made twice", n))
	value.made = true
	return value.id, nil
}

@(private = "file")
value_starts :: proc(p: ^Parser) -> bool {
	#partial switch p.at.what {
	case .Number, .Text: return true
	case .Mark: return p.at.mark == '-' || p.at.mark == '*' || p.at.mark == '&'
	case .Word:
		switch p.at.text {
		case "true", "false", "null", "none", "bool", "address": return true
		}
		_, value := numbered(p, 'v')
		_, param := numbered(p, 'p')
		return value || param
	}
	return false
}

@(private = "file")
parse_value :: proc(p: ^Parser) -> (id: Id, problem: Problem) {
	if n, is := numbered(p, 'v'); is {
		id = value_called(p, n).id
		return id, next(p)
	}
	if n, is := numbered(p, 'p'); is {
		next(p) or_return
		return floating(p.f, {op = .Param, kind = n < u32(p.f.sig.count) ? kind_of(p.f.sig.params[n]) : .Word, imm = i64(n)}), nil
	}
	#partial switch p.at.what {
	case .Number: return constant(p.f, parse_number(p) or_return), nil
	case .Text: return floating(p.f, {op = .Text, kind = .Address}, parse_symbol(p, "text") or_return), nil
	}
	if take(p, '-') or_return do return constant(p.f, parse_number(p, minus = true) or_return), nil
	if take_word(p, "true") or_return do return constant(p.f, 1, .Bool), nil
	if take_word(p, "false") or_return do return constant(p.f, 0, .Bool), nil
	if take_word(p, "null") or_return do return constant(p.f, 0, .Address), nil
	if take_word(p, "none") or_return do return NONE, nil
	if is_word(p, "bool") || is_word(p, "address") { // one that isn't as it should be, for a test of `check`
		kind := parse_kind(p) or_return
		expect(p, ':') or_return
		return constant(p.f, parse_number(p) or_return, kind), nil
	}
	if take(p, '*') or_return do return floating(p.f, {op = .Literal, kind = .Address}, parse_symbol(p, "literal") or_return), nil
	if take(p, '&') or_return {
		name := parse_symbol(p, "symbol") or_return
		flags: Flags
		if (name == "weak" || name == "thread") && (p.at.what == .Word || p.at.what == .Text) {
			flags = name == "weak" ? {.Weak} : {.Thread}
			name = parse_symbol(p, "symbol") or_return
		}
		return floating(p.f, {op = .Symbol, kind = .Address, flags = flags}, name), nil
	}
	return NONE, expected(p, "a value")
}

@(private = "file")
parse_edge :: proc(p: ^Parser, from: Block_Id, which: int) -> Problem {
	n, is := numbered(p, 'b')
	if !is do return expected(p, "a block, as `b1`")
	append(&p.ways, Way{from, which, p.at.line})
	next(p) or_return
	args := make([dynamic]Id)
	if take(p, '(') or_return {
		for len(args) == 0 || (take(p, ',') or_return) do append(&args, parse_value(p) or_return)
		expect(p, ')') or_return
	}
	edge := Edge{to = Block_Id(n), args = arena_make(p.arena, Id, len(args))}
	copy(edge.args, args[:])
	get_block(p.f, from).out[which] = edge
	return nil
}

@(private = "file")
parse_call :: proc(p: ^Parser, inst: ^Inst) -> Problem {
	sig := arena_new(p.arena, Lab_Sig)
	sig.name = ""
	call := new_call(sig, nil)
	if inst.op == .Call_Ptr do inst.a = parse_value(p) or_return
	else do sig.name = parse_symbol(p, "function") or_return
	args := make([dynamic]Id)
	expect(p, '(') or_return
	for !is_mark(p, ')') {
		if is_mark(p, '.') {
			if call.variadic != 0 do return wrong(p, "a second `...`")
			next(p) or_return
			call.variadic = u8(len(args)) + 1
		} else {
			if len(args) == LAB_MAX_PARAMS do return wrong(p, "too many arguments")
			kind := parse_lab_kind(p) or_return
			sig.params[len(args)] = kind
			if kind != .Addr {
				append(&args, parse_value(p) or_return)
			} else {
				if len(args) > 1 do return wrong(p, "only the first two can be an `addr`")
				if p.at.what != .Text do return wrong(p, "an `addr` is a text, not ", found(p))
				call.text[len(args)] = parse_symbol(p, "text") or_return
				append(&args, NONE)
			}
		}
		if !(take(p, ',') or_return) do break
	}
	expect(p, ')') or_return
	sig.count = u8(len(args))
	sig.result = parse_lab_kind(p) or_return
	call.effects = parse_effects(p) or_return
	made := arena_make(p.arena, Id, len(args))
	copy(made, args[:])
	call.args = raw_data(made)
	inst.c = Id(len(p.f.calls.items))
	push(p.arena, &p.f.calls, call)
	return nil
}

@(private = "file")
parse_operation :: proc(p: ^Parser, block: Block_Id) -> (inst: Inst, problem: Problem) {
	if p.at.what != .Word do return inst, expected(p, "an instruction")
	text := p.at.text
	letters := len(text)
	for letters > 0 && is_digit(text[letters - 1]) do letters -= 1
	is := false
	for info, op in OP_INFOS do if info.name == text[:letters] do inst.op, is = op, true
	if !is do return inst, wrong(p, "there's no operation ", found(p))
	if block == NOWHERE && inst.op != .Room do return inst, wrong(p, "only a `room` comes before the first block")
	if block != NOWHERE && (inst.op == .Phi || has(inst.op, {.Floating})) {
		return inst, wrong(p, "a `", text[:letters], "` isn't in a block: see the top of text.odin")
	}
	width := 0
	for c in transmute([]u8)text[letters:] do width = min(width * 10 + int(c - '0'), 1 << 30)
	if width > 255 do return inst, wrong(p, fmt.aprintf("a width of %d", width))
	inst.width = u8(width)
	next(p) or_return
	for more := true; more; {
		more = false
		for name, flag in FLAGS do if take_word(p, name) or_return {
			inst.flags += {flag}
			more = true
		}
	}
	#partial switch inst.op {
	case .Room: inst.imm = parse_number(p) or_return
	case .Load, .Store, .Swap, .Swap_Add, .Cas:
		inst.a = parse_value(p) or_return
		if take(p, '+') or_return do inst.imm = parse_number(p) or_return
		else if take(p, '-') or_return do inst.imm = parse_number(p, minus = true) or_return
		if inst.op != .Load {
			expect(p, ',') or_return
			inst.b = parse_value(p) or_return
		}
		if inst.op == .Cas {
			if !(take_word(p, "if") or_return) do return inst, expected(p, "`if` and what has to be there")
			inst.c = parse_value(p) or_return
		}
	case .To_Int, .To_Float:
		inst.a = parse_value(p) or_return
		if !(take_word(p, "as") or_return) do return inst, expected(p, "`as` and how many bytes")
		inst.imm = parse_number(p) or_return
	case .Call, .Call_Ptr: parse_call(p, &inst) or_return
	case .Jump: parse_edge(p, block, 0) or_return
	case .Branch:
		inst.a = parse_value(p) or_return
		expect(p, ',') or_return
		parse_edge(p, block, 0) or_return
		expect(p, ',') or_return
		parse_edge(p, block, 1) or_return
	case:
		if value_starts(p) {
			taken := [3]^Id{&inst.a, &inst.b, &inst.c}
			for count := 0; count == 0 || (take(p, ',') or_return); count += 1 {
				if count == 3 do return inst, wrong(p, "nothing takes four values")
				taken[count]^ = parse_value(p) or_return
			}
		}
		if take_word(p, "imm") or_return {
			minus := take(p, '-') or_return
			inst.imm = parse_number(p, minus) or_return
		}
	}
	return
}

// One line: what it makes, if that has a name, and the instruction. `block` is NOWHERE before the first.
@(private = "file")
parse_statement :: proc(p: ^Parser, block: Block_Id) -> Problem {
	n, has_name := numbered(p, 'v')
	said := Kind.None
	id := NONE
	if has_name {
		id = value_made(p, n) or_return
		next(p) or_return
		if take(p, ':') or_return do said = parse_kind(p) or_return
		expect(p, '=') or_return
	}
	inst := parse_operation(p, block) or_return
	inst.kind = said != .None ? said : usual_kind(p.f, &inst)
	if has_name && inst.kind == .None do return wrong(p, "a `", OP_INFOS[inst.op].name, "` makes nothing here")
	inst.block = block
	if has_name do get(p.f, id)^ = inst
	else do id = make_inst(p.f, inst)
	if block != NOWHERE do push(p.arena, &get_block(p.f, block).code, id)
	return line_end(p)
}

// Where a block starts, which is the one that this gives.
@(private = "file")
parse_label :: proc(p: ^Parser, n: u32) -> (b: Block_Id, problem: Problem) {
	if n in p.blocks do return b, wrong(p, fmt.aprintf("there are two of b%d", n))
	if len(p.blocks) > 0 {
		b = new_block(p.f)
		push(p.arena, &p.f.order, b)
	}
	p.blocks[n] = b
	next(p) or_return
	if take(p, '(') or_return {
		for first := true; first || (take(p, ',') or_return); first = false do parse_parameter(p, b) or_return
		expect(p, ')') or_return
	}
	for {
		if take_word(p, "head") or_return do get_block(p.f, b).head = true
		else if take_word(p, "cold") or_return do get_block(p.f, b).cold = true
		else do break
	}
	expect(p, ':') or_return
	return b, line_end(p)
}

@(private = "file")
parse_parameter :: proc(p: ^Parser, b: Block_Id) -> Problem {
	n, is := numbered(p, 'v')
	if !is do return expected(p, "a parameter, as `v1`")
	id := value_made(p, n) or_return
	next(p) or_return
	kind := Kind.Word
	if take(p, ':') or_return do kind = parse_kind(p) or_return
	get(p.f, id)^ = {op = .Phi, kind = kind, block = b}
	push(p.arena, &get_block(p.f, b).params, id)
	return nil
}

@(private = "file")
parse_function :: proc(p: ^Parser) -> (f: ^Function, problem: Problem) {
	if !(take_word(p, "fn") or_return) do return nil, expected(p, "`fn`")
	sig := Lab_Sig{name = parse_symbol(p, "function") or_return}
	expect(p, '(') or_return
	for !is_mark(p, ')') {
		if sig.count == LAB_MAX_PARAMS do return nil, wrong(p, "too many parameters")
		sig.params[sig.count] = parse_lab_kind(p) or_return
		sig.count += 1
		if !(take(p, ',') or_return) do break
	}
	expect(p, ')') or_return
	sig.result = parse_lab_kind(p) or_return
	f = new_function(p.arena, sig)
	p.f = f
	clear(&p.named)
	clear(&p.values)
	clear(&p.blocks)
	clear(&p.ways)
	for {
		if take_word(p, "unkept") or_return do f.kept = false
		else if take_word(p, "taken") or_return do f.taken = true
		else if is_word(p, "effects") do f.effects = parse_effects(p) or_return
		else do break
	}
	expect(p, '{') or_return
	skip_lines(p) or_return
	for block := NOWHERE; !is_mark(p, '}'); {
		if p.at.what == .End do return nil, wrong(p, "a function without its `}`")
		if n, is := numbered(p, 'b'); is do block = parse_label(p, n) or_return
		else do parse_statement(p, block) or_return
	}
	next(p) or_return
	if len(p.blocks) == 0 do return nil, wrong(p, "a function without a block")
	for way in p.ways {
		edge := &get_block(f, way.from).out[way.edge]
		to, there := p.blocks[u32(edge.to)]
		if !there do return nil, wrong_at(way.line, fmt.aprintf("there's no b%d", edge.to))
		edge.to = to
	}
	missing: ^Named
	for &value in p.named {
		if value.made do continue
		if missing == nil || value.line < missing.line || (value.line == missing.line && value.number < missing.number) do missing = &value
	}
	if missing != nil do return nil, wrong_at(missing.line, fmt.aprintf("v%d isn't made anywhere", missing.number))
	return f, nil
}
