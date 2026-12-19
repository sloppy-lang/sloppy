#+build linux
package sloppy

import "core:fmt"
import "core:hash/xxhash"
import "core:math"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"

// A small compiler for the C a native build leaves over: bridges, tables, drops, traces and the bodies not lowered to IR. `sloppy`
// wrote all of it, so it's regular, and what isn't known here refuses the whole unit, which clang then compiles as before. It reads
// C as C: the program's includes as clang preprocessed them (`-E -dD`), real macros, types and layouts. Nothing is matched by its text.
// backend_lab_cc_gen.odin turns the typed tree into IR.

CC_Token_Kind :: enum u8 {End, Name, Int, Float, Str, Char, Punct, Define}
CC_Token :: struct {
	kind: CC_Token_Kind,
	text: string,
}

CC_Kind :: enum u8 {Void, Bool, I8, U8, I16, U16, I32, U32, I64, U64, F32, F64, Ptr, Array, Struct, Union, Func, Odd}
CC_Type :: struct {
	kind: CC_Kind,
	size, align, count: int,
	base: ^CC_Type,
	fields: [dynamic]CC_Field,
	params: []^CC_Type,
	variadic, unspecified, complete, odd, atomic: bool,
	tag: string,
	pointer: ^CC_Type,
	// Only kept for the checks of calls into other C: see backend_lab_checks.odin.
	quals: u8,
	flavour: CC_Flavour,
	of: ^CC_Type, // without `quals`
}
CC_Field :: struct {name: string, type: ^CC_Type, offset: int}

CC_Sym_Kind :: enum u8 {Typedef, Var, Func, Const}
CC_Sym :: struct {
	name, link: string,
	kind: CC_Sym_Kind,
	type: ^CC_Type,
	local, thread, static_data: bool,
	where_: enum u8 {None, Slot, Room, Value}, // what a local is
	off: int, // 1 more than the instruction that gives it
	value: i64,
	body: []CC_Token, // of a `static inline` function, which is compiled into each object that calls it
	params: []^CC_Sym,
	saves: bool, // `preserve_most`
	odd: bool, // it has an attribute that could change how it's called or where it is
	constant: bool, // a header's data that's `const`
	held: int, // 1 more than which of this object's data holds it, at `code`, and no other object sees it
	weak: bool, // may be nowhere, and then its address is null
	text: ^CC_Node, // what a local `static const char x[] = "..."` says
	state: enum u8 {None, Busy, Done, Refused},
	code: int, // where in this object's data it is
}

CC_Op :: enum u8 {
	Int, Float, Str, Var, Deref, Member, Addr, Neg, Not, Inv, Cast,
	Add, Sub, Mul, Div, Mod, And, Or, Xor, Shl, Shr, Eq, Ne, Lt, Le,
	And_Also, Or_Else, Cond, Comma, Assign, Update, Post, Call, Statements, Clear, Init,
	Add_Fails, Sub_Fails, Mul_Fails, Finite, Trap, Swap, Swap_Add, Cas,
	Block, Expr, If, While, Do, For, Switch, Case, Default, Break, Continue, Return, Goto, Label,
}
CC_Node :: struct {
	op: CC_Op,
	how: CC_Op, // the operator of an Update or Post
	type: ^CC_Type,
	a, b, c, d: ^CC_Node,
	list: [dynamic]^CC_Node,
	value: i64,
	float: f64,
	sym: ^CC_Sym,
	text: string,
	label: int,
}

CC_Macro :: struct {
	params: []string,
	body: []CC_Token,
	call, rest: bool,
}

// What every worker reads and none writes.
CC_Shared :: struct {
	macros: map[string]string, // the line that says each, which is read if it's used
	toks: []CC_Token, // the includes
	at: map[string][2]int, // the last declaration of each name there. A tag is under "struct x"
}

CC :: struct {
	source: ^CC_Source,
	raw: [dynamic]CC_Token, // a text's, before its macros are put in
	looked: map[string]u64, // names looked for in the program's declarations, and what they were
	shared: ^CC_Shared,
	toks: []CC_Token,
	i: int,
	bad: string,
	scopes: [dynamic]map[string]^CC_Sym, // a function's
	syms: map[string]^CC_Sym,
	tags: map[string]^CC_Type,
	macros: map[string]CC_Macro, // a unit's own
	active: [dynamic]string,
	busy: map[string]bool, // declarations being read, by text or place
	basic: [CC_Kind]^CC_Type,
	ret: ^CC_Type,
	switches: [dynamic]^CC_Node,
	// What's been said about the declaration being read.
	attr_alias: string,
	attr_saves, attr_odd, attr_weak, attr_start: bool,
	quals: u8, // the last `cc_attributes` passed
	strict: bool, // types are told apart as C does, to check something
	unit_names: [dynamic]string, // a unit's own `static` data, which the next unit doesn't see
	obj: CC_Object,
}

cc_fail :: proc(c: ^CC, why: string) {
	if c.bad == "" do c.bad = why
	c.i = len(c.toks)
}

// --- tokens ---

cc_lex :: proc(text: string, out: ^[dynamic]CC_Token) -> bool {
	i := 0
	line_start := true
	for i < len(text) {
		ch := text[i]
		switch {
		case ch == '\n':
			line_start = true
			i += 1
			continue
		case ch == ' ' || ch == '\t' || ch == '\r' || ch == '\f' || ch == '\v':
			i += 1
			continue
		case ch == '\\' && i+1 < len(text) && text[i+1] == '\n':
			i += 2
			continue
		case ch == '/' && i+1 < len(text) && text[i+1] == '*':
			end := strings.index(text[i+2:], "*/")
			if end < 0 do return false
			i += end + 4
			continue
		case ch == '/' && i+1 < len(text) && text[i+1] == '/':
			end := strings.index_byte(text[i:], '\n')
			if end < 0 do return true
			i += end
			continue
		case ch == '#' && line_start:
			// One token: the whole line, with the ones it continues on.
			start := i
			for i < len(text) && text[i] != '\n' do i += text[i] == '\\' ? 2 : 1
			append(out, CC_Token{.Define, text[start:min(i, len(text))]})
			continue
		}
		line_start = false
		start := i
		kind := CC_Token_Kind.Punct
		switch ch {
		case 'a'..='z', 'A'..='Z', '_':
			kind = .Name
			for i < len(text) {
				switch text[i] {
				case 'a'..='z', 'A'..='Z', '_', '0'..='9':
					i += 1
					continue
				}
				break
			}
		case '"', '\'':
			kind = ch == '"' ? .Str : .Char
			i += 1
			for i < len(text) && text[i] != ch do i += text[i] == '\\' ? 2 : 1
			i += 1
			if i > len(text) do return false
		case '0'..='9': kind, i = cc_number(text, i)
		case '.':
			if i+1 < len(text) && text[i+1] >= '0' && text[i+1] <= '9' do kind, i = cc_number(text, i)
			else do i += strings.has_prefix(text[i:], "...") ? 3 : 1
		case:
			n := 1
			if i+2 < len(text) do switch text[i:i+3] { case "<<=", ">>=": n = 3 }
			if n == 1 && i+1 < len(text) do switch text[i:i+2] {
			case "->", "++", "--", "<<", ">>", "<=", ">=", "==", "!=", "&&", "||", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "##": n = 2
			}
			i += n
		}
		append(out, CC_Token{kind, text[start:i]})
	}
	return true
}

cc_number :: proc(text: string, from: int) -> (CC_Token_Kind, int) {
	i := from
	hex := strings.has_prefix(text[i:], "0x") || strings.has_prefix(text[i:], "0X")
	float := false
	for i < len(text) {
		ch := text[i]
		switch ch {
		case '0'..='9', 'a'..='z', 'A'..='Z', '_', '.':
			if ch == '.' || !hex && (ch == 'e' || ch == 'E') || hex && (ch == 'p' || ch == 'P') do float = true
			i += 1
			if float && i < len(text) && (text[i] == '+' || text[i] == '-') do switch ch { case 'e', 'E', 'p', 'P': i += 1 }
			continue
		}
		break
	}
	return float ? .Float : .Int, i
}

cc_note_macro :: proc(sh: ^CC_Shared, line: string) {
	rest := strings.trim_left_space(line[1:])
	gone := strings.has_prefix(rest, "undef")
	if !gone && !strings.has_prefix(rest, "define") do return
	rest = strings.trim_left_space(rest[gone ? 5 : 6:])
	n := 0
	for n < len(rest) && (rest[n] == '_' || rest[n] >= '0' && rest[n] <= '9' || rest[n] >= 'a' && rest[n] <= 'z' || rest[n] >= 'A' && rest[n] <= 'Z') do n += 1
	if gone do delete_key(&sh.macros, rest[:n])
	else do sh.macros[rest[:n]] = line
}

cc_define :: proc(macros: ^map[string]CC_Macro, line: string) -> bool {
	rest := strings.trim_space(line[1:])
	if !strings.has_prefix(rest, "define") do return false
	rest = strings.trim_space(rest[6:])
	n := 0
	for n < len(rest) && (rest[n] == '_' || rest[n] >= '0' && rest[n] <= '9' || rest[n] >= 'a' && rest[n] <= 'z' || rest[n] >= 'A' && rest[n] <= 'Z') do n += 1
	name := rest[:n]
	rest = rest[n:]
	m: CC_Macro
	if strings.has_prefix(rest, "(") {
		m.call = true
		end := strings.index_byte(rest, ')')
		if end < 0 do return false
		params: [dynamic]string
		for p in strings.split(rest[1:end], ",") {
			p := strings.trim_space(p)
			if p == "" do continue
			if p == "..." do m.rest, p = true, "__VA_ARGS__"
			append(&params, p)
		}
		m.params = params[:]
		rest = rest[end+1:]
	}
	body: [dynamic]CC_Token
	// Its body isn't at the start of a line, so a `#` in it is the operator.
	if !cc_lex(strings.concatenate({"_ ", rest}), &body) do return false
	m.body = body[1:]
	macros[name] = m
	return true
}

cc_expand :: proc(c: ^CC, toks: []CC_Token, out: ^[dynamic]CC_Token) {
	for i := 0; i < len(toks) && c.bad == ""; i += 1 {
		t := toks[i]
		if t.kind == .Define && strings.has_prefix(t.text, "#ifdef __OPTIMIZE__") {
			// A debug build isn't optimised.
			for i < len(toks) && !(toks[i].kind == .Define && (toks[i].text == "#else" || toks[i].text == "#endif")) do i += 1
			continue
		}
		if t.kind == .Define && (t.text == "#endif" || strings.has_prefix(t.text, "#line 1 \"sloppy")) do continue
		if t.kind == .Define {
			if !cc_define(&c.macros, t.text) do cc_fail(c, strings.concatenate({"directive ", t.text[:min(len(t.text), 12)]}))
			continue
		}
		if t.kind != .Name {
			append(out, t)
			continue
		}
		m, found := c.macros[t.text]
		if !found {
			line: string
			line, found = c.shared.macros[t.text]
			if found {
				if !cc_define(&c.macros, line) {
					cc_fail(c, strings.concatenate({"the macro ", t.text}))
					return
				}
				m = c.macros[t.text]
			}
			if found do if state, numbered := c.source.numbered[t.text]; numbered do c.looked[strings.concatenate({"#", t.text})] = state
		}
		for name in c.active do if name == t.text do found = false
		if !found || m.call && (i+1 >= len(toks) || toks[i+1].text != "(" || toks[i+1].kind != .Punct) {
			append(out, t)
			continue
		}
		args: [dynamic][]CC_Token
		if m.call {
			depth, from := 0, i+2
			end := -1
			for j := i+1; j < len(toks); j += 1 {
				if toks[j].kind != .Punct do continue
				switch toks[j].text {
				case "(", "[", "{": depth += 1
				case ")", "]", "}":
					depth -= 1
					if depth == 0 do end = j
				case ",":
					if depth == 1 && !(m.rest && len(args) == len(m.params)-1) {
						append(&args, toks[from:j])
						from = j+1
					}
				}
				if end >= 0 do break
			}
			if end < 0 {
				cc_fail(c, "a macro's arguments end outside it")
				return
			}
			if len(m.params) > 0 do append(&args, toks[from:end])
			if len(args) != len(m.params) && !(m.rest && len(args) == len(m.params)-1) {
				cc_fail(c, "a macro's argument count")
				return
			}
			i = end
		}
		body: [dynamic]CC_Token
		param :: proc(m: CC_Macro, args: [][]CC_Token, t: CC_Token) -> (arg: []CC_Token, ok: bool) {
			if t.kind != .Name do return nil, false
			for p, i in m.params do if p == t.text do return i < len(args) ? args[i] : nil, true
			return nil, false
		}
		expanded := make([][]CC_Token, len(args))
		for j := 0; j < len(m.body); j += 1 {
			b := m.body[j]
			if b.text == "#" && b.kind == .Punct && m.call {
				arg, ok := param(m, args[:], j+1 < len(m.body) ? m.body[j+1] : {})
				if !ok {
					cc_fail(c, "# in a macro")
					return
				}
				s := strings.builder_make()
				strings.write_byte(&s, '"')
				for a in arg {
					if a.kind == .Str || a.kind == .Char {
						cc_fail(c, "# of a string")
						return
					}
					strings.write_string(&s, a.text)
				}
				strings.write_byte(&s, '"')
				append(&body, CC_Token{.Str, strings.to_string(s)})
				j += 1
				continue
			}
			pasting := j+1 < len(m.body) && m.body[j+1].text == "##"
			pasted := j > 0 && m.body[j-1].text == "##"
			if b.text == "##" do continue
			piece := m.body[j:j+1]
			if arg, ok := param(m, args[:], b); ok {
				if pasting || pasted do piece = arg
				else {
					for p, k in m.params do if p == b.text && k < len(args) {
						if expanded[k] == nil {
							list := make([dynamic]CC_Token, 0, len(arg)+1)
							cc_expand(c, arg, &list)
							expanded[k] = list[:]
						}
						piece = expanded[k]
					}
					if len(arg) == 0 do piece = nil
				}
			}
			if pasted && len(piece) > 0 && len(body) > 0 {
				joined := strings.concatenate({body[len(body)-1].text, piece[0].text})
				one: [dynamic]CC_Token
				if !cc_lex(joined, &one) || len(one) != 1 {
					cc_fail(c, "## in a macro")
					return
				}
				body[len(body)-1] = one[0]
				piece = piece[1:]
			}
			append(&body, ..piece)
		}
		append(&c.active, t.text)
		cc_expand(c, body[:], out)
		pop(&c.active)
	}
}

cc_tokens :: proc(c: ^CC, text: string) -> []CC_Token {
	clear(&c.raw)
	if !cc_lex(text, &c.raw) do cc_fail(c, "a token")
	raw := c.raw
	out := make([dynamic]CC_Token, 0, len(raw) + len(raw)/4)
	cc_expand(c, raw[:], &out)
	return out[:]
}

// --- the includes ---

cc_prepare :: proc(includes: string, program_macros: []string) -> ^CC_Shared {
	sh := new(CC_Shared)
	sh.macros = make(map[string]string, 16384)
	sh.at = make(map[string][2]int, 16384)
	raw := make([dynamic]CC_Token, 0, len(includes)/6)
	if !cc_lex(includes, &raw) do return nil
	toks := make([dynamic]CC_Token, 0, len(raw))
	packs := make([dynamic]bool)
	pack := false
	for t in raw {
		if t.kind == .Define {
			if strings.has_prefix(t.text, "#pragma pack") {
				how, _ := strings.replace_all(t.text[len("#pragma pack"):], " ", "")
				switch {
				case strings.has_prefix(how, "(push"):
					append(&packs, pack)
					if strings.contains(how, ",") do pack = true
				case strings.has_prefix(how, "(pop"): pack = len(packs) > 0 ? pop(&packs) : false
				case: pack = how != "()"
				}
			} else do cc_note_macro(sh, t.text)
			continue
		}
		append(&toks, t)
		// Which makes it one whose layout isn't worked out here.
		if pack && t.kind == .Name && (t.text == "struct" || t.text == "union") {
			append(&toks, CC_Token{.Name, "__attribute__"}, CC_Token{.Punct, "("}, CC_Token{.Punct, "("}, CC_Token{.Name, "packed"}, CC_Token{.Punct, ")"}, CC_Token{.Punct, ")"})
		}
	}
	for line in program_macros do cc_note_macro(sh, line)
	sh.toks = toks[:]
	depth, from := 0, 0
	body := false
	for t, i in toks {
		if t.kind != .Punct do continue
		ended := false
		switch t.text {
		case "(", "[": depth += 1
		case "{":
			if depth == 0 do body = i > 0 && toks[i-1].text == ")" || cc_after_attribute(toks[from:i])
			depth += 1
		case ")", "]": depth -= 1
		case "}":
			depth -= 1
			ended = depth == 0 && body
		case ";": ended = depth == 0
		}
		if !ended do continue
		cc_index(sh, from, i+1)
		from, body = i+1, false
	}
	return sh
}

// `type name(params) __attribute__((x)) {`: the braces are a function's.
cc_after_attribute :: proc(toks: []CC_Token) -> bool {
	depth := 0
	named := false
	for t, i in toks {
		if t.text == "(" && t.kind == .Punct {
			if depth == 0 && i > 0 && toks[i-1].kind == .Name && toks[i-1].text != "__attribute__" do named = true
			depth += 1
		} else if t.text == ")" && t.kind == .Punct do depth -= 1
		else if depth == 0 && (t.text == "struct" || t.text == "union" || t.text == "enum" || t.text == "=") && !named do return false
	}
	return named
}

cc_index :: proc(sh: ^CC_Shared, from, to: int) {
	depth := 0
	toks := sh.toks[from:to]
	enums := false
	for t, i in toks {
		if t.kind == .Punct {
			switch t.text {
			case "(", "[", "{":
				// `(*name)(`
				if depth == 0 && t.text == "(" && i+3 < len(toks) && toks[i+1].text == "*" && toks[i+2].kind == .Name && toks[i+3].text == ")" {
					sh.at[toks[i+2].text] = {from, to}
				}
				depth += 1
			case ")", "]", "}": depth -= 1
			}
			continue
		}
		if t.kind != .Name || i+1 >= len(toks) do continue
		next := toks[i+1].text
		if depth == 0 {
			switch t.text {
			case "enum":
				enums = true
				// `enum Tag {`, with attributes before the tag or not, which `enum Tag` alone reads: see cc_enum.
				if tag, ok := cc_enum_tag(toks[i+1:]); ok do sh.at[strings.concatenate({"enum ", tag})] = {from, to}
			case "__attribute__", "__asm__", "__typeof__", "_Alignas", "_Static_assert": continue
			}
			switch next {
			case ";", ",", "=", "[", "(", "__attribute__", "__asm__", ")":
				if i > 0 && (toks[i-1].text == "struct" || toks[i-1].text == "union" || toks[i-1].text == "enum") do continue
				if next == "(" && i+2 < len(toks) && toks[i+2].text == "*" do continue // the type of `(*name)`
				sh.at[t.text] = {from, to}
			case "{":
				if i > 0 && (toks[i-1].text == "struct" || toks[i-1].text == "union") do sh.at[strings.concatenate({"struct ", t.text})] = {from, to}
			}
		} else if depth == 1 && enums && (next == "," || next == "=" || next == "}") && (toks[i-1].text == "{" || toks[i-1].text == ",") {
			sh.at[t.text] = {from, to}
		}
	}
}

// The tag of an enum that's defined here, after `enum` and any attributes.
cc_enum_tag :: proc(toks: []CC_Token) -> (tag: string, ok: bool) {
	at := 0
	for {
		for at < len(toks) && (toks[at].text == "__attribute__" || toks[at].text == "__attribute") {
			depth := 0
			for at += 1; at < len(toks); at += 1 {
				if toks[at].text == "(" do depth += 1
				else if toks[at].text == ")" do depth -= 1
				if depth == 0 {
					at += 1
					break
				}
			}
		}
		if tag != "" || at >= len(toks) || toks[at].kind != .Name do break
		tag = toks[at].text
		at += 1
	}
	return tag, tag != "" && at < len(toks) && toks[at].text == "{"
}

// --- names ---

cc_start :: proc(c: ^CC, shared: ^CC_Shared) {
	c.shared = shared
	sizes := [CC_Kind]int{.Void = 1, .Bool = 1, .I8 = 1, .U8 = 1, .I16 = 2, .U16 = 2, .I32 = 4, .U32 = 4, .I64 = 8, .U64 = 8, .F32 = 4, .F64 = 8, .Ptr = 8, .Array = 0, .Struct = 0, .Union = 0, .Func = 1, .Odd = 16}
	for size, kind in sizes {
		t := new(CC_Type)
		t.kind, t.size, t.align, t.complete = kind, size, max(size, 1), true
		t.odd = kind == .Odd
		c.basic[kind] = t
	}
}

cc_pointer :: proc(c: ^CC, t: ^CC_Type) -> ^CC_Type {
	if t.pointer == nil {
		p := new(CC_Type)
		p.kind, p.size, p.align, p.complete, p.base = .Ptr, 8, 8, true, t
		t.pointer = p
	}
	return t.pointer
}

// Reads a declaration from somewhere else, and comes back.
cc_visit :: proc(c: ^CC, toks: []CC_Token) {
	old, at := c.toks, c.i
	scopes, switches, ret := c.scopes, c.switches, c.ret
	alias, saves, odd, weak, start := c.attr_alias, c.attr_saves, c.attr_odd, c.attr_weak, c.attr_start
	c.toks, c.i, c.scopes, c.switches = toks, 0, nil, nil
	for c.i < len(c.toks) && c.bad == "" do cc_external(c, false)
	c.toks, c.scopes, c.switches, c.ret = old, scopes, switches, ret
	c.attr_alias, c.attr_saves, c.attr_odd, c.attr_weak, c.attr_start = alias, saves, odd, weak, start
	c.i = c.bad == "" ? at : len(old)
}

cc_visit_named :: proc(c: ^CC, name: string, tag: bool) {
	sh := c.shared
	for nth := 0; c.bad == ""; nth += 1 {
		text, decl, ok := cc_lookup(c, name, nth)
		if !ok do break
		key := cc_place('p', decl)
		if c.busy[key] do continue
		c.busy[key] = true // once is enough, read or being read
		toks := cc_tokens(c, text)
		cc_visit(c, toks)
		if c.bad != "" do delete_key(&c.busy, key) // the next unit can do without what this one couldn't read
		if !tag && name in c.syms do return
	}
	span, ok := sh.at[tag ? strings.concatenate({"struct ", name}, context.temp_allocator) : name]
	if !ok || c.bad != "" do return
	key := cc_place('i', span[0])
	if c.busy[key] do return
	c.busy[key] = true
	cc_visit(c, sh.toks[span[0]:span[1]]) // clang has expanded these
	if c.bad != "" do delete_key(&c.busy, key)
}

cc_place :: proc(kind: rune, n: int) -> string {
	b := strings.builder_make()
	strings.write_rune(&b, kind)
	strings.write_int(&b, n)
	return strings.to_string(b)
}

cc_find :: proc(c: ^CC, name: string) -> ^CC_Sym {
	#reverse for scope in c.scopes do if s, ok := scope[name]; ok do return s
	if s, ok := c.syms[name]; ok do return s
	cc_visit_named(c, name, false)
	return c.syms[name]
}

cc_complete :: proc(c: ^CC, t: ^CC_Type) {
	if (t.kind == .Struct || t.kind == .Union) && !t.complete && t.tag != "" do cc_visit_named(c, t.tag, true)
	if t.kind == .Array {
		cc_complete(c, t.base)
		if t.count >= 0 do t.size = t.count * t.base.size
		t.align = t.base.align
	}
}

cc_size :: proc(c: ^CC, t: ^CC_Type) -> int {
	cc_complete(c, t)
	if !t.complete || t.odd || t.kind == .Array && t.count < 0 do cc_fail(c, strings.concatenate({"the size of a type ", t.tag}))
	return t.size
}

// --- reading declarations ---

cc_peek :: proc(c: ^CC, ahead := 0) -> string {return c.i+ahead < len(c.toks) && c.toks[c.i+ahead].kind != .Str && c.toks[c.i+ahead].kind != .Char ? c.toks[c.i+ahead].text : ""}
cc_next_kind_after :: proc(c: ^CC) -> CC_Token_Kind {return c.i+1 < len(c.toks) ? c.toks[c.i+1].kind : .End}
cc_next_kind :: proc(c: ^CC) -> CC_Token_Kind {return c.i < len(c.toks) ? c.toks[c.i].kind : .End}
cc_take :: proc(c: ^CC, text: string) -> bool {
	if cc_peek(c) != text do return false
	c.i += 1
	return true
}
cc_want :: proc(c: ^CC, text: string) {
	if !cc_take(c, text) do cc_fail(c, strings.concatenate({"wanted ", text, " and not ", cc_peek(c)}))
}

cc_attributes :: proc(c: ^CC, sym: ^string = nil) {
	for {
		switch cc_peek(c) {
		case "__attribute__", "__attribute":
			c.i += 1
			cc_want(c, "(")
			cc_want(c, "(")
			for c.bad == "" && !cc_take(c, ")") {
				if cc_take(c, ",") do continue
				name := strings.trim(cc_peek(c), "_")
				c.i += 1
				switch name {
				case "noinline", "unused", "cold", "hot", "pure", "const", "always_inline", "nonnull", "nothrow", "noreturn", "format", "leaf", "malloc",
				     "warn_unused_result", "visibility", "returns_nonnull", "alloc_size", "alloc_align", "deprecated", "format_arg", "used", "artificial", "gnu_inline",
				     "access", "may_alias", "fd_arg", "flatten", "sentinel", "returns_twice", "noclone", "optnone", "nonstring", "null_terminated_string_arg", "nodebug":
				case "preserve_most": c.attr_saves = true
				case "alias":
					if cc_peek(c) == "(" && c.i+1 < len(c.toks) do c.attr_alias = cc_string(c, c.toks[c.i+1].text)
				case "weak": c.attr_weak = true
				case "constructor":
					if cc_peek(c) == "(" do c.attr_odd = true // with a priority
					c.attr_start = true
				case: c.attr_odd = true
				}
				if cc_peek(c) == "(" do cc_skip(c)
			}
			cc_want(c, ")")
		case "__asm__", "__asm", "asm":
			c.i += 1
			cc_want(c, "(")
			text := strings.builder_make()
			for cc_next_kind(c) == .Str {
				strings.write_string(&text, cc_string(c, c.toks[c.i].text))
				c.i += 1
			}
			if sym != nil do sym^ = strings.to_string(text)
			cc_want(c, ")")
		case "const", "__const":
			c.quals |= CC_CONST
			c.i += 1
		case "volatile", "__volatile__":
			c.quals |= CC_VOLATILE
			c.i += 1
		case "restrict", "__restrict", "__restrict__":
			c.quals |= CC_RESTRICT
			c.i += 1
		case "__extension__", "__inline", "__inline__", "inline", "_Noreturn", "register": c.i += 1
		case: return
		}
	}
}

cc_skip :: proc(c: ^CC) {
	depth := 0
	for c.i < len(c.toks) {
		switch cc_peek(c) {
		case "(", "[", "{": depth += 1
		case ")", "]", "}": depth -= 1
		}
		c.i += 1
		if depth == 0 do return
	}
	cc_fail(c, "unclosed")
}

cc_is_type :: proc(c: ^CC, ahead := 0) -> bool {
	if c.i+ahead >= len(c.toks) || c.toks[c.i+ahead].kind != .Name do return false
	name := c.toks[c.i+ahead].text
	switch name {
	case "void", "char", "short", "int", "long", "float", "double", "signed", "unsigned", "_Bool", "__signed__", "struct", "union", "enum", "const", "volatile", "static",
	     "extern", "inline", "typedef", "register", "__extension__", "__typeof__", "typeof", "__typeof", "_Atomic", "_Thread_local", "__thread", "__inline", "__int128", "__attribute__",
	     "__builtin_va_list", "_Float128", "__auto_type", "_Alignas", "_Noreturn", "_Complex", "__const", "__volatile__", "_Float64", "_Float32", "_Float64x", "_Float32x": return true
	}
	s := cc_find(c, name)
	return s != nil && s.kind == .Typedef
}

CC_Storage :: struct {typedef_, extern_, static_, thread, auto_, const_: bool}

cc_base :: proc(c: ^CC) -> (t: ^CC_Type, st: CC_Storage) {
	c.attr_alias, c.attr_saves, c.attr_odd, c.attr_weak, c.attr_start = "", false, false, false, false
	unsigned, signed, longs, short, char, int_, odd, atomic := false, false, 0, false, false, false, false, false
	quals: u8
	for c.bad == "" {
		if cc_peek(c) == "const" do st.const_ = true
		c.quals = 0
		cc_attributes(c)
		quals |= c.quals
		if cc_next_kind(c) != .Name do break
		w := cc_peek(c)
		known := true
		switch w {
		case "typedef": st.typedef_ = true
		case "extern": st.extern_ = true
		case "static": st.static_ = true
		case "_Thread_local", "__thread": st.thread = true
		case "unsigned": unsigned = true
		case "signed", "__signed__": signed = true
		case "long": longs += 1
		case "short": short = true
		case "char": char = true
		case "int": int_ = true
		case: known = false
		}
		if known {
			c.i += 1
			continue
		}
		if t != nil || unsigned || signed || longs > 0 || short || char || int_ {
			if w == "double" || w == "__int128" || w == "_Complex" do odd = true
			else do break
			c.i += 1
			continue
		}
		switch w {
		case "void": t = c.basic[.Void]
		case "_Bool": t = c.basic[.Bool]
		case "float", "_Float32": t = c.basic[.F32]
		case "double", "_Float64", "_Float32x": t = c.basic[.F64]
		case "_Atomic":
			c.i += 1
			atomic = true
			if cc_take(c, "(") {
				t = cc_type_name(c)
				cc_want(c, ")")
			}
			continue
		case "__int128", "_Float128", "_Float64x", "_Complex", "__builtin_va_list", "_Alignas":
			odd = true
			if cc_peek(c, 1) == "(" {
				c.i += 1
				cc_skip(c)
				c.i -= 1
			}
		case "__auto_type": st.auto_, t = true, c.basic[.Void]
		case "struct", "union": t = cc_struct(c)
		case "enum":
			t = cc_enum(c)
			if c.strict do t = cc_marked(t, 0, .Enum)
		case "__typeof__", "typeof", "__typeof":
			c.i += 1
			cc_want(c, "(")
			if cc_is_type(c) do t = cc_type_name(c)
			else if e := cc_expr(c); e != nil do t = e.type
			cc_want(c, ")")
		case:
			s := cc_find(c, w)
			if s == nil || s.kind != .Typedef {
				cc_fail(c, strings.concatenate({"type ", w}))
				break
			}
			t = s.type
			c.i += 1
		}
		switch w { case "struct", "union", "enum", "__typeof__", "typeof", "__typeof": continue }
		if t == nil || t.kind != .Odd {
			switch w {
			case "void", "_Bool", "float", "_Float32", "double", "_Float64", "_Float32x", "__int128", "_Float128", "_Float64x", "_Complex", "__builtin_va_list", "_Alignas", "__auto_type": c.i += 1
			}
		}
	}
	// C also accepts `double long`. Neither order is a double on this ABI.
	if odd || t != nil && t.kind == .F64 && longs > 0 do t = c.basic[.Odd]
	else if t == nil {
		switch {
		case char: t = c.basic[unsigned ? .U8 : .I8]
		case short: t = c.basic[unsigned ? .U16 : .I16]
		case longs > 0: t = c.basic[unsigned ? .U64 : .I64]
		case unsigned: t = c.basic[.U32]
		case int_ || signed: t = c.basic[.I32]
		case:
			cc_fail(c, strings.concatenate({"a type at ", cc_peek(c)}))
			t = c.basic[.I32]
		}
	}
	if c.strict && t != nil {
		if !odd && (t == c.basic[.I8] && char && !signed) do t = cc_marked(t, 0, .Char)
		else if !odd && longs > 1 do t = cc_marked(t, 0, .Long_Long)
		t = cc_marked(t, quals)
	}
	if atomic && t != nil {
		if !cc_is_int(t) && t.kind != .Ptr do t = c.basic[.Odd]
		else {
			whole := new(CC_Type)
			whole^ = t^
			whole.atomic, whole.pointer = true, nil
			t = whole
		}
	}
	return
}

cc_struct :: proc(c: ^CC) -> ^CC_Type {
	kind: CC_Kind = cc_peek(c) == "union" ? .Union : .Struct
	c.i += 1
	odd_before := c.attr_odd
	c.attr_odd = false
	cc_attributes(c)
	odd := c.attr_odd // packed, as in `struct __attribute__((packed)) tag`
	tag := ""
	if cc_next_kind(c) == .Name {
		tag = cc_peek(c)
		c.i += 1
	}
	t: ^CC_Type
	if tag != "" do t = c.tags[tag]
	if t == nil || len(c.scopes) > 0 && cc_peek(c) == "{" {
		t = new(CC_Type)
		t.kind, t.tag = kind, tag
		if tag != "" do c.tags[tag] = t
	}
	if !cc_take(c, "{") {
		c.attr_odd = odd_before
		return t
	}
	if t.complete {
		// Read again for something else that's declared with it.
		c.i -= 1
		cc_skip(c)
		cc_attributes(c)
		c.attr_odd = odd_before
		return t
	}
	clear(&t.fields) // of a try that failed
	at, align, size := 0, 1, 0
	for c.bad == "" && !cc_take(c, "}") {
		if cc_peek(c) == "_Static_assert" {
			cc_assert(c)
			continue
		}
		base, _ := cc_base(c)
		add :: proc(c: ^CC, t: ^CC_Type, name: string, f: ^CC_Type, at, align, size: ^int) {
			cc_complete(c, f)
			if !f.complete || f.odd do t.odd = true
			a := max(f.align, 1)
			if t.kind == .Struct do at^ = (at^ + a-1) &~ (a-1)
			append(&t.fields, CC_Field{name, f, at^})
			align^ = max(align^, a)
			if t.kind == .Struct {
				at^ += f.size
				size^ = at^
			} else do size^ = max(size^, f.size)
		}
		if cc_take(c, ";") {
			add(c, t, "", base, &at, &align, &size) // what's in it are members of this
			odd ||= c.attr_odd
			continue
		}
		for c.bad == "" {
			name, f, _ := cc_declarator(c, base)
			if cc_take(c, ":") {
				_ = cc_cond(c)
				t.odd = true
			}
			cc_attributes(c)
			if f.kind == .Array && f.count < 0 do f.count, f.size = 0, 0
			add(c, t, name, f, &at, &align, &size)
			if !cc_take(c, ",") do break
		}
		cc_want(c, ";")
		odd ||= c.attr_odd // a field's, which the next one's start clears
	}
	c.attr_odd = false
	cc_attributes(c)
	if odd || c.attr_odd do t.odd = true // packed or aligned
	c.attr_odd = odd_before
	if c.bad != "" do return t
	t.align, t.size, t.complete = align, (size + align-1) &~ (align-1), true
	return t
}

// An enum is the integer the C compiler makes it, which a definition says and a use of its tag alone, `enum Tag`, finds again: an `unsigned
// int` with no negative constant and an `int` with one, or with `packed`, the smallest that holds every constant, as gcc and clang have it.
cc_enum :: proc(c: ^CC) -> ^CC_Type {
	c.i += 1
	packed := cc_packed(c)
	cc_attributes(c)
	tag := ""
	if cc_next_kind(c) == .Name {
		tag = cc_peek(c)
		c.i += 1
	}
	packed ||= cc_packed(c)
	cc_attributes(c)
	key := tag != "" ? strings.concatenate({"enum ", tag}) : ""
	if !cc_take(c, "{") {
		if key == "" do return c.basic[.U32]
		if known, ok := c.tags[key]; ok do return known
		// Its definition, in the headers, read now.
		span: [2]int
		found := false
		if c.shared != nil do span, found = c.shared.at[key]
		if found {
			place := cc_place('i', span[0])
			if !c.busy[place] {
				c.busy[place] = true
				cc_visit(c, c.shared.toks[span[0]:span[1]])
				if c.bad != "" do delete_key(&c.busy, place)
			}
		}
		if known, ok := c.tags[key]; ok do return known
		// Which integer it is can't be guessed: `unsigned int` is wrong for a packed one or one with a negative constant.
		cc_fail(c, strings.concatenate({"an enum that isn't defined: ", key}))
		return c.basic[.U32]
	}
	negative, wide := false, false
	low, high: i64
	value: i64
	for c.bad == "" && !cc_take(c, "}") {
		name := cc_peek(c)
		c.i += 1
		cc_attributes(c)
		if cc_take(c, "=") do value = cc_constant(c, cc_cond(c))
		s := new(CC_Sym)
		s.name, s.kind, s.type, s.value = name, .Const, c.basic[.I32], value
		// The type of one that isn't an `int` depends on the others.
		if value != i64(i32(value)) do s.odd, wide = true, true
		cc_declare(c, s)
		if value < 0 do negative = true
		low, high = min(low, value), max(high, value)
		value += 1
		if !cc_take(c, ",") && cc_peek(c) != "}" do cc_fail(c, "an enum")
	}
	// `enum { ... } __attribute__((packed))`, which the declaration after it reads too.
	packed ||= cc_packed(c)
	kind: CC_Kind = negative ? .I32 : .U32
	switch {
	case wide: kind = .Odd
	case packed && negative: kind = low >= -128 && high <= 127 ? .I8 : low >= -32768 && high <= 32767 ? .I16 : .I32
	case packed: kind = high <= 255 ? .U8 : high <= 65535 ? .U16 : .U32
	}
	t := c.basic[kind]
	if key != "" && c.bad == "" do c.tags[key] = t
	return t
}

// Whether the attributes at this point, if any, say `packed`. Reads nothing.
cc_packed :: proc(c: ^CC) -> bool {
	at := c.i
	for at < len(c.toks) && (c.toks[at].text == "__attribute__" || c.toks[at].text == "__attribute") {
		depth := 0
		for at += 1; at < len(c.toks); at += 1 {
			switch c.toks[at].text {
			case "(": depth += 1
			case ")": depth -= 1
			case "packed", "__packed__": if depth == 2 do return true
			}
			if depth == 0 {
				at += 1
				break
			}
		}
	}
	return false
}

cc_declare :: proc(c: ^CC, s: ^CC_Sym) {
	if c.bad != "" do return // what a failed try made of it isn't kept
	if len(c.scopes) > 0 do c.scopes[len(c.scopes)-1][s.name] = s
	else do c.syms[s.name] = s
}

cc_declarator :: proc(c: ^CC, base: ^CC_Type) -> (name: string, t: ^CC_Type, params: []^CC_Sym) {
	t = base
	cc_attributes(c)
	for cc_take(c, "*") {
		t = cc_pointer(c, t)
		c.quals = 0
		cc_attributes(c)
		if c.strict && c.quals != 0 do t = cc_marked(t, c.quals)
	}
	if cc_peek(c) == "(" && (cc_peek(c, 1) == "*" || cc_peek(c, 1) == "(" || cc_peek(c, 1) == "__attribute__" || c.i+1 < len(c.toks) && c.toks[c.i+1].kind == .Name && !cc_is_type(c, 1)) {
		// What's inside is of the type that's outside, which comes first.
		start := c.i
		cc_skip(c)
		t, _ = cc_suffix(c, t)
		end := c.i
		c.i = start + 1
		name, t, params = cc_declarator(c, t)
		cc_want(c, ")")
		if c.bad == "" do c.i = end
		return
	}
	if cc_next_kind(c) == .Name {
		name = cc_peek(c)
		c.i += 1
	}
	t, params = cc_suffix(c, t)
	return
}

cc_suffix :: proc(c: ^CC, base: ^CC_Type) -> (t: ^CC_Type, params: []^CC_Sym) {
	t = base
	if cc_take(c, "[") {
		cc_attributes(c)
		count := -1
		if cc_peek(c) == "static" do c.i += 1
		if cc_peek(c) != "]" do count = int(cc_constant(c, cc_cond(c)))
		cc_want(c, "]")
		inner, _ := cc_suffix(c, base)
		t = new(CC_Type)
		t.kind, t.base, t.count, t.complete = .Array, inner, count, true
		if c.bad == "" do cc_complete(c, t)
		return
	}
	if !cc_take(c, "(") do return
	t = new(CC_Type)
	t.kind, t.base, t.size, t.align, t.complete = .Func, base, 1, 1, true
	types: [dynamic]^CC_Type
	syms: [dynamic]^CC_Sym
	if cc_peek(c) == "void" && cc_peek(c, 1) == ")" do c.i += 1
	else if cc_peek(c) == ")" do t.unspecified = true
	for c.bad == "" && cc_peek(c) != ")" {
		if cc_take(c, "...") {
			t.variadic = true
			break
		}
		alias, saves, odd, weak, start := c.attr_alias, c.attr_saves, c.attr_odd, c.attr_weak, c.attr_start
		b, _ := cc_base(c)
		name, p, _ := cc_declarator(c, b)
		cc_attributes(c)
		c.attr_alias, c.attr_saves, c.attr_odd, c.attr_weak, c.attr_start = alias, saves, odd, weak, start
		if p.kind == .Array do p = cc_pointer(c, p.base)
		if p.kind == .Func do p = cc_pointer(c, p)
		s := new(CC_Sym)
		s.name, s.kind, s.type, s.local = name, .Var, p, true
		append(&types, p)
		append(&syms, s)
		if !cc_take(c, ",") do break
	}
	cc_want(c, ")")
	t.params, params = types[:], syms[:]
	return
}

cc_type_name :: proc(c: ^CC) -> ^CC_Type {
	base, _ := cc_base(c)
	_, t, _ := cc_declarator(c, base)
	return t
}

// One declaration or definition outside functions. `define` is for a unit's own, whose functions are to be compiled.
cc_external :: proc(c: ^CC, define: bool) {
	if cc_take(c, ";") do return
	if cc_peek(c) == "_Static_assert" {
		cc_assert(c)
		return
	}
	base, st := cc_base(c)
	if cc_take(c, ";") do return
	for c.bad == "" {
		saves, odd, weak, starts := c.attr_saves, c.attr_odd, c.attr_weak, c.attr_start
		name, t, params := cc_declarator(c, base)
		link := name
		cc_attributes(c, &link)
		saves, odd, weak = saves || c.attr_saves, odd || c.attr_odd, weak || c.attr_weak
		if name == "" do cc_fail(c, "a declaration of nothing")
		if c.bad != "" do return
		if (odd || weak) && !st.typedef_ && define {
			cc_fail(c, "an attribute")
			return
		}
		if st.typedef_ {
			if odd {
				copy_ := new(CC_Type)
				copy_^ = t^
				copy_.odd, copy_.atomic, copy_.pointer = true, c.strict, nil
				t = copy_
			}
			s := new(CC_Sym)
			s.name, s.kind, s.type = name, .Typedef, t
			cc_declare(c, s)
		} else {
			s, known := c.syms[name]
			if !known || len(c.scopes) > 0 {
				s = new(CC_Sym)
				s.name, s.link = name, link
				cc_declare(c, s)
			}
			if c.strict && s.type != nil && (t.kind == .Func || s.type.kind == .Func) && !cc_exact(s.type, t) do cc_fail(c, "two declarations of a function")
			if s.type == nil || !s.type.complete || t.kind != .Array || t.count >= 0 do s.type = t
			if link != name do s.link = link
			s.kind = t.kind == .Func ? .Func : .Var
			s.thread = s.thread || st.thread
			s.saves, s.weak, s.odd = s.saves || saves, s.weak || weak, s.odd || odd
			if t.kind == .Func {
				if cc_peek(c) == "{" {
					start := c.i
					cc_skip(c)
					if c.bad != "" do return
					body := c.toks[start:c.i]
					if define {
						if st.static_ && cc_is_local_inline(c, s) {
							cc_fail(c, "a function that's also in a header")
							return
						}
						s.params = params
						cc_function(c, s, body, true)
						if starts && c.bad == "" do append(&c.obj.starts, s.link)
					} else {
						if !st.static_ {
							// `extern inline` in a header: the library has it.
							return
						}
						s.body, s.params = body, params
					}
					return
				}
				if c.attr_alias != "" {
					if !define {
						cc_fail(c, "an alias")
						return
					}
					cc_alias(c, s.link, c.attr_alias)
				}
			} else if cc_peek(c) == "=" || st.static_ || !st.extern_ && define {
				if define {
					if s.thread {
						cc_fail(c, "a thread's own data")
						return
					}
					// What the rest of the program declares loses its `static` when the C is split.
					_, _, shown := cc_lookup(c, name, 0)
					global := shown || !st.static_
					if !global do append(&c.unit_names, name)
					cc_data(c, s, st.const_, global)
					if c.bad != "" || !cc_take(c, ",") do break
					continue
				}
				s.static_data, s.constant = st.static_, st.const_
				start := c.i
				for c.i < len(c.toks) && cc_peek(c) != ";" {
					if cc_peek(c) == "{" || cc_peek(c) == "(" do cc_skip(c)
					else do c.i += 1
				}
				if st.static_ do s.body = c.toks[start:min(c.i+1, len(c.toks))]
			}
		}
		if !cc_take(c, ",") do break
	}
	cc_want(c, ";")
}

cc_is_local_inline :: proc(c: ^CC, s: ^CC_Sym) -> bool {return s.body != nil}

cc_assert :: proc(c: ^CC) {
	c.i += 1
	cc_want(c, "(")
	e := cc_cond(c)
	ok := cc_constant(c, e) != 0
	if cc_take(c, ",") do for cc_next_kind(c) == .Str do c.i += 1
	cc_want(c, ")")
	cc_want(c, ";")
	if !ok do cc_fail(c, "an assertion that's false")
}

// --- expressions, with their types ---

cc_node :: proc(op: CC_Op, t: ^CC_Type, a: ^CC_Node = nil, b: ^CC_Node = nil) -> ^CC_Node {
	n := new(CC_Node)
	n.op, n.type, n.a, n.b = op, t, a, b
	return n
}
cc_int :: proc(c: ^CC, value: i64, kind := CC_Kind.I32) -> ^CC_Node {
	n := cc_node(.Int, c.basic[kind])
	n.value = value
	return n
}
cc_nothing :: proc(c: ^CC, why: string) -> ^CC_Node {
	cc_fail(c, why)
	return cc_int(c, 0)
}
cc_is_int :: proc(t: ^CC_Type) -> bool {return t.kind >= .Bool && t.kind <= .U64}
cc_is_float :: proc(t: ^CC_Type) -> bool {return t.kind == .F32 || t.kind == .F64}
cc_is_big :: proc(t: ^CC_Type) -> bool {return t.kind == .Struct || t.kind == .Union}
cc_is_unsigned :: proc(t: ^CC_Type) -> bool {
	#partial switch t.kind { case .Bool, .U8, .U16, .U32, .U64, .Ptr: return true }
	return false
}

cc_decay :: proc(c: ^CC, n: ^CC_Node) -> ^CC_Node {
	if n.type.kind == .Array do return cc_node(.Addr, cc_pointer(c, n.type.base), n)
	if n.type.kind == .Func do return cc_node(.Addr, cc_pointer(c, n.type), n)
	return n
}

cc_truncate :: proc(v: i64, k: CC_Kind) -> i64 {
	#partial switch k {
	case .Bool: return v != 0 ? 1 : 0
	case .I8: return i64(i8(v))
	case .U8: return i64(u8(v))
	case .I16: return i64(i16(v))
	case .U16: return i64(u16(v))
	case .I32: return i64(i32(v))
	case .U32: return i64(u32(v))
	}
	return v
}

cc_cast :: proc(c: ^CC, n: ^CC_Node, t: ^CC_Type) -> ^CC_Node {
	n := cc_decay(c, n)
	if n.type == t || n.type.kind == t.kind && !cc_is_big(t) && t.kind != .Ptr do return n
	if t.kind == .Void do return cc_node(.Cast, t, n)
	if cc_is_big(t) || cc_is_big(n.type) {
		if cc_same(t, n.type) do return n
		return cc_nothing(c, "a cast of a struct")
	}
	if n.type.kind == .Void || t.odd || n.type.odd || t.kind == .Array || t.kind == .Func do return cc_nothing(c, "a cast")
	if t.kind == .Ptr && cc_is_float(n.type) || cc_is_float(t) && n.type.kind == .Ptr do return cc_nothing(c, "a cast of a pointer")
	if n.op == .Int && !cc_is_float(t) {
		r := cc_node(.Int, t)
		r.value = cc_truncate(n.value, t.kind)
		return r
	}
	return cc_node(.Cast, t, n)
}

cc_same :: proc(a, b: ^CC_Type) -> bool {
	if a == b do return true
	if a.kind != b.kind do return false
	#partial switch a.kind {
	case .Ptr: return cc_same(a.base, b.base)
	case .Array: return a.count == b.count && cc_same(a.base, b.base)
	case .Struct, .Union: return false
	case .Func:
		if a.variadic != b.variadic || len(a.params) != len(b.params) || !cc_same(a.base, b.base) do return false
		for p, i in a.params do if !cc_same(p, b.params[i]) do return false
		return true
	}
	return true
}

cc_promote :: proc(c: ^CC, n: ^CC_Node) -> ^CC_Node {
	n := cc_decay(c, n)
	if n.type.kind >= .Bool && n.type.kind < .I32 do return cc_cast(c, n, c.basic[.I32])
	return n
}

cc_balance :: proc(c: ^CC, a, b: ^CC_Node) -> (^CC_Node, ^CC_Node, ^CC_Type) {
	a, b := cc_promote(c, a), cc_promote(c, b)
	if !(cc_is_int(a.type) || cc_is_float(a.type)) || !(cc_is_int(b.type) || cc_is_float(b.type)) {
		cc_fail(c, "arithmetic on these types")
		return a, b, c.basic[.I32]
	}
	k := max(a.type.kind, b.type.kind) // the order of the kinds is C's order of ranks
	t := c.basic[k]
	return cc_cast(c, a, t), cc_cast(c, b, t), t
}

cc_scaled :: proc(c: ^CC, n: ^CC_Node, p: ^CC_Type) -> ^CC_Node {
	size := p.base.kind == .Void ? 1 : cc_size(c, p.base)
	n := cc_cast(c, n, c.basic[.I64])
	if n.op == .Int do return cc_int(c, n.value * i64(size), .I64)
	return size == 1 ? n : cc_node(.Mul, c.basic[.I64], n, cc_int(c, i64(size), .I64))
}

cc_binary_of :: proc(c: ^CC, op: CC_Op, a, b: ^CC_Node) -> ^CC_Node {
	a, b := cc_decay(c, a), cc_decay(c, b)
	int_ := c.basic[.I32]
	#partial switch op {
	case .And_Also, .Or_Else: return cc_node(op, int_, cc_test(c, a), cc_test(c, b))
	case .Add:
		if b.type.kind == .Ptr do a, b = b, a
		if a.type.kind == .Ptr {
			if !cc_is_int(b.type) do return cc_nothing(c, "a sum")
			return cc_node(.Add, a.type, a, cc_scaled(c, b, a.type))
		}
	case .Sub:
		if a.type.kind == .Ptr && b.type.kind == .Ptr {
			size := a.type.base.kind == .Void ? 1 : cc_size(c, a.type.base)
			d := cc_node(.Sub, c.basic[.I64], cc_cast(c, a, c.basic[.I64]), cc_cast(c, b, c.basic[.I64]))
			return size == 1 ? d : cc_node(.Div, c.basic[.I64], d, cc_int(c, i64(size), .I64))
		}
		if a.type.kind == .Ptr {
			if !cc_is_int(b.type) do return cc_nothing(c, "a difference")
			return cc_node(.Sub, a.type, a, cc_scaled(c, b, a.type))
		}
	case .Eq, .Ne, .Lt, .Le:
		if a.type.kind == .Ptr || b.type.kind == .Ptr {
			p := a.type.kind == .Ptr ? a.type : b.type
			return cc_node(op, int_, cc_cast(c, a, p), cc_cast(c, b, p))
		}
		x, y, _ := cc_balance(c, a, b)
		return cc_node(op, int_, x, y)
	case .Shl, .Shr:
		x, y := cc_promote(c, a), cc_promote(c, b)
		if !cc_is_int(x.type) || !cc_is_int(y.type) do return cc_nothing(c, "a shift")
		return cc_fold(c, cc_node(op, x.type, x, y))
	}
	x, y, t := cc_balance(c, a, b)
	if cc_is_float(t) && op != .Add && op != .Sub && op != .Mul && op != .Div do return cc_nothing(c, "an operator on floats")
	return cc_fold(c, cc_node(op, t, x, y))
}

cc_fold :: proc(c: ^CC, n: ^CC_Node) -> ^CC_Node {
	if v, ok := cc_value(n); ok do return cc_int(c, v, n.type.kind)
	return n
}

// The value of a constant, or not ok.
cc_value :: proc(n: ^CC_Node) -> (v: i64, ok: bool) {
	if !cc_is_int(n.type) do return
	if n.op == .Int do return n.value, true
	if n.op == .Cond {
		t := cc_value(n.a) or_return
		return cc_value(t != 0 ? n.b : n.c)
	}
	if n.a == nil || !cc_is_int(n.a.type) do return
	a := cc_value(n.a) or_return
	b: i64
	#partial switch n.op {
	case .And_Also: if a == 0 do return 0, true
	case .Or_Else: if a != 0 do return 1, true
	}
	if n.b != nil do b = cc_value(n.b) or_return
	unsigned := cc_is_unsigned(n.a.type)
	narrow := n.type.size == 4
	#partial switch n.op {
	case .Cast: v = a
	case .Neg: v = -a
	case .Inv: v = ~a
	case .Not: v = a == 0 ? 1 : 0
	case .Add: v = a + b
	case .Sub: v = a - b
	case .Mul: v = a * b
	case .Div, .Mod:
		if b == 0 || b == -1 do return
		if unsigned do v = n.op == .Div ? i64(u64(a) / u64(b)) : i64(u64(a) % u64(b))
		else do v = n.op == .Div ? a / b : a % b
	case .And: v = a & b
	case .Or: v = a | b
	case .Xor: v = a ~ b
	case .Shl, .Shr:
		if b < 0 || b >= (narrow ? 32 : 64) do return
		v = n.op == .Shl ? i64(u64(a) << u64(b)) : unsigned ? i64(u64(a) >> u64(b)) : a >> u64(b)
	case .Eq: v = a == b ? 1 : 0
	case .Ne: v = a != b ? 1 : 0
	case .Lt: v = (unsigned ? u64(a) < u64(b) : a < b) ? 1 : 0
	case .Le: v = (unsigned ? u64(a) <= u64(b) : a <= b) ? 1 : 0
	case .And_Also, .Or_Else: v = b != 0 ? 1 : 0
	case: return
	}
	return cc_truncate(v, n.type.kind), true
}

cc_constant :: proc(c: ^CC, n: ^CC_Node) -> i64 {
	v, ok := cc_value(n)
	if !ok do cc_fail(c, "a constant")
	return v
}

// Something that's tested against nought.
cc_test :: proc(c: ^CC, n: ^CC_Node) -> ^CC_Node {
	n := cc_decay(c, n)
	if !cc_is_int(n.type) && !cc_is_float(n.type) && n.type.kind != .Ptr do cc_fail(c, "a condition")
	return n
}

cc_expr :: proc(c: ^CC) -> ^CC_Node {
	n := cc_assign(c)
	for cc_take(c, ",") {
		b := cc_decay(c, cc_assign(c))
		n = cc_node(.Comma, b.type, n, b)
	}
	return n
}

cc_is_place :: proc(n: ^CC_Node) -> bool {
	#partial switch n.op {
	case .Var: return n.sym.kind == .Var
	case .Deref: return true
	case .Member: return cc_is_place(n.a) || cc_is_big(n.a.type)
	case .Init: return true
	}
	return false
}

cc_assign :: proc(c: ^CC) -> ^CC_Node {
	a := cc_cond(c)
	op := CC_Op.Int
	switch cc_peek(c) {
	case "=":
		c.i += 1
		b := cc_assign(c)
		if !cc_is_place(a) || a.type.kind == .Array do return cc_nothing(c, "an assignment")
		return cc_node(.Assign, a.type, a, cc_cast(c, b, a.type))
	case "+=": op = .Add
	case "-=": op = .Sub
	case "*=": op = .Mul
	case "/=": op = .Div
	case "%=": op = .Mod
	case "&=": op = .And
	case "|=": op = .Or
	case "^=": op = .Xor
	case "<<=": op = .Shl
	case ">>=": op = .Shr
	case: return a
	}
	c.i += 1
	return cc_update(c, .Update, op, a, cc_assign(c))
}

// `a op= b`, with `a` worked out once: `d` is the new value, where `a`'s old one is the node `c`.
cc_update :: proc(c: ^CC, as: CC_Op, op: CC_Op, a, b: ^CC_Node) -> ^CC_Node {
	if !cc_is_place(a) || cc_is_big(a.type) || a.type.kind == .Array do return cc_nothing(c, "an update")
	n := cc_node(as, a.type, a)
	n.how = op
	old := new(CC_Sym)
	old.kind, old.type, old.local = .Var, a.type, true
	n.c = cc_node(.Var, a.type)
	n.c.sym = old
	// The other side goes first, as clang does it, in a local of its own.
	right := cc_decay(c, b)
	if right.op != .Int {
		s := new(CC_Sym)
		s.kind, s.type, s.local = .Var, right.type, true
		v := cc_node(.Var, right.type)
		v.sym = s
		n.b = cc_node(.Assign, right.type, v, right)
		right = v
	}
	n.d = cc_cast(c, cc_binary_of(c, op, n.c, right), a.type)
	return n
}

cc_cond :: proc(c: ^CC) -> ^CC_Node {
	a := cc_binary(c, 0)
	if !cc_take(c, "?") do return a
	a = cc_test(c, a)
	if cc_peek(c) == ":" do return cc_nothing(c, "a ?: b")
	b := cc_decay(c, cc_expr(c))
	cc_want(c, ":")
	d := cc_decay(c, cc_cond(c))
	t := b.type
	switch {
	case b.type.kind == .Void || d.type.kind == .Void: t = c.basic[.Void]
	case cc_is_big(b.type): if !cc_same(b.type, d.type) do return cc_nothing(c, "a ? b : c of structs")
	case b.type.kind == .Ptr && d.type.kind == .Ptr: if b.op == .Int && b.type.base.kind == .Void || d.type.base.kind == .Void && d.op != .Int do t = d.type
	case b.type.kind == .Ptr:
	case d.type.kind == .Ptr: t = d.type
	case: b, d, t = cc_balance(c, b, d)
	}
	if t.kind != .Void do b, d = cc_cast(c, b, t), cc_cast(c, d, t)
	n := cc_node(.Cond, t, a, b)
	n.c = d
	return n
}

CC_LEVELS :: 10
cc_operator :: proc(text: string) -> (op: CC_Op, level: int, swap: bool) {
	switch text {
	case "||": return .Or_Else, 0, false
	case "&&": return .And_Also, 1, false
	case "|": return .Or, 2, false
	case "^": return .Xor, 3, false
	case "&": return .And, 4, false
	case "==": return .Eq, 5, false
	case "!=": return .Ne, 5, false
	case "<": return .Lt, 6, false
	case "<=": return .Le, 6, false
	case ">": return .Lt, 6, true
	case ">=": return .Le, 6, true
	case "<<": return .Shl, 7, false
	case ">>": return .Shr, 7, false
	case "+": return .Add, 8, false
	case "-": return .Sub, 8, false
	case "*": return .Mul, 9, false
	case "/": return .Div, 9, false
	case "%": return .Mod, 9, false
	}
	return .Int, -1, false
}

cc_binary :: proc(c: ^CC, level: int) -> ^CC_Node {
	a := cc_unary(c)
	for c.bad == "" && cc_next_kind(c) == .Punct {
		op, at, swap := cc_operator(cc_peek(c))
		if at < level do break
		c.i += 1
		b := cc_binary(c, at+1)
		// `a > b` is `b < a`, which works the two out in the other order. That only shows if both do something.
		if swap {
			if !cc_quiet(a) || !cc_quiet(b) {
				if cc_is_float(cc_decay(c, a).type) || cc_is_float(cc_decay(c, b).type) {
					if !cc_quiet(a) && !cc_quiet(b) do return cc_nothing(c, "a comparison of two calls")
				} else {
					a = cc_node(.Not, c.basic[.I32], cc_binary_of(c, op == .Lt ? .Le : .Lt, a, b))
					continue
				}
			}
			a = cc_binary_of(c, op, b, a)
		} else do a = cc_binary_of(c, op, a, b)
	}
	return a
}

// Whether working it out changes nothing.
cc_quiet :: proc(n: ^CC_Node) -> bool {
	if n == nil do return true
	#partial switch n.op {
	case .Assign, .Update, .Post, .Call, .Statements, .Add_Fails, .Sub_Fails, .Mul_Fails, .Init, .Clear, .Trap: return false
	}
	for x in n.list do if !cc_quiet(x) do return false
	return cc_quiet(n.a) && cc_quiet(n.b) && cc_quiet(n.c) && cc_quiet(n.d)
}

cc_unary :: proc(c: ^CC) -> ^CC_Node {
	if c.bad != "" do return cc_int(c, 0)
	w := cc_peek(c)
	if cc_next_kind(c) == .Punct do switch w {
	case "&":
		c.i += 1
		a := cc_unary(c)
		if a.op == .Deref do return cc_cast(c, a.a, cc_pointer(c, a.type))
		if a.type.kind != .Func && !cc_is_place(a) do return cc_nothing(c, "an address")
		return cc_node(.Addr, cc_pointer(c, a.type), a)
	case "*":
		c.i += 1
		return cc_deref(c, cc_unary(c))
	case "+":
		c.i += 1
		return cc_promote(c, cc_unary(c))
	case "-", "~":
		c.i += 1
		a := cc_promote(c, cc_unary(c))
		if !cc_is_int(a.type) && (w == "~" || !cc_is_float(a.type)) do return cc_nothing(c, "an operand")
		if a.op == .Float {
			a.float = -a.float
			return a
		}
		return cc_fold(c, cc_node(w == "-" ? .Neg : .Inv, a.type, a))
	case "!":
		c.i += 1
		return cc_fold(c, cc_node(.Not, c.basic[.I32], cc_test(c, cc_unary(c))))
	case "++", "--":
		c.i += 1
		return cc_update(c, .Update, w == "++" ? .Add : .Sub, cc_unary(c), cc_int(c, 1))
	case "(":
		if cc_is_type(c, 1) {
			c.i += 1
			t := cc_type_name(c)
			cc_want(c, ")")
			if cc_peek(c) == "{" do return cc_postfix(c, cc_literal(c, t))
			return cc_cast(c, cc_unary(c), t)
		}
	}
	switch w {
	case "__extension__":
		c.i += 1
		return cc_unary(c)
	case "sizeof", "_Alignof", "__alignof__":
		c.i += 1
		t: ^CC_Type
		if cc_peek(c) == "(" && cc_is_type(c, 1) {
			c.i += 1
			t = cc_type_name(c)
			cc_want(c, ")")
		} else do t = cc_unary(c).type
		size := cc_size(c, t)
		return cc_int(c, i64(w == "sizeof" ? size : t.align), .U64)
	}
	return cc_postfix(c, cc_primary(c))
}

cc_deref :: proc(c: ^CC, a: ^CC_Node) -> ^CC_Node {
	a := cc_decay(c, a)
	if a.type.kind != .Ptr do return cc_nothing(c, "a dereference")
	if a.type.base.kind == .Func do return cc_node(.Deref, a.type.base, a)
	if a.op == .Addr && cc_same(a.a.type, a.type.base) do return a.a
	if a.type.base.kind == .Void do return cc_nothing(c, "a dereference of void")
	_ = cc_size(c, a.type.base)
	return cc_node(.Deref, a.type.base, a)
}

cc_member :: proc(t: ^CC_Type, name: string) -> (f: CC_Field, ok: bool) {
	for it in t.fields {
		if it.name == name do return it, true
		if it.name == "" && cc_is_big(it.type) {
			if inner, found := cc_member(it.type, name); found {
				inner.offset += it.offset
				return inner, true
			}
		}
	}
	return
}

cc_postfix :: proc(c: ^CC, from: ^CC_Node) -> ^CC_Node {
	n := from
	for c.bad == "" && cc_next_kind(c) == .Punct {
		switch cc_peek(c) {
		case "[":
			c.i += 1
			index := cc_expr(c)
			cc_want(c, "]")
			n = cc_deref(c, cc_binary_of(c, .Add, n, index))
		case ".", "->":
			if cc_peek(c) == "->" do n = cc_deref(c, n)
			c.i += 1
			name := cc_peek(c)
			c.i += 1
			if !cc_is_big(n.type) do return cc_nothing(c, "a member of something else")
			_ = cc_size(c, n.type)
			f, ok := cc_member(n.type, name)
			if !ok do return cc_nothing(c, strings.concatenate({"no member ", name}))
			n = cc_node(.Member, f.type, n)
			n.value = i64(f.offset)
		case "++", "--": 
			how: CC_Op = cc_peek(c) == "++" ? .Add : .Sub
			c.i += 1
			n = cc_update(c, .Post, how, n, cc_int(c, 1))
		case "(": n = cc_call(c, n)
		case: return n
		}
	}
	return n
}

cc_call :: proc(c: ^CC, f: ^CC_Node) -> ^CC_Node {
	c.i += 1
	t := f.type
	if t.kind == .Ptr do t = t.base
	if t.kind != .Func do return cc_nothing(c, "a call of something else")
	if t.base.odd do return cc_nothing(c, "a call's result")
	n := cc_node(.Call, t.base, f.op == .Deref && f.type.kind == .Func ? f.a : cc_decay(c, f))
	if f.op == .Var && f.sym.kind == .Func do n.sym = f.sym
	for c.bad == "" && cc_peek(c) != ")" {
		a := cc_decay(c, cc_assign(c))
		i := len(n.list)
		if i < len(t.params) do a = cc_cast(c, a, t.params[i])
		else if t.variadic || t.unspecified {
			a = cc_promote(c, a)
			if a.type.kind == .F32 do a = cc_cast(c, a, c.basic[.F64])
		} else do return cc_nothing(c, "too many arguments")
		if a.type.kind == .Void do return cc_nothing(c, "an argument of type void")
		if cc_is_big(a.type) do _ = cc_size(c, a.type)
		append(&n.list, a)
		if !cc_take(c, ",") do break
	}
	cc_want(c, ")")
	if len(n.list) < len(t.params) do return cc_nothing(c, "too few arguments")
	if cc_is_big(n.type) do _ = cc_size(c, n.type)
	if n.sym != nil do cc_need(c, n.sym)
	return n
}

cc_string :: proc(c: ^CC, text: string) -> string {
	b := strings.builder_make()
	inner := text[1:len(text)-1]
	for i := 0; i < len(inner); i += 1 {
		if inner[i] != '\\' {
			strings.write_byte(&b, inner[i])
			continue
		}
		i += 1
		switch inner[i] {
		case 'n': strings.write_byte(&b, '\n')
		case 't': strings.write_byte(&b, '\t')
		case 'r': strings.write_byte(&b, '\r')
		case 'a': strings.write_byte(&b, 7)
		case 'b': strings.write_byte(&b, 8)
		case 'f': strings.write_byte(&b, 12)
		case 'v': strings.write_byte(&b, 11)
		case 'e': strings.write_byte(&b, 27)
		case '\\', '"', '\'', '?': strings.write_byte(&b, inner[i])
		case '0'..='7':
			v := 0
			n := 0
			for ; n < 3 && i+n < len(inner) && inner[i+n] >= '0' && inner[i+n] <= '7'; n += 1 do v = v*8 + int(inner[i+n]-'0')
			strings.write_byte(&b, u8(v))
			i += n-1
		case 'x':
			v := 0
			n := 1
			for ; i+n < len(inner); n += 1 {
				ch := inner[i+n]
				d := ch >= '0' && ch <= '9' ? int(ch-'0') : ch >= 'a' && ch <= 'f' ? int(ch-'a')+10 : ch >= 'A' && ch <= 'F' ? int(ch-'A')+10 : -1
				if d < 0 do break
				v = v*16 + d
			}
			strings.write_byte(&b, u8(v))
			i += n-1
		case: cc_fail(c, "an escape")
		}
	}
	return strings.to_string(b)
}

cc_primary :: proc(c: ^CC) -> ^CC_Node {
	if c.i >= len(c.toks) do return cc_nothing(c, "the end")
	t := c.toks[c.i]
	c.i += 1
	#partial switch t.kind {
	case .Int:
		digits := strings.trim_right(t.text, "uUlL")
		suffix := t.text[len(digits):]
		base := 10
		if strings.has_prefix(digits, "0x") || strings.has_prefix(digits, "0X") do base, digits = 16, digits[2:]
		else if strings.has_prefix(digits, "0b") do base, digits = 2, digits[2:]
		else if len(digits) > 1 && digits[0] == '0' do base, digits = 8, digits[1:]
		v, ok := strconv.parse_u64_of_base(digits, base)
		if !ok do return cc_nothing(c, "a number")
		unsigned := strings.contains_any(suffix, "uU")
		long := strings.contains_any(suffix, "lL")
		kind: CC_Kind
		switch {
		case !unsigned && !long && v <= 0x7fffffff: kind = .I32
		case !long && v <= 0xffffffff && (unsigned || base != 10): kind = .U32
		case !unsigned && v <= 0x7fffffffffffffff: kind = .I64
		case: kind = .U64
		}
		return cc_int(c, i64(v), kind)
	case .Float:
		text := strings.trim_right(t.text, "fFlL")
		if strings.has_prefix(text, "0x") || strings.has_suffix(t.text, "l") || strings.has_suffix(t.text, "L") do return cc_nothing(c, "a float")
		v, ok := strconv.parse_f64(text)
		if !ok do return cc_nothing(c, "a float")
		n := cc_node(.Float, c.basic[strings.has_suffix(t.text, "f") || strings.has_suffix(t.text, "F") ? .F32 : .F64])
		n.float = v
		return n
	case .Char:
		text := cc_string(c, t.text)
		if len(text) != 1 do return cc_nothing(c, "a character")
		return cc_int(c, i64(i8(text[0])))
	case .Str:
		b := strings.builder_make()
		strings.write_string(&b, cc_string(c, t.text))
		for cc_next_kind(c) == .Str {
			strings.write_string(&b, cc_string(c, c.toks[c.i].text))
			c.i += 1
		}
		n := cc_node(.Str, new(CC_Type))
		n.text = strings.to_string(b)
		n.type.kind, n.type.base, n.type.count, n.type.size, n.type.align, n.type.complete = .Array, c.basic[.I8], len(n.text)+1, len(n.text)+1, 1, true
		return n
	case .Punct:
		if t.text != "(" do return cc_nothing(c, strings.concatenate({"an expression at ", t.text}))
		if cc_peek(c) == "{" {
			if len(c.scopes) == 0 do return cc_nothing(c, "statements outside a function")
			n := cc_node(.Statements, c.basic[.Void], cc_block(c))
			if len(n.a.list) > 0 {
				last := n.a.list[len(n.a.list)-1]
				if last.op == .Expr {
					last.a = cc_decay(c, last.a)
					n.type = last.a.type
				}
			}
			cc_want(c, ")")
			return n
		}
		n := cc_expr(c)
		cc_want(c, ")")
		return n
	case .Name:
		if strings.has_prefix(t.text, "__builtin_") || strings.has_prefix(t.text, "__atomic_") || strings.has_prefix(t.text, "__c11_atomic_") || t.text == "_Generic" || cc_peek(c) == "(" && strings.has_prefix(t.text, "offsetof") {
			if n := cc_builtin(c, t.text); n != nil || c.bad != "" do return n != nil ? n : cc_int(c, 0)
		}
		name := strings.trim_prefix(t.text, "__builtin_")
		s := cc_find(c, name)
		if s == nil do return cc_nothing(c, strings.concatenate({"unknown ", name}))
		#partial switch s.kind {
		case .Const:
			if s.odd do return cc_nothing(c, "a wide enum")
			return cc_int(c, s.value, s.type.kind)
		case .Typedef: return cc_nothing(c, "a type as a value")
		}
		if s.text != nil do return s.text
		if s.odd do return cc_nothing(c, strings.concatenate({"an attribute of ", name}))
		if s.static_data {
			// Each object has its own, which nothing can tell if it never changes.
			if !s.constant || s.thread do return cc_nothing(c, strings.concatenate({"a header's data ", name}))
			cc_need_data(c, s)
		}
		if s.kind == .Func && s.body != nil && cc_peek(c) != "(" do cc_need(c, s)
		n := cc_node(.Var, s.type)
		n.sym = s
		return n
	}
	return cc_nothing(c, "an expression")
}

// nil if it's a library function by its plain name.
cc_builtin :: proc(c: ^CC, name: string) -> ^CC_Node {
	switch name {
	case "__builtin_memcpy", "__builtin_memset", "__builtin_memmove", "__builtin_memcmp", "__builtin_strlen", "__builtin_trunc", "__builtin_round", "__builtin_floor", "__builtin_ceil",
	     "__builtin_sqrt", "__builtin_abort", "__builtin_fabs", "__builtin_log", "__builtin_exp", "__builtin_pow", "__builtin_fmod": return nil
	}
	cc_want(c, "(")
	switch name {
	case "__builtin_expect":
		a := cc_cast(c, cc_assign(c), c.basic[.I64])
		cc_want(c, ",")
		_ = cc_assign(c)
		cc_want(c, ")")
		return a
	case "offsetof", "__builtin_offsetof":
		t := cc_type_name(c)
		cc_want(c, ",")
		at := 0
		_ = cc_size(c, t)
		for c.bad == "" {
			f, ok := cc_member(t, cc_peek(c))
			if !ok do return cc_nothing(c, "offsetof")
			at += f.offset
			t = f.type
			c.i += 1
			if !cc_take(c, ".") do break
			_ = cc_size(c, t)
		}
		cc_want(c, ")")
		return cc_int(c, i64(at), .U64)
	case "_Generic":
		// glibc's, around a search that gives `const` back for what's `const`: either way it's the same call. Any other is a question about
		// types, which a program's own C is held to, and clang says what's wrong there.
		_ = cc_cond(c)
		cc_want(c, ",")
		if cc_peek(c) != "const" || cc_peek(c, 1) != "void" do return cc_nothing(c, "_Generic")
		_ = cc_type_name(c)
		cc_want(c, ":")
		_ = cc_assign(c)
		cc_want(c, ",")
		cc_want(c, "default")
		cc_want(c, ":")
		n := cc_decay(c, cc_assign(c))
		cc_want(c, ")")
		if n.type.kind != .Ptr do return cc_nothing(c, "_Generic")
		return n
	case "__c11_atomic_store", "__c11_atomic_exchange", "__c11_atomic_fetch_add", "__c11_atomic_fetch_sub", "__atomic_store_n", "__atomic_exchange_n", "__atomic_fetch_add", "__atomic_fetch_sub":
		p := cc_decay(c, cc_assign(c))
		cc_want(c, ",")
		v := cc_decay(c, cc_assign(c))
		cc_want(c, ",")
		_ = cc_constant(c, cc_cond(c)) // all as the strictest
		cc_want(c, ")")
		adds := strings.contains(name, "fetch")
		if c.bad != "" || p.type.kind != .Ptr || p.type.base.odd || !cc_is_int(p.type.base) && (adds || p.type.base.kind != .Ptr) || adds && p.type.base.kind == .Bool do return cc_nothing(c, "an atomic operation")
		v = cc_cast(c, v, p.type.base)
		if strings.has_suffix(name, "_sub") do v = cc_cast(c, cc_binary_of(c, .Sub, cc_int(c, 0), v), p.type.base)
		n := cc_node(adds ? .Swap_Add : .Swap, p.type.base, p, v)
		if strings.contains(name, "store") do return cc_node(.Cast, c.basic[.Void], n)
		return n
	case "__c11_atomic_compare_exchange_strong", "__c11_atomic_compare_exchange_weak":
		p := cc_decay(c, cc_assign(c))
		cc_want(c, ",")
		expected := cc_decay(c, cc_assign(c))
		cc_want(c, ",")
		v := cc_decay(c, cc_assign(c))
		for _ in 0 ..< 2 {
			cc_want(c, ",")
			_ = cc_constant(c, cc_cond(c))
		}
		cc_want(c, ")")
		if c.bad != "" || p.type.kind != .Ptr || p.type.base.odd || !cc_is_int(p.type.base) && p.type.base.kind != .Ptr || expected.type.kind != .Ptr || expected.type.base.size != p.type.base.size do return cc_nothing(c, "an atomic operation")
		n := cc_node(.Cas, c.basic[.Bool], p, expected)
		n.c = cc_cast(c, v, p.type.base)
		return n
	case "__atomic_load_n", "__c11_atomic_load":
		p := cc_decay(c, cc_assign(c))
		cc_want(c, ",")
		_ = cc_constant(c, cc_cond(c)) // a load is ordered as it has to be anyway
		cc_want(c, ")")
		if p.type.kind != .Ptr || p.type.base.size > 8 || cc_is_big(p.type.base) || p.type.base.odd do return cc_nothing(c, "an atomic load")
		return cc_node(.Deref, p.type.base, p)
	case "__builtin_types_compatible_p":
		a := cc_type_name(c)
		cc_want(c, ",")
		b := cc_type_name(c)
		cc_want(c, ")")
		return cc_int(c, cc_same(a, b) ? 1 : 0)
	case "__builtin_unreachable", "__builtin_trap":
		cc_want(c, ")")
		return cc_node(.Trap, c.basic[.Void])
	case "__builtin_isfinite":
		a := cc_decay(c, cc_assign(c))
		cc_want(c, ")")
		if !cc_is_float(a.type) do return cc_nothing(c, "isfinite")
		return cc_node(.Finite, c.basic[.I32], cc_cast(c, a, c.basic[.F64]))
	case "__builtin_isnan":
		a := cc_decay(c, cc_assign(c))
		cc_want(c, ")")
		if !cc_is_float(a.type) || !cc_quiet(a) do return cc_nothing(c, "isnan")
		return cc_node(.Ne, c.basic[.I32], a, a)
	case "__builtin_inf", "__builtin_huge_val", "__builtin_inff", "__builtin_nanf", "__builtin_nan":
		if strings.has_prefix(name, "__builtin_nan") {
			if cc_next_kind(c) != .Str || c.toks[c.i].text != `""` do return cc_nothing(c, "a NaN")
			c.i += 1
		}
		cc_want(c, ")")
		n := cc_node(.Float, c.basic[strings.has_suffix(name, "f") && name != "__builtin_inf" ? .F32 : .F64])
		n.float = strings.has_prefix(name, "__builtin_nan") ? math.nan_f64() : math.inf_f64(1)
		return n
	case "__builtin_add_overflow", "__builtin_sub_overflow", "__builtin_mul_overflow":
		a := cc_decay(c, cc_assign(c))
		cc_want(c, ",")
		b := cc_decay(c, cc_assign(c))
		cc_want(c, ",")
		out := cc_decay(c, cc_assign(c))
		cc_want(c, ")")
		if out.type.kind != .Ptr || !cc_is_int(out.type.base) || out.type.base.kind == .Bool do return cc_nothing(c, "an overflow check")
		t := out.type.base
		// Both are the result's type, or constants that fit in it.
		fits :: proc(c: ^CC, n: ^CC_Node, t: ^CC_Type) -> (^CC_Node, bool) {
			if n.type.kind == t.kind do return n, true
			if n.op == .Int && cc_is_unsigned(n.type) == cc_is_unsigned(t) && cc_truncate(n.value, t.kind) == n.value do return cc_cast(c, n, t), true
			if n.op == .Int && n.value >= 0 && cc_truncate(n.value, t.kind) == n.value && n.type.kind != .U64 do return cc_cast(c, n, t), true
			return n, false
		}
		x, x_ok := fits(c, a, t)
		y, y_ok := fits(c, b, t)
		if !x_ok || !y_ok do return cc_nothing(c, "an overflow check of mixed types")
		n := cc_node(name == "__builtin_add_overflow" ? .Add_Fails : name == "__builtin_sub_overflow" ? .Sub_Fails : .Mul_Fails, c.basic[.Bool], x, y)
		n.c = out
		return n
	}
	return cc_nothing(c, name)
}

// --- initial values ---

cc_literal :: proc(c: ^CC, t: ^CC_Type) -> ^CC_Node {
	if len(c.scopes) == 0 do return cc_nothing(c, "a literal outside a function")
	s := new(CC_Sym)
	s.kind, s.type, s.local = .Var, t, true
	v := cc_node(.Var, t)
	v.sym = s
	n := cc_node(.Init, t, v)
	cc_initial(c, v, n)
	v.type = s.type
	n.type = s.type
	return n
}

// How many values the braces ahead give.
cc_elements :: proc(c: ^CC) -> (n: int) {
	depth := 0
	given := false
	for at := c.i; at < len(c.toks); at += 1 {
		t := c.toks[at]
		if t.kind != .Punct {
			given = true
			continue
		}
		switch t.text {
		case "[": if depth == 1 && !given do cc_fail(c, "an array's size from its designators")
		case ",": if depth == 1 {
			n += 1
			given = false
			continue
		}
		case "}", ")", "]":
			depth -= 1
			if depth == 0 do return given ? n+1 : n
		}
		if t.text == "(" || t.text == "[" || t.text == "{" {
			depth += 1
			if depth == 1 do continue
		}
		given = true
	}
	cc_fail(c, "an array without a size")
	return
}

cc_initial :: proc(c: ^CC, v: ^CC_Node, n: ^CC_Node) {
	t := v.type
	if cc_peek(c) == "{" || t.kind == .Array {
		if t.kind == .Array && t.count < 0 {
			full := new(CC_Type)
			full^ = t^
			full.count, full.pointer = cc_next_kind(c) == .Str ? len(cc_string(c, c.toks[c.i].text))+1 : cc_elements(c), nil
			t, v.type, v.sym.type = full, full, full
		}
		_ = cc_size(c, t)
		append(&n.list, cc_node(.Clear, t, v))
	}
	cc_fill(c, v, n, true)
}

// Assignments to the parts of `v` that are given, which was cleared.
cc_fill :: proc(c: ^CC, v: ^CC_Node, n: ^CC_Node, outer: bool) {
	t := v.type
	part :: proc(c: ^CC, v: ^CC_Node, i: int) -> ^CC_Node {
		if v.type.kind == .Array {
			p := cc_node(.Member, v.type.base, v)
			p.value = i64(i * cc_size(c, v.type.base))
			return p
		}
		p := cc_node(.Member, v.type.fields[i].type, v)
		p.value = i64(v.type.fields[i].offset)
		return p
	}
	if t.kind == .Array && cc_next_kind(c) == .Str {
		text := cc_string(c, c.toks[c.i].text)
		c.i += 1
		if t.base.size != 1 || len(text) > t.count {
			cc_fail(c, "an array's text")
			return
		}
		for i in 0 ..< len(text) {
			append(&n.list, cc_node(.Assign, t.base, part(c, v, i), cc_int(c, cc_truncate(i64(text[i]), t.base.kind), t.base.kind)))
		}
		return
	}
	if t.kind != .Array && !cc_is_big(t) {
		braces := cc_take(c, "{")
		e := cc_assign(c)
		append(&n.list, cc_node(.Assign, t, v, cc_cast(c, e, t)))
		if braces {
			cc_take(c, ",")
			cc_want(c, "}")
		}
		return
	}
	if cc_peek(c) != "{" {
		if outer || cc_is_big(t) {
			at := c.i
			e := cc_assign(c)
			if cc_is_big(e.type) && cc_same(e.type, t) {
				append(&n.list, cc_node(.Assign, t, v, e))
				return
			}
			if c.bad != "" || outer {
				cc_fail(c, "a struct from something else")
				return
			}
			c.i = at
		}
		// `{0}` for a struct whose first field is one: the braces are left out.
		if cc_peek(c) == "0" && cc_peek(c, 1) == "}" {
			c.i += 1
			return
		}
		cc_fail(c, "braces left out")
		return
	}
	cc_want(c, "{")
	_ = cc_size(c, t)
	i := 0
	for c.bad == "" && !cc_take(c, "}") {
		place := v
		if cc_peek(c) == "." || cc_peek(c) == "[" {
			first := true
			for c.bad == "" && cc_peek(c) != "=" {
				if cc_take(c, ".") {
					name := cc_peek(c)
					c.i += 1
					if !cc_is_big(place.type) {
						cc_fail(c, "a designator")
						return
					}
					_ = cc_size(c, place.type)
					f, ok := cc_member(place.type, name)
					if !ok {
						cc_fail(c, "a designator")
						return
					}
					if first do for it, k in place.type.fields do if it.name == name do i = k
					next := cc_node(.Member, f.type, place)
					next.value = i64(f.offset)
					place = next
				} else {
					cc_want(c, "[")
					k := int(cc_constant(c, cc_cond(c)))
					cc_want(c, "]")
					if place.type.kind != .Array || k < 0 || k >= place.type.count {
						cc_fail(c, "a designator")
						return
					}
					if first do i = k
					place = part(c, place, k)
				}
				first = false
			}
			cc_want(c, "=")
		} else {
			if i >= (t.kind == .Array ? t.count : t.kind == .Union ? min(1, len(t.fields)) : len(t.fields)) {
				cc_fail(c, "too many values")
				return
			}
			place = part(c, v, i)
		}
		cc_fill(c, place, n, false)
		i += 1
		if !cc_take(c, ",") && cc_peek(c) != "}" do cc_fail(c, "an initial value")
	}
}

// --- statements ---

cc_block :: proc(c: ^CC) -> ^CC_Node {
	n := cc_node(.Block, c.basic[.Void])
	cc_want(c, "{")
	append(&c.scopes, make(map[string]^CC_Sym))
	for c.bad == "" && !cc_take(c, "}") do cc_statement(c, n)
	pop(&c.scopes)
	return n
}

cc_one :: proc(c: ^CC) -> ^CC_Node {
	n := cc_node(.Block, c.basic[.Void])
	cc_statement(c, n)
	return n
}

cc_statement :: proc(c: ^CC, into: ^CC_Node) {
	void := c.basic[.Void]
	w := cc_peek(c)
	if c.i >= len(c.toks) {
		cc_fail(c, "the end in a block")
		return
	}
	switch w {
	case "{":
		append(&into.list, cc_block(c))
		return
	case ";":
		c.i += 1
		append(&into.list, cc_node(.Block, void))
		return
	case "_Static_assert":
		cc_assert(c)
		return
	case "if":
		c.i += 1
		cc_want(c, "(")
		n := cc_node(.If, void, cc_test(c, cc_expr(c)))
		cc_want(c, ")")
		n.b = cc_one(c)
		if cc_take(c, "else") do n.c = cc_one(c)
		append(&into.list, n)
		return
	case "while":
		c.i += 1
		cc_want(c, "(")
		n := cc_node(.While, void, cc_test(c, cc_expr(c)))
		cc_want(c, ")")
		n.b = cc_one(c)
		append(&into.list, n)
		return
	case "do":
		c.i += 1
		n := cc_node(.Do, void)
		n.b = cc_one(c)
		cc_want(c, "while")
		cc_want(c, "(")
		n.a = cc_test(c, cc_expr(c))
		cc_want(c, ")")
		cc_want(c, ";")
		append(&into.list, n)
		return
	case "for":
		c.i += 1
		cc_want(c, "(")
		append(&c.scopes, make(map[string]^CC_Sym))
		n := cc_node(.For, void)
		n.d = cc_node(.Block, void)
		if cc_peek(c) != ";" do cc_statement(c, n.d)
		else do c.i += 1
		if cc_peek(c) != ";" do n.a = cc_test(c, cc_expr(c))
		cc_want(c, ";")
		if cc_peek(c) != ")" do n.c = cc_expr(c)
		cc_want(c, ")")
		n.b = cc_one(c)
		pop(&c.scopes)
		append(&into.list, n)
		return
	case "switch":
		c.i += 1
		cc_want(c, "(")
		n := cc_node(.Switch, void, cc_promote(c, cc_expr(c)))
		if !cc_is_int(n.a.type) do cc_fail(c, "a switch")
		cc_want(c, ")")
		append(&c.switches, n)
		n.b = cc_one(c)
		pop(&c.switches)
		append(&into.list, n)
		return
	case "case", "default":
		c.i += 1
		if len(c.switches) == 0 {
			cc_fail(c, "a case")
			return
		}
		sw := c.switches[len(c.switches)-1]
		n := cc_node(w == "case" ? .Case : .Default, void)
		if w == "case" do n.value = cc_truncate(cc_constant(c, cc_cond(c)), sw.a.type.kind)
		cc_want(c, ":")
		append(&sw.list, n)
		append(&into.list, n)
		return
	case "break", "continue":
		c.i += 1
		cc_want(c, ";")
		append(&into.list, cc_node(w == "break" ? .Break : .Continue, void))
		return
	case "goto":
		c.i += 1
		n := cc_node(.Goto, void)
		n.text = cc_peek(c)
		c.i += 1
		cc_want(c, ";")
		append(&into.list, n)
		return
	case "return":
		c.i += 1
		n := cc_node(.Return, void)
		if cc_peek(c) != ";" {
			e := cc_expr(c)
			n.a = c.ret.kind == .Void ? e : cc_cast(c, e, c.ret)
		}
		cc_want(c, ";")
		append(&into.list, n)
		return
	}
	if cc_next_kind(c) == .Name && cc_peek(c, 1) == ":" {
		n := cc_node(.Label, void)
		n.text = w
		c.i += 2
		append(&into.list, n)
		return
	}
	if cc_is_type(c) {
		cc_local(c, into)
		return
	}
	n := cc_node(.Expr, void, cc_expr(c))
	cc_want(c, ";")
	append(&into.list, n)
}

cc_local :: proc(c: ^CC, into: ^CC_Node) {
	base, st := cc_base(c)
	if cc_take(c, ";") do return
	for c.bad == "" {
		name, t, _ := cc_declarator(c, base)
		link := name
		cc_attributes(c, &link)
		if st.static_ {
			if st.thread || t.kind != .Array || t.count >= 0 || t.base.kind != .I8 || cc_peek(c) != "=" || cc_next_kind_after(c) != .Str {
				// Data of its own, which the function's code has the address of.
				s := new(CC_Sym)
				s.name, s.link, s.type, s.kind, s.thread = name, link, t, .Var, st.thread
				cc_declare(c, s)
				cc_data(c, s, st.const_ && !st.thread, false)
				if c.bad != "" || !cc_take(c, ",") do break
				continue
			}
			c.i += 1
			s := new(CC_Sym)
			s.name, s.kind, s.local, s.text = name, .Var, true, cc_primary(c)
			s.type = s.text.type
			cc_declare(c, s)
			if !cc_take(c, ",") do break
			continue
		}
		if c.attr_odd {
			cc_fail(c, "a local's attribute")
			return
		}
		s := new(CC_Sym)
		s.name, s.link, s.type = name, link, t
		switch {
		case st.typedef_: s.kind = .Typedef
		case t.kind == .Func: s.kind = .Func
		case st.extern_: s.kind = .Var
		case:
			s.kind, s.local = .Var, true
			if st.auto_ || cc_peek(c) != "=" {
				if st.auto_ {
					cc_want(c, "=")
					e := cc_decay(c, cc_assign(c))
					s.type = e.type
					v := cc_node(.Var, e.type)
					v.sym = s
					append(&into.list, cc_node(.Expr, c.basic[.Void], cc_node(.Assign, e.type, v, e)))
				} else do _ = cc_size(c, t)
				cc_declare(c, s)
				break
			}
			c.i += 1
			cc_declare(c, s) // in scope in its own value, as `sizeof(*r)`
			v := cc_node(.Var, t)
			v.sym = s
			n := cc_node(.Init, t, v)
			cc_initial(c, v, n)
			append(&into.list, cc_node(.Expr, c.basic[.Void], n))
		}
		if !s.local do cc_declare(c, s)
		if !cc_take(c, ",") do break
	}
	cc_want(c, ";")
}

// --- the build ---

cc_includes: string // what a program's includes come to, for split_c; empty leaves all the C to clang
cc_dir: string // where a program's objects are kept
cc_objects: []string // what split_c compiled here, for the linker
cc_plugin: string // the writer of their IR
cc_counts: [2]int // units compiled here, and those tried

cc_hash :: proc(text: string) -> u64 {return text == "" ? 0 : xxhash.XXH3_64(transmute([]u8)text)}

CC_Source :: struct {
	includes: string,
	macros: []string, // the program's own
	numbered: map[string]u64, // those with a number of their own, and a hash of what they say
	data: rawptr,
	find: proc(data: rawptr, name: string, nth: int) -> (text: string, decl: int, ok: bool), // the program's declarations of a name
	state: proc(data: rawptr, name: string) -> u64, // changes with them, and is 0 if there are none
	dir: string,
	identity: u64,
	emit: Lab_Emit,
	shared: ^CC_Shared,
	once: sync.Once,
}

// Units are compiled together by their names, so that an edit changes few of the objects.
CC_Bucket :: struct {
	units: [dynamic]int,
	key: u64,
	path, data: string, // the code, and its texts and data
	code_empty, data_empty: bool,
	reused: bool,
}

CC_Work :: struct {
	source: ^CC_Source,
	texts, why: []string,
	buckets: []CC_Bucket,
	next: int,
}
CC_Worker :: struct {
	work: ^CC_Work,
	arena: Bump,
	worker: ^thread.Thread,
}

// A name that was looked for in the program, and what it was then.
cc_lookup :: proc(c: ^CC, name: string, nth: int) -> (text: string, decl: int, ok: bool) {
	if name not_in c.looked do c.looked[name] = c.source.state(c.source.data, name)
	return c.source.find(c.source.data, name, nth)
}

// Compiles units, and says for each why it couldn't, or nothing. An object from before is used again if its units are the same, and every name
// looked for while they were compiled still is what it was.
cc_compile :: proc(source: ^CC_Source, names, texts: []string) -> []string {
	total := 0
	for text in texts do total += len(text)
	work := CC_Work{source = source, texts = texts, why = make([]string, len(texts))}
	count := 1
	for count < CC_MOST_BUCKETS && count * 48 * 1024 < total do count *= 2
	work.buckets = make([]CC_Bucket, count)
	for name, i in names do append(&work.buckets[cc_hash(name) % u64(count)].units, i)
	parts := make([dynamic]u64)
	append(&parts, cc_hash(compiler_identity()), cc_hash(source.includes), cc_hash(cc_plugin))
	if info, err := os.stat(cc_plugin, context.allocator); err == nil do append(&parts, cc_hash(fmt.aprintf("%d %v", info.size, info.modification_time)))
	if source.emit == nil do source.emit = lab_load_writer(cc_plugin)
	if source.shared == nil && cc_early != nil {
		for line in source.macros do cc_note_macro(cc_early, line)
		source.shared = cc_early
	}
	cc_early = nil
	for text in source.macros {
		// `list_new_123` is nobody else's name, so only what uses it depends on it. Any other could stand in for anything.
		name := text[len("#define "):]
		end := 0
		for end < len(name) && (name[end] == '_' || name[end] >= '0' && name[end] <= '9' || name[end] >= 'a' && name[end] <= 'z' || name[end] >= 'A' && name[end] <= 'Z') do end += 1
		name = name[:end]
		digits := end
		for digits > 0 && name[digits-1] >= '0' && name[digits-1] <= '9' do digits -= 1
		if digits > 1 && digits < end && name[digits-1] == '_' do source.numbered[name] = cc_hash(text)
		else do append(&parts, cc_hash(text))
	}
	source.identity = xxhash.XXH3_64(mem.slice_to_bytes(parts[:]))
	threads := context.allocator.procedure != bump_allocator(nil).procedure ? 1 : clamp(os.get_processor_core_count() - 2, 1, count)
	workers := make([]CC_Worker, threads)
	for &w in workers do w.work = &work
	for &w in workers[1:] do w.worker = start_thread(&w, proc(w: ^CC_Worker) {
		context.allocator = bump_allocator(&w.arena)
		context.temp_allocator = context.allocator
		cc_work(w.work)
	})
	cc_work(&work)
	for &w in workers do if w.worker != nil {
		thread.join(w.worker)
		thread.destroy(w.worker)
	}
	objects := make([dynamic]string)
	cc_reused = 0
	for b in work.buckets {
		if b.reused do cc_reused += 1
		if !b.code_empty do append(&objects, b.path)
		if !b.data_empty do append(&objects, b.data)
	}
	cc_objects = objects[:]
	return work.why
}
CC_MOST_BUCKETS :: 32
cc_reused: int

cc_work :: proc(work: ^CC_Work) {
	source := work.source
	for {
		at := sync.atomic_add(&work.next, 1)
		if at >= len(work.buckets) do return
		b := &work.buckets[at]
		b.path, b.data = aprintf("%s/lab-cc-%02d.o", source.dir, at), aprintf("%s/lab-cc-data-%02d.o", source.dir, at)
		if len(b.units) == 0 {
			b.code_empty, b.data_empty = true, true
			continue
		}
		parts := make([]u64, len(b.units)+1)
		parts[0] = source.identity
		for unit, i in b.units do parts[i+1] = cc_hash(work.texts[unit])
		b.key = xxhash.XXH3_64(mem.slice_to_bytes(parts))
		check := os.get_env("SLOPPY_LAB_CC", context.temp_allocator) == "check"
		b.reused = cc_kept(work, b)
		if b.reused && !check do continue
		sync.once_do(&source.once, proc(data: rawptr) {
			source := cast(^CC_Source)data
			if source.shared == nil do source.shared = cc_prepare(source.includes, source.macros)
		}, source)
		c := new(CC)
		c.source = source
		c.obj.tag = aprintf("%d", at)
		failed := source.emit == nil ? "no writer" : ""
		data: []u8
		if failed == "" && source.shared == nil do failed = "the includes"
		if failed == "" {
			cc_start(c, source.shared)
			for unit in b.units {
				why := strings.clone(cc_is_checks(work.texts[unit]) ? cc_checks(c, work.texts[unit]) : cc_unit(c, work.texts[unit]))
				if b.reused && why != work.why[unit] do panic("a unit of C compiled here before was refused now, or the other way")
				work.why[unit] = why
			}
			data = cc_object(&c.obj)
			b.code_empty, b.data_empty = len(c.obj.fns) == 0, len(data) == 0
			if !b.code_empty {
				view := Lab_ABI_Module{LAB_ABI, size_of(Lab_ABI_Inst), c.obj.fns[:], nil}
				message: [1024]u8
				path := b.reused ? aprintf("%s.again", b.path) : b.path
				if !b.reused do os.remove(aprintf("%s.kept", b.path))
				if source.emit(&view, strings.clone_to_cstring(path), raw_data(message[:]), len(message) - 1) != 0 {
					failed = strings.clone(string(cstring(raw_data(message[:]))))
				}
			}
		}
		if failed != "" {
			for unit in b.units do work.why[unit] = failed
			b.code_empty, b.data_empty = true, true
		}
		if b.reused {
			same :: proc(a, b: string) -> bool {
				x, _ := os.read_entire_file(a, context.allocator)
				y, _ := os.read_entire_file(b, context.allocator)
				return string(x) == string(y)
			}
			was, _ := os.read_entire_file(b.data, context.allocator)
			if !b.data_empty && string(was) != string(data) || !b.code_empty && !same(b.path, aprintf("%s.again", b.path)) do panic("an object of C that was kept isn't what would be made now")
			continue
		}
		cc_keep(work, b, c, data)
	}
}

// What's beside an object: its key and size, the units in it that were refused and why, then the names looked for.
cc_keep :: proc(work: ^CC_Work, b: ^CC_Bucket, c: ^CC, data: []u8) {
	kept := aprintf("%s.kept", b.path)
	os.remove(kept) // first, so it never says what an object that's been replaced was
	if !b.data_empty do write_atomic(b.data, string(data))
	code_size := 0
	if !b.code_empty do if info, err := os.stat(b.path, context.allocator); err == nil do code_size = int(info.size)
	out: [dynamic]u8
	number :: proc(out: ^[dynamic]u8, v: u64) {
		v := v
		append(out, ..mem.ptr_to_bytes(&v))
	}
	said :: proc(out: ^[dynamic]u8, text: string) {
		number(out, u64(len(text)))
		append(out, text)
	}
	number(&out, b.key)
	number(&out, u64(code_size))
	number(&out, u64(b.data_empty ? 0 : len(data)))
	refused := 0
	for unit in b.units do if work.why[unit] != "" do refused += 1
	number(&out, u64(refused))
	for unit, i in b.units do if work.why[unit] != "" {
		number(&out, u64(i))
		said(&out, work.why[unit])
	}
	number(&out, u64(len(c.looked)))
	for name, state in c.looked {
		number(&out, state)
		said(&out, name)
	}
	write_atomic(kept, string(out[:]))
}

cc_kept :: proc(work: ^CC_Work, b: ^CC_Bucket) -> bool {
	data, err := os.read_entire_file(aprintf("%s.kept", b.path), context.allocator)
	if err != nil do return false
	say := os.get_env("SLOPPY_LAB_CC_SAY", context.temp_allocator) == "1"
	rest := data
	number :: proc(rest: ^[]u8) -> (v: u64, ok: bool) {
		if len(rest) < 8 do return
		v = u64((cast(^u64le)raw_data(rest^))^)
		rest^ = rest[8:]
		return v, true
	}
	said :: proc(rest: ^[]u8) -> (text: string, ok: bool) {
		n := number(rest) or_return
		if n > u64(len(rest)) do return
		text = string(rest[:n])
		rest^ = rest[n:]
		return text, true
	}
	if key := number(&rest) or_return; key != b.key {
		if say do fmt.eprintfln("lab cc: %s: other units, or another compiler", b.path)
		return false
	}
	size := number(&rest) or_return
	data_size := number(&rest) or_return
	if size > 0 do if info, e := os.stat(b.path, context.allocator); e != nil || u64(info.size) != size do return false
	if data_size > 0 do if info, e := os.stat(b.data, context.allocator); e != nil || u64(info.size) != data_size do return false
	refused := rest
	refusals := number(&rest) or_return // a range's end is worked out each time round
	for _ in 0 ..< refusals {
		_ = number(&rest) or_return
		_ = said(&rest) or_return
	}
	names := number(&rest) or_return // a range's end is worked out each time round
	for _ in 0 ..< names {
		state := number(&rest) or_return
		name := said(&rest) or_return
		now := strings.has_prefix(name, "#") ? work.source.numbered[name[1:]] : work.source.state(work.source.data, name)
		if now != state {
			if say do fmt.eprintfln("lab cc: %s: %s was %x and is %x", b.path, name, state, now)
			return false
		}
	}
	again := number(&refused) or_return // a range's end is worked out each time round
	for _ in 0 ..< again {
		i := number(&refused) or_return
		if i >= u64(len(b.units)) do return false
		work.why[b.units[i]] = said(&refused) or_return
	}
	b.code_empty, b.data_empty = size == 0, data_size == 0
	return true
}

// The includes as clang preprocesses them, with their macros. Kept until a file clang read for it changes.
cc_read_includes :: proc(cc: C_Compiler, includes: string, flags: []string) -> string {
	command, reads := make([dynamic]string), make([dynamic]string)
	append(&command, ..cc.words)
	append(&command, "-std=gnu11", "-w", "-D_GNU_SOURCE", "-O0")
	append(&command, ..flags)
	stem := aprintf("%s/lab-cc-%016x", cc.cache, xxhash.XXH3_64(transmute([]u8)strings.concatenate({strings.join(command[:], " "), includes})))
	list, kept, source := aprintf("%s.deps", stem), aprintf("%s.i", stem), aprintf("%s.c", stem)
	if paths := deps_list_read(list); len(paths) > 0 {
		if data, err := os.read_entire_file(kept, context.allocator); err == nil {
			state := aprintf("%016x\n", xxhash.XXH3_64(transmute([]u8)deps_states(paths)))
			if strings.has_prefix(string(data), state) do return string(data)[len(state):]
		}
	}
	write_atomic(source, includes)
	made, depfile := private_name(kept), aprintf("%s.d", private_name(kept))
	// And read whole once, as only what's used of them is read here. With a mistake in them, everything is the C compiler's, which says so.
	append(&reads, ..command[:])
	append(&reads, "-fsyntax-only", source)
	append(&command, "-E", "-dD", "-P", "-MD", "-MF", depfile, source, "-o", made)
	runs := run_children({command[:], reads[:]}, capture = true)
	defer os.remove(made)
	defer os.remove(depfile)
	if len(runs) != 2 || runs[0].cant_start != "" || runs[0].code != 0 || runs[1].cant_start != "" || runs[1].code != 0 {
		if os.get_env("SLOPPY_LAB_CC_SAY", context.temp_allocator) == "1" do for run in runs do fmt.eprintf("lab cc: the includes: %s\n", string(run.stderr))
		return ""
	}
	data, err := os.read_entire_file(made, context.allocator)
	if err != nil do return ""
	paths := deps_of(depfile, "")
	if len(paths) > 0 {
		deps_list_write(list, paths)
		write_atomic(kept, aprintf("%016x\n", xxhash.XXH3_64(transmute([]u8)deps_states(paths))), string(data))
	}
	return string(data)
}
