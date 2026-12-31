package sloppy

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

Parser :: struct {
	file:             ^Source_File,
	tokens:           []Token,
	i:                int,
	// `if x { ... }`: a `{` here starts the block, not a record literal.
	no_record:        bool,
	// In a match arm, a line starting with `.Draft` is the next arm rather than a method chain.
	arm_body:         bool,
	// In `Some(n) if n > limit => "big"`, `limit =>` isn't the start of a lambda.
	in_guard:         bool,
	// Inside `( )` or `[ ]`, where a line break doesn't end an expression. A `{` puts statement rules back. See `breaks_line`.
	in_brackets:      bool,
	// The braces just read ended with `..`, which only `into`'s may, and where. See `parse_record_fields`.
	saw_rest:         bool,
	rest_at:          Token,
	// Reading the literal after `into`, which ends with its braces, so `x into User { ... }.name` reads `.name` of what `into` made.
	into_literal:     bool,
	conditions:       int, // how many conditions this is inside, with no `{` between: `if let n = match x { ... } {` is two
	split_from:       int, // where a `>>=` or `>=` that closes type arguments, and has been said, now starts. See `close_type_args`
	// While trying out a reading of the code, mistakes mean "it's not that" and aren't reported.
	speculating:      int,
	in_fixture:       bool, // where `provide` means something
	// Reading a function's parameters and result in an `extern` block, where `out`, `inout`, `pointer`, `lengthOf` and `frees` are words, and
	// what was read of them.
	in_extern:        bool,
	extern_params:    [dynamic]Extern_Param,
	extern_ret_c:     string,
	extern_frees:     Token,
	run_fixture:      string, // the run-wide fixture this is in, by name, for what `provide` and `skip` become
	provides:         int, // how many `provide`s this fixture has so far
	in_test:          bool, // in a test's own block, where `cases` could have gone
	has_table:        bool, // and that test has its `cases` already
	lost_table:       bool, // or has one where it can't go, so the names it would have given don't exist
	row_end:          int, // while reading a row of a `cases` table, the token after it, since a row ends with its line. 0 is nowhere
	data:             bool, // a data file, where a key can be in quotes
	made:             bool, // text the compiler wrote, where its own names are written `$x`: see `tokenize`
	speculation_fail: bool,
	arm_jump:         bool, // a `return`, `break` or `continue` that is a whole `match` arm, which a comma can end
	// Where everything open is taken to end, as at a `fn` at the start of a line inside another function, most likely because the one before
	// is missing a `}`. From here the parser sees the end of the file and reports nothing more until it's back at the top level. 0 is nowhere.
	// `unclosed_at` finds these before parsing starts.
	stop_at:          int,
	ast:              ^File_AST,
	// How deep the parser is, and how deep the tree it has built so far goes, so neither it nor anything that walks the tree runs out of stack.
	depth:            int,
	height:           int,
}

// No hand-written program gets near these. In a debug build on an 8 MiB stack, a level costs up to about 16 KiB of stack, and a chain link about 4.
@(private = "file")
MAX_NESTING :: 256
// `a + b + c` and `a.b().c()` are loops here, but each link is one level deeper in the tree.
@(private = "file")
MAX_CHAIN :: 1000

// A short list parsed onto the stack, then handed out as one exact slice.
@(private = "file")
LIST_SMALL :: 8

@(private = "file")
Short_List :: struct($T: typeid) {
	small: [LIST_SMALL]T,
	count: int,
	big:   [dynamic]T,
}

@(private = "file")
short_len :: proc(l: Short_List($T)) -> int {
	return l.count + len(l.big)
}

@(private = "file")
short_append :: proc(l: ^Short_List($T), item: T) {
	if len(l.big) == 0 && l.count < LIST_SMALL {
		l.small[l.count] = item
		l.count += 1
		return
	}
	if len(l.big) == 0 {
		reserve(&l.big, l.count * 2)
		append(&l.big, ..l.small[:l.count])
		l.count = 0
	}
	append(&l.big, item)
}

@(private = "file")
short_finish :: proc(l: ^Short_List($T)) -> []T {
	if len(l.big) > 0 do return l.big[:]
	if l.count == 0 do return nil
	exact := make([]T, l.count)
	copy(exact, l.small[:l.count])
	return exact
}

// Stops reading the file here. Everything above sees the end of the file, and nothing more is reported about it. This holds while trying out a reading
// too, since the other reading of something like `f<List<List<...` is hundreds of meaningless comparisons.
@(private = "file")
give_up_too_deep :: proc(p: ^Parser, message: string) {
	t := peek(p)
	report(p.file, t.pos, t.end, message, "Move some of it into a `let` or a function of its own.")
	p.file.gave_up = true
	p.i = len(p.tokens) - 1
}

@(private = "file")
enter_nesting :: proc(p: ^Parser) {
	p.depth += 1
	if p.depth > MAX_NESTING do give_up_too_deep(p, fmt.tprintf("this is nested too deeply: the limit is %d levels", MAX_NESTING))
}

@(private = "file")
add_link :: proc(p: ^Parser) {
	p.height += 1
	if p.height > MAX_CHAIN do give_up_too_deep(p, fmt.tprintf("this expression is too long: the limit is %d links in a chain", MAX_CHAIN))
}

// A `${...}` gets its own parser, which starts as deep as what it's in.
@(private = "file")
sub_parser :: proc(p: ^Parser, tokens: []Token) -> Parser {
	return Parser{file = p.file, tokens = tokens, ast = p.ast, depth = p.depth, made = p.made}
}

// Every file of a program goes into one tree, so a directory is one namespace. Each file is lexed alone, so an unclosed string stops at its end.
parse_file :: proc(file: ^Source_File) -> ^File_AST {
	before := enter_phase(.Parse)
	defer enter_phase(before)
	was := parsing_made
	parsing_made = file.made
	defer parsing_made = was
	// A standard library or a prelude read from its file, or the compiler's own tests of what's internal, which are written as a library is.
	if !file.internal && len(file.parts) == 0 && source_is_internal(file.path) do file.internal = true
	if ast := parse_parts(file); ast != nil do return ast
	ast := new(File_AST)
	// The tree keeps token values and slices of the source, never pointers into the token list.
	// Reuse the list between parts and free it after parsing, outside the run's bump allocator.
	scratch := make([dynamic]Token, runtime.default_allocator())
	defer delete(scratch)
	for part in parts_of(file) do if !part.not_sloppy do parse_part(file, part, ast, &scratch)
	return ast
}

// One file of a package, into `ast`.
parse_part :: proc(file: ^Source_File, part: Source_Part, ast: ^File_AST, scratch: ^[dynamic]Token) {
	before := enter_phase(.Parse)
	defer enter_phase(before)
	was := parsing_made
	parsing_made = file.made
	defer parsing_made = was
	p := Parser{file = file, tokens = tokenize(file, file.text[part.start:part.end], Pos{part.start, 1, 1}, scratch = scratch), ast = ast}
	parse_declarations(&p, ast)
	parse_doc_examples(file, part, ast)
}

// A ```slop fence in a comment is a test: its lines are read where they are, with each one's `//` skipped, so what's wrong in one is said
// at its own line and column. It's named after what the comment is on. A sample that's only indented is a sketch, and isn't read.
@(private = "file")
parse_doc_examples :: proc(file: ^Source_File, part: Source_Part, ast: ^File_AST) {
	FENCE :: "```slop"
	text := file.text[part.start:part.end]
	if !strings.contains(text, FENCE) do return
	line_end :: proc(text: string, from: int) -> int {
		to := strings.index_byte(text[from:], '\n')
		return to < 0 ? len(text) : from + to
	}
	names := make(map[string]int, context.temp_allocator)
	at, counted, line := 0, 0, i32(1)
	for {
		found := strings.index(text[at:], FENCE)
		if found < 0 do break
		open := at + found
		at = open + len(FENCE)
		start := open
		for start > 0 && text[start - 1] != '\n' do start -= 1
		open_end := line_end(text, open)
		if strings.trim_space(text[start:open]) != "//" || strings.trim_space(text[at:open_end]) != "" do continue
		line += i32(strings.count(text[counted:open], "\n"))
		counted = open
		first := min(open_end + 1, len(text))
		close, close_end := -1, first
		for cur := first; cur < len(text); {
			end := line_end(text, cur)
			written := strings.trim_space(text[cur:end])
			if !strings.has_prefix(written, "//") do break
			if strings.trim_space(written[2:]) == "```" {
				close, close_end = cur + strings.index(text[cur:end], "```"), end
				break
			}
			cur = end + 1
		}
		open_pos := Pos{part.start + open, line, i32(open - start + 1)}
		if close < 0 {
			report(file, open_pos, part.start + at, "this sample is never closed", "End it with a line of its own that says ` ``` `.")
			continue
		}
		body := text[first:close]
		for body != "" && body[len(body) - 1] != '\n' do body = body[:len(body) - 1]
		// One that starts with an `import` is written as a program that uses the package, so it isn't part of this file. A library's are
		// compiled that way by the compiler's own tests.
		if written := strings.trim_space(strings.trim_left(strings.trim_space(body), "/")); strings.has_prefix(written, "import ") {
			if !strings.has_prefix(part.path, "<") {
				report(file, open_pos, part.start + at, "a sample in a comment is read as part of this file, so it can't have an `import`", "Leave the `import` out. It uses what this file imports.")
			}
			at = close_end
			continue
		}
		append(&file.samples, [2]int{part.start + first, part.start + first + len(body)})
		inside := tokenize(file, body, Pos{part.start + first, line + 1, 1})
		close_pos := Pos{part.start + close, line + 1 + i32(strings.count(body, "\n")), i32(close - (first + len(body)) + 1)}
		tokens := make([dynamic]Token, 0, len(inside) + 2)
		append(&tokens, Token{kind = .LBrace, text = "{", pos = open_pos, end = part.start + at})
		append(&tokens, ..inside[:len(inside) - 1])
		append(&tokens, Token{kind = .RBrace, text = "}", pos = close_pos, end = close_pos.offset + 3, newline_before = true})
		append(&tokens, Token{kind = .EOF, pos = close_pos, end = close_pos.offset + 3, newline_before = true})
		d := new(Test_Decl)
		d.pos = open_pos
		of := documented_name(text, min(close_end + 1, len(text)))
		d.name = of == "" ? fmt.aprintf("example at line %d", line) : fmt.aprintf("%s (example)", of)
		names[d.name] += 1
		if names[d.name] > 1 do d.name = fmt.aprintf("%s %d", d.name, names[d.name])
		p := Parser{file = file, tokens = tokens[:], ast = ast}
		d.body = parse_test_body(&p)
		append(&ast.tests, d)
		at = close_end
	}
}

// The name of what a comment is on: the first name after the words that say what kind of thing the line under it declares.
@(private = "file")
documented_name :: proc(text: string, from: int) -> string {
	at := from
	for at < len(text) {
		end := strings.index_byte(text[at:], '\n')
		end = end < 0 ? len(text) : at + end
		written := strings.trim_space(text[at:end])
		if strings.has_prefix(written, "//") {
			at = end + 1
			continue
		}
		words := strings.fields(written, context.temp_allocator)
		for word, i in words {
			switch word {
			case "pub", "test", "mutable", "opaque", "extern":
				continue
			case "fn", "type", "let", "interface", "fixture", "alias", "view", "schema":
				if i + 1 >= len(words) do return ""
				name := words[i + 1]
				for j := 0; j < len(name); j += 1 {
					c := name[j]
					if c == '(' || c == '<' || c == ':' || c == '=' || c == '{' do return name[:j]
				}
				return name
			}
			return ""
		}
		return ""
	}
	return ""
}

// A file of `key: value` fields, such as a `sloppy.scoop`: Sloppy's syntax, parsed but never evaluated, so its values must be plain.
parse_data_fields :: proc(file: ^Source_File) -> []Record_Field {
	before := enter_phase(.Parse)
	defer enter_phase(before)
	p := Parser{file = file, tokens = tokenize(file, file.text), ast = new(File_AST), data = true}
	return data_fields(&p)
}

@(private = "file")
data_fields :: proc(p: ^Parser) -> []Record_Field {
	fields := make([dynamic]Record_Field)
	for !at(p, .EOF) {
		mark_item(p)
		t := peek(p)
		field := Record_Field{pos = t.pos}
		if (at(p, .Ident) || keyword_at(p)) && kind_at(p, 1) == .Colon {
			field.name = next(p).text
			next(p)
		} else if at_quoted_key(p) {
			field.name = quoted_key(p)
		} else if at(p, .Ident) && kind_at(p, 1) == .Assign {
			fail(p, peek(p, 1), fmt.tprintf("a setting is written `%s: value`, with a `:`", t.text), "A data file uses Sloppy's syntax, where a field has a `:`.")
			break
		} else {
			fail(p, t, "expected a setting like `name: value`", "A data file is only `name: value` lines, and `//` comments.")
			break
		}
		field.value = parse_expr(p)
		field.end = previous_end(p)
		if is_plain(p.file, field.value) do append(&fields, field)
		if !accept(p, .Comma) && !at(p, .EOF) && !token_at(p).newline_before {
			fail(p, peek(p), "expected the next setting on a line of its own")
			break
		}
	}
	return fields[:]
}

@(private = "file")
at_quoted_key :: proc(p: ^Parser) -> bool {
	return at(p, .String) && kind_at(p, 1) == .Colon
}

@(private = "file")
quoted_key :: proc(p: ^Parser) -> string {
	key := parse_expr(p)
	expect(p, .Colon)
	text, is_text := key.v.(String_Lit)
	if !is_text || len(text.parts) > 0 {
		report(p.file, key.pos, key.end, "a key can't have `${` in it", "A data file is never evaluated, so write the key out.")
		return ""
	}
	return text.segments[0]
}

// A value in a data file is what it looks like: text, a number, `true`, `None`, `.Prod`, or a list or fields of those. Anything else is reported here.
@(private = "file")
is_plain :: proc(file: ^Source_File, value: ^Expr) -> bool {
	plain := false
	#partial switch v in value.v {
	case Int_Lit, Float_Lit, Bool_Lit, Dot_Name:
		return true
	case String_Lit:
		if len(v.parts) == 0 do return true
		report(file, value.pos, value.end, "a data file is never evaluated, so `${` can't go in its text", "Write `\\$` for the character, or use a backtick string, which reads nothing specially.")
		return false
	case Ident:
		plain = v.name == "None"
	case Block_Expr:
		// `deps: { }`, which reads as an empty block: it's fields with none in them.
		if len(v.block.stmts) == 0 {
			value.v = Record_Lit{undotted = true}
			return true
		}
	case Unary:
		if v.op == .Neg {
			#partial switch _ in v.value.v {
			case Int_Lit, Float_Lit:
				plain = true
			}
		}
	case List_Lit:
		all := true
		for item in v.items do all = is_plain(file, item) && all
		return all
	case Record_Lit:
		variant := false
		if v.target != nil do _, variant = v.target.v.(Dot_Name)
		if v.target == nil || variant {
			all := true
			for field in v.fields do all = is_plain(file, field.value) && all
			return all
		}
	}
	if !plain do report(file, value.pos, value.end, "a data file is never evaluated, so this has to be a plain value", "A value here is text, a number, `true` or `false`, `None`, `.Variant`, a list or `{ name: value }`.")
	return plain
}

// Declarations the compiler writes for a program. They all sit where their type was written, so that's where errors about them point, and
// a name in them means what it means in that file. Text with `${...}` in it would need more than this.
parse_generated :: proc(file: ^Source_File, text: string, at: Pos, end: int, ast: ^File_AST) {
	lab_door(.Checker)
	defer lab_door_close()
	was := parsing_made
	parsing_made = true
	defer parsing_made = was
	tokens := tokenize(file, text, made = true)
	for &t in tokens do t.pos, t.end = at, end
	p := Parser{file = file, tokens = tokens, ast = ast, made = true}
	before := len(ast.fns)
	parse_declarations(&p, ast, written = false)
	for f in ast.fns[before:] do f.is_generated = true
}

// An interface's methods the compiler writes for it, as `declare_wire_of` writes what a value held as one is encoded with. They sit where
// the interface is written, and aren't among its declaration's methods, so nothing that reads what was written sees them.
parse_generated_methods :: proc(file: ^Source_File, text: string, at: Pos, end: int) -> []^Fn_Decl {
	was := parsing_made
	parsing_made = true
	defer parsing_made = was
	tokens := tokenize(file, text, made = true)
	for &t in tokens do t.pos, t.end = at, end
	ast := new(File_AST)
	p := Parser{file = file, tokens = tokens, ast = ast, made = true}
	parse_declarations(&p, ast, written = false)
	if len(ast.interfaces) != 1 do return nil
	for m in ast.interfaces[0].methods do m.is_generated = true
	return ast.interfaces[0].methods
}

// A type or a value the compiler writes for a program. It sits where what it's for was written, and keeps its own text, as there's none
// in the file to read back. See derived_lower.odin.
parse_generated_type :: proc(file: ^Source_File, text: string, at: Pos, end: int, ast: ^File_AST) -> ^Type_Expr {
	was := parsing_made
	parsing_made = true
	defer parsing_made = was
	// Read where it is in its own text, so each part inside it keeps its own text too, as `int` in `Box<int>`, and then moved.
	tokens := tokenize(file, text, made = true)
	p := Parser{file = file, tokens = tokens, ast = ast, made = true}
	type := parse_type(&p)
	place :: proc(te: ^Type_Expr, text: string, at: Pos, end: int) {
		if te == nil do return
		if te.text == "" && te.pos.offset >= 0 && te.end <= len(text) && te.pos.offset <= te.end do te.text = strings.clone(text[te.pos.offset:te.end])
		te.pos, te.end = at, end
		switch v in te.v {
		case Type_Name:
			for a in v.args do place(a, text, at, end)
		case Type_Optional:
			place(v.inner, text, at, end)
		case Type_Union:
			for m in v.members do place(m, text, at, end)
		case Type_Fn:
			for a in v.params do place(a, text, at, end)
			place(v.ret, text, at, end)
		}
	}
	place(type, text, at, end)
	type.text = text
	return type
}

parse_generated_expr :: proc(file: ^Source_File, text: string, at: Pos, end: int, ast: ^File_AST) -> ^Expr {
	was := parsing_made
	parsing_made = true
	defer parsing_made = was
	tokens := tokenize(file, text, made = true)
	for &t in tokens do t.pos, t.end = at, end
	p := Parser{file = file, tokens = tokens, ast = ast, made = true}
	return parse_expr(&p)
}

// Declarations the compiler wrote from tokens it has already placed where what they're made of is written, as a scenario's test is placed
// in its `.feature` file. See gherkin.odin.
parse_placed :: proc(file: ^Source_File, tokens: []Token) -> ^File_AST {
	was := parsing_made
	parsing_made = true
	defer parsing_made = was
	ast := new(File_AST)
	p := Parser{file = file, tokens = tokens, ast = ast, made = true}
	parse_declarations(&p, ast, written = false)
	return ast
}

// How a type is written: in the file, or as the compiler wrote it.
type_text :: proc(file: ^Source_File, t: ^Type_Expr) -> string {
	return t.text != "" ? t.text : file.text[t.pos.offset:t.end]
}

// A template's declaration, read again from its text into a tree of its own with its real positions, since checking it for one set of
// types changes the tree. See comptime.odin.
reparse_fn :: proc(file: ^Source_File, d: ^Fn_Decl) -> ^Fn_Decl {
	before := enter_phase(.Parse)
	defer enter_phase(before)
	p := Parser{file = file, tokens = kept_tokens(file, d.pos, d.body.end), ast = new(File_AST)}
	defer delete(p.tokens, runtime.default_allocator())
	out := parse_fn_after_keyword(&p, d.is_pub)
	out.name, out.is_test, out.is_component, out.c_name = d.name, d.is_test, d.is_component, d.c_name
	return out
}

// And an `inline for`'s body, once for each field.
reparse_block :: proc(file: ^Source_File, b: ^Block) -> ^Block {
	before := enter_phase(.Parse)
	defer enter_phase(before)
	p := Parser{file = file, tokens = kept_tokens(file, b.pos, b.end), ast = new(File_AST)}
	defer delete(p.tokens, runtime.default_allocator())
	return parse_block(&p)
}

// Keep one untouched tokenization per template span. Parsing marks and even
// splits tokens, so each parser owns its copy. Like parse_file, free that
// copy when the tree is ready, outside the run's bump allocator.
@(private = "file")
kept_tokens :: proc(file: ^Source_File, at: Pos, end: int) -> []Token {
	span := Template_Span{file, at.offset, end}
	tokens, kept := c.comptime.tokens[span]
	if !kept {
		tokens = tokenize(file, file.text[at.offset:end], at)
		c.comptime.tokens[span] = tokens
	}
	return slice.clone(tokens, runtime.default_allocator())
}

// For `sloppy fmt`: one file's tokens, marked with what parsing found, and its comments.
parse_for_format :: proc(file: ^Source_File) -> (tokens, comments: []Token) {
	if !file.internal && source_is_internal(file.path) do file.internal = true
	found := make([dynamic]Token)
	p := Parser{file = file, tokens = tokenize(file, file.text, Pos{0, 1, 1}, &found), ast = new(File_AST), data = strings.has_suffix(file.path, ".scoop")}
	if p.data do data_fields(&p)
	else do parse_declarations(&p, p.ast)
	return p.tokens, found[:]
}

@(private = "file")
peek :: proc(p: ^Parser, ahead: int = 0) -> Token {
	at := p.i + ahead
	if p.stop_at > 0 && at >= p.stop_at {
		t := p.tokens[p.stop_at]
		t.kind = .EOF
		return t
	}
	return p.tokens[at] if at < len(p.tokens) else p.tokens[len(p.tokens) - 1]
}

// Where the token `ahead` is, without the copy `peek` makes: a token is 48 bytes, and most of what asks wants one field of it. Past where
// parsing stops it's the token there, whose kind `kind_at` says is the end.
@(private = "file")
token_at :: #force_inline proc(p: ^Parser, ahead: int = 0) -> ^Token #no_bounds_check {
	at := p.i + ahead
	if p.stop_at > 0 && at >= p.stop_at do return &p.tokens[p.stop_at]
	return &p.tokens[at] if at < len(p.tokens) else &p.tokens[len(p.tokens) - 1]
}

@(private = "file")
kind_at :: #force_inline proc(p: ^Parser, ahead: int = 0) -> Token_Kind #no_bounds_check {
	at := p.i + ahead
	if p.stop_at > 0 && at >= p.stop_at do return .EOF
	return p.tokens[at].kind if at < len(p.tokens) else p.tokens[len(p.tokens) - 1].kind
}

// Inlined, so a call that only moves on, which most do, copies nothing.
@(private = "file")
next :: #force_inline proc(p: ^Parser) -> Token {
	t := token_at(p)^
	if p.stop_at > 0 && p.i >= p.stop_at do t.kind = .EOF
	if p.i < len(p.tokens) - 1 && (p.stop_at == 0 || p.i < p.stop_at) do p.i += 1
	return t
}

// Declarations until the end, each a tree of its own. Where a bracket is left open, each stops where `unclosed_at` says, so what follows
// is read as it was meant.
@(private = "file")
parse_declarations :: proc(p: ^Parser, ast: ^File_AST, written := true) {
	stops := written ? unclosed_at(p) : nil
	for kind_at(p) != .EOF {
		for len(stops) > 0 && stops[0] <= p.i do stops = stops[1:]
		p.stop_at = len(stops) > 0 ? stops[0] : 0
		before := p.i
		parse_top_level(p, ast)
		p.stop_at = 0
		if p.i == before do next(p) // always make progress, whatever went wrong
	}
}

// Where a `{` is still open, at a declaration that starts a line or at the end of the file: each is said once, at that `{`, and parsing
// stops there, so the declaration is read as one of its own and not as more of what's open. A `}` less indented than the line of the `{`
// it closes most likely belongs to a block further out, so a `{` it closed that way is the one said to be missing its `}`. A `(` or a `[`
// left open with no `{` around it is the parser's to say, where it finds what should have closed it. The `{` of an `interface` or an
// `extern` holds declarations, so one at the left edge in there is where it should be.
@(private = "file")
unclosed_at :: proc(p: ^Parser) -> []int {
	Open :: struct {
		at:           int, // where the bracket is in the tokens
		indent:       int, // the column its line starts at
		kind:         Token_Kind,
		declarations: bool, // an `interface`'s or an `extern`'s
	}
	stops := make([dynamic]int, context.temp_allocator)
	open := make([dynamic]Open, context.temp_allocator)
	suspect := -1 // the last `{` closed by a `}` less indented than its line
	indent := 1
	holder := false // an `interface` or an `extern` earlier on this line. Kept as the line is read: looking back from each bracket made a long line of them take the square of its length
	for &t, i in p.tokens {
		if t.newline_before || i == 0 do indent, holder = int(t.pos.col), false
		#partial switch t.kind {
		case .LBrace, .LParen, .LBracket:
			append(&open, Open{i, indent, t.kind, t.kind == .LBrace && holder})
		case .RBrace, .RParen, .RBracket:
			opener: Token_Kind = t.kind == .RBrace ? .LBrace : t.kind == .RParen ? .LParen : .LBracket
			for j := len(open) - 1; j >= 0; j -= 1 {
				if open[j].kind != opener do continue
				if t.kind == .RBrace && t.newline_before && int(t.pos.col) < open[j].indent do suspect = open[j].at
				resize(&open, j)
				break
			}
		case:
			holder = holder || t.kind == .Interface || t.kind == .Extern
			at_end := t.kind == .EOF
			if len(open) == 0 || !(at_end || (t.newline_before || i == 0) && t.pos.col == 1 && starts_declaration(p.tokens[i:])) do continue
			innermost := Open{at = -1}
			for o in open do if o.kind == .LBrace do innermost = o
			if innermost.declarations do continue
			clear(&open)
			if innermost.at < 0 do continue
			sure := suspect < 0 || p.tokens[suspect].pos.offset < p.tokens[innermost.at].pos.offset
			which := &p.tokens[sure ? innermost.at : suspect]
			message := sure && at_end ? "this `{` is never closed" : "a `}` is probably missing for this `{`"
			d := report(p.file, which.pos, which.end, message, "Add the `}` where its block ends.")
			relate(d, t.pos, at_end ? t.pos.offset : t.end, at_end ? "the file ends here" : "the next declaration starts here")
			append(&stops, i)
			suspect = -1
		}
	}
	return stops[:]
}

// Whether these tokens start a declaration that can't be a statement, as `fn` or `type` does. A `let` can be either, so it isn't one: code
// at the left edge inside a function is only badly indented, and `sloppy fmt` takes it as it is.
@(private = "file")
starts_declaration :: proc(tokens: []Token) -> bool {
	t := tokens[0]
	after := len(tokens) > 1 ? tokens[1] : t
	#partial switch t.kind {
	case .Fn, .Type, .Interface, .Pub, .Import, .Extern, .Mutable, .Opaque:
		// `type: string,` is a field called `type`, wherever it's indented.
		return after.kind != .Colon || after.newline_before
	case .Ident:
		switch t.text {
		case "test": return after.kind == .String || after.kind == .Raw_String || !after.newline_before && (after.kind == .Pub || after.kind == .Fn || after.kind == .Type)
		case "step": return after.kind == .String && !after.newline_before
		case "schema", "fixture": return !after.newline_before && (after.kind == .Ident || after.kind == .String || after.kind == .Sql_Block)
		}
	}
	return false
}

@(private = "file")
at :: #force_inline proc(p: ^Parser, kind: Token_Kind) -> bool {return kind_at(p) == kind}

@(private = "file")
accept :: proc(p: ^Parser, kind: Token_Kind) -> bool {
	if at(p, kind) {
		next(p)
		return true
	}
	return false
}

// The `,` between items. `[1,, 2]` has one too many, which is said once and read past.
@(private = "file")
accept_comma :: proc(p: ^Parser) -> bool {
	if !accept(p, .Comma) do return false
	if at(p, .Comma) {
		first := peek(p)
		for at(p, .Comma) do next(p)
		fixed(fail(p, Token{pos = first.pos, end = previous_end(p)}, "two commas in a row", "Take one out."), first.pos.offset, previous_end(p), "")
	}
	return true
}

@(private = "file")
fail :: proc(p: ^Parser, token: Token, message: string, help: string = "") -> ^Diagnostic {
	if p.stop_at > 0 && p.i >= p.stop_at do return nil
	if p.speculating > 0 {
		p.speculation_fail = true
		return nil
	}
	return report(p.file, token.pos, token.end, message, help)
}

@(private = "file")
TOKEN_NAMES := #partial [Token_Kind]string {
	.EOF       = "the end of the file",
	.Ident     = "a name",
	.LParen    = "`(`",
	.RParen    = "`)`",
	.LBrace    = "`{`",
	.RBrace    = "`}`",
	.LBracket  = "`[`",
	.RBracket  = "`]`",
	.Comma     = "`,`",
	.Colon     = "`:`",
	.Assign    = "`=`",
	.Arrow     = "`=>`",
	.Gt        = "`>`",
	.Pipe      = "`|`",
	.Bar       = "`|`",
	.In        = "`in`",
	.String    = "a string",
	.Raw_String = "a raw string",
}

@(private = "file")
describe :: proc(t: Token) -> string {
	if t.kind == .EOF do return "the end of the file"
	return fmt.tprintf("`%s`", t.text)
}

@(private = "file")
expect :: proc(p: ^Parser, kind: Token_Kind) -> Token {
	t := peek(p)
	if t.kind == kind {
		next(p)
		return t
	}
	help := ""
	#partial switch kind {
	case .RBrace, .RParen, .RBracket, .Comma, .Assign, .In, .Colon:
		help = fmt.tprintf("Add %s before this.", TOKEN_NAMES[kind])
	}
	fail(p, t, fmt.tprintf("expected %s, but found %s", TOKEN_NAMES[kind], describe(t)), help)
	return t
}

@(private = "file")
expect_name :: proc(p: ^Parser, what: string) -> Token {
	t := peek(p)
	if t.kind == .Ident {
		next(p)
		return t
	}
	if _, is_keyword := keyword_kind(t.text); is_keyword {
		fail(p, t, fmt.tprintf("`%s` is a keyword, so it can't be used as %s", t.text, what))
		next(p)
		return t
	}
	fail(p, t, fmt.tprintf("expected %s, but found %s", what, describe(t)))
	return t
}

// A keyword is only a keyword where a statement or expression could use it, so a field can be called `type`. Whether the token `ahead` is one, as
// written: a word read on as one, as `const` for `let`, isn't.
@(private = "file")
keyword_at :: #force_inline proc(p: ^Parser, ahead := 0) -> bool {
	kind := kind_at(p, ahead)
	return kind >= .Fn && kind <= .False && token_at(p, ahead).text == KEYWORD_TEXT[kind]
}

@(private = "file")
expect_field_name :: proc(p: ^Parser) -> Token {
	return next(p) if keyword_at(p) else expect_name(p, "a field's name")
}

// The name a declaration gives, which can't be `_`: that's how a `let`, a parameter or a pattern says a value isn't wanted, so nothing
// could ever name what was called it.
@(private = "file")
expect_declared_name :: proc(p: ^Parser, what: string) -> Token {
	name := expect_name(p, what)
	refuse_discard_name(p, name)
	return name
}

@(private = "file")
expect_declared_field_name :: proc(p: ^Parser) -> Token {
	name := expect_field_name(p)
	refuse_discard_name(p, name)
	return name
}

@(private = "file")
refuse_discard_name :: proc(p: ^Parser, name: Token) {
	if name.kind == .Ident && name.text == "_" do fail(p, name, "`_` is how to say a name isn't wanted, so nothing can be called that", "Give it a name. `_` is for a `let`, a parameter or a pattern whose value isn't used.")
}

@(private = "file")
previous_end :: proc(p: ^Parser) -> int {
	return p.tokens[p.i - 1].end if p.i > 0 else 0
}

@(private = "file")
new_expr :: proc(pos: Pos, end: int, v: Expr_Variant) -> ^Expr {
	e := new(Expr)
	e.pos, e.end, e.v, e.made = pos, end, v, parsing_made
	return e
}

// While reading text the compiler wrote, each expression and type read is marked as its, which is how the checker tells it from what a
// program wrote, for what only an import brings and the prelude's C functions: see `program_writes`.
@(private = "file", thread_local)
parsing_made: bool

// Whether what's parsed now is marked as the compiler's, which a template's tree copied in place of parsing again is too: see `tree_copy.odin`.
parsing_made_now :: proc() -> bool {return parsing_made}

@(private = "file")
new_type_expr :: proc() -> ^Type_Expr {
	t := new(Type_Expr)
	t.made = parsing_made
	return t
}

@(private = "file")
new_stmt :: proc(pos: Pos, end: int, v: Stmt_Variant) -> ^Stmt {
	s := new(Stmt)
	s.pos, s.end, s.v = pos, end, v
	return s
}

@(private = "file")
mark_item :: proc(p: ^Parser) {
	p.tokens[p.i].starts_item = true
}

@(private = "file")
mark_in_type :: proc(p: ^Parser) {
	p.tokens[p.i].in_type = true
}

// A reading that failed leaves no marks for the one that works.
@(private = "file")
unmark_in_type :: proc(p: ^Parser, from: int) {
	for i in from ..= p.i do p.tokens[i].in_type = false
}

// A statement ends at a line break, a `;`, a closing `}`, or the end of the file.
@(private = "file")
end_statement :: proc(p: ^Parser) {
	t := peek(p)
	if t.kind == .Semicolon {
		next(p)
		return
	}
	if t.newline_before || t.kind == .RBrace || t.kind == .EOF || (p.arm_jump && t.kind == .Comma) do return
	if p.i > 0 && p.tokens[p.i - 1].kind == .Literal_Block {
		open := p.tokens[p.i - 1].pos
		fail(p, t, fmt.tprintf("unexpected %s after the literal block starting at %d:%d", describe(t), open.line, open.col), "Comments aren't recognised inside a block. If a `}` closed it early, put the text on the next line and indent it.")
	} else {
		fail(p, t, fmt.tprintf("expected the end of this statement, but found %s", describe(t)), "Start a new line here, or put a `;` before it, if it's another statement.")
	}
	// Skip to where things probably make sense again: the next line, or the `}` this statement is in. A `{ }` on the way is skipped whole, so its `}`
	// isn't taken for that one.
	depth := 0
	for !at(p, .EOF) {
		if depth == 0 && (token_at(p).newline_before || at(p, .RBrace)) do break
		if at(p, .LBrace) do depth += 1
		if at(p, .RBrace) do depth -= 1
		next(p)
	}
}

@(private = "file")
parse_top_level :: proc(p: ^Parser, ast: ^File_AST) {
	// Each declaration is its own tree, so the `?`s of earlier ones don't make it any taller.
	p.height = 0
	mark_item(p)
	if at(p, .At) {
		skip_annotation(p)
		return
	}
	t := peek(p)
	// `test pub fn`: only `test` blocks and other `test` declarations can use it. Like `test "name" { }`, it's a word, not a keyword.
	is_test := starts_test_declaration(p)
	if is_test do next(p)
	is_pub := accept(p, .Pub)
	if is_pub && !is_test && starts_test_declaration(p) {
		fixed(fail(p, peek(p), "`test` goes before `pub`", "Write `test pub fn`. `test` says which builds have it, and `pub` who can see it there."), t.pos.offset, token_at(p, 1).pos.offset, "test pub ")
		next(p)
		is_test = true
	}
	is_mutable := accept(p, .Mutable)
	is_opaque := accept(p, .Opaque)
	if (is_mutable || is_opaque) && !is_pub && at(p, .Pub) {
		// `opaque pub type`
		word := is_opaque ? "opaque" : "mutable"
		fixed(fail(p, peek(p), fmt.tprintf("`pub` goes before `%s`", word), fmt.tprintf("Write `pub %s`.", word)), t.pos.offset, token_at(p).end, fmt.tprintf("pub %s", word))
		next(p)
		is_pub = true
	}
	for respell_declaration(p, &is_pub) {}
	not_test :: proc(p: ^Parser, t: Token, is_test: bool, what: string) {
		if is_test do fail(p, t, fmt.tprintf("%s can't be `test`", what), "Only a `fn`, a `type` or a `let` can be: write `test` on what's only for tests.")
	}

	// A word and not a keyword, as `test` is.
	if kind_at(p) == .Ident && token_at(p).text == "fixture" && kind_at(p, 1) == .Ident && kind_at(p, 2) == .LParen {
		if fixture := parse_fixture(p, is_pub); fixture != nil do append(&ast.fns, fixture)
		return
	}

	#partial switch kind_at(p) {
	case .Type:
		d := parse_type_decl(p, is_pub, is_mutable, is_opaque)
		d.is_test = is_test
		append(&ast.types, d)
	case .Interface:
		if is_opaque do fail(p, t, "an interface can't be `opaque`")
		not_test(p, t, is_test, "an interface")
		append(&ast.interfaces, parse_interface(p, is_pub, is_mutable))
	case .Fn:
		if is_mutable || is_opaque do fail(p, t, "only types can be `mutable` or `opaque`", "Delete the word.")
		d := parse_fn(p, is_pub)
		d.is_test = is_test
		append(&ast.fns, d)
	case .Import:
		not_test(p, t, is_test, "an `import`")
		if is_mutable || is_opaque do fail(p, t, "only types can be `mutable` or `opaque`", "Delete the word.")
		if is_pub do fail(p, t, "`import` can't be `pub`", "Take `pub` off. A package only shows what it declares itself.")
		parse_import(p, ast)
	case .Let:
		if is_mutable || is_opaque do fail(p, t, "only types can be `mutable` or `opaque`", "Delete the word.")
		next(p)
		name := expect_declared_name(p, "a constant's name")
		c := new(Const_Decl)
		c.name, c.pos, c.end, c.is_pub, c.is_test = name.text, name.pos, name.end, is_pub, is_test
		// `let math.PI = ...`: a constant that lives on a type, like `fn math.sqrt(...)`.
		if accept(p, .Dot) {
			inner := expect_declared_name(p, "a constant's name")
			c.owner, c.name, c.end = name.text, inner.text, inner.end
		}
		if accept(p, .Colon) do c.type = parse_type(p)
		expect(p, .Assign)
		c.value = parse_expr(p)
		append(&ast.consts, c)
		end_statement(p)
	case .Extern:
		if is_mutable || is_opaque do fail(p, t, "only types can be `mutable` or `opaque`", "Delete the word.")
		not_test(p, t, is_test, "an `extern` block")
		if is_pub do fail(p, t, "an `extern` block can't be `pub`", "Write `pub` on the `fn`s and `type`s inside it that other packages should see.")
		parse_extern(p, ast)
	case .Var:
		fail(p, peek(p), "a package can't have top-level `var`s", "Pass state around in values instead, so nothing changes behind a function's back.")
		next(p)
	case .Ident:
		// `component` only means something here, so UI code can still name variables `component`.
		if token_at(p).text == "component" && kind_at(p, 1) == .Ident {
			if is_mutable || is_opaque do fail(p, t, "only types can be `mutable` or `opaque`", "Delete the word.")
			next(p)
			name := peek(p)
			d := parse_fn_after_keyword(p, is_pub)
			d.is_component, d.is_test = true, is_test
			if d.owner != "" do fail(p, name, "a component can't be a method")
			append(&ast.fns, d)
			return
		}
		// So does `alias`, so a variable, field or package can still be called that.
		if token_at(p).text == "alias" && kind_at(p, 1) == .Ident {
			if is_mutable || is_opaque do fail(p, t, "an alias can't be `mutable` or `opaque`", "Write `type` for a type of its own. An alias is another name for a type, so it's whatever that type is.")
			if is_test do fail(p, t, "an alias can't be `test`", "Write `test` on the type instead. An alias is whatever its type is.")
			append(&ast.types, parse_alias(p, is_pub))
			return
		}
		if is_test do not_test(p, t, is_test, fmt.tprintf("`%s`", token_at(p).text))
		// No other package could use any of these.
		only_here :: proc(p: ^Parser, t: Token, is_pub, is_mutable, is_opaque: bool, what: string) {
			if is_mutable || is_opaque do fail(p, t, "only types can be `mutable` or `opaque`", "Delete the word.")
			if is_pub do fail(p, t, fmt.tprintf("`%s` can't be `pub`", what), "Take `pub` off. It belongs to this package, and other packages can't see it.")
		}
		if token_at(p).text == "link" && kind_at(p, 1) == .String {
			only_here(p, t, is_pub, is_mutable, is_opaque, "link")
			next(p)
			named := next(p)
			link := Link_Decl{path = strings.trim(named.text, "\""), pos = named.pos, end = named.end}
			is_c := strings.has_suffix(link.path, ".c") || strings.has_suffix(link.path, ".h")
			wrote_defines := false
			// What isn't C and isn't a library's name: an object or an archive is given to the linker as it is.
			refused := true
			switch filepath.ext(link.path) {
			case ".cpp", ".cc", ".cxx", ".c++":
				fail(p, named, fmt.tprintf("`link` compiles C, and `%s` is C++", link.path), "Build it into a `.a` or a `.o` with a C++ compiler, and `link` that, with the C++ library as `link \"stdc++\"`. What C calls in it is declared `extern \"C\"`.")
			case ".S", ".s", ".asm":
				fail(p, named, fmt.tprintf("`link` compiles C, and `%s` is assembly", link.path), "Build it into a `.o` with an assembler, and `link` that.")
			case ".so", ".dylib", ".dll":
				base := strings.trim_prefix(filepath.stem(link.path), "lib")
				fail(p, named, fmt.tprintf("`%s` is a shared library, which `link` names without its file", link.path), fmt.tprintf("Link it by its name, `link \"%s\"`, which the linker finds where it looks for libraries. A library pkg-config knows can be `link \"pkg:NAME\"`, with the name pkg-config has for it.", base))
			case:
				refused = false
			}
			// `defines ["STB_IMAGE_WRITE_IMPLEMENTATION", "LEVEL=2"]`, which C sees as `-D` would give them.
			if at(p, .Ident) && token_at(p).text == "defines" && kind_at(p, 1) == .LBracket {
				wrote_defines = true
				word := next(p)
				next(p)
				defines := make([dynamic]string)
				for !at(p, .RBracket) && !at(p, .EOF) {
					item := expect(p, .String)
					if item.kind != .String do break
					define, escaped := define_text(item.text)
					name, _, _ := strings.partition(define, "=")
					control := false
					for b in transmute([]u8)define do control ||= b < 0x20 || b == 0x7f
					if !escaped {
						fail(p, item, "a define's value can only have `\\\"` and `\\\\` escaped in it, and no `${`", "C is given the value as it's written here, as `-D` would give it.")
					} else if control {
						fail(p, item, "a define can't have a control character in it, as a line break or a carriage return", "C is given it as one argument, as `-D` would give it, and those would be read as something else on the way.")
					} else if name == "" {
						fail(p, item, "this define has no name before its `=`", "A define is a C name, with a value after `=` if it has one, as in `\"LEVEL=2\"`.")
					} else if strings.contains(name, "(") {
						fail(p, item, fmt.tprintf("`%s` is a macro with parameters, which `defines` can't make", name), "`defines` makes what `-D` makes: a name, with a value after `=` if it has one. Define the macro in a header the C file includes.")
					} else if !is_c_name(name) {
						fail(p, item, fmt.tprintf("`%s` isn't a name C can define", name), "A define is a C name, of letters, digits and `_`, not starting with a digit, with a value after `=` if it has one, as in `\"LEVEL=2\"`.")
					} else {
						for other in defines {
							other_name, _, _ := strings.partition(other, "=")
							if other_name == name do fail(p, item, fmt.tprintf("`%s` is defined twice here", name), "Keep one of them.")
						}
						append(&defines, define)
					}
					if !accept(p, .Comma) do break
				}
				expect(p, .RBracket)
				if !is_c do fail(p, word, "only a C file or a header takes `defines`", "A library or a `pkg:` name is linked as it was built. `defines` is for C this build compiles: a `.c` file, or a header that's a whole library, as stb's are.")
				link.defines = defines[:]
			}
			// Without defines a header would be passed on as `-llib.h`, and the linker would say it can't find a library of that name.
			if refused {
			} else if strings.has_suffix(link.path, ".h") && !wrote_defines {
				fail(p, named, "`link` takes a `.c` file or a library, and a header isn't either", "Name the header in an `extern` block, and `link` the `.c` file that defines what it declares. A library that's all in one header, as stb's are, is linked with the define that turns its implementation on: `link \"stb_image_write.h\" defines [\"STB_IMAGE_WRITE_IMPLEMENTATION\"]`.")
			} else {
				same := false
				for other in ast.links do same = same || other.path == link.path && slice.equal(other.defines, link.defines)
				if !same do append(&ast.links, link)
			}
			end_statement(p)
			return
		}
		// `schema Orders sqlite "db"`: the name and the engine are each optional, and a name makes its own type.
		named := kind_at(p, 1) == .Ident && token_at(p, 1).text != "sqlite" && token_at(p, 1).text[0] >= 'A' && token_at(p, 1).text[0] <= 'Z'
		engine_at := named ? 2 : 1
		engine_word := kind_at(p, engine_at) == .Ident && token_at(p, engine_at).text == "sqlite"
		schema_body := kind_at(p, engine_word ? engine_at + 1 : engine_at)
		if token_at(p).text == "schema" && (schema_body == .Sql_Block || schema_body == .String) {
			if !named || is_mutable || is_opaque do only_here(p, t, is_pub, is_mutable, is_opaque, "schema")
			next(p)
			name: Token
			if named do name = next(p)
			engine := engine_word ? next(p).text : ""
			body := next(p)
			schema := Sql_Schema{pos = t.pos, end = body.end, engine = engine, name = name.text, name_pos = name.pos, is_pub = is_pub && named}
			if body.kind == .Sql_Block {
				schema.text, schema.body_offset = body.text[1:max(len(body.text) - 1, 1)], body.pos.offset + 1
				append(&ast.sql.schemas, schema)
			} else {
				schema.path = strings.trim(body.text, "\"")
				append(&ast.sql.schemas, schema)
				end_statement(p)
			}
			return
		}
		if token_at(p).text == "column" && (kind_at(p, 1) == .Ident || keyword_at(p, 1)) && kind_at(p, 2) == .Dot {
			only_here(p, t, is_pub, is_mutable, is_opaque, "column")
			next(p)
			column := next(p).text
			for accept(p, .Dot) {
				part := next(p) if keyword_at(p) else expect_name(p, "a column's name")
				column = fmt.aprintf("%s.%s", column, part.text)
			}
			database := ""
			if accept(p, .In) do database = expect_name(p, "a database's name, as its `schema` gives it").text
			expect(p, .Colon)
			// `List<string>` on an array column, which says none of its elements is NULL.
			if kind_at(p, 1) == .Lt {
				te := parse_type(p)
				written, _ := strings.replace_all(p.file.text[te.pos.offset:te.end], " ", "")
				append(&ast.sql.bindings, Sql_Binding{pos = t.pos, end = te.end, column = column, type = written, database = database, type_pos = te.pos, type_end = te.end, list = te})
				end_statement(p)
				return
			}
			type_token := expect_name(p, "a type's name")
			b := Sql_Binding{pos = t.pos, end = type_token.end, column = column, type = type_token.text, database = database, type_pos = type_token.pos, type_end = type_token.end}
			// `money.Currency`, a type of a package this file imports.
			if at(p, .Dot) && !token_at(p).newline_before {
				next(p)
				name := expect_name(p, "a type's name")
				b.type, b.end, b.type_end = fmt.aprintf("%s.%s", b.type, name.text), name.end, name.end
			}
			// `{ amount: price, currency: price_ccy }`: the columns of a pair, by the type's parts, where they aren't named after them.
			if at(p, .LBrace) && !token_at(p).newline_before {
				next(p)
				parts := make([dynamic]Sql_Binding_Part)
				for !at(p, .RBrace) && !at(p, .EOF) {
					part := expect_name(p, "the name of one of the type's parts")
					expect(p, .Colon)
					named := next(p) if keyword_at(p) else expect_name(p, "a column's name")
					append(&parts, Sql_Binding_Part{part.text, named.text, part.pos, named.end})
					if !accept_comma(p) do break
				}
				b.end = token_at(p).end
				expect(p, .RBrace)
				b.parts = parts[:]
			}
			append(&ast.sql.bindings, b)
			end_statement(p)
			return
		}
		// Like `test`, `step` is a word, not a keyword: it only means this in front of a sentence.
		if token_at(p).text == "step" && kind_at(p, 1) == .String && !token_at(p, 1).newline_before {
			only_here(p, t, is_pub, is_mutable, is_opaque, "step")
			parse_step(p, ast)
			return
		}
		// Like `test`, `sim` is a word, not a keyword: it only means this in front of a test.
		is_sim := token_at(p).text == "sim" && kind_at(p, 1) == .Ident && token_at(p, 1).text == "test" && kind_at(p, 2) == .String
		if is_sim || (token_at(p).text == "test" && (kind_at(p, 1) == .String || kind_at(p, 1) == .Raw_String)) {
			only_here(p, t, is_pub, is_mutable, is_opaque, "test")
			if is_sim do next(p)
			next(p)
			name := next(p)
			if name.kind == .Raw_String {
				inside := strings.trim(name.text, "`")
				d := fail(p, name, "a test's name is a string, so it goes in double quotes", fmt.tprintf("Write `\"%s\"`.", inside))
				if !strings.contains_any(inside, "\"\\$") do fixed(d, name.pos.offset, name.end, fmt.tprintf("\"%s\"", inside))
			}
			d := new(Test_Decl)
			d.name, d.pos, d.is_sim = strings.trim(name.text, "\"`"), t.pos, is_sim
			if at(p, .LParen) do parse_test_options(p, d)
			d.body = parse_test_body(p)
			append(&ast.tests, d)
			return
		}
		if foreign_declaration(p) {
			// One line, and its `{ ... }` if it has one.
			next(p)
			for !at(p, .EOF) && !at(p, .LBrace) && !token_at(p).newline_before do next(p)
			if at(p, .LBrace) do skip_braces(p)
			return
		}
		fail(p, peek(p), fmt.tprintf("expected a declaration, but found %s", describe(peek(p))), "Top-level code goes in `fn`, `type`, `interface`, `let`, `import` or `test`.")
		skip_to_next_declaration(p)
	case:
		fail(p, peek(p), fmt.tprintf("expected a declaration, but found %s", describe(peek(p))), "Top-level code goes in `fn`, `type`, `interface`, `let`, `import` or `test`.")
		skip_to_next_declaration(p)
	}
}

// `test` before a declaration on the same line, as in `test pub fn`, not before a test's name, as in `test "name" { }`.
@(private = "file")
starts_test_declaration :: proc(p: ^Parser) -> bool {
	t := peek(p)
	if t.kind != .Ident || t.text != "test" do return false
	after := peek(p, 1)
	if after.newline_before do return false
	#partial switch after.kind {
	case .Pub, .Fn, .Type, .Let, .Mutable, .Opaque, .Interface, .Import, .Extern:
		return true
	case .Ident:
		return after.text == "component" || after.text == "alias"
	}
	return false
}

// Each of these fires on one exact word or form that is a syntax error anyway, where nothing else could be meant, so a suggestion can't
// mislead. Where the meaning is clear, parsing goes on as if it had been written properly, so there's one error and not six.

@(private = "file")
no_such_word :: proc(p: ^Parser, t: Token, help: string) -> ^Diagnostic {
	return fail(p, t, fmt.tprintf("Sloppy has no `%s`", t.text), help)
}

// A word that only means something when a name, a value or the next declaration follows it on the same line.
@(private = "file")
followed_on_line :: proc(p: ^Parser, ahead: int, kinds: ..Token_Kind) -> bool {
	t := peek(p, ahead)
	if t.newline_before do return false
	for kind in kinds do if t.kind == kind do return true
	return false
}

// The source text of what's been parsed, for saying exactly what to write.
@(private = "file")
source_of :: proc(p: ^Parser, from: Pos, end: int) -> string {
	if from.offset < 0 || end > len(p.file.text) || from.offset > end do return "..."
	return p.file.text[from.offset:end]
}

// `const x`, `function f` and `export` mean something Sloppy spells another way: this says so and reads on as that.
@(private = "file")
respell_declaration :: proc(p: ^Parser, is_pub: ^bool) -> bool {
	t := peek(p)
	if t.kind != .Ident do return false
	switch t.text {
	case "const", "val", "static":
		if !followed_on_line(p, 1, .Ident) do return false
		fixed(no_such_word(p, t, fmt.tprintf("Write `let %s = ...`. A top-level `let` already never changes.", token_at(p, 1).text)), t.pos.offset, t.end, "let")
		p.tokens[p.i].kind = .Let
		return false
	case "function", "def", "func", "fun", "proc":
		if !followed_on_line(p, 1, .Ident) do return false
		fixed(no_such_word(p, t, fmt.tprintf("Functions start with `fn`: `fn %s(a: int): int {{ ... }}`.", token_at(p, 1).text)), t.pos.offset, t.end, "fn")
		p.tokens[p.i].kind = .Fn
		return false
	case "export", "public":
		if !followed_on_line(p, 1, .Ident, .Fn, .Type, .Let, .Mutable, .Opaque, .Interface) do return false
		fixed(no_such_word(p, t, "Write `pub`, which shows it to other packages."), t.pos.offset, t.end, "pub")
		next(p)
		is_pub^ = true
		return true
	case "async":
		if !followed_on_line(p, 1, .Ident, .Fn) do return false
		fixed(no_such_word(p, t, "Any function can block without holding up other tasks, so delete `async`."), t.pos.offset, token_at(p, 1).pos.offset, "")
		next(p)
		return true
	case "private", "internal":
		if !followed_on_line(p, 1, .Ident, .Fn, .Type, .Let, .Mutable, .Opaque, .Interface) do return false
		fixed(no_such_word(p, t, "Delete this. Everything is private to its package unless it's `pub`."), t.pos.offset, token_at(p, 1).pos.offset, "")
		next(p)
		return true
	}
	return false
}

// How an import of a package by this name is written: a standard library's under `std/`.
@(private = "file")
import_written :: proc(name: string) -> string {
	return find_library(name) != nil ? fmt.tprintf("std/%s", name) : name
}

// A declaration Sloppy writes so differently that it can't be read on as anything: says what to write instead. False if this isn't one.
@(private = "file")
foreign_declaration :: proc(p: ^Parser) -> bool {
	t := peek(p)
	name := followed_on_line(p, 1, .Ident) ? token_at(p, 1).text : "T"
	switch t.text {
	case "class", "struct", "record", "data", "object":
		no_such_word(p, t, fmt.tprintf("Write `type %s = {{ field: int }}`, with methods after it as `fn %s.name(self) {{ ... }}`.", name, name))
	case "enum":
		variants := make([dynamic]string, context.temp_allocator)
		for i := p.i + 2; i < len(p.tokens) && p.tokens[i].kind != .RBrace && p.tokens[i].kind != .EOF; i += 1 {
			before := p.tokens[i - 1].kind
			if p.tokens[i].kind == .Ident && (before == .LBrace || before == .Comma) do append(&variants, fmt.tprintf("| %s", p.tokens[i].text))
		}
		listed := len(variants) > 0 ? strings.join(variants[:], " ", context.temp_allocator) : "| First | Second"
		no_such_word(p, t, fmt.tprintf("Write `type %s = %s`.", name, listed))
	case "impl", "extension":
		no_such_word(p, t, fmt.tprintf("Methods are written one at a time, after the type: `fn %s.name(self) {{ ... }}`.", name))
	case "trait", "protocol":
		no_such_word(p, t, fmt.tprintf("Write `interface %s {{ fn name(self): int }}`.", name))
	case "use", "using", "require", "include":
		d := no_such_word(p, t, fmt.tprintf("Write `import %s`.", name == "T" ? "std/time" : import_written(name)))
		if name != "T" do fixed(d, t.pos.offset, token_at(p, 1).pos.offset, find_library(name) != nil ? "import std/" : "import ")
	case "from":
		what := "..."
		if kind_at(p, 2) == .Import do what = source_of(p, token_at(p, 3).pos, token_at(p, 3).end)
		d := fail(p, t, "an import starts with the package", fmt.tprintf("Write `import %s {{ %s }}`.", name == "T" ? "std/time" : import_written(name), what))
		if what != "..." && name != "T" do fixed(d, t.pos.offset, token_at(p, 3).end, fmt.tprintf("import %s {{ %s }}", import_written(name), what))
	case "package", "module", "namespace":
		no_such_word(p, t, "A package is its directory, so delete this line.")
	case "print", "println", "console", "main":
		fail(p, t, "code can't run at the top level of a file", "Put it in `fn main() { ... }`.")
	case:
		return false
	}
	return true
}

// What every statement or expression starting with this word would be a syntax error for anyway.
@(private = "file")
VALUE_STARTS := []Token_Kind{.Ident, .Int, .Float, .String, .Raw_String, .Char, .True, .False, .Try}

// `await f()`, `new T { ... }`, `go f()`, `throw e`, `not x`: nil if this isn't one of them.
@(private = "file")
word_before_value :: proc(p: ^Parser) -> ^Expr {
	t := peek(p)
	if t.kind != .Ident || !followed_on_line(p, 1, ..VALUE_STARTS) do return nil
	switch t.text {
	case "await":
		next(p)
		value := parse_unary(p)
		fixed(no_such_word(p, t, fmt.tprintf("Any function can block without holding up other tasks, so call it: `%s`.", source_of(p, value.pos, value.end))), t.pos.offset, value.pos.offset, "")
		return value
	case "new":
		next(p)
		value := parse_unary(p)
		written := source_of(p, value.pos, value.end)
		if call, is_call := value.v.(Call); is_call do written = source_of(p, call.callee.pos, call.callee.end)
		if _, is_literal := value.v.(Record_Lit); is_literal {
			fixed(no_such_word(p, t, fmt.tprintf("Write `%s`, without `new`.", written)), t.pos.offset, value.pos.offset, "")
		} else {
			no_such_word(p, t, fmt.tprintf("A value is written `%s {{ field: value }}`, with every field, or made by a function such as `%s.empty()`.", written, written))
		}
		return new_expr(t.pos, value.end, Ident{"<error>"})
	case "go", "spawn":
		next(p)
		value := parse_unary(p)
		no_such_word(p, t, fmt.tprintf("Tasks start in a scope: `scope s {{ s.spawn(() => %s) }}`.", source_of(p, value.pos, value.end)))
		return value
	case "throw", "raise":
		next(p)
		value := parse_expr(p)
		text := source_of(p, value.pos, value.end)
		if _, is_text := value.v.(String_Lit); is_text do text = fmt.tprintf("Error(%s)", text)
		no_such_word(p, t, fmt.tprintf("Errors are values: `return Err(%s)`, in a function that returns a `Result`. For a bug, `panic(\"why\")`.", text))
		return new_expr(t.pos, value.end, Ident{"<error>"})
	case "not":
		next(p)
		value := parse_unary(p)
		fixed(no_such_word(p, t, fmt.tprintf("Write `!%s`.", source_of(p, value.pos, value.end))), t.pos.offset, value.pos.offset, "!")
		return new_expr(t.pos, value.end, Unary{.Not, value})
	case "elif", "elsif":
		next(p)
		parse_condition(p)
		fixed(no_such_word(p, t, "Write `else if`."), t.pos.offset, t.end, "else if")
		if at(p, .LBrace) do parse_block(p)
		return new_expr(t.pos, previous_end(p), Ident{"<error>"})
	case "switch", "when":
		next(p)
		subject := parse_condition(p)
		no_such_word(p, t, fmt.tprintf("Write `match %s {{ pattern => value, _ => other }}`.", source_of(p, subject.pos, subject.end)))
		if at(p, .LBrace) do skip_braces(p)
		return new_expr(t.pos, previous_end(p), Ident{"<error>"})
	}
	return nil
}

// Skips a `{ ... }` that can't mean anything here.
@(private = "file")
skip_braces :: proc(p: ^Parser) {
	depth := 0
	for !at(p, .EOF) {
		t := next(p)
		if t.kind == .LBrace do depth += 1
		if t.kind == .RBrace {
			depth -= 1
			if depth <= 0 do return
		}
	}
}

// `try { ... } catch (e) { ... } finally { ... }`.
@(private = "file")
try_block :: proc(p: ^Parser) -> ^Expr {
	t := next(p)
	fail(p, t, "Sloppy has no `try` block", "Errors are values: `match f() { Ok(x) => ..., Err(e) => ... }`, or `if let Err(e) = f() { ... }`. `try f()` passes one on to the caller.")
	skip_braces(p)
	for at(p, .Ident) && (token_at(p).text == "catch" || token_at(p).text == "finally" || token_at(p).text == "except") {
		next(p)
		for !at(p, .LBrace) && !at(p, .EOF) && !token_at(p).newline_before do next(p)
		if at(p, .LBrace) do skip_braces(p)
	}
	return new_expr(t.pos, previous_end(p), Ident{"<error>"})
}

// `(x) { ... }` after `fn`, as other languages write a closure.
@(private = "file")
fn_as_closure :: proc(p: ^Parser) -> ^Expr {
	t := next(p)
	params := "x: int"
	if at(p, .LParen) {
		open := peek(p)
		depth := 0
		for !at(p, .EOF) {
			inner := next(p)
			if inner.kind == .LParen do depth += 1
			if inner.kind == .RParen {
				depth -= 1
				if depth == 0 do break
			}
		}
		params = source_of(p, Pos{offset = open.pos.offset + 1}, max(previous_end(p) - 1, open.pos.offset + 1))
	}
	if accept(p, .Colon) do parse_type(p)
	if at(p, .LBrace) do skip_braces(p)
	fail(p, t, "a closure doesn't start with `fn`", fmt.tprintf("Write `(%s) => {{ ... }}`, or `(%s) => value`.", params, params))
	return new_expr(t.pos, previous_end(p), Ident{"<error>"})
}

// `fn helper(a: int): int { ... }` inside another function, read as the closure it should be, so the statement can be the `let` it should be
// and using it isn't another mistake. One at the start of a line never gets here: `unclosed_at` takes the function before it to be missing
// its `}`, and it's read as a declaration of its own. Nil if it doesn't make a closure.
@(private = "file")
nested_fn :: proc(p: ^Parser) -> (lambda: ^Expr, name: Token) {
	t := peek(p)
	name = peek(p, 1)
	next(p)
	// What's been found about the enclosing function stays with that function.
	returns_value, reads_types, asks_kind := p.ast.returns_value, p.ast.reads_types, p.ast.asks_kind
	previous_calls := slice.clone(p.ast.previous_calls[:], context.temp_allocator)
	d := parse_fn_after_keyword(p, false)
	p.ast.returns_value, p.ast.reads_types, p.ast.asks_kind = returns_value, reads_types || d.reads_types, asks_kind || d.asks_kind
	clear(&p.ast.previous_calls)
	append(&p.ast.previous_calls, ..previous_calls)
	signature := "(a: int)"
	if d.body != nil do signature = strings.trim_space(source_of(p, Pos{offset = name.end}, d.body.pos.offset))
	if strings.contains_rune(signature, '\n') || !strings.has_prefix(signature, "(") do signature = "(a: int)"
	fail(p, t, "a function can't be declared inside another", fmt.tprintf("Write `let %s = %s => {{ ... }}`, or move it out to the top level.", d.name, signature))
	if d.body == nil || d.owner != "" do return nil, name
	params := make([dynamic]Lambda_Param)
	for a in d.args do append(&params, Lambda_Param{name = a.name, pos = a.pos, type = a.type})
	body := new_expr(d.body.pos, d.body.end, Block_Expr{d.body})
	return new_expr(t.pos, previous_end(p), Lambda{params = params[:], ret = d.ret, body = body}), name
}

// `|a, b| a + b`
@(private = "file")
pipes_as_closure :: proc(p: ^Parser) -> ^Expr {
	t := next(p)
	from := token_at(p).pos
	for !at(p, .Pipe) && !at(p, .EOF) && !token_at(p).newline_before do next(p)
	params := source_of(p, from, token_at(p).pos.offset)
	accept(p, .Pipe)
	body := parse_body_expr(p)
	fixed(fail(p, t, "a closure isn't written between `|`s", fmt.tprintf("Write `(%s) => %s`.", strings.trim_space(params), source_of(p, body.pos, body.end))), t.pos.offset, body.pos.offset, fmt.tprintf("(%s) => ", strings.trim_space(params)))
	return new_expr(t.pos, body.end, Ident{"<error>"})
}

// `{ "a": 1 }` and `{ a: 1 }` must name their type, and neither is a block.
@(private = "file")
untyped_braces :: proc(p: ^Parser) -> ^Expr {
	t := peek(p)
	if p.data {
		fields := parse_record_fields(p)
		lit := Record_Lit{fields = fields, rest = p.saw_rest}
		if p.saw_rest do record_set_rest_pos(&lit, p.rest_at.pos)
		return new_expr(t.pos, previous_end(p), lit)
	}
	if kind_at(p, 1) == .String || kind_at(p, 1) == .Raw_String {
		key := source_of(p, token_at(p, 1).pos, token_at(p, 1).end)
		fail(p, t, "a map isn't written out with `{ ... }`", fmt.tprintf("Build one: `Map.empty().put(%s, value)`.", key))
	} else {
		// What it would be with a dot in front, for the checker to refuse: it knows whether the type is known here, which is what says whether a dot is all that's missing.
		fields := parse_record_fields(p)
		lit := Record_Lit{target = new_expr(t.pos, t.pos.offset, Dot_Name{name = ""}), fields = fields, undotted = true, rest = p.saw_rest}
		if p.saw_rest do record_set_rest_pos(&lit, p.rest_at.pos)
		return new_expr(t.pos, previous_end(p), lit)
	}
	skip_braces(p)
	return new_expr(t.pos, previous_end(p), Ident{"<error>"})
}

// `for (let i = 0; i < 3; i++)`, `for (;;)` or `for (x of xs)`. Nil for `for (a, b) in pairs`, which is what a `(` after `for` usually is.
@(private = "file")
parenthesized_for :: proc(p: ^Parser, t: Token) -> ^Stmt {
	depth := 0
	semicolons := make([dynamic]int, context.temp_allocator)
	in_at, close := -1, -1
	scan: for i := p.i; i < len(p.tokens); i += 1 {
		tok := p.tokens[i]
		#partial switch tok.kind {
		case .LParen:
			depth += 1
		case .RParen:
			depth -= 1
			if depth == 0 {
				close = i
				break scan
			}
		case .Semicolon:
			if depth == 1 do append(&semicolons, i)
		case .In:
			if depth == 1 do in_at = i
		case .Ident:
			if depth == 1 && tok.text == "of" do in_at = i
		case .LBrace, .EOF:
			break scan
		}
	}
	if close < 0 || (len(semicolons) == 0 && in_at < 0) do return nil

	first := p.i + 1
	if p.tokens[first].kind == .Let || p.tokens[first].kind == .Var || (p.tokens[first].kind == .Ident && p.tokens[first].text == "const") do first += 1
	name := p.tokens[first].kind == .Ident ? p.tokens[first].text : "_"
	help, header := "", ""
	switch {
	case in_at >= 0:
		iterable := source_of(p, p.tokens[in_at + 1].pos, p.tokens[close - 1].end)
		help = fmt.tprintf("Write `for %s in %s {{ ... }}`.", name, iterable)
		header = fmt.tprintf("for %s in %s", name, iterable)
	case first == semicolons[0] && len(semicolons) == 2 && semicolons[1] == semicolons[0] + 1 && close == semicolons[1] + 1:
		help = "Write `while true { ... }`."
		header = "while true"
	case len(semicolons) == 2 && p.tokens[first + 1].kind == .Assign && p.tokens[semicolons[0] + 1].text == name && p.tokens[semicolons[0] + 2].kind == .Lt:
		range := fmt.tprintf("%s..%s", source_of(p, p.tokens[first + 2].pos, p.tokens[semicolons[0] - 1].end), source_of(p, p.tokens[semicolons[0] + 3].pos, p.tokens[semicolons[1] - 1].end))
		help = fmt.tprintf("Write `for %s in %s {{ ... }}`, which stops before the end.", name, range)
		// Only if it counts up by one.
		if close - semicolons[1] == 4 && p.tokens[semicolons[1] + 2].kind == .Plus && p.tokens[semicolons[1] + 3].kind == .Plus do header = fmt.tprintf("for %s in %s", name, range)
	case:
		help = fmt.tprintf("Write `for %s in 0..10 {{ ... }}`, which stops before the end, or a `var` and a `while`.", name)
	}
	message := in_at >= 0 ? "a `for` isn't written with parentheses" : "Sloppy has no C-style `for`"
	d := fail(p, peek(p), message, help)
	if header != "" do fixed(d, t.pos.offset, p.tokens[close].end, header)
	p.i = close + 1
	f := For_Stmt{name = name, name_pos = t.pos, iterable = new_expr(t.pos, t.end, Ident{"<error>"})}
	if at(p, .LBrace) do f.body = parse_block(p)
	if f.body == nil do f.body = new(Block)
	return new_stmt(t.pos, previous_end(p), f)
}

// `import { app } from "http"`, `import * as http from "http"` or `import http from "http"`.
@(private = "file")
import_from :: proc(p: ^Parser) -> bool {
	first := peek(p)
	from := -1
	for i := p.i; i < len(p.tokens) && p.tokens[i].kind != .EOF; i += 1 {
		if i > p.i && p.tokens[i].newline_before do break
		if p.tokens[i].kind == .Ident && p.tokens[i].text == "from" do from = i
	}
	if from < 0 || p.tokens[from + 1].kind != .String || p.tokens[from + 1].newline_before do return false
	path := strings.trim(p.tokens[from + 1].text, "\"")
	written := import_written(path)
	replacement := fmt.tprintf("import %s", written)
	#partial switch first.kind {
	case .LBrace:
		replacement = fmt.tprintf("import %s %s", written, source_of(p, first.pos, p.tokens[from - 1].end))
	case .Star:
		replacement = fmt.tprintf("import %s as %s", written, p.tokens[from - 1].text)
	case:
		if p.tokens[from - 1].text != path do replacement = fmt.tprintf("import %s as %s", written, first.text)
	}
	fixed(fail(p, first, "an import starts with the package", fmt.tprintf("Write `%s`.", replacement)), p.tokens[p.i - 1].pos.offset, p.tokens[from + 1].end, replacement)
	p.i = from + 2
	return true
}

// `->`, in a type or where an arm's arrow goes.
@(private = "file")
at_thin_arrow :: proc(p: ^Parser) -> bool {
	return at(p, .Minus) && kind_at(p, 1) == .Gt && token_at(p, 1).pos.offset == token_at(p).end
}

// `-> int` or ` int` where the `: int` goes, in `fn` and in a function's type.
@(private = "file")
misplaced_return_type :: proc(p: ^Parser, written: string) {
	t := peek(p)
	previous := previous_end(p)
	if at_thin_arrow(p) {
		next(p)
		next(p)
	}
	ret := parse_type(p)
	fixed(fail(p, t, "a return type goes after a `:`", fmt.tprintf("Write `%s: %s`.", written, source_of(p, ret.pos, ret.end))), previous, ret.pos.offset, ": ")
}

// Whether what starts at this offset is the first thing in its statement.
@(private = "file")
starts_statement :: proc(p: ^Parser, offset: int) -> bool {
	i := p.i
	for i > 0 && p.tokens[i].pos.offset > offset do i -= 1
	if i == 0 || p.tokens[i].newline_before do return true
	#partial switch p.tokens[i - 1].kind {
	case .LBrace, .Semicolon:
		return true
	}
	return false
}

@(private = "file")
ends_expression :: proc(t: Token) -> bool {
	#partial switch t.kind {
	case .Semicolon, .RParen, .RBrace, .RBracket, .Comma, .EOF:
		return true
	}
	return t.newline_before
}

// `a ? b : c`, which reads on as `b`, since that's usually a value of the right type.
@(private = "file")
ternary :: proc(p: ^Parser, cond: ^Expr) -> ^Expr {
	question := next(p)
	then := parse_binary(p, 1)
	if !accept(p, .Colon) {
		fail(p, question, "Sloppy has no `a ? b : c`", fmt.tprintf("Write `if %s {{ %s }} else {{ other }}`.", source_of(p, cond.pos, cond.end), source_of(p, then.pos, then.end)))
		return then
	}
	other := parse_binary(p, 1)
	written := fmt.tprintf("if %s {{ %s }} else {{ %s }}", source_of(p, cond.pos, cond.end), source_of(p, then.pos, then.end), source_of(p, other.pos, other.end))
	fixed(fail(p, question, "Sloppy has no `a ? b : c`", fmt.tprintf("Write `%s`.", written)), cond.pos.offset, other.end, written)
	return then
}

// A program's files can ask for the same C. Linking a `.c` twice would define everything in it twice.
add_once :: proc(list: ^[dynamic]string, item: string) {
	if !slice.contains(list[:], item) do append(list, item)
}

// What a string in `defines` says, with its `\"` and `\\` undone, and false if it has any other escape, or an interpolation.
define_text :: proc(quoted: string) -> (text: string, ok: bool) {
	body := strings.trim_suffix(strings.trim_prefix(quoted, "\""), "\"")
	if strings.contains(body, "${") do return body, false
	out := strings.builder_make()
	for i := 0; i < len(body); i += 1 {
		if body[i] == '\\' {
			if i + 1 >= len(body) || (body[i + 1] != '"' && body[i + 1] != '\\') do return body, false
			i += 1
		}
		strings.write_byte(&out, body[i])
	}
	return strings.to_string(out), true
}

// Whether C could name something this: letters, digits and `_`, not starting with a digit.
is_c_name :: proc(name: string) -> bool {
	if name == "" || name[0] >= '0' && name[0] <= '9' do return false
	for b in transmute([]u8)name do if !(b == '_' || b >= 'a' && b <= 'z' || b >= 'A' && b <= 'Z' || b >= '0' && b <= '9') do return false
	return true
}

// `import std/time`, `import editor/ui as panes`, `import std/gooey.*` or `import std/time { PlainDate, Instant }`.
@(private = "file")
parse_import :: proc(p: ^Parser, ast: ^File_AST) {
	next(p)
	if import_from(p) do return
	// A path that goes anywhere but down from the root is refused, and nothing is loaded for it.
	bad_path :: proc(p: ^Parser) {
		fail(p, peek(p), "an import's path can't be absolute or relative, or be in quotes", "Name the package by its path in the project's source directory, as `import editor/ui`. That directory is `src` beside `sloppy.scoop`, unless the manifest says otherwise.")
		for !at(p, .EOF) && !token_at(p).newline_before do next(p)
	}
	segment :: proc(p: ^Parser) -> (Token, bool) {
		#partial switch kind_at(p) {
		case .Slash, .Dot, .DotDot, .String, .Raw_String:
			bad_path(p)
			return {}, false
		}
		name := expect_name(p, "a package name")
		return name, name.kind == .Ident
	}
	first, ok := segment(p)
	if !ok do return
	d := Import_Decl {
		path = first.text,
		pos  = first.pos,
		end  = first.end,
	}
	for accept(p, .Slash) {
		part, part_ok := segment(p)
		if !part_ok do return
		d.path = fmt.aprintf("%s/%s", d.path, part.text)
		d.end = part.end
	}
	d.path_end = d.end
	if kind_at(p) == .Ident && token_at(p).text == "as" && !token_at(p).newline_before {
		next(p)
		d.alias = expect_name(p, "a name for the package").text
	}
	switch {
	case at(p, .Dot):
		next(p)
		star := expect(p, .Star)
		d.star, d.end = true, star.end
	case at(p, .LBrace) && !token_at(p).newline_before:
		next(p)
		names := make([dynamic]Import_Name)
		for !at(p, .RBrace) && !at(p, .EOF) {
			name := expect_name(p, "a name from the package")
			if name.kind != .Ident do break
			append(&names, Import_Name{name.text, name.pos, name.end})
			// `{ Duration as D }`, as TypeScript and Rust have it. Read past, so the rest of the import still counts.
			if as := peek(p); as.kind == .Ident && as.text == "as" && kind_at(p, 1) == .Ident {
				next(p)
				other := next(p)
				fail(p, Token{pos = as.pos, end = other.end}, "a name from a package can't be given another name", fmt.tprintf("Leave out `as %s`. Only a package can be: `import %s as t`, and then `t.%s`.", other.text, d.path, name.text))
			}
			if !accept_comma(p) do break
		}
		expect(p, .RBrace)
		d.names = names[:]
	}
	d.stop = max(previous_end(p), d.end)
	append(&ast.imports, d)
	end_statement(p)
}

// `extern "header.h" { type Window; fn make(): Window? }`: what a C header provides, in terms Sloppy can check.
@(private = "file")
parse_extern :: proc(p: ^Parser, ast: ^File_AST) {
	expect(p, .Extern)
	header := expect(p, .String)
	header_name := header.kind == .String ? strings.trim(header.text, "\"") : ""
	if header.kind == .String do add_once(&ast.includes, header_name)
	// `extern "turbojpeg.h" checked { ... }` has the C compiler compare each declaration with the header.
	checked := at(p, .Ident) && token_at(p).text == "checked" && kind_at(p, 1) == .LBrace
	if checked do next(p)
	expect(p, .LBrace)
	for !at(p, .RBrace) && !at(p, .EOF) {
		mark_item(p)
		is_pub := accept(p, .Pub)
		// `blocking fn read_card(): string` can wait, so a program with tasks calls it on the blocking pool.
		is_blocking := at(p, .Ident) && token_at(p).text == "blocking" && kind_at(p, 1) == .Fn
		if is_blocking do next(p)
		// `const TJPF_RGB: cint` is a name the header gives a value: a `#define`, an `enum`'s member or a variable.
		if !is_blocking && at(p, .Ident) && token_at(p).text == "const" && kind_at(p, 1) == .Ident {
			next(p)
			parse_extern_const(p, ast, is_pub, checked, header_name)
			continue
		}
		#partial switch kind_at(p) {
		case .Fn:
			p.in_extern = true
			clear(&p.extern_params)
			p.extern_ret_c, p.extern_frees = "", {}
			d := parse_fn(p, is_pub)
			p.in_extern = false
			d.is_extern = true
			d.is_blocking = is_blocking
			d.c_header = header_name
			at_name := Token {
				pos = d.pos,
				end = d.end,
			}
			if d.body != nil do fail(p, at_name, fmt.tprintf("`%s` is declared in `extern`, so it can't have a body here", d.name))
			// `fn math.sqrt(x: float): float` is C's `sqrt`, reached through `math`. With `self` it would need wrapping.
			if d.has_self do fail(p, at_name, "a C function can't be a method", "Wrap it in a Sloppy method if that's how it should read.")
			if len(d.params) > 0 do fail(p, at_name, "a C function can't be generic")
			extern_signature(p, d, at_name, checked, header_name)
			append(&ast.fns, d)
		case .Type:
			next(p)
			name := expect_declared_name(p, "a type's name")
			d := new(Type_Decl)
			d.name, d.pos, d.end, d.kind, d.is_mutable, d.is_pub = name.text, name.pos, name.end, .Foreign, true, is_pub
			d.c_header = header_name
			// `type Tj = "tjhandle"`: what C calls it, for a handle that isn't a pointer to a struct of this name.
			if at(p, .Assign) && kind_at(p, 1) == .String {
				next(p)
				d.c_spelling = c_name_written(p, next(p))
			} else if at(p, .Assign) && kind_at(p, 1) == .Ident && token_at(p, 1).text == "struct" && (kind_at(p, 2) == .LBrace || kind_at(p, 2) == .String) {
				// `type Size = struct { width: f32, height: f32 }`: a struct that's passed and returned whole, and a record here.
				next(p)
				next(p)
				parse_extern_struct(p, d, checked, header_name)
			} else if at(p, .Assign) && kind_at(p, 1) == .Ident && token_at(p, 1).text == "int" && kind_at(p, 2) == .String {
				// `type Off = int "off_t"`: a whole number C has a name of its own for, and an `int` here.
				next(p)
				target := parse_type(p)
				d.kind, d.is_mutable, d.target = .Alias, false, target
				d.c_number = c_name_written(p, next(p))
				d.c_header = header_name
			} else if at(p, .Assign) {
				fail(p, peek(p), "a C type is opaque here, unless it's a `struct` or a number", "`type T = struct { x: f32, y: f32 }` is a struct that's copied each way, with those fields. `type T = int \"c_name\"` is a whole number C has a name for, as `off_t`. `type T = \"c_name\"` says what C calls an opaque one, which is reached into through functions.")
				for !at(p, .EOF) && !at(p, .RBrace) && !token_at(p).newline_before do next(p)
			}
			if d.c_struct != nil && at(p, .Ident) && token_at(p).text == "drops" {
				fail(p, peek(p), "a `struct` is copied, so there's nothing of C's to drop", "Leave `drops` out. What C keeps and closes is an opaque type: `type T drops close`.")
			}
			if d.c_number != "" && at(p, .Ident) && token_at(p).text == "drops" {
				fail(p, peek(p), "a number is copied, so there's nothing of C's to drop", "Leave `drops` out. What C keeps and closes is an opaque type: `type T drops close`.")
			}
			if at(p, .Ident) && token_at(p).text == "drops" {
				next(p)
				d.drops = expect_name(p, "the C function that closes it")
				d.c_header, d.c_checked = header_name, checked
			}
			end_statement(p)
			append(&ast.types, d)
		case:
			fail(p, peek(p), fmt.tprintf("expected `fn`, `type` or `const` in an `extern` block, but found %s", describe(peek(p))))
			next(p)
			for !at(p, .EOF) && !at(p, .RBrace) && !token_at(p).newline_before do next(p)
		}
	}
	expect(p, .RBrace)
}

// What a string in an `extern` block says C calls something, which can't be nothing.
@(private = "file")
c_name_written :: proc(p: ^Parser, written: Token) -> string {
	name := strings.trim_space(strings.trim(written.text, "\""))
	if name == "" do fail(p, written, "this is where C's name for it goes, and there's none", "Write what the header calls it, as `\"struct timespec\"`, or leave the string out where C's name is the same.")
	return name
}

// `struct { width: f32, height: f32 }`, or `struct "struct timespec" { tv_sec: clong, tv_nsec: clong }` where C calls it something else. A field
// is named as C names it. Its type is a number, a `bool`, another struct, or `f32[16]` for an array of numbers. A `..` after the fields keeps
// the rest of C's struct in the record, as `struct "wuffs_base__status" { .. }` keeps all of one whose fields aren't the program's to read.
@(private = "file")
parse_extern_struct :: proc(p: ^Parser, d: ^Type_Decl, checked: bool, header: string) {
	in_c := new(Extern_Struct)
	in_c.c_name, in_c.checked, in_c.header = d.name, checked, header
	if at(p, .String) {
		if written := c_name_written(p, next(p)); written != "" do in_c.c_name = written
	}
	d.kind, d.is_mutable, d.c_struct = .Record, false, in_c
	fields := make([dynamic]Field_Decl)
	c_fields := make([dynamic]Extern_Field)
	lengths := make([dynamic]Extern_Length)
	expect(p, .LBrace)
	for !at(p, .RBrace) && !at(p, .EOF) {
		mark_item(p)
		before := p.i
		// `..` is the rest of C's struct, kept as C has it. It's the last thing in the braces, as it is in a pattern.
		if at(p, .DotDot) {
			dots := next(p)
			in_c.rest, in_c.rest_pos = true, dots.pos
			accept_comma(p)
			if !at(p, .RBrace) && !at(p, .EOF) {
				fail(p, peek(p), "`..` is the rest of the struct, so it goes last", "Write the fields the program reads and sets first, and then `..`.")
				for !at(p, .RBrace) && !at(p, .EOF) do next(p)
			}
			break
		}
		if keyword_at(p) && kind_at(p, 1) != .Colon do break
		name := expect_declared_field_name(p)
		expect(p, .Colon)
		// `ptr: pointer MutBytes` lends a buffer for the call, as a parameter does. Only a word with a type after it, so a type can be called that.
		lent := at(p, .Ident) && token_at(p).text == "pointer" && followed_on_line(p, 1, .Ident)
		if lent do next(p)
		type, c_type := c_number_type(parse_type(p))
		field := Extern_Field{c_type = c_type, pointer = lent}
		// `len: csize = lengthOf ptr`: how long the buffer in another field is. C's struct has it and the record doesn't.
		if at(p, .Assign) && kind_at(p, 1) == .Ident && peek(p, 1).text == "lengthOf" && followed_on_line(p, 2, .Ident) {
			next(p)
			next(p)
			of := next(p)
			if !lent {
				append(&lengths, Extern_Length{name = name.text, pos = name.pos, end = name.end, type = type, c_type = c_type, length_of = of, source = -1})
				if p.i == before || (!accept_comma(p) && !token_at(p).newline_before) do break
				continue
			}
			fail(p, name, fmt.tprintf("`%s` is a `pointer`, so it can't be a length too", name.text), fmt.tprintf("A length is a number, in a field of its own, as in `size: csize = lengthOf %s`.", name.text))
		}
		if at(p, .LBracket) && kind_at(p, 1) == .Int && kind_at(p, 2) == .RBracket {
			next(p)
			count := next(p)
			fits: bool
			field.count, fits = strconv.parse_int(count.text)
			if !fits || field.count > MAX_C_ARRAY {
				fail(p, count, fmt.tprintf("`%s` can't be an array of that many", name.text), fmt.tprintf("An array in a C struct is a list here, and it's copied each way, so it has at most %d.", MAX_C_ARRAY))
				field.count = 1
			}
			field.count_pos, field.count_end = count.pos, count.end
			close := next(p)
			list := new_type_expr()
			list.pos, list.end = type.pos, close.end
			list.v = Type_Name{slice.clone([]string{"List"}), slice.clone([]^Type_Expr{type})}
			type = list
		} else if at(p, .Assign) {
			fail(p, peek(p), "a field of a C struct can't have a default", "One that isn't set is zero in C. Set it where the struct is made. The one thing that can follow a `=` here is `lengthOf` and the name of a field that lends a buffer.")
			next(p)
			_ = parse_expr(p)
		}
		append(&fields, Field_Decl{name = name.text, pos = name.pos, end = name.end, type = type})
		append(&c_fields, field)
		if p.i == before || (!accept_comma(p) && !token_at(p).newline_before) do break
	}
	expect(p, .RBrace)
	d.fields, in_c.fields, in_c.lengths = fields[:], c_fields[:], lengths[:]
}

// The most an array in a C struct can have. One is copied whole wherever its struct goes, so this is far more than any should.
MAX_C_ARRAY :: 1 << 20

// What a function just read is in C, kept only if its declaration says more than its own parameters and result do: any `out`, `inout`,
// `pointer`, `lengthOf` or `frees`, one of C's own number types, or a `checked` block. What the function returns here is then C's result and
// each `out` and `inout`, in order: a tuple if that's more than one.
@(private = "file")
extern_signature :: proc(p: ^Parser, d: ^Fn_Decl, at_name: Token, checked: bool, header: string) {
	needed := checked || p.extern_ret_c != "" || p.extern_frees.text != ""
	for x in p.extern_params do needed = needed || x.kind != .Plain || x.pointer || x.c_type != "" || x.frees.text != ""
	if !needed do return
	// `: void` is nothing, so an `out` beside it comes back alone.
	if d.ret != nil {
		if name, is_name := d.ret.v.(Type_Name); is_name && len(name.parts) == 1 && name.parts[0] == "void" do d.ret = nil
	}
	sig := new(Extern_Sig)
	sig.params = slice.clone(p.extern_params[:])
	sig.ret, sig.ret_c_type, sig.frees, sig.checked, sig.header = d.ret, p.extern_ret_c, p.extern_frees, checked, header
	d.c_sig = sig
	parts := make([dynamic]^Type_Expr)
	if d.ret != nil do append(&parts, d.ret)
	for x in sig.params {
		if x.kind != .Out && x.kind != .Inout || x.type == nil do continue
		part := x.type
		// C may leave an opaque type's pointer NULL, or a string's, so that comes back as `T?`.
		name, is_name := part.v.(Type_Name)
		if x.kind == .Out && is_name && !(len(name.parts) == 1 && is_number_name(name.parts[0])) {
			part = new_type_expr()
			part.pos, part.end = x.type.pos, x.type.end
			part.v = Type_Optional{x.type, true}
		}
		append(&parts, part)
	}
	if len(parts) == (d.ret != nil ? 1 : 0) do return
	if len(parts) == 1 {
		d.ret = parts[0]
		return
	}
	if len(parts) > MAX_TUPLE {
		fail(p, at_name, fmt.tprintf("`%s` would return a tuple of %d values, and a tuple can hold at most %d", d.name, len(parts), MAX_TUPLE), "What C returns and each `out` and `inout` come back together. Wrap it in a small C helper that gives back fewer.")
		resize(&parts, MAX_TUPLE)
	}
	t := new_type_expr()
	t.pos, t.end = at_name.pos, at_name.end
	t.v = Type_Name{slice.clone([]string{tuple_name(len(parts))}), parts[:]}
	d.ret = t
}

@(private = "file")
is_number_name :: proc(name: string) -> bool {
	switch name {
	case "int", "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "float", "f32", "bool": return true
	}
	return false
}

// `const NAME: T` in an `extern` block: a top-level `let` whose value is C's `NAME`, read where it's used. It's a call of a function of its
// own that nobody can name, so that it's checked and converted as what a C function returns is.
@(private = "file")
parse_extern_const :: proc(p: ^Parser, ast: ^File_AST, is_pub, checked: bool, header: string) {
	name := expect_declared_name(p, "a constant's name")
	if !accept(p, .Colon) {
		fail(p, name, fmt.tprintf("the constant `%s` needs a type", name.text), fmt.tprintf("Write `const %s: i32`, or whichever number type, `bool` or `string` it is in C.", name.text))
		for !at(p, .EOF) && !at(p, .RBrace) && !token_at(p).newline_before do next(p)
		return
	}
	type, c_type := c_number_type(parse_type(p))
	if at(p, .Assign) {
		fail(p, peek(p), fmt.tprintf("`%s` is C's, so its value is the header's to give", name.text), "Take the `=` and what follows out. A constant of this program's own is a `let` outside the block.")
		for !at(p, .EOF) && !at(p, .RBrace) && !token_at(p).newline_before do next(p)
	}
	end_statement(p)
	f := new(Fn_Decl)
	f.name, f.pos, f.end, f.ret = fmt.aprintf("$const_%s", name.text), name.pos, name.end, type
	f.is_extern, f.is_generated, f.c_name, f.shown_as = true, true, name.text, name.text
	f.c_sig = new(Extern_Sig)
	f.c_sig.ret, f.c_sig.ret_c_type, f.c_sig.checked, f.c_sig.is_const, f.c_sig.header = type, c_type, checked, true, header
	append(&ast.fns, f)
	d := new(Const_Decl)
	d.name, d.pos, d.end, d.is_pub, d.type = name.text, name.pos, name.end, is_pub, type
	d.value = new_expr(name.pos, name.end, Call{callee = new_expr(name.pos, name.end, Ident{f.name})})
	d.extern_const = f
	append(&ast.consts, d)
}

@(private = "file")
skip_to_next_declaration :: proc(p: ^Parser) {
	next(p)
	for {
		#partial switch kind_at(p) {
		case .EOF, .Fn, .Type, .Interface, .Pub, .Mutable, .Opaque, .Import:
			if token_at(p).newline_before || at(p, .EOF) do return
		}
		next(p)
	}
}

@(private = "file")
parse_type_params :: proc(p: ^Parser) -> []Type_Param_Decl {
	if !at(p, .Lt) do return nil
	mark_in_type(p)
	next(p)
	params := make([dynamic]Type_Param_Decl)
	for !at(p, .Gt) && !at(p, .EOF) {
		name := expect_declared_name(p, "a type parameter's name")
		param := Type_Param_Decl {
			name = name.text,
			pos  = name.pos,
		}
		// `T: Ord + Shown`: the interfaces it has to implement, which lets the body use what they provide.
		if accept(p, .Colon) {
			bounds := make([dynamic]^Type_Expr)
			append(&bounds, parse_type(p))
			for at(p, .Plus) || at(p, .Amp) {
				joined := next(p)
				if joined.kind == .Amp do fixed(fail(p, joined, "bounds are joined with `+`", fmt.tprintf("Write `%s: A + B` for a `%s` that's both.", name.text, name.text)), joined.pos.offset, joined.end, "+")
				append(&bounds, parse_type(p))
			}
			param.bounds = bounds[:]
		}
		if accept(p, .Assign) do param.default = parse_type(p)
		append(&params, param)
		if !accept_comma(p) do break
	}
	mark_in_type(p)
	expect(p, .Gt)
	return params[:]
}

@(private = "file")
parse_fields :: proc(p: ^Parser, in_mutable: bool, in_opaque := false, owner := "T") -> []Field_Decl {
	expect(p, .LBrace)
	fields := make([dynamic]Field_Decl)
	for !at(p, .RBrace) && !at(p, .EOF) {
		mark_item(p)
		before := p.i
		if at(p, .At) do skip_annotation(p)
		// A `fn` taking `self` was meant to be in here. Any other `fn` is the next declaration, and the `}` is missing.
		if at(p, .Fn) && kind_at(p, 1) == .Ident && kind_at(p, 2) == .LParen && token_at(p, 3).text == "self" {
			method := parse_fn(p, false)
			fail(p, Token{pos = method.pos, end = method.end}, "a method goes after its type, not inside it", fmt.tprintf("Write `fn %s.%s(self) {{ ... }}` after the `}}`.", owner, method.name))
			accept(p, .Comma)
			continue
		}
		// `pub fn` here is the next declaration, and the `}` is missing.
		is_pub := at(p, .Pub) && (kind_at(p, 1) == .Var || kind_at(p, 2) == .Colon)
		if is_pub {
			pub_token := next(p)
			if !in_opaque do fail(p, pub_token, "`pub` on a field only means something in an `opaque type`", "Write `opaque type` to keep the other fields in this package, or leave `pub` out. A field of any other type can be seen wherever the type can.")
		}
		is_var := at(p, .Var) && kind_at(p, 1) != .Colon
		var_token := peek(p)
		if is_var do next(p)
		if is_var && !in_mutable {
			fail(p, var_token, "only a `mutable type` can have `var` fields", "Write `mutable type` if this is meant to change in place, or use `value with { field }` to make an updated copy.")
		}
		// Without a `:`, this is the next declaration, and the `}` is missing.
		if keyword_at(p) && kind_at(p, 1) != .Colon do break
		name := expect_declared_field_name(p)
		expect(p, .Colon)
		type := parse_type(p)
		default: ^Expr
		if accept(p, .Assign) do default = parse_expr(p)
		append(&fields, Field_Decl{name = name.text, pos = name.pos, end = name.end, type = type, is_var = is_var, is_pub = is_pub, default = default})
		if p.i == before || (!accept_comma(p) && !token_at(p).newline_before) do break
	}
	expect(p, .RBrace)
	return fields[:]
}

@(private = "file")
parse_type_decl :: proc(p: ^Parser, is_pub, is_mutable, is_opaque: bool) -> ^Type_Decl {
	keyword := expect(p, .Type)
	name := expect_declared_name(p, "a type's name")
	d := new(Type_Decl)
	d.name, d.pos, d.end, d.is_pub, d.is_mutable, d.is_opaque = name.text, name.pos, name.end, is_pub, is_mutable, is_opaque
	// `type fs.Info = ...`: a type under one of the prelude's namespaces, which checking allows only there. See `namespaced_type`.
	if accept(p, .Dot) {
		inner := expect_declared_name(p, "a type's name")
		d.name, d.end = fmt.aprintf("%s.%s", name.text, inner.text), inner.end
	}
	d.params = parse_type_params(p)
	head_end := previous_end(p)
	// `type Status(code: int, title: string) =` and variants under it: a union of names, each with its values.
	with_values := at(p, .LParen) && union_with_values_ahead(p)
	if with_values {
		next(p)
		values := make([dynamic]Field_Decl)
		for !at(p, .RParen) && !at(p, .EOF) {
			field := expect_declared_field_name(p)
			expect(p, .Colon)
			append(&values, Field_Decl{name = field.text, pos = field.pos, end = field.end, type = parse_type(p)})
			// `tags: List<string> = []`, as a record's field can have. Read past, so the variants are still read.
			if at(p, .Assign) {
				eq := next(p)
				default_value := parse_expr(p)
				fail(p, Token{pos = eq.pos, end = default_value.end}, "the values of a union's variants can't have defaults", fmt.tprintf("Take out `%s`, and give each variant its `%s`.", source_of(p, eq.pos, default_value.end), field.text))
			}
			if !accept_comma(p) do break
		}
		expect(p, .RParen)
		d.values = values[:]
	}
	// `type UserId(int)`: a type of one value, made with `UserId(1)` and read with `id.value`.
	one_value := !with_values && accept(p, .LParen)
	if one_value {
		d.kind = .Distinct
		// `opaque type Error(pub message: string)`: other packages read what it holds by its name, as an `opaque` record's `pub` field.
		pub_token: Token
		if at(p, .Pub) && kind_at(p, 1) != .Colon {
			pub_token = next(p)
			if !is_opaque do fail(p, pub_token, "`pub` on what a type holds only means something in an `opaque type`", "Write `opaque type` to keep making one in this package, or leave `pub` out. What any other type holds can be read wherever the type can.")
			d.held_pub = is_opaque
		}
		// `type Age(years: int)`: what it holds has a name, so only `age.years` reads it.
		if kind_at(p, 1) == .Colon {
			held := expect_declared_field_name(p)
			d.held_name, d.held_pos, d.held_end = held.text, held.pos, held.end
			expect(p, .Colon)
		}
		d.target = parse_type(p)
		// `value` is every unnamed one's, so there's nothing of this type's own for `pub` to mark.
		if d.held_pub && d.held_name == "" {
			fail(p, pub_token, "`pub` marks what a type holds by the name it's read with, and this gives it none", fmt.tprintf("Name it, as in `opaque type %s(pub text: %s)`, so `.text` reads it.", d.name, source_of(p, d.target.pos, d.target.end)))
			d.held_pub = false
		}
		if at(p, .Comma) {
			fail(p, peek(p), "a type of one value holds exactly one", fmt.tprintf("Use a record, as in `type %s = {{ a: int, b: int }}`, so that each has a name.", d.name))
			for !at(p, .RParen) && !at(p, .EOF) && !token_at(p).newline_before do next(p)
		}
		expect(p, .RParen)
	}
	if accept(p, .Colon) {
		conforms := make([dynamic]^Type_Expr)
		for {
			append(&conforms, parse_type(p))
			if !accept_comma(p) do break
		}
		d.conforms = conforms[:]
	}
	if one_value {
		if at(p, .Assign) {
			fail(p, peek(p), fmt.tprintf("`type %s(...)` already says what it holds", d.name), "Delete what comes after it, apart from a `where`.")
			for !at(p, .EOF) && !token_at(p).newline_before do next(p)
		}
		parse_type_rule(p, d)
		end_statement(p)
		return d
	}
	expect(p, .Assign)

	switch {
	case at(p, .LBrace):
		d.kind = .Record
		d.fields = parse_fields(p, is_mutable, is_opaque, name.text)
	// `view` and `changes` are only keywords here, before a type's name on the same line, so a program can still use them as names.
	case at(p, .Ident) && (token_at(p).text == "view" || token_at(p).text == "changes") && kind_at(p, 1) == .Ident && !token_at(p, 1).newline_before:
		word := next(p)
		d.kind = .Record
		d.derived = new(Derived_Decl)
		d.derived.changes, d.derived.word = word.text == "changes", word.pos
		d.derived.of = parse_type(p)
		d.derived.items = parse_derived_items(p, d.derived.changes)
		d.derived.rest, d.derived.rest_pos = p.saw_rest, p.rest_at.pos
		// It has no rule of its own: a view is made from a value that passed its own rule, and a change's `applyTo` checks the rule of what it makes.
		if at(p, .Ident) && token_at(p).text == "where" {
			fail(p, peek(p), fmt.tprintf("a %s has no rule of its own", d.derived.changes ? "change" : "view"), d.derived.changes ? "Take the `where` out. `applyTo` checks the rule of what it makes." : "Take the `where` out. A view is made from a value that has passed its own rule.")
			for !at(p, .EOF) && !token_at(p).newline_before do next(p)
			for !at(p, .EOF) && !token_at(p).newline_before do next(p)
		}
	case at(p, .Pipe), unmarked_union_ahead(p):
		d.kind = .Union
		// `type Color = Red | Green`, as TypeScript writes one. Checking says whether these were meant as variants, as `Red` could be a type.
		d.unmarked = !at(p, .Pipe)
		variants := make([dynamic]Variant_Decl)
		for first := d.unmarked; first || accept(p, .Pipe); first = false {
			v := expect_declared_name(p, "a variant's name")
			variant := Variant_Decl {
				name = v.text,
				pos  = v.pos,
				end  = v.end,
			}
			if len(d.values) > 0 && accept(p, .LParen) {
				values := make([dynamic]^Expr)
				for !at(p, .RParen) && !at(p, .EOF) {
					append(&values, parse_expr(p))
					if !accept_comma(p) do break
				}
				expect(p, .RParen)
				variant.values = values[:]
			} else if at(p, .LBrace) {
				variant.fields = parse_fields(p, false)
			} else if accept(p, .LParen) {
				payload := make([dynamic]^Type_Expr)
				for !at(p, .RParen) && !at(p, .EOF) {
					append(&payload, parse_type(p))
					if !accept_comma(p) do break
				}
				expect(p, .RParen)
				variant.payload = payload[:]
			}
			append(&variants, variant)
		}
		d.variants = variants[:]
	case at(p, .String) || at(p, .Raw_String):
		// `type Size = "small" | "large"`, as TypeScript writes one.
		fail(p, peek(p), "a union's variants are names, each after a `|`", fmt.tprintf("As in `type %s = | Small | Large`.", d.name))
		d.kind = .Union
		for !at(p, .EOF) && (!token_at(p).newline_before || at(p, .Pipe)) do next(p)
		return d
	case:
		d.target = parse_type(p)
		target := source_of(p, d.target.pos, d.target.end)
		// Read as one or the other, so what uses it isn't wrong as well. Only a type of its own can have a rule.
		d.kind = is_opaque || is_primitive_name(d.target) ? .Distinct : .Alias
		parse_type_rule(p, d)
		if d.rule != nil {
			d.kind = .Distinct
			fixed(report(p.file, keyword.pos, d.target.end, fmt.tprintf("a type with a rule is written `type %s(%s) where ...`", d.name, target)), head_end, d.target.end, fmt.tprintf("(%s)", target))
		} else {
			report(p.file, keyword.pos, d.target.end, fmt.tprintf("`type %s = ...` is for a record, `{{ ... }}`, or a union, `| A | B`", d.name), fmt.tprintf("Write `type %s(%s)` for a type of its own, or `alias %s = %s` for another name for `%s`.", d.name, target, d.name, target, target))
		}
		end_statement(p)
		return d
	}
	parse_type_rule(p, d)
	end_statement(p)
	return d
}

// Whether the parentheses after a type's name are what each variant of a union has, as `type Status(code: int) = | Ok(200)`, rather than what a
// type of one value holds: a `=` follows them, before the line ends, and a `|` follows that.
@(private = "file")
union_with_values_ahead :: proc(p: ^Parser) -> bool {
	depth := 0
	for i := p.i; i < len(p.tokens); i += 1 {
		t := p.tokens[i]
		if i > p.i && t.newline_before && depth == 0 do return false
		#partial switch t.kind {
		case .LParen: depth += 1
		case .RParen: depth -= 1
		case .Assign:
			if depth == 0 do return i + 1 < len(p.tokens) && p.tokens[i + 1].kind == .Pipe
		case .EOF: return false
		}
	}
	return false
}

// Whether what follows `=` is a union whose first variant has no `|`, as in `type Color = Red | Green`, or across lines, `Red` on one and
// `| Green` on the next: names joined by `|`, each of which may hold something, as `Circle(float)` or `Box { w: int }` do.
@(private = "file")
unmarked_union_ahead :: proc(p: ^Parser) -> bool {
	i := p.i
	pipes := 0
	for {
		if p.tokens[i].kind != .Ident do return false
		i += 1
		// What the variant holds, in brackets or braces, on the same line.
		if open := p.tokens[i].kind; (open == .LParen || open == .LBrace) && !p.tokens[i].newline_before {
			close: Token_Kind = open == .LParen ? .RParen : .RBrace
			depth := 0
			for ; p.tokens[i].kind != .EOF; i += 1 {
				if p.tokens[i].kind == open do depth += 1
				if p.tokens[i].kind == close do depth -= 1
				if depth == 0 do break
			}
			if p.tokens[i].kind == .EOF do return false
			i += 1
		}
		if p.tokens[i].kind != .Pipe do return pipes > 0 && (p.tokens[i].newline_before || p.tokens[i].kind == .EOF)
		pipes += 1
		i += 1
	}
}

// What a view or a change lists: `name`, `name: Through`, a view's `total = amount`, or a change's `address { city, street }`.
@(private = "file")
parse_derived_items :: proc(p: ^Parser, changes: bool) -> []Derived_Item {
	expect(p, .LBrace)
	items := make([dynamic]Derived_Item)
	rest, rest_at := false, Token{}
	defer p.saw_rest, p.rest_at = rest, rest_at
	for !at(p, .RBrace) && !at(p, .EOF) {
		mark_item(p)
		before := p.i
		// `view User { givenName, .. }`: the rest of what it's of is left out, so it's read as itself. Last, as in a pattern.
		if at(p, .DotDot) {
			rest_at = next(p)
			rest = true
			accept_comma(p)
			if !at(p, .RBrace) do fail(p, rest_at, "`..` is the rest of the fields, so it goes last", "Move it to the end of the list.")
			if changes do fail(p, rest_at, "a change has no `..`", "A change lists the fields a client can set, and keeps the rest of what it changes as it is.")
			continue
		}
		if keyword_at(p) && kind_at(p, 1) != .Colon && kind_at(p, 1) != .Comma && kind_at(p, 1) != .RBrace do break
		if at(p, .String) || at(p, .Raw_String) {
			if item, ok := parse_keyed_item(p, changes); ok do append(&items, item)
			if p.i == before || (!accept_comma(p) && !token_at(p).newline_before) do break
			continue
		}
		name := expect_field_name(p)
		item := Derived_Item{name = name.text, pos = name.pos, end = name.end, from = name.text}
		switch {
		case at(p, .LBrace):
			if !changes do fail(p, peek(p), "a view's field goes through another view by its name", fmt.tprintf("Declare a view of what `%s` is, and write `%s: ThatView`.", name.text, name.text))
			item.nested, item.is_nested = parse_derived_items(p, changes), true
		case at(p, .Colon):
			next(p)
			item.type = parse_type(p)
		}
		if at(p, .Assign) {
			equals := next(p)
			source := expect_field_name(p)
			item.from, item.from_pos = source.text, source.pos
			if changes do fail(p, equals, "a change's fields are called what they are in what's changed", fmt.tprintf("Write `%s`, as a change has to say which field it sets.", source.text))
		}
		append(&items, item)
		if p.i == before || (!accept_comma(p) && !token_at(p).newline_before) do break
	}
	expect(p, .RBrace)
	return items[:]
}

// `"user-id" = userId` in a view: a key that can't be a name, for the field or method it's made from, which is what the program calls it.
@(private = "file")
parse_keyed_item :: proc(p: ^Parser, changes: bool) -> (item: Derived_Item, ok: bool) {
	t := next(p)
	quote: u8 = t.kind == .Raw_String ? '`' : '"'
	key := len(t.text) >= 2 && t.text[len(t.text) - 1] == quote ? t.text[1:len(t.text) - 1] : ""
	is_name := key != ""
	for i in 0 ..< len(key) {
		ch := key[i]
		is_name = is_name && (ch == '_' || ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z' || i > 0 && ch >= '0' && ch <= '9')
	}
	ok = true
	switch {
	case changes:
		fail(p, t, "a change's fields are called what they are in what's changed", "Use the field's own name. A change is read by the names of what it changes.")
		ok = false
	case key == "" || strings.contains_any(key, "\\\"`$\n") || strings.has_prefix(t.text, "\"\"\"") || strings.has_prefix(t.text, "```"):
		fail(p, t, "a key is plain text between quotes", "As in `\"user-id\" = userId`.")
		ok = false
	case is_name:
		fixed(fail(p, t, fmt.tprintf("`%s` can be a name, so it isn't written in quotes", key), fmt.tprintf("Write `%s = ...`. Quotes are for a key that can't be a name, as `\"user-id\"` can't.", key)), t.pos.offset, t.end, key)
		ok = false
	}
	item = Derived_Item{name = key, key = key, pos = t.pos, end = t.end, from = key}
	if !at(p, .Assign) {
		if ok do fail(p, peek(p), fmt.tprintf("`\"%s\"` needs what it's made from", key), fmt.tprintf("Write `\"%s\" = someField`, where `someField` is what the program calls it.", key))
		return item, false
	}
	next(p)
	source := expect_field_name(p)
	item.from, item.from_pos, item.name = source.text, source.pos, source.text
	if at(p, .Colon) {
		next(p)
		item.type = parse_type(p)
	}
	return item, ok
}

// `alias Owner = UserId`: another name for a type, and the same type.
@(private = "file")
parse_alias :: proc(p: ^Parser, is_pub: bool) -> ^Type_Decl {
	keyword := next(p)
	name := expect_declared_name(p, "an alias's name")
	d := new(Type_Decl)
	d.name, d.pos, d.end, d.is_pub, d.kind = name.text, name.pos, name.end, is_pub, .Alias
	d.params = parse_type_params(p)
	if at(p, .Colon) {
		fail(p, peek(p), "an alias can't say what it conforms to", "Write it on the aliased type instead.")
		for accept(p, .Colon) || accept(p, .Comma) do parse_type(p)
	}
	expect(p, .Assign)
	if at(p, .LBrace) || at(p, .Pipe) {
		fixed(fail(p, peek(p), "an alias is another name for a type that exists, and this would be a new one", fmt.tprintf("Write `type %s = ...`.", d.name)), keyword.pos.offset, keyword.end, "type")
		d.kind = .Record
		if at(p, .LBrace) do skip_braces(p)
		else do skip_to_next_declaration(p)
		return d
	}
	d.target = parse_type(p)
	if at(p, .Ident) && token_at(p).text == "where" {
		fail(p, peek(p), "an alias can't have a `where`", fmt.tprintf("A rule makes a type of its own: write `type %s(%s) where ...`.", d.name, source_of(p, d.target.pos, d.target.end)))
		next(p)
		parse_expr(p)
	}
	end_statement(p)
	return d
}

// `where ...`, and what a client is told with `else`.
@(private = "file")
parse_type_rule :: proc(p: ^Parser, d: ^Type_Decl) {
	is_mutable := d.is_mutable
	if at(p, .Ident) && token_at(p).text == "where" {
		p.tokens[p.i].word_keyword = true
		where_word := next(p)
		rule_starts, said_before := p.i, len(p.file.diagnostics)
		d.rule = parse_expr(p)
		rule_ends := p.i
		// From its first token to its last, which can be a `(` and a `)` that the expression's own place leaves out, as in `(self.length <= 5)` and
		// `!(self.length > 12)`.
		rule_text_start, rule_text_end := d.rule.pos.offset, d.rule.end
		if rule_ends > rule_starts {
			rule_text_start = min(rule_text_start, p.tokens[rule_starts].pos.offset)
			rule_text_end = max(rule_text_end, p.tokens[rule_ends - 1].end)
		}
		d.rule_text = strings.join(strings.fields(p.file.text[rule_text_start:rule_text_end]), " ")
		target_is_name := true
		if d.target != nil do _, target_is_name = d.target.v.(Type_Name)
		switch {
		case is_mutable:
			fail(p, where_word, "a `mutable type` can't have a `where`", "Put the rule on the type of a field, or make the type immutable. Its fields change one at a time, so a rule about them could be false halfway through a change.")
			d.rule = nil
		case d.kind == .Union:
			fail(p, where_word, "a union can't have a `where` yet", "Put the rule on a type its variants hold.")
			d.rule = nil
		case d.target != nil && !target_is_name:
			fail(p, where_word, "a `where` has to be on a record or a named type")
			d.rule = nil
		case:
			// A rule makes this its own type, so what's checked stays checked.
			if d.kind == .Alias do d.kind = .Distinct
			holds := rule_fn(d)
			append(&p.ast.fns, holds)
			// A rule that might call something can give a `string?`, which is what's wrong, where others give whether they hold. So it's also a
			// function of whatever it gives, which is the rule as written and what an editor reads. The function that says whether it holds is
			// then a second reading of it, as a tree is only ever checked as one thing: see `rule_holds_when_none`.
			if rule_might_call(p.file.text[d.rule.pos.offset:d.rule.end]) && len(p.file.diagnostics) == said_before {
				p.i = rule_starts
				again := parse_expr(p)
				p.i = rule_ends
				why := rule_fn(d)
				why.name, why.ret, why.returns_value = rule_why_name(d.name), nil, true
				append(&p.ast.fns, why)
				holds.is_generated = true
				holds.body = generated_block(d, generated_stmt(d, Return_Stmt{value = again}))
			}
		}
		if at(p, .Else) {
			p.tokens[p.i].rule_else = true
			next(p)
			parse_rule_else(p, d)
		}
	}
}

// What a client is told when a rule is broken: `else "has to be at least 1"`, or `else Invalid("too_small", "has to be at least 1")` to add
// a code it can match on. It's only ever literal text, because a `${self}` would put a `Password` in a response.
@(private = "file")
parse_rule_else :: proc(p: ^Parser, d: ^Type_Decl) {
	plain_text :: proc(e: ^Expr) -> (string, bool) {
		lit, is_text := e.v.(String_Lit)
		if !is_text || len(lit.parts) > 0 do return "", false
		return strings.concatenate(lit.segments), true
	}
	e := parse_expr(p)
	refuse :: proc(p: ^Parser, e: ^Expr, message: string, help := "") {
		report(p.file, e.pos, e.end, message, help)
	}
	shape_help := "Write `else \"has to be at least 1\"`, or `else Invalid(\"too_small\", \"has to be at least 1\")` to give a code as well."
	message_expr := e
	if call, is_call := e.v.(Call); is_call {
		callee, is_name := call.callee.v.(Ident)
		if !is_name || callee.name != "Invalid" || len(call.args) != 2 || call_trailing(call) != nil {
			refuse(p, e, "an `else` on a rule says what a client is told, and this doesn't", shape_help)
			return
		}
		code, code_ok := plain_text(call.args[0].value)
		if !code_ok || !is_rule_code(code) {
			refuse(p, call.args[0].value, "a code has to be plain text in `lower_snake_case`", "Write it out as plain text, as `\"too_small\"`. Clients match on it, so it shouldn't change with the code around it.")
			return
		}
		d.rule_code = code
		message_expr = call.args[1].value
	}
	message, is_plain := plain_text(message_expr)
	switch {
	case !is_plain:
		if _, is_text := message_expr.v.(String_Lit); is_text {
			refuse(p, message_expr, "what a rule tells a client has to be plain text, with no `${...}`", "Write the text out without `${...}`. It could show the value, and a `Password` shouldn't end up in a response.")
		} else {
			refuse(p, message_expr, "an `else` on a rule says what a client is told, and this doesn't", shape_help)
		}
		d.rule_code = ""
	case message == "":
		refuse(p, message_expr, "this tells a client nothing", "Leave the `else` out and it's told that the value isn't valid.")
		d.rule_code = ""
	case:
		d.rule_message = message
	}
}

@(private = "file")
is_rule_code :: proc(code: string) -> bool {
	if len(code) == 0 || code[0] < 'a' || code[0] > 'z' do return false
	for i in 0 ..< len(code) {
		c := code[i]
		if !(c == '_' || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')) do return false
	}
	return true
}

// `type UserId = int` made a type of its own, because a second name for a number wouldn't stop anything being mixed up.
is_primitive_name :: proc(target: ^Type_Expr) -> bool {
	name, is_name := target.v.(Type_Name)
	if !is_name || len(name.parts) != 1 || len(name.args) != 0 do return false
	switch name.parts[0] {
	case "int", "float", "bool", "string", "Char", "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "f32":
		return true
	}
	return false
}

// A rule is a function of what's being checked, `self`: `self.x` is a record's field, and in a type of one value `self` is what it holds,
// as `self.value` (or `self.years` for a named one) is. See `own_in_rule` in check.odin.
@(private = "file")
rule_fn :: proc(d: ^Type_Decl) -> ^Fn_Decl {
	f := new(Fn_Decl)
	f.name, f.pos, f.end = rule_fn_name(d.name), d.rule.pos, d.rule.end
	f.holds_one = d.target != nil
	f.rule_of = d
	// A generic type's rule is a function of the same parameters, so it can ask about them, as `where patternProblem<T>(self)` does.
	f.params = slice.clone(d.params)
	f.args = slice.clone([]Param_Decl{{name = "self", pos = d.rule.pos, end = d.rule.end, type = own_type_expr(d)}})
	f.ret = name_type_expr(d, "bool")
	f.body = generated_block(d, generated_stmt(d, Return_Stmt{value = d.rule}))
	return f
}

rule_fn_name :: proc(type_name: string) -> string {return fmt.aprintf("$where_%s", type_name)}
rule_why_name :: proc(type_name: string) -> string {return fmt.aprintf("$why_%s", type_name)}
rule_might_call :: proc(rule: string) -> bool {return strings.contains(rule, "(")}

// A rule that gives a `string?` holds when that's `None`. Its function is written as that once the checker knows, as the rule as written isn't a `bool`.
rule_holds_when_none :: proc(f: ^Fn_Decl) {
	d := f.rule_of
	asked := generated_call(d, rule_why_name(d.name), generated_name(d, "self"))
	holds := new(Expr)
	holds.pos, holds.end = d.rule.pos, d.rule.end
	holds.v = Binary{op = .Eq, left = asked, right = generated_name(d, "None")}
	f.holds_one = false // `self` is the value here, to hand on, and not what it holds
	f.body = generated_block(d, generated_stmt(d, Return_Stmt{value = holds}))
}


// The type itself, as it's written where its parameters are in scope: `Pattern<T>`.
@(private = "file")
own_type_expr :: proc(d: ^Type_Decl) -> ^Type_Expr {
	t := name_type_expr(d, d.name)
	if len(d.params) == 0 do return t
	args := make([]^Type_Expr, len(d.params))
	for param, i in d.params do args[i] = name_type_expr(d, param.name)
	t.v = Type_Name{parts = slice.clone([]string{d.name}), args = args}
	return t
}

@(private = "file")
name_type_expr :: proc(d: ^Type_Decl, name: string) -> ^Type_Expr {
	t := new_type_expr()
	t.pos, t.end = d.pos, d.end
	t.v = Type_Name{parts = slice.clone([]string{name})}
	return t
}

@(private = "file")
generated_name :: proc(d: ^Type_Decl, name: string) -> ^Expr {
	e := new(Expr)
	e.pos, e.end = d.pos, d.end
	e.v = Ident{name}
	return e
}

@(private = "file")
generated_call :: proc(d: ^Type_Decl, callee: string, arg: ^Expr) -> ^Expr {
	e := new(Expr)
	e.pos, e.end = d.pos, d.end
	e.v = Call{callee = generated_name(d, callee), args = slice.clone([]Call_Arg{{value = arg}})}
	return e
}

@(private = "file")
generated_stmt :: proc(d: ^Type_Decl, v: Stmt_Variant) -> ^Stmt {
	s := new(Stmt)
	s.pos, s.end, s.v = d.pos, d.end, v
	return s
}

@(private = "file")
generated_block :: proc(d: ^Type_Decl, stmts: ..^Stmt) -> ^Block {
	b := new(Block)
	b.pos, b.end, b.close = d.pos, d.end, d.pos
	b.stmts = slice.clone(stmts)
	return b
}

@(private = "file")
parse_interface :: proc(p: ^Parser, is_pub, is_mutable: bool) -> ^Interface_Decl {
	expect(p, .Interface)
	name := expect_declared_name(p, "an interface's name")
	d := new(Interface_Decl)
	d.name, d.pos, d.end, d.is_pub, d.is_mutable = name.text, name.pos, name.end, is_pub, is_mutable
	// `interface text.Shown for int`: an interface's list is in its own declaration, so another package can't add to it.
	qualified := ""
	if at(p, .Dot) {
		last := name
		for accept(p, .Dot) do last = expect_name(p, "an interface's name")
		// A name that's missing, as in `interface a.`, ends where it was looked for, which can be before the dot.
		qualified = last.end > name.pos.offset && last.end <= len(p.file.text) ? p.file.text[name.pos.offset:last.end] : name.text
		d.name, d.end = last.text, max(last.end, name.end)
	}
	d.params = parse_type_params(p)
	// `interface HttpError: Marshal`, what each of its types says too. Only `Marshal` means anything there, which the checker says.
	if accept(p, .Colon) {
		asks := make([dynamic]^Type_Expr)
		for {
			append(&asks, parse_type(p))
			// `interface E: Marshal + Ord`, as a bound is written: only `Marshal` can be asked, and nothing's joined to it.
			for at(p, .Plus) {
				joined := next(p)
				_ = parse_type(p)
				fail(p, joined, "an interface can ask only that its types are `Marshal`, so nothing's joined to it with `+`", "Take `+` and what follows it out, and write that on each type that's one.")
			}
			if !accept_comma(p) do break
		}
		d.asks = asks[:]
	}
	if accept(p, .For) {
		listed := make([dynamic]^Type_Expr)
		for {
			append(&listed, parse_type(p))
			if !accept_comma(p) do break
		}
		d.listed = listed[:]
	}
	if qualified != "" {
		first := "int"
		if len(d.listed) > 0 {
			te := d.listed[0]
			if te.pos.offset >= 0 && te.end > te.pos.offset && te.end <= len(p.file.text) do first = p.file.text[te.pos.offset:te.end]
		}
		fail(p, Token{pos = name.pos, end = d.end}, fmt.tprintf("only the package that declares `%s` can say which types are one", qualified), fmt.tprintf("Wrap it in a type of your own that conforms, as `type Wrapped(%s): %s`, which gets its methods from what it holds.", first, qualified))
		d.listed = nil
	}
	expect(p, .LBrace)
	methods := make([dynamic]^Fn_Decl)
	for !at(p, .RBrace) && !at(p, .EOF) {
		mark_item(p)
		// A word that goes before a function elsewhere. A method here is only what a type has to have, and its default an ordinary body.
		if kind_at(p, 1) == .Fn && (at(p, .Pub) || at(p, .Extern) || at(p, .Ident) && (token_at(p).text == "test" || token_at(p).text == "blocking")) {
			word := next(p)
			help: string
			switch word.text {
			case "pub": help = "Take `pub` off. A method of an interface is as public as the interface is."
			case "test": help = "Take `test` off. An interface is in every build, and so is what its methods' defaults do."
			case: help = fmt.tprintf("Take `%s` off. That's for a C function in an `extern` block, and a default is an ordinary body.", word.text)
			}
			fixed(fail(p, word, fmt.tprintf("a method in an interface can't be `%s`", word.text), help), word.pos.offset, token_at(p).pos.offset, "")
		}
		if !at(p, .Fn) {
			fail(p, peek(p), fmt.tprintf("expected a method like `fn name(self): int`, but found %s", describe(peek(p))))
			next(p)
			continue
		}
		expect(p, .Fn)
		method := parse_fn_after_keyword(p, false, in_interface = true)
		if method.body != nil do keep_default(p, d, method)
		append(&methods, method)
	}
	expect(p, .RBrace)
	d.methods = methods[:]
	return d
}

// A body after an interface's method is its default: what a type that says the interface gets when it doesn't write the method. The method stays
// as one with no body is, and the body is a function of the file's, so everything that walks functions' bodies comes to it. What can't be a
// default says so here, and is then a method with no default.
@(private = "file")
keep_default :: proc(p: ^Parser, d: ^Interface_Decl, method: ^Fn_Decl) {
	body := method.body
	method.body = nil
	at := Token{pos = method.pos, end = method.end}
	switch {
	case !method.has_self:
		fail(p, Token{pos = body.pos, end = body.pos.offset + 1}, fmt.tprintf("`%s` has no `self`, so it can't have a default: a default is what a value of a type that says `%s` does", method.name, d.name), fmt.tprintf("Write `fn %s(self, ...)`, or end it after its return type and write `fn T.%s(...)` for each type that is one.", method.name, method.name))
		return
	case method.reads_types:
		fail(p, at, fmt.tprintf("the default of `%s` reads types, with an `inline for` or a `match type`, which a default can't yet", method.name), "Put that in a function of its own, and call it from the default.")
		return
	}
	for a in method.args do if a.comptime {
		fail(p, Token{pos = a.pos, end = a.end}, fmt.tprintf("`%s` is `comptime`, which a method with a default can't take, as a call through `%s` doesn't say which type's method runs", a.name, d.name), "Take `comptime` off.")
		return
	}
	if len(method.previous_calls) > 0 {
		fail(p, at, fmt.tprintf("the default of `%s` calls `previous`, and there's no method before a default", method.name))
		return
	}
	given := new_clone(method^)
	given.body, given.owner, given.default_of = body, d.name, d
	method.default = given
	// The method itself is only its signature again.
	method.returns_value, method.previous_calls, method.asks_kind, method.value_loops = false, nil, false, nil
	append(&p.ast.fns, given)
}

@(private = "file")
parse_fn :: proc(p: ^Parser, is_pub: bool) -> ^Fn_Decl {
	expect(p, .Fn)
	return parse_fn_after_keyword(p, is_pub)
}

@(private = "file")
// A method can be called what a keyword is, as a field can, since it's only reached after a `.`; a function couldn't be called by that name.
parse_fn_after_keyword :: proc(p: ^Parser, is_pub: bool, in_interface := false, step: ^Token = nil) -> ^Fn_Decl {
	first: Token
	if step != nil {
		first = step^
	} else {
		first = next(p) if in_interface && keyword_at(p) else expect_declared_name(p, "a function's name")
	}
	d := new(Fn_Decl)
	d.pos, d.end, d.is_pub = first.pos, first.end, is_pub
	d.name = first.text
	// A step is named for its sentence, and which of the steps with that sentence it is, with a name nobody can write, so it's the same function after
	// an edit above it. Two with one sentence are said to be a mistake where a line matches both.
	if step != nil {
		sentence := step.text[1:len(step.text) - 1] if len(step.text) >= 2 else ""
		same := 0
		for other in p.ast.steps do if other.sentence == sentence do same += 1
		d.name = fmt.aprintf("$step%08x_%d", hash.fnv32a(transmute([]u8)sentence), same)
	}
	if step == nil && accept(p, .Dot) {
		method := next(p) if keyword_at(p) else expect_declared_name(p, "a method's name")
		d.owner = first.text
		d.name = method.text
		d.end = method.end
		// `fn fs.Info.dangling(self)`: a method of a type under a namespace.
		if accept(p, .Dot) {
			inner := next(p) if keyword_at(p) else expect_declared_name(p, "a method's name")
			d.owner, d.name, d.end = fmt.aprintf("%s.%s", first.text, method.text), inner.text, inner.end
		}
	}
	if step == nil do d.params = parse_type_params(p)
	// A step that takes nothing can leave out `()`.
	has_params := step == nil || at(p, .LParen)
	if has_params do expect(p, .LParen)
	args: Short_List(Param_Decl)
	lost := !has_params // nothing here looks like a parameter, already reported once
	for has_params && !at(p, .RParen) && !at(p, .EOF) {
		before := p.i
		// `comptime` is only a word here, before a parameter's name, so a parameter can still be called that.
		known := at(p, .Ident) && token_at(p).text == "comptime" && p.i + 2 < len(p.tokens) && p.tokens[p.i + 1].kind == .Ident && p.tokens[p.i + 2].kind == .Colon
		if known do next(p)
		name := expect_name(p, "a parameter's name")
		if p.i == before {
			for !at(p, .RParen) && !at(p, .LBrace) && !at(p, .EOF) do next(p)
			accept(p, .RParen)
			lost = true
			break
		}
		if name.text == "self" && short_len(args) == 0 {
			d.has_self, d.self_pos = true, name.pos
		} else {
			param := Param_Decl {
				name = name.text,
				pos  = name.pos,
				end  = name.end,
				comptime = known,
			}
			in_c := Extern_Param {
				name = name.text,
				pos  = name.pos,
				end  = name.end,
				arg  = -1,
			}
			if accept(p, .Colon) {
				if p.in_extern do extern_param_word(p, &in_c)
				param.type = parse_type(p)
				if p.in_extern do param.type, in_c.c_type = c_number_type(param.type)
				// `message: out string frees sqlite3_free`: C made the string for the caller, who frees it with that.
				if p.in_extern && at(p, .Ident) && token_at(p).text == "frees" && followed_on_line(p, 1, .Ident) {
					next(p)
					in_c.frees = next(p)
				}
				// `n: out int` in a function of the program's own, as C# and Swift have it.
				if word, is_name := param.type.v.(Type_Name); !p.in_extern && is_name && len(word.parts) == 1 && len(word.args) == 0 && followed_on_line(p, 0, .Ident) {
					switch word.parts[0] {
					case "out", "inout", "pointer":
						fail(p, Token{pos = param.type.pos, end = param.type.end}, fmt.tprintf("`%s` is only a word in an `extern` block, for a C function's parameters", word.parts[0]), "A function here returns what it makes: a tuple, as `(int, int)`, for more than one value.")
						param.type = parse_type(p)
					}
				}
			} else if followed_on_line(p, 0, .Ident) {
				// `a int`
				param.type = parse_type(p)
				fixed(fail(p, name, "a parameter's type goes after a `:`", fmt.tprintf("Write `%s: %s`.", name.text, source_of(p, param.type.pos, param.type.end))), name.end, param.type.pos.offset, ": ")
			}
			if p.in_extern && at(p, .Assign) && kind_at(p, 1) == .Ident && peek(p, 1).text == "lengthOf" && followed_on_line(p, 2, .Ident) {
				// `size: csize = lengthOf data`: how long another parameter is, which the caller doesn't pass.
				next(p)
				next(p)
				in_c.length_of = next(p)
				if in_c.kind == .Out {
					fail(p, in_c.length_of, fmt.tprintf("`%s` is an `out`, which C fills, so it can't start as a length", name.text), "Write `inout` for what's passed and comes back.")
				} else if in_c.kind == .Plain {
					in_c.kind = .Length
				}
			} else if p.in_extern && in_c.kind == .Out && at(p, .Assign) {
				fail(p, next(p), fmt.tprintf("`%s` is an `out`, which C fills, so it can't have a default", name.text), "Take the `=` and what follows out. The caller doesn't pass an `out`.")
				_ = parse_bracketed(p)
			} else if accept(p, .Assign) {
				param.default = parse_bracketed(p)
			}
			if p.in_extern {
				in_c.type = param.type
				if in_c.kind == .Plain || in_c.kind == .Inout && in_c.length_of.text == "" {
					in_c.arg = short_len(args)
					short_append(&args, param)
				}
				append(&p.extern_params, in_c)
			} else {
				short_append(&args, param)
			}
		}
		if !accept_comma(p) do break
	}
	if !lost do expect(p, .RParen)
	d.args = short_finish(&args)
	if accept(p, .Colon) {
		d.ret = parse_type(p)
		if p.in_extern {
			d.ret, p.extern_ret_c = c_number_type(d.ret)
			// `: string frees sqlite3_free`: C made it for the caller, who frees it with that.
			if at(p, .Ident) && token_at(p).text == "frees" && followed_on_line(p, 1, .Ident) {
				next(p)
				p.extern_frees = next(p)
			}
		}
	} else if p.in_extern && at(p, .Ident) && token_at(p).text == "frees" && followed_on_line(p, 0, .Ident) && followed_on_line(p, 1, .Ident) {
		// With nothing returned, which the checker says can't be freed.
		next(p)
		p.extern_frees = next(p)
	} else if at_thin_arrow(p) || followed_on_line(p, 0, .Ident) {
		misplaced_return_type(p, fmt.tprintf("fn %s", source_of(p, first.pos, previous_end(p))))
	}
	p.in_extern = false
	p.ast.returns_value = false
	p.ast.reads_types = false
	p.ast.asks_kind = false
	clear(&p.ast.previous_calls)
	clear(&p.ast.value_loops)
	queries := len(p.ast.sql.queries)
	if at(p, .LBrace) do d.body = parse_block(p)
	d.returns_value = p.ast.returns_value
	d.reads_types = p.ast.reads_types
	d.has_query = len(p.ast.sql.queries) > queries
	d.asks_kind = p.ast.asks_kind
	if len(p.ast.value_loops) > 0 do d.value_loops = slice.clone(p.ast.value_loops[:])
	// What a query becomes is worked out once, before checking, but a template's body is read again for each instance.
	if d.reads_types && d.has_query do fail(p, first, fmt.tprintf("`%s` reads types, with an `inline for` or a `match type`, so it can't have a query in it yet", d.name), "Put the query in a function of its own, and call that.")
	if len(p.ast.previous_calls) > 0 do d.previous_calls = slice.clone(p.ast.previous_calls[:])
	return d
}

// `out`, `inout` or `pointer` before a parameter's type in an `extern` block. Each is only a word with a type after it, so a type can
// still be called that.
@(private = "file")
extern_param_word :: proc(p: ^Parser, in_c: ^Extern_Param) {
	if !at(p, .Ident) || !followed_on_line(p, 1, .Ident) do return
	switch token_at(p).text {
	case "out": in_c.kind = .Out
	case "inout": in_c.kind = .Inout
	case "pointer": in_c.pointer = true
	case: return
	}
	next(p)
}

// C's own number types, which an `extern` block can name so that its declarations say what the header says. Each is an `int` to the program.
C_NUMBER_TYPES := [?][2]string {
	{"cchar", "char"},
	{"cschar", "signed char"},
	{"cuchar", "unsigned char"},
	{"cshort", "short"},
	{"cushort", "unsigned short"},
	{"cint", "int"},
	{"cuint", "unsigned int"},
	{"clong", "long"},
	{"culong", "unsigned long"},
	{"clonglong", "long long"},
	{"culonglong", "unsigned long long"},
	{"csize", "size_t"},
	{"cssize", "ssize_t"},
}

// `cint` as the `int` the program sees, and the `int` that C does. Any other type is as it was, with no C type.
@(private = "file")
c_number_type :: proc(te: ^Type_Expr) -> (^Type_Expr, string) {
	if te == nil do return te, ""
	name, is_name := te.v.(Type_Name)
	if !is_name || len(name.parts) != 1 || len(name.args) > 0 do return te, ""
	for pair in C_NUMBER_TYPES {
		if pair[0] != name.parts[0] do continue
		t := new_type_expr()
		t.pos, t.end = te.pos, te.end
		t.v = Type_Name{slice.clone([]string{"int"}), nil}
		t.text = "int"
		return t, pair[1]
	}
	return te, ""
}

// A complete type written as an argument of `sloppy layout`.
parse_layout_type :: proc(file: ^Source_File) -> ^Type_Expr {
	p := Parser{file = file, tokens = tokenize(file, file.text), ast = new(File_AST)}
	te := parse_type(&p)
	if !at(&p, .EOF) do fail(&p, peek(&p), "expected just one type")
	return te
}

parse_type :: proc(p: ^Parser) -> ^Type_Expr {
	enter_nesting(p)
	defer p.depth -= 1
	first := parse_type_atom(p)
	if !at(p, .Pipe) do return first
	// `A | B`, as error sets are written. A `|` on a new line starts the next variant of a union instead.
	if token_at(p).newline_before do return first
	members := make([dynamic]^Type_Expr)
	append(&members, first)
	for at(p, .Pipe) && !token_at(p).newline_before {
		next(p)
		append(&members, parse_type_atom(p))
	}
	t := new_type_expr()
	t.pos, t.end = first.pos, previous_end(p)
	t.v = Type_Union{members[:]}
	return t
}

@(private = "file")
parse_type_atom :: proc(p: ^Parser) -> ^Type_Expr {
	// Sibling fields with `?` don't make one long chain of optionals.
	outside := p.height
	p.height = 0
	defer p.height = max(outside, p.height)
	t := new_type_expr()
	t.pos = token_at(p).pos

	if at(p, .LParen) {
		from := next(p)
		items := make([dynamic]^Type_Expr)
		for !at(p, .RParen) && !at(p, .EOF) {
			append(&items, parse_type(p))
			if !accept_comma(p) do break
		}
		expect(p, .RParen)
		if len(items) == 1 {
			// With its brackets, since a generated function writes a type as its source text.
			items[0].pos, items[0].end = from.pos, previous_end(p)
			return optional_suffix(p, items[0])
		}
		if !tuple_fits(p, from, len(items)) do items = make([dynamic]^Type_Expr)
		parts := make([]string, 1)
		parts[0] = tuple_name(len(items))
		t.v = Type_Name{parts, items[:]}
		t.end = previous_end(p)
		return optional_suffix(p, t)
	}

	if at(p, .Fn) || at(p, .Mutable) {
		is_mutable := accept(p, .Mutable)
		expect(p, .Fn)
		expect(p, .LParen)
		params := make([dynamic]^Type_Expr)
		for !at(p, .RParen) && !at(p, .EOF) {
			append(&params, parse_type(p))
			if !accept_comma(p) do break
		}
		expect(p, .RParen)
		ret: ^Type_Expr
		if accept(p, .Colon) do ret = parse_type(p)
		if at_thin_arrow(p) do misplaced_return_type(p, "fn(...)")
		t.v = Type_Fn{params[:], ret, is_mutable}
		t.end = previous_end(p)
		return t
	}

	// `[string]` and `[]string`
	if at(p, .LBracket) {
		from := next(p)
		accept(p, .RBracket)
		inner := parse_type(p)
		accept(p, .RBracket)
		written := source_of(p, inner.pos, inner.end)
		fixed(fail(p, from, "a list's type is written `List<T>`", fmt.tprintf("Write `List<%s>`.", written)), from.pos.offset, previous_end(p), fmt.tprintf("List<%s>", written))
		return list_type_of(p, t, inner)
	}

	// `p: { x: int }`, a record's type written in place, as TypeScript has it. Read past as a type that's already been said to be wrong.
	if at(p, .LBrace) && (kind_at(p, 1) == .Ident || keyword_at(p, 1)) && kind_at(p, 2) == .Colon {
		skip_braces(p)
		written := source_of(p, t.pos, previous_end(p))
		fail(p, Token{pos = t.pos, end = previous_end(p)}, "a record's type needs a name", fmt.tprintf("Declare it on its own, as `type Point = %s`, and write `Point` here.", written))
		parts := make([]string, 1)
		parts[0] = "<error>"
		t.v = Type_Name{parts = parts}
		t.end = previous_end(p)
		return optional_suffix(p, t)
	}

	name := expect_name(p, "a type")
	parts := make([dynamic]string, 0, 1)
	append(&parts, name.text)
	for at(p, .Dot) && kind_at(p, 1) == .Ident {
		next(p)
		append(&parts, next(p).text)
	}
	args := make([dynamic]^Type_Expr)
	if at(p, .Lt) {
		mark_in_type(p)
		next(p)
		for !at(p, .Gt) && !at(p, .EOF) {
			append(&args, parse_type(p))
			if !accept_comma(p) do break
		}
		close_type_args(p)
	}
	t.v = Type_Name{parts[:], args[:]}
	t.end = previous_end(p)
	return optional_suffix(p, t)
}

// The `>` that ends a type's arguments. In `let xs: List<List<int>>= []`, the lexer reads `>>=` as one operator, and `>=` in
// `List<int>= []`. Either is said once, and read as the `>` and `=` they were meant to be.
@(private = "file")
close_type_args :: proc(p: ^Parser) {
	t := peek(p)
	if p.speculating == 0 && (t.kind == .Shr_Assign || t.kind == .Ge) {
		if p.split_from != t.pos.offset {
			fixed(fail(p, t, fmt.tprintf("`%s` here reads as one operator", t.text), fmt.tprintf("Put a space before the `=`: `%s =`.", t.text[:len(t.text) - 1])), t.end - 1, t.end - 1, " ")
		}
		p.tokens[p.i].kind = t.kind == .Shr_Assign ? .Ge : .Assign
		p.tokens[p.i].text = t.text[1:]
		p.tokens[p.i].pos.offset += 1
		p.tokens[p.i].pos.col += 1
		p.split_from = p.tokens[p.i].pos.offset
		return
	}
	mark_in_type(p)
	expect(p, .Gt)
}

@(private = "file")
list_type_of :: proc(p: ^Parser, t: ^Type_Expr, inner: ^Type_Expr) -> ^Type_Expr {
	t.v = Type_Name{slice.clone([]string{"List"}), slice.clone([]^Type_Expr{inner})}
	t.end = previous_end(p)
	return t
}

// `User?`, or `string[]` written as another language would.
@(private = "file")
optional_suffix :: proc(p: ^Parser, inner: ^Type_Expr) -> ^Type_Expr {
	t := inner
	// `string[]`
	if at(p, .LBracket) && kind_at(p, 1) == .RBracket && !token_at(p).newline_before {
		from := next(p)
		next(p)
		fixed(fail(p, from, "a list's type is written `List<T>`", fmt.tprintf("Write `List<%s>`.", source_of(p, inner.pos, inner.end))), inner.pos.offset, previous_end(p), fmt.tprintf("List<%s>", source_of(p, inner.pos, inner.end)))
		outer := new_type_expr()
		outer.pos = inner.pos
		return list_type_of(p, outer, inner)
	}
	// `T??`, which the lexer reads as `??`.
	if at(p, .Coalesce) && token_at(p).pos.offset == inner.end {
		q := next(p)
		written := source_of(p, inner.pos, inner.end)
		fixed(fail(p, q, "an optional inside another is written `Option<T?>`", fmt.tprintf("Write `Option<%s?>`.", written)), inner.pos.offset, q.end, fmt.tprintf("Option<%s?>", written))
		outer := new_type_expr()
		outer.pos, outer.end, outer.v = t.pos, q.end, Type_Optional{t, false}
		return outer
	}
	// One `?`: an optional optional is written `Option<T?>`.
	if at(p, .Question) {
		mark_in_type(p)
		next(p)
		add_link(p)
		outer := new_type_expr()
		outer.pos, outer.end = t.pos, previous_end(p)
		outer.v = Type_Optional{t, false}
		t = outer
	}
	return t
}

parse_block :: proc(p: ^Parser) -> ^Block {
	pos := token_at(p).pos
	if accept(p, .LBrace) do return parse_block_after_brace(p, pos)
	fail(p, peek(p), fmt.tprintf("expected `{{`, but found %s", describe(peek(p))), "Add braces, even around one statement: `if ok { ... }`.")
	// `if ok print("x")`, read on as what it clearly means.
	if followed_on_line(p, 0, ..VALUE_STARTS) {
		b := new(Block)
		b.pos = pos
		b.stmts = slice.clone([]^Stmt{parse_stmt(p)})
		b.end = previous_end(p)
		b.close = token_at(p).pos
		return b
	}
	return parse_block_after_brace(p, pos)
}

@(private = "file")
parse_block_after_brace :: proc(p: ^Parser, pos: Pos) -> ^Block {
	b := new(Block)
	b.pos = pos
	enter_nesting(p)
	defer p.depth -= 1

	// Inside braces, the surrounding expression's restrictions no longer apply.
	saved_no_record, saved_arm, saved_guard, saved_brackets, saved_conditions := p.no_record, p.arm_body, p.in_guard, p.in_brackets, p.conditions
	p.no_record, p.arm_body, p.in_guard, p.in_brackets, p.conditions = false, false, false, false, 0
	defer p.no_record, p.arm_body, p.in_guard, p.in_brackets, p.conditions = saved_no_record, saved_arm, saved_guard, saved_brackets, saved_conditions

	stmts: Short_List(^Stmt)
	said := false
	previous: ^Stmt
	for !at(p, .RBrace) && !at(p, .EOF) {
		mark_item(p)
		before := p.i
		stmt := parse_stmt(p)
		short_append(&stmts, stmt)
		if !said && previous != nil do said = after_leaving(p, previous, stmt)
		previous = stmt
		if accept(p, .Semicolon) do continue
		if p.i == before do next(p)
	}
	b.end = token_at(p).end
	b.close = token_at(p).pos
	if at(p, .EOF) {
		b.unclosed = true // which `unclosed_at` has said
	} else {
		next(p)
	}
	b.stmts = short_finish(&stmts)
	return b
}

// A statement after a `return`, `break` or `continue` in the same block never runs, which is an error, said once a block. Most often it's
// a value written on the line after `return`, which a line break leaves out of it, so that's said as what it is.
@(private = "file")
after_leaving :: proc(p: ^Parser, left, next: ^Stmt) -> bool {
	if p.speculating > 0 || (p.stop_at > 0 && p.i >= p.stop_at) do return false
	word := ""
	#partial switch v in left.v {
	case Return_Stmt:
		// A `skip` can come before the `provide` a fixture still has to have.
		if v.is_provide || v.is_skip || strings.has_prefix(p.file.text[left.pos.offset:], "skip") do return false
		word = "return"
	case Jump_Stmt:
		word = v.is_continue ? "continue" : "break"
	case:
		return false
	}
	line_end := strings.index_byte(p.file.text[next.pos.offset:], '\n')
	end := line_end < 0 ? next.end : min(next.end, next.pos.offset + line_end)
	if ret, is_return := left.v.(Return_Stmt); is_return && ret.value == nil && next.pos.line == left.pos.line + 1 && next.pos.col > left.pos.col {
		text := source_of(p, next.pos, next.end)
		d := report(p.file, next.pos, end, "a line break ends a `return`, so this isn't what it returns, and it never runs", fmt.tprintf("Write `return %s` on one line, or move this to before the `return`.", strings.contains(text, "\n") ? "..." : text))
		relate(d, left.pos, left.end, "this `return` gives back nothing")
		return true
	}
	d := report(p.file, next.pos, end, fmt.tprintf("this never runs, as the `%s` before it always leaves", word), "Take it out, or move it to before that.")
	relate(d, left.pos, left.end, fmt.tprintf("this `%s` leaves", word))
	return true
}

// Like `skip`, `cases {` is a word, not a keyword: a name and a `{` on one line can't be anything else, since a call that ends in a block
// has its parentheses.
@(private = "file")
at_cases :: proc(p: ^Parser) -> bool {
	t := peek(p)
	return t.kind == .Ident && t.text == "cases" && kind_at(p, 1) == .LBrace && !token_at(p, 1).newline_before
}

@(private = "file")
misplaced_cases :: proc(p: ^Parser) -> ^Stmt {
	t := next(p)
	switch {
	case p.in_test && p.has_table:
		fail(p, t, "a test has one `cases` table, and this is its second", "Put these rows in the first, with a column for what differs, or write another test for them.")
	case p.in_test:
		fail(p, t, "`cases` is the first thing in a test, since the rest of the test runs once for each of its rows", "Move it to the top of the test. What has to happen once, before every row, goes in a `fixture`, or in a function a cell calls.")
	case:
		fail(p, t, "`cases` is only for a `test`, as the first thing in it", "Anywhere else, loop over a list: `for (input, want) in [(\"41\", 41), (\"7\", 7)] { ... }`.")
	}
	if p.in_test do p.lost_table = true
	skip_braces(p)
	return new_stmt(t.pos, previous_end(p), Expr_Stmt{new_expr(t.pos, previous_end(p), Ident{"<error>"})})
}

// A test's block, which can start with a table:
//
//     cases {
//       text: string | want: int?
//       "41"         | 41
//       "x"          | None
//     }
//
// It's read as the loop over a list of tuples it would otherwise be written as, with the rest of the test as the loop's body, so a table
// does everything a loop does in a test: see `For_Stmt.table`.
@(private = "file")
parse_test_body :: proc(p: ^Parser) -> ^Block {
	saved_test, saved_table := p.in_test, p.has_table
	p.in_test, p.has_table, p.lost_table = true, false, false
	defer p.in_test, p.has_table = saved_test, saved_table
	if !at(p, .LBrace) do return parse_block(p)
	open := next(p)
	if !at_cases(p) {
		body := parse_block_after_brace(p, open.pos)
		if p.lost_table do body.stmts = nil
		return body
	}
	mark_item(p)
	word := next(p)
	table := parse_cases(p, word)
	p.has_table = true
	rest := parse_block_after_brace(p, open.pos)
	// With no columns to name, the rest of the test uses names that don't exist, and the table's errors are already reported.
	if table == nil || p.lost_table {
		rest.stmts = nil
		return rest
	}

	loop := For_Stmt{body = rest}
	for_extra_mut(&loop).table = table
	items := make([]^Expr, len(table.rows))
	first := table.columns[0]
	if len(table.columns) == 1 {
		loop.name, loop.name_pos = first.name, first.pos
		for row, i in table.rows do items[i] = row[0]
	} else {
		// As with a `for` over a pattern: the item gets its own name, and its pieces get theirs in a `let` at the top of the body.
		loop.name, loop.name_pos = fmt.aprintf("$item%d", first.pos.offset), first.pos
		size := len(table.columns)
		last := table.columns[size - 1]
		names := make([]Pat_Field, size)
		for column, i in table.columns do names[i] = Pat_Field{fmt.aprintf("%d", i), column.pos, column.end, new_pattern(column.pos, column.end, Pat_Bind{column.name})}
		pattern := new_pattern(first.pos, last.end, Pat_Ctor{parts = slice.clone([]string{tuple_name(size)}), has_fields = true, fields = names})
		for row, i in table.rows {
			fields := make([]Record_Field, size)
			for cell, at in row do fields[at] = Record_Field{fmt.aprintf("%d", at), cell.pos, cell.end, cell, false, nil, false}
			items[i] = new_expr(row[0].pos, row[size - 1].end, Record_Lit{target = new_expr(row[0].pos, row[0].pos.offset, Ident{tuple_name(size)}), fields = fields})
		}
		stmts := make([dynamic]^Stmt)
		row_let := Let_Stmt{value = new_expr(first.pos, last.end, Ident{loop.name})}
		let_extra_mut(&row_let).pattern = pattern
		append(&stmts, new_stmt(first.pos, last.end, row_let))
		append(&stmts, ..rest.stmts)
		rest.stmts = stmts[:]
	}
	loop.iterable = new_expr(first.pos, first.end, List_Lit{items})
	if rows := table.rows; len(rows) > 0 do loop.iterable = new_expr(rows[0][0].pos, rows[len(rows) - 1][len(table.columns) - 1].end, List_Lit{items})
	body := new(Block)
	body^ = rest^
	body.stmts = slice.clone([]^Stmt{new_stmt(word.pos, rest.end, loop)})
	return body
}

// Where the row starting here ends: at the next token that starts a line outside brackets, or at the table's `}`. Each `|` of the row
// outside brackets becomes a `Bar`, so no cell reads it as an operator. A cell that needs one uses parentheses: `(a | b)`.
// `broken` is the token after the first line break inside the row, if any; a row can't have one.
@(private = "file")
mark_row :: proc(p: ^Parser) -> (end: int, broken: int) {
	depth := 0
	for i := p.i; i < len(p.tokens); i += 1 {
		t := &p.tokens[i]
		if i > p.i && t.newline_before {
			if depth == 0 do return i, broken
			if broken == 0 do broken = i
		}
		// A string of several lines, or a query.
		if broken == 0 && strings.contains(t.text, "\n") do broken = i + 1
		#partial switch t.kind {
		case .LParen, .LBracket, .LBrace:
			depth += 1
		case .RParen, .RBracket, .RBrace:
			// The table's own `}`. A `)` with nothing open is a mistake in a cell, which the cell reports.
			if depth == 0 && t.kind == .RBrace do return i, broken
			depth = max(depth - 1, 0)
		case .Pipe:
			if depth == 0 do t.kind = .Bar
		case .EOF:
			return i, broken
		}
	}
	return len(p.tokens) - 1, broken
}

// The cells of the row from here to `end`, or nil (already reported) if it isn't a row.
@(private = "file")
parse_row :: proc(p: ^Parser, end: int, columns: []Case_Column, header: string) -> []^Expr {
	defer p.i = end
	start := peek(p)
	cells := make([dynamic]^Expr)
	ok := true
	for {
		if p.i >= end {
			bar := p.tokens[p.i - 1]
			if ok do fixed(fail(p, bar, "a row doesn't end with `|`", "Remove this one. The bars go between cells, not around them."), p.tokens[p.i - 2].end, bar.end, "")
			return nil
		}
		if t := peek(p); t.kind == .Bar {
			if len(cells) == 0 && ok {
				fixed(fail(p, t, "a row doesn't start with `|`", "Remove this one. The bars go between cells, not around them."), t.pos.offset, token_at(p, 1).pos.offset, "")
			} else {
				fail(p, t, "there's no cell before this `|`", "Write `None`, in a column of optionals. Every row has a value for every column.")
			}
			ok = false
			next(p)
			continue
		}
		said := len(p.file.diagnostics)
		append(&cells, parse_expr(p))
		if p.i >= end do break
		if accept(p, .Bar) do continue
		if len(p.file.diagnostics) > said do return nil
		fail(p, peek(p), fmt.tprintf("expected `|` or the end of the row, but found %s", describe(peek(p))), "A `|` goes between two cells, and a row ends at the end of its line.")
		return nil
	}
	if !ok do return nil
	if len(cells) != len(columns) {
		last := p.tokens[end - 1]
		fail(p, Token{pos = start.pos, end = last.end}, fmt.tprintf("this row has %d %s, and the header has %d %s", len(cells), len(cells) == 1 ? "cell" : "cells", len(columns), len(columns) == 1 ? "column" : "columns"), fmt.tprintf("A row has one cell for each column of `%s`, with a `|` between them.%s", header, len(cells) > len(columns) ? " A `|` that's part of a cell goes in parentheses, as in `(a | b)`." : ""))
		return nil
	}
	return cells[:]
}

// From the `{` after `cases` to its `}`. Nil if its columns can't be told (already reported). A row with an error, also reported, is left
// out, so a table can come back with no rows.
@(private = "file")
parse_cases :: proc(p: ^Parser, word: Token) -> ^Case_Table {
	next(p)
	defer p.row_end = 0
	ok := true
	columns := make([dynamic]Case_Column)
	header_from, header_end := peek(p), 0
	if !at(p, .RBrace) && !at(p, .EOF) {
		mark_item(p)
		end, _ := mark_row(p)
		p.row_end = end
		header_end = p.tokens[end - 1].end
		#partial switch kind_at(p) {
		case .String, .Raw_String, .Int, .Float, .Char, .True, .False, .Minus, .Dot, .LBracket, .LParen:
			fail(p, Token{pos = header_from.pos, end = header_end}, "the first row of a table names its columns, and this is a row of values", "Write a name for each column above it, as in `input | want`, or `input: string | want: int?` to say what they hold.")
			ok = false
			p.i = end
		}
		for p.i < end {
			t := peek(p)
			if t.kind == .Bar {
				what := len(columns) == 0 ? "the header doesn't start with `|`" : p.i + 1 >= end ? "the header doesn't end with `|`" : "there's no column before this `|`"
				fail(p, t, what, "The bars go between columns, and not around them: `input | want`.")
				ok = false
				next(p)
				continue
			}
			name := expect_name(p, "a column's name")
			if name.kind != .Ident {
				ok = false
				break
			}
			column := Case_Column{name = name.text, pos = name.pos, end = name.end}
			if name.text == "_" {
				fail(p, name, "a column has a name, and `_` isn't one", "Name it, or remove the column if the test doesn't use it. A failing row is shown by its columns' names.")
				ok = false
			}
			if accept(p, .Colon) do column.type = parse_type(p)
			append(&columns, column)
			if p.i >= end do break
			if at(p, .Bar) {
				if p.i + 1 >= end do continue
				next(p)
				continue
			}
			help := "A `|` goes between two columns, and the header ends at the end of its line."
			if at(p, .Comma) do help = "Columns are separated by `|`, as the cells under them are: `input | want`."
			if at(p, .Assign) do help = "A column is a name, or a name and a type, as in `want: int?`. Its values are the rows under it."
			fail(p, peek(p), fmt.tprintf("expected `|` or the end of the header, but found %s", describe(peek(p))), help)
			ok = false
			break
		}
		p.i = end
	}
	if len(columns) > MAX_TUPLE {
		extra := columns[MAX_TUPLE]
		fail(p, Token{pos = extra.pos, end = extra.end}, fmt.tprintf("a table has at most %d columns, and this has %d", MAX_TUPLE, len(columns)), "Put what belongs together in a record, as one column.")
		ok = false
	}
	header := header_end > 0 ? source_of(p, header_from.pos, header_end) : ""
	rows := make([dynamic][]^Expr)
	rows_ok := true
	for !at(p, .RBrace) && !at(p, .EOF) {
		mark_item(p)
		end, broken := mark_row(p)
		if broken > 0 {
			// The cell the line break is in: the one after the last `|` before it.
			from := p.i
			for i in p.i ..< broken do if p.tokens[i].kind == .Bar do from = i + 1
			line_end := strings.index_byte(p.file.text[p.tokens[from].pos.offset:], '\n') + p.tokens[from].pos.offset
			fail(p, Token{pos = p.tokens[from].pos, end = min(p.tokens[broken - 1].end, line_end)}, "a cell is on one line, as its row is", "Put this in a function, or a `test let`, and name that here.")
			rows_ok = false
			p.i = end
			continue
		}
		if !ok || len(columns) == 0 {
			p.i = end
			continue
		}
		p.row_end = end
		row := parse_row(p, end, columns[:], header)
		p.row_end = 0
		if row == nil {
			rows_ok = false
			continue
		}
		append(&rows, row)
	}
	close := peek(p)
	if at(p, .EOF) {
		fail(p, word, "this table is never closed; expected `}`")
		return nil
	}
	next(p)
	switch {
	case len(columns) == 0 && ok:
		fail(p, word, "this table is empty", "Its first row names the columns, and each row under that is one case:\n\n    cases {\n      input | want\n      \"41\"  | 41\n    }")
	case !ok || !rows_ok:
	case len(rows) == 0:
		fail(p, Token{pos = header_from.pos, end = header_end}, "this table has a header and no rows, so the test would never run", fmt.tprintf("Add a row under it, with a cell for each column of `%s`.", header))
	case !close.newline_before:
		fail(p, close, "the `}` of a table is on a line of its own", "Start a new line before this. A row ends at the end of its line.")
	}
	if !ok || len(columns) == 0 do return nil
	return new_clone(Case_Table{columns = columns[:], rows = rows[:]})
}

// `fixture db(): Db { ...; provide it }` is a `test fn` that returns `Result<Db, Error>`, so a function's checks, `try` and `defer` all apply.
@(private = "file")
parse_fixture :: proc(p: ^Parser, is_pub: bool) -> ^Fn_Decl {
	next(p)
	name := expect_declared_name(p, "a fixture's name")
	d := new(Fn_Decl)
	d.name, d.pos, d.end, d.is_pub, d.is_test, d.is_fixture = name.text, name.pos, name.end, is_pub, true, true
	for_the_run := false
	expect(p, .LParen)
	if !at(p, .RParen) {
		label := peek(p)
		if label.kind == .Ident && label.text == "lifetime" && kind_at(p, 1) == .Colon && kind_at(p, 2) == .Dot && kind_at(p, 3) == .Ident {
			lifetime := peek(p, 3)
			for _ in 0 ..< 4 do next(p)
			switch lifetime.text {
			case "Test":
			case "Run": for_the_run = true
			case: fail(p, lifetime, fmt.tprintf("there's no `.%s` lifetime", lifetime.text), "Write `.Test` or `.Run`.")
			}
		} else {
			fail(p, label, "a fixture takes nothing but its `lifetime`", "Write `fixture name(): Type { ... }` or `fixture name(lifetime: .Test): Type { ... }`. What it needs from another fixture, it gets with `use`.")
		}
		for !at(p, .RParen) && !at(p, .LBrace) && !at(p, .EOF) do next(p)
	}
	accept(p, .RParen)
	if !at(p, .Colon) do fail(p, peek(p), "a fixture says what it provides", "Write `fixture name(): Type { ... }`.")
	accept(p, .Colon)
	provided := parse_type(p)
	failure := new_type_expr()
	failure.pos, failure.end, failure.v = provided.pos, provided.end, Type_Name{parts = slice.clone([]string{"Error"})}
	result := new_type_expr()
	result.pos, result.end, result.v = provided.pos, provided.end, Type_Name{parts = slice.clone([]string{"Result"}), args = slice.clone([]^Type_Expr{provided, failure})}
	d.ret = result
	outer_in_fixture, outer_provides, outer_run := p.in_fixture, p.provides, p.run_fixture
	p.in_fixture, p.provides, p.run_fixture = true, 0, for_the_run ? name.text : ""
	d.body = parse_block(p)
	last_is_provide := false
	if d.body != nil && len(d.body.stmts) > 0 {
		last := d.body.stmts[len(d.body.stmts) - 1]
		// Or the last of a `scope` that ends the fixture, so what it provides can keep tasks there: the test runs while it's held in the scope.
		if s, is_scope := last.v.(Scope_Stmt); is_scope && s.body != nil && len(s.body.stmts) > 0 do last = s.body.stmts[len(s.body.stmts) - 1]
		ret, is_return := last.v.(Return_Stmt)
		last_is_provide = is_return && ret.is_provide
	}
	if p.provides != 1 || !last_is_provide {
		fail(p, name, "a fixture says `provide` once, as its last statement", "Put what has to happen at the end in a `defer` above it. One whose tasks go on ends in `scope s { ...; provide x }`.")
	}
	p.in_fixture, p.provides, p.run_fixture = outer_in_fixture, outer_provides, outer_run
	d.returns_value = true
	if for_the_run {
		split_run_fixture(p, d, provided)
		return nil
	}
	return d
}

// `step "a customer with {n} orders" (n: int) { ... }`: a test function. Its sentence is checked against what it takes with the program, as
// that needs types. With no return type written it ends with `return Ok()`, and what it returns is worked out, so it fails with whatever
// its `try`s can, as a test does: `try db.sql { ... }` needs no `Result<void, DbError>` written.
@(private = "file")
parse_step :: proc(p: ^Parser, ast: ^File_AST) {
	next(p)
	sentence := next(p)
	d := parse_fn_after_keyword(p, false, step = &sentence)
	d.is_test, d.shown_as = true, fmt.aprintf("step %s", sentence.text)
	if d.ret == nil {
		if d.body != nil {
			stmts := d.body.stmts
			returns := false
			if len(stmts) > 0 do _, returns = stmts[len(stmts) - 1].v.(Return_Stmt)
			if !returns {
				close := d.body.close
				ok := new_expr(close, close.offset + 1, Call{callee = new_expr(close, close.offset + 1, Ident{name = "Ok"})})
				d.body.stmts = slice.concatenate([][]^Stmt{stmts, {new_stmt(close, close.offset + 1, Return_Stmt{value = ok})}})
			}
		}
		d.returns_value = true
	}
	step := new(Step_Decl)
	text := sentence.text
	step.sentence = text[1:len(text) - 1] if len(text) >= 2 else ""
	step.pos, step.end, step.fn = sentence.pos, sentence.end, d
	append(&ast.steps, step)
	append(&ast.fns, d)
}

// A fixture for the whole run is split in three: what was written holds its body and runs in a host; what `provide` gives is written as JSON;
// and what's called by that name asks for it and reads the JSON back, in Sloppy. So anything `Marshal` can be provided, and what isn't gets the usual error.
@(private = "file")
split_run_fixture :: proc(p: ^Parser, d: ^Fn_Decl, provided: ^Type_Expr) {
	ast := p.ast
	name, is_pub := d.name, d.is_pub
	type_text := source_of(p, provided.pos, provided.end)
	whole, _ := absolute_path(p.file.path, context.allocator)
	key := fmt.aprintf("%s#%s", whole, name)
	has_json := false
	// An import belongs to its file, so each file of a package with one of these gets its own.
	for existing in ast.imports do has_json = has_json || existing.alias == "$fixture_json" && part_index(p.file, existing.pos.offset) == part_index(p.file, d.pos.offset)
	if !has_json {
		append(&ast.imports, Import_Decl{path = "std/json", alias = "$fixture_json", pos = d.pos, end = d.end, path_end = d.end, stop = d.end})
	}
	failure := new_type_expr()
	failure.pos, failure.end, failure.v = provided.pos, provided.end, Type_Name{parts = slice.clone([]string{"Error"})}
	void_type := new_type_expr()
	void_type.pos, void_type.end, void_type.v = provided.pos, provided.end, Type_Name{parts = slice.clone([]string{"void"})}
	result := new_type_expr()
	result.pos, result.end, result.v = provided.pos, provided.end, Type_Name{parts = slice.clone([]string{"Result"}), args = slice.clone([]^Type_Expr{void_type, failure})}
	d.is_fixture, d.fixture_host, d.ret, d.fixture_key, d.fixture_provides = false, true, result, key, provided
	append(&ast.fns, d)
	text := fmt.aprintf(
		"test fn $fixture_encode_%s($value: %s): string {{ return $fixture_json.encode($value) }}\ntest fn $fixture_use_%s(): Result<%s, Error> {{\n  let $text = try $fixtureUse(`%s`)\n  return $fixture_json.decode<%s>($text).mapErr($problems => Error(\"what the fixture `%s` provided couldn't be read back\"))\n}}\n",
		name, type_text, name, type_text, key, type_text, name,
	)
	before := len(ast.fns)
	parse_generated(p.file, text, d.pos, d.end, ast)
	for f in ast.fns[before:] {
		if f.name != fmt.tprintf("$fixture_use_%s", name) do continue
		f.is_fixture, f.fixture_run, f.fixture_key, f.is_pub = true, true, key, is_pub
	}
}

@(private = "file")
call_of_name :: proc(name: string, arg: ^Expr) -> ^Expr {
	callee := new(Expr)
	callee.pos, callee.end, callee.v = arg.pos, arg.end, Ident{name = name}
	call := new(Expr)
	call.pos, call.end, call.v = arg.pos, arg.end, Call{callee = callee, args = slice.clone([]Call_Arg{{value = arg}})}
	return call
}

// `(timeout: "30s")`, after a test's name.
@(private = "file")
parse_test_options :: proc(p: ^Parser, d: ^Test_Decl) {
	next(p)
	label := peek(p)
	if label.kind == .Ident && label.text == "timeout" && kind_at(p, 1) == .Colon && kind_at(p, 2) != .String && !(kind_at(p, 2) == .Ident && token_at(p, 2).text == "Duration") {
		// A timeout, but not written as one: `30000` doesn't say what unit it's in.
		value := peek(p, 2)
		help := "Write it with its unit, as in `(timeout: \"30s\")` or `(timeout: Duration.seconds(30))`."
		if value.kind == .Int do help = fmt.tprintf("Write it as text with its unit, as in `(timeout: \"%sms\")` or `(timeout: \"30s\")`.", value.text)
		fail(p, value, "a test's timeout says its unit", help)
	} else if label.kind == .Ident && label.text == "timeout" && kind_at(p, 1) == .Colon && kind_at(p, 2) == .Ident && token_at(p, 2).text == "Duration" && kind_at(p, 3) == .Dot && kind_at(p, 4) == .Ident && kind_at(p, 5) == .LParen && kind_at(p, 6) == .Int && kind_at(p, 7) == .RParen {
		// `timeout: Duration.seconds(30)`, written out, as everything else that waits takes one. It's read here, so the runner knows
		// it without running anything.
		unit, count := peek(p, 4), peek(p, 6)
		suffix := ""
		switch unit.text {
		case "millis": suffix = "ms"
		case "seconds": suffix = "s"
		case "minutes": suffix = "m"
		case "hours": suffix = "h"
		}
		digits, _ := strings.remove_all(count.text, "_", context.temp_allocator)
		d.timeout_text = fmt.aprintf("%s%s", digits, suffix)
		milliseconds, ok := timeout_milliseconds(d.timeout_text)
		if suffix == "" || !ok {
			fail(p, Token{pos = token_at(p, 2).pos, end = token_at(p, 7).end}, "a test's timeout is a whole number above zero of `millis`, `seconds`, `minutes` or `hours`", "Write it as `Duration.seconds(30)`, or `\"30s\"`.")
		}
		d.timeout_ms = milliseconds
		next(p)
		next(p)
		d.timeout_value = parse_expr(p)
	} else if label.kind != .Ident || label.text != "timeout" || kind_at(p, 1) != .Colon || kind_at(p, 2) != .String {
		fail(p, label, "the only thing that goes here is a timeout", "Write `test \"name\" (timeout: \"30s\") { ... }`.")
	} else {
		next(p)
		next(p)
		value := next(p)
		d.timeout_text = strings.trim(value.text, "\"")
		milliseconds, ok := timeout_milliseconds(d.timeout_text)
		if !ok {
			fail(p, value, fmt.tprintf("`%s` isn't a timeout", d.timeout_text), "Write a whole number above zero and then `ms`, `s`, `m` or `h`, such as \"30s\".")
		}
		d.timeout_ms = milliseconds
	}
	for !at(p, .RParen) && !at(p, .LBrace) && !at(p, .EOF) do next(p)
	accept(p, .RParen)
}

@(private = "file")
timeout_milliseconds :: proc(text: string) -> (milliseconds: i64, ok: bool) {
	units := [][2]string{{"ms", "1"}, {"s", "1000"}, {"m", "60000"}, {"h", "3600000"}}
	for unit in units {
		if !strings.has_suffix(text, unit[0]) do continue
		// Not `parse_int`: 25 days is more than a 32-bit `int` holds, and `int` is 32 bits when the compiler is WebAssembly.
		count, count_ok := strconv.parse_i64(text[:len(text) - len(unit[0])], 10)
		scale, _ := strconv.parse_i64(unit[1], 10)
		if count_ok && count > 0 do return count * scale, true
		return 0, false
	}
	return 0, false
}

@(private = "file")
parse_stmt :: proc(p: ^Parser) -> ^Stmt {
	t := peek(p)
	if at_cases(p) do return misplaced_cases(p)
	// Like `test`, `skip "why"` is a word, not a keyword, since a name followed by a string on the same line can't be anything else.
	if t.kind == .Ident && t.text == "skip" && (kind_at(p, 1) == .String || kind_at(p, 1) == .Raw_String) && !token_at(p, 1).newline_before {
		next(p)
		skip := Return_Stmt{is_skip = true}
		skip.value = parse_expr(p)
		if p.run_fixture != "" do skip = Return_Stmt{value = call_of_name("$fixtureHostSkip", skip.value)}
		s := new_stmt(t.pos, previous_end(p), skip)
		end_statement(p)
		return s
	}
	if p.in_fixture && t.kind == .Ident && t.text == "provide" && !token_at(p, 1).newline_before && kind_at(p, 1) != .Assign && kind_at(p, 1) != .Dot && kind_at(p, 1) != .RBrace && kind_at(p, 1) != .EOF {
		p.tokens[p.i].word_keyword = true
		next(p)
		p.provides += 1
		value := parse_expr(p)
		provided := call_of_name("Ok", value)
		if p.run_fixture != "" do provided = call_of_name("$fixtureHostGive", call_of_name(fmt.aprintf("$fixture_encode_%s", p.run_fixture), value))
		s := new_stmt(t.pos, previous_end(p), Return_Stmt{value = provided, is_provide = true})
		end_statement(p)
		return s
	}
	// `inline for f in fieldsOf<T>()`: `inline` is a word, not a keyword, as only a `for` after it gives it meaning.
	if t.kind == .Ident && t.text == "inline" && kind_at(p, 1) == .For {
		next(p)
		s := parse_stmt(p)
		if loop, is_for := &s.v.(For_Stmt); is_for {
			for_extra_mut(loop).is_inline = true
			s.pos = t.pos
			p.ast.reads_types = true
			if written, _ := comptime_header(loop.iterable); written == nil && loop.iterable != nil {
				append(&p.ast.value_loops, Value_Loop{at = t.pos.offset, from = loop.iterable.pos.offset, to = loop.iterable.end})
			}
			if strings.has_prefix(loop.name, "$item") do fail(p, t, "an `inline for` takes a name for each field, not a pattern", "Write `inline for f in fieldsOf<T>()`, and `f.get(x)` reads that field of `x`.")
		}
		return s
	}
	// `const x = 1`, read on as the `let` it's meant to be.
	if t.kind == .Ident && (t.text == "const" || t.text == "val" || t.text == "auto" || t.text == "final") && followed_on_line(p, 1, .Ident) {
		fixed(no_such_word(p, t, fmt.tprintf("Write `let %s = ...`, or `var %s = ...` if it changes.", token_at(p, 1).text, token_at(p, 1).text)), t.pos.offset, t.end, "let")
		p.tokens[p.i].kind = .Let
		t = peek(p)
	}
	#partial switch t.kind {
	case .Let, .Var:
		next(p)
		let := Let_Stmt {
			is_var = t.kind == .Var,
		}
		// `let mut x = 1`
		if t.kind == .Let && at(p, .Ident) && token_at(p).text == "mut" && followed_on_line(p, 1, .Ident) {
			fixed(fail(p, peek(p), "Sloppy has no `let mut`", fmt.tprintf("Write `var %s = ...`.", token_at(p, 1).text)), t.pos.offset, token_at(p).end, "var")
			next(p)
			let.is_var = true
		}
		if at_let_pattern(p) {
			if let.is_var do fail(p, t, "`var` takes a single name", "Write `let (a, b) = ...`, and then a `var` for whichever has to change.")
			let.is_var = false
			let_extra_mut(&let).pattern = parse_pattern(p)
		} else {
			name := expect_name(p, "a variable's name")
			let.name, let.name_pos, let.name_end = name.text, name.pos, name.end
		}
		if colon := peek(p); accept(p, .Colon) {
			if at(p, .Assign) {
				// `let x: = 1`
				fixed(fail(p, colon, "a `:` here says the type, and there's none after it", fmt.tprintf("Take the `:` out, as in `let %s = ...`, or write the type after it.", let.name)), colon.pos.offset, colon.end, "")
			} else {
				let.type = parse_type(p)
			}
		}
		expect(p, .Assign)
		let.value = parse_expr(p)
		else_token := peek(p)
		if accept(p, .Else) {
			// `else e { ... }` names the error, the way `scope s { ... }` names its handle.
			err: Token
			if at(p, .Ident) && kind_at(p, 1) == .LBrace && !token_at(p, 1).newline_before {
				err = next(p)
			} else if at(p, .Pipe) && kind_at(p, 1) == .Ident && kind_at(p, 2) == .Pipe {
				// `else |e| { ... }`, as a closure's parameters are written elsewhere.
				bar := next(p)
				err = next(p)
				fixed(fail(p, Token{pos = bar.pos, end = token_at(p).end}, "the error after `else` is named without bars", fmt.tprintf("Write `else %s {{ ... }}`.", err.text)), bar.pos.offset, token_at(p).end, err.text)
				next(p)
			} else if !at(p, .LBrace) && followed_on_line(p, 0, ..VALUE_STARTS) {
				// `let n = text.toInt() else 0`
				fallback := parse_expr(p)
				written := fmt.tprintf("%s ?? %s", source_of(p, let.value.pos, let.value.end), source_of(p, fallback.pos, fallback.end))
				fixed(fail(p, else_token, "a `let`'s `else` takes a block that leaves, with `return`, `break` or `continue`", fmt.tprintf("For a value to use when there's none, write `%s`.", written)), else_token.pos.offset, else_token.end, "??")
				let.value = new_expr(let.value.pos, fallback.end, Binary{.Coalesce, let.value, fallback})
				s := new_stmt(t.pos, previous_end(p), let)
				end_statement(p)
				return s
			}
			if err.text != "" {
				if let_pattern(let) != nil {
					fail(p, err, "`else` can only name the error after a plain name", fmt.tprintf("Write `let x = value else %s {{ ... }}`, and take `x` apart after it.", err.text))
				} else {
					let_extra := let_extra_mut(&let)
					let_extra.err_name, let_extra.err_pos = err.text, err.pos
				}
			}
			let.otherwise = parse_block(p)
		}
		s := new_stmt(t.pos, previous_end(p), let)
		end_statement(p)
		return s
	case .Return:
		next(p)
		ret := Return_Stmt{}
		following := peek(p)
		if !following.newline_before && following.kind != .RBrace && following.kind != .Semicolon && following.kind != .EOF && !(p.arm_jump && following.kind == .Comma) {
			ret.value = parse_expr(p)
			p.ast.returns_value = true
		}
		s := new_stmt(t.pos, previous_end(p), ret)
		end_statement(p)
		return s
	case .Break, .Continue:
		next(p)
		s := new_stmt(t.pos, previous_end(p), Jump_Stmt{t.kind == .Continue})
		end_statement(p)
		return s
	case .While:
		next(p)
		w := While_Stmt{}
		clauses := make([dynamic]If_Clause, 0, 1)
		for {
			if accept(p, .Let) {
				append(&clauses, parse_let_clause(p, "while"))
			} else {
				append(&clauses, If_Clause{nil, parse_condition(p)})
			}
			if !accept_comma(p) do break
		}
		p.tokens[p.i].header_brace = true
		body := parse_block(p)
		first := clauses[0]
		switch {
		case len(clauses) > 1:
			// `while let x = next(), x < 3 { ... }` is `while true { if let x = next(), x < 3 { ... } else { break } }`.
			leave := new(Block)
			leave.pos, leave.end, leave.close = body.close, body.end, body.close
			leave.stmts = slice.clone([]^Stmt{new_stmt(body.close, body.end, Jump_Stmt{false})})
			if_node := If_Expr{then = body, otherwise = new_expr(body.close, body.end, Block_Expr{leave})}
			if_set_clauses(&if_node, clauses[:])
			asked := new_expr(t.pos, body.end, if_node)
			around := new(Block)
			around.pos, around.end, around.close = body.pos, body.end, body.close
			around.stmts = slice.clone([]^Stmt{new_stmt(t.pos, body.end, Expr_Stmt{asked})})
			w.cond = new_expr(t.pos, t.end, Bool_Lit{true})
			w.body = around
		case first.pattern == nil:
			w.cond, w.body = first.value, body
		case:
			w.cond, w.body = first.value, body
			if bind, is_bind := first.pattern.v.(Pat_Bind); is_bind {
				w.let_name, w.let_pos = bind.name, first.pattern.pos
			} else {
				w.pattern = first.pattern
			}
		}
		return new_stmt(t.pos, previous_end(p), w)
	case .For:
		next(p)
		if at(p, .LParen) {
			if written := parenthesized_for(p, t); written != nil do return written
		}
		f := For_Stmt{}
		pattern, mistaken: ^Pattern
		if at(p, .LParen) {
			pattern = parse_pattern(p)
			if at(p, .Comma) {
				fail(p, peek(p), "the first of two loop variables is the position, which is a single name", "The item comes second, as in `for i, (a, b) in pairs`.")
				next(p)
				mistaken = pattern
				pattern = parse_pattern(p)
			}
		} else {
			said := len(p.file.diagnostics)
			name := expect_name(p, "a loop variable's name")
			if accept(p, .Comma) {
				for_extra := for_extra_mut(&f)
			for_extra.index_name, for_extra.index_pos = name.text, name.pos
				if at(p, .LParen) {
					pattern = parse_pattern(p)
				} else {
					name = expect_name(p, "a loop variable's name")
				}
			}
			if pattern == nil do f.name, f.name_pos = name.text, name.pos
			// `for i, 5 in xs`: what's left before the `in` is read past, so the loop still reads.
			if len(p.file.diagnostics) > said {
				for !at(p, .In) && !at(p, .LBrace) && !at(p, .EOF) && !token_at(p).newline_before do next(p)
				f.name = "_"
			}
		}
		// The item gets its own name, and the pattern becomes an ordinary `let` at the top of the body.
		if pattern != nil do f.name, f.name_pos = fmt.aprintf("$item%d", pattern.pos.offset), pattern.pos
		// `for x of xs`, `for x : xs`
		if (at(p, .Ident) && token_at(p).text == "of") || at(p, .Colon) {
			wrong := next(p)
			iterable := parse_condition(p)
			fixed(fail(p, wrong, fmt.tprintf("a `for` is written with `in`, not `%s`", wrong.text), fmt.tprintf("Write `for %s in %s {{ ... }}`.", f.name, source_of(p, iterable.pos, iterable.end))), wrong.pos.offset, wrong.end, "in")
			f.iterable = iterable
		} else {
			expect(p, .In)
			f.iterable = parse_condition(p)
		}
		p.tokens[p.i].header_brace = true
		f.body = parse_block(p)
		if pattern != nil {
			value := new_expr(pattern.pos, pattern.end, Ident{f.name})
			stmts := make([dynamic]^Stmt)
			bound := Let_Stmt{value = value}
			let_extra_mut(&bound).pattern = pattern
			append(&stmts, new_stmt(pattern.pos, pattern.end, bound))
			// Its names were meant to mean something, so using them isn't another mistake.
			if mistaken != nil {
				bad := Let_Stmt{value = new_expr(mistaken.pos, mistaken.end, Ident{"<error>"})}
				let_extra_mut(&bad).pattern = mistaken
				append(&stmts, new_stmt(mistaken.pos, mistaken.end, bad))
			}
			append(&stmts, ..f.body.stmts)
			f.body.stmts = stmts[:]
		}
		return new_stmt(t.pos, previous_end(p), f)
	case .Defer:
		next(p)
		start := p.i
		value := parse_expr(p)
		// `defer x = 50`: an assignment is a statement, which goes in a block. It's read on as that block.
		if _, assigns := assign_op(kind_at(p)); assigns && !token_at(p).newline_before {
			p.i = start
			b := new(Block)
			b.pos = token_at(p).pos
			b.stmts = slice.clone([]^Stmt{parse_stmt(p)})
			b.end = previous_end(p)
			b.close = token_at(p).pos
			fail(p, Token{pos = b.pos, end = b.end}, "an assignment after `defer` goes in braces", fmt.tprintf("Write `defer {{ %s }}`.",source_of(p, b.pos, b.end)))
			return new_stmt(t.pos, b.end, Defer_Stmt{new_expr(b.pos, b.end, Block_Expr{b})})
		}
		s := new_stmt(t.pos, previous_end(p), Defer_Stmt{value})
		end_statement(p)
		return s
	case .Assert:
		next(p)
		from := token_at(p).pos.offset
		value := parse_expr(p)
		s := new_stmt(t.pos, previous_end(p), Assert_Stmt{value, from})
		end_statement(p)
		return s
	}

	if t.kind == .Fn && kind_at(p, 1) == .Ident {
		lambda, name := nested_fn(p)
		if lambda == nil do return new_stmt(t.pos, previous_end(p), Expr_Stmt{new_expr(t.pos, t.end, Ident{"<error>"})})
		return new_stmt(t.pos, previous_end(p), Let_Stmt{name = name.text, name_pos = name.pos, name_end = name.end, value = lambda})
	}
	// `scope` isn't a reserved word: only `scope`, a name, then a block means this.
	if t.kind == .Ident && t.text == "scope" && kind_at(p, 1) == .Ident && kind_at(p, 2) == .LBrace {
		next(p)
		name := next(p)
		body := parse_block(p)
		return new_stmt(t.pos, previous_end(p), Scope_Stmt{name.text, name.pos, body})
	}
	if t.kind == .Ident && t.text == "scope" && kind_at(p, 1) == .LBrace && !token_at(p, 1).newline_before {
		fail(p, peek(p, 1), "a `scope` needs a name for its tasks to be spawned on", "Write `scope s { s.spawn(() => ...) }`.")
		next(p)
		body := parse_block(p)
		return new_stmt(t.pos, previous_end(p), Scope_Stmt{"<error>", t.pos, body})
	}

	value := parse_expr(p)
	if at_wrapping_assign(p) {
		s := new_stmt(t.pos, 0, wrapping_assign(p, value))
		s.end = previous_end(p)
		end_statement(p)
		return s
	}
	op_token := peek(p)
	op, has_op := assign_op(op_token.kind)
	if has_op && !op_token.newline_before {
		next(p)
		right := parse_expr(p)
		s := new_stmt(t.pos, previous_end(p), Assign_Stmt{value, op, right})
		end_statement(p)
		return s
	}
	s := new_stmt(t.pos, previous_end(p), Expr_Stmt{value})
	// `if` and `match` end at their own closing brace, so another statement can follow directly.
	switch _ in value.v {
	case If_Expr, Match_Expr, Match_Type, Block_Expr:
		if !at(p, .Semicolon) do return s
	case Int_Lit, Char_Lit, Float_Lit, String_Lit, Bool_Lit, List_Lit, Ident, Field_Expr, Dot_Name, Call, Record_Lit, With_Expr, Into_Expr, Lambda, Binary, Unary, Try_Expr, Is_Expr, Range_Expr, Index_Expr, Path_Expr:
	}
	end_statement(p)
	return s
}

// `let x = ...` is by far the most common, and an uppercase name can still be a variable's unless it's followed by something a pattern would have.
@(private = "file")
at_let_pattern :: proc(p: ^Parser) -> bool {
	if at(p, .LParen) || at(p, .Dot) do return true
	if !at(p, .Ident) || !starts_uppercase(token_at(p).text) do return false
	#partial switch kind_at(p, 1) {
	case .LParen, .LBrace, .Dot:
		return true
	}
	return false
}

@(private = "file")
assign_op :: proc(kind: Token_Kind) -> (Assign_Op, bool) {
	#partial switch kind {
	case .Assign: return .Set, true
	case .Plus_Assign: return .Add, true
	case .Minus_Assign: return .Sub, true
	case .Star_Assign: return .Mul, true
	case .Slash_Assign: return .Div, true
	case .Percent_Assign: return .Rem, true
	case .Amp_Assign: return .Bit_And, true
	case .Pipe_Assign: return .Bit_Or, true
	case .Caret_Assign: return .Bit_Xor, true
	case .Shl_Assign: return .Shl, true
	case .Shr_Assign: return .Shr, true
	}
	return .Set, false
}

// `x +%= 1`, which isn't a token: wrapping is rare enough to spell out where it happens, so it has no assigning form.
@(private = "file")
at_wrapping_assign :: proc(p: ^Parser) -> bool {
	t := peek(p)
	if t.kind != .Plus_Wrap && t.kind != .Minus_Wrap && t.kind != .Star_Wrap do return false
	return !t.newline_before && kind_at(p, 1) == .Assign && token_at(p, 1).pos.offset == t.end
}

// Reads `x +%= y` on as `x = x +% y`, and says to write that. If finding `x` runs something, writing it twice would run that twice, so there's only the help.
@(private = "file")
wrapping_assign :: proc(p: ^Parser, target: ^Expr) -> Assign_Stmt {
	op_token := next(p)
	next(p)
	right := parse_expr(p)
	op: Binary_Op = op_token.kind == .Plus_Wrap ? .Add_Wrap : (op_token.kind == .Minus_Wrap ? .Sub_Wrap : .Mul_Wrap)
	written := source_of(p, target.pos, target.end)
	value := source_of(p, right.pos, right.end)
	#partial switch _ in right.v {
	case Binary, Range_Expr, Is_Expr, Lambda:
		value = fmt.tprintf("(%s)", value)
	}
	replacement := fmt.tprintf("%s = %s %s %s", written, written, op_token.text, value)
	d := fail(p, Token{pos = op_token.pos, end = op_token.end + 1}, fmt.tprintf("Sloppy has no `%s=`", op_token.text), fmt.tprintf("Write `%s`, so that the wrapping is in the expression where it happens.", replacement))
	if is_plain_path(target) do fixed(d, target.pos.offset, right.end, replacement)
	return Assign_Stmt{target, .Set, new_expr(target.pos, right.end, Binary{op, target, right})}
}

// A name, or a field path from one, which can be written twice without running anything twice.
@(private = "file")
is_plain_path :: proc(e: ^Expr) -> bool {
	#partial switch v in e.v {
	case Ident:
		return true
	case Field_Expr:
		return !field_optional(v) && is_plain_path(v.base)
	}
	return false
}

// An expression where `{` means the start of a block, as in `if x { ... }`.
@(private = "file")
parse_condition :: proc(p: ^Parser) -> ^Expr {
	saved, saved_arm := p.no_record, p.arm_body
	p.no_record, p.arm_body = true, false
	p.conditions += 1
	defer p.no_record, p.arm_body = saved, saved_arm
	defer p.conditions -= 1
	e := parse_expr(p)
	// `if x = 1 {`, read on as the comparison it was meant to be.
	if at(p, .Assign) && !token_at(p).newline_before {
		eq := next(p)
		right := parse_expr(p)
		fixed(fail(p, eq, "a condition compares with `==`, and `=` gives a variable a value", fmt.tprintf("Write `%s == %s`.", source_of(p, e.pos, e.end), source_of(p, right.pos, right.end))), eq.pos.offset, eq.end, "==")
		e = new_expr(e.pos, right.end, Binary{.Eq, e, right})
	}
	return e
}

parse_expr :: proc(p: ^Parser) -> ^Expr {
	e := parse_binary(p, 1)
	if at(p, .Question) && !breaks_line(p, peek(p)) do return ternary(p, e)
	return e
}

// Whether a line break before `t` ends the expression before it. Inside `( )` and `[ ]` it never does, as in Python and Kotlin, so
// `(a` and `+ b)` on the next line are one sum. Elsewhere it does, so `-x` on the next line is a statement of its own.
@(private = "file")
breaks_line :: proc(p: ^Parser, t: Token) -> bool {
	return t.newline_before && !p.in_brackets
}

// An expression inside a `(` or `[`, where a line break doesn't end it.
@(private = "file")
parse_bracketed :: proc(p: ^Parser) -> ^Expr {
	saved := p.in_brackets
	p.in_brackets = true
	defer p.in_brackets = saved
	return parse_expr(p)
}

// A keyword that only starts a statement or a declaration, never a value.
@(private = "file")
starts_statement_word :: proc(t: Token) -> bool {
	#partial switch t.kind {
	case .Let, .Var, .Return, .Type, .Pub, .Import, .For, .While, .Break, .Continue, .Defer, .Assert, .Extern, .Interface, .Opaque:
		return true
	}
	return false
}

// A list's item from `from` on, which a `-` starting a line carried on: `[1` and `-1]` on the next line is `[0]`. Where items go a line
// each, that's most likely two items with no comma, so it has to be written so it can't be read either way.
@(private = "file")
minus_on_its_line :: proc(p: ^Parser, from: int) {
	depth := 0
	for i := from; i < p.i; i += 1 {
		t := p.tokens[i]
		#partial switch t.kind {
		case .LParen, .LBracket, .LBrace:
			depth += 1
		case .RParen, .RBracket, .RBrace:
			depth -= 1
		case .Minus:
			if depth != 0 || !t.newline_before || i == from do continue
			fail(p, t, "this `-` carries on the item on the line before", "Put a `,` at the end of the line before if this is a new item, or move the `-` to the end of that line if it's a subtraction. Inside `[ ]` a line break doesn't end an item.")
			return
		}
	}
}

@(private = "file")
binary_info :: proc(kind: Token_Kind) -> (op: Binary_Op, precedence: int, ok: bool) {
	#partial switch kind {
	case .Or: return .Or, 1, true
	case .And: return .And, 2, true
	case .Eq: return .Eq, 3, true
	case .Ne: return .Ne, 3, true
	case .Lt: return .Lt, 3, true
	case .Gt: return .Gt, 3, true
	case .Le: return .Le, 3, true
	case .Ge: return .Ge, 3, true
	// Tighter than comparing, as in Swift and Kotlin, so `a ?? 0 == 0` is `(a ?? 0) == 0`. Looser than `+`, so `a ?? b + 1` is `a ?? (b + 1)`.
	case .Coalesce: return .Coalesce, 4, true
	case .Plus: return .Add, 5, true
	case .Minus: return .Sub, 5, true
	case .Plus_Wrap: return .Add_Wrap, 5, true
	case .Minus_Wrap: return .Sub_Wrap, 5, true
	// As in Go: `&` and shifts bind like `*`, and `|` and `^` like `+`, so all are tighter than comparing. `a & 1 == 0` means what it looks like.
	case .Pipe: return .Bit_Or, 5, true
	case .Caret: return .Bit_Xor, 5, true
	case .Amp: return .Bit_And, 6, true
	case .Shl: return .Shl, 6, true
	case .Star: return .Mul, 6, true
	case .Slash: return .Div, 6, true
	case .Percent: return .Rem, 6, true
	case .Star_Wrap: return .Mul_Wrap, 6, true
	}
	return {}, 0, false
}

@(private = "file")
parse_binary :: proc(p: ^Parser, min_precedence: int) -> ^Expr {
	outside := p.height
	p.height = 0
	defer p.height = max(outside, p.height)
	left := parse_unary(p)
	for {
		if p.row_end > 0 && p.i >= p.row_end do return left
		t := peek(p)
		if !breaks_line(p, t) {
			adjacent := token_at(p, 1).pos.offset == t.end
			switch {
			// `===` and `!==`, read on as what they'd mean here.
			case (t.kind == .Eq || t.kind == .Ne) && kind_at(p, 1) == .Assign && adjacent:
				spelled := source_of(p, t.pos, token_at(p, 1).end)
				fixed(fail(p, Token{pos = t.pos, end = token_at(p, 1).end}, fmt.tprintf("Sloppy has no `%s`", spelled), fmt.tprintf("Write `%s`.", t.text)), t.pos.offset, token_at(p, 1).end, t.text)
				next(p)
				p.tokens[p.i].kind = t.kind
				t = peek(p)
			// `a and b`, `a or b`
			case t.kind == .Ident && (t.text == "and" || t.text == "or"):
				fixed(no_such_word(p, t, t.text == "and" ? "Write `&&`." : "Write `||`."), t.pos.offset, t.end, t.text == "and" ? "&&" : "||")
				p.tokens[p.i].kind = t.text == "and" ? .And : .Or
				t = peek(p)
			// `x -> x + 1`
			case at_thin_arrow(p):
				next(p)
				next(p)
				body := parse_body_expr(p)
				fixed(fail(p, t, "a closure's arrow is `=>`", fmt.tprintf("Write `%s => %s`.", source_of(p, left.pos, left.end), source_of(p, body.pos, body.end))), t.pos.offset, t.end + 1, "=>")
				return new_expr(left.pos, body.end, Ident{"<error>"})
			// `x as i8`, as TypeScript, Rust and Kotlin write it. A number's conversion is read on as `i8(x)`, so nothing after it goes wrong too.
			case t.kind == .Ident && t.text == "as" && kind_at(p, 1) == .Ident && !token_at(p, 1).newline_before:
				next(p)
				target := parse_type(p)
				value := source_of(p, left.pos, left.end)
				if is_primitive_name(target) && target.v.(Type_Name).parts[0] != "string" && target.v.(Type_Name).parts[0] != "bool" {
					name := target.v.(Type_Name).parts[0]
					help := fmt.tprintf("A conversion is `%s(%s)`, which panics if the value doesn't fit.", name, value)
					fixed(fail(p, Token{pos = t.pos, end = target.end}, "Sloppy has no `as`", help), left.pos.offset, target.end, fmt.tprintf("%s(%s)", name, value))
					args := make([]Call_Arg, 1)
					args[0] = Call_Arg{value = left, pos = left.pos}
					left = new_expr(left.pos, target.end, Call{callee = new_expr(target.pos, target.end, Ident{name}), args = args})
				} else {
					fail(p, Token{pos = t.pos, end = target.end}, "Sloppy has no `as`", "Use `float(n)` or `int(x)` to convert a number, or `match` or `is` to ask which kind of value something is.")
				}
				continue
			}
		}
		if t.kind == .Is && !breaks_line(p, t) && min_precedence <= 3 {
			next(p)
			// `a is not .Paid`
			if no := peek(p); no.kind == .Ident && no.text == "not" && !no.newline_before && !token_at(p, 1).newline_before && kind_at(p, 1) != .LBrace {
				pattern := parse_pattern_after(p, no)
				fail(p, no, "there's no `is not`", fmt.tprintf("Write `!(%s is %s)`.", source_of(p, left.pos, left.end), source_of(p, pattern.pos, pattern.end)))
				left = new_expr(left.pos, previous_end(p), Unary{.Not, new_expr(left.pos, previous_end(p), Is_Expr{left, pattern})})
				add_link(p)
				continue
			}
			pattern := parse_pattern(p)
			left = new_expr(left.pos, previous_end(p), Is_Expr{left, pattern})
			add_link(p)
			continue
		}
		if (t.kind == .DotDot || t.kind == .DotDot_Eq) && min_precedence <= 1 {
			inclusive := next(p).kind == .DotDot_Eq
			right := parse_binary(p, 2)
			left = new_expr(left.pos, right.end, Range_Expr{left, right, inclusive})
			add_link(p)
			continue
		}
		// `x +%= 1` is left to the statement, which says what to write.
		if at_wrapping_assign(p) do return left
		op, precedence, ok := binary_info(t.kind)
		is_shr := t.kind == .Gt && kind_at(p, 1) == .Gt && token_at(p, 1).pos.offset == t.end
		if is_shr do op, precedence = .Shr, 6
		if !ok || precedence < min_precedence do return left
		// Outside brackets, a line break ends the expression, so `-x` on the next line is its own statement. Only these operators read naturally as a continuation.
		if breaks_line(p, t) && t.kind != .Or && t.kind != .And && t.kind != .Coalesce do return left
		next(p)
		if is_shr do next(p)
		right := parse_binary(p, precedence + 1)
		left = new_expr(left.pos, right.end, Binary{op, left, right})
		add_link(p)
	}
}

@(private = "file")
parse_unary :: proc(p: ^Parser) -> ^Expr {
	enter_nesting(p)
	defer p.depth -= 1
	t := peek(p)
	#partial switch t.kind {
	case .Minus:
		next(p)
		value := parse_unary(p)
		return new_expr(t.pos, value.end, Unary{.Neg, value})
	case .Bang:
		next(p)
		value := parse_unary(p)
		return new_expr(t.pos, value.end, Unary{.Not, value})
	case .Tilde:
		next(p)
		value := parse_unary(p)
		return new_expr(t.pos, value.end, Unary{.Bit_Not, value})
	case .Try:
		if kind_at(p, 1) == .LBrace do return try_block(p)
		next(p)
		value := parse_unary(p)
		return new_expr(t.pos, value.end, Try_Expr{value})
	case .Plus:
		// `++x`, which reads on as `x`.
		if kind_at(p, 1) == .Plus && token_at(p, 1).pos.offset == t.end {
			next(p)
			next(p)
			value := parse_unary(p)
			text := source_of(p, value.pos, value.end)
			fail(p, Token{pos = t.pos, end = value.pos.offset}, "Sloppy has no `++`", fmt.tprintf("Write `%s += 1`, on a line of its own.", text))
			return new_expr(t.pos, value.end, Ident{"<error>"})
		}
	}
	return parse_postfix(p, parse_primary(p))
}

@(private = "file")
parse_args :: proc(p: ^Parser) -> []Call_Arg {
	open := expect(p, .LParen)
	on_its_line := !token_at(p).newline_before // `f(a, b` rather than `f(` with an argument on each line after it
	saved, saved_arm, saved_guard, saved_brackets := p.no_record, p.arm_body, p.in_guard, p.in_brackets
	p.no_record, p.arm_body, p.in_guard, p.in_brackets = false, false, false, true
	defer p.no_record, p.arm_body, p.in_guard, p.in_brackets = saved, saved_arm, saved_guard, saved_brackets

	args: Short_List(Call_Arg)
	for !at(p, .RParen) && !at(p, .EOF) {
		arg := Call_Arg {
			pos = token_at(p).pos,
		}
		if at(p, .Ident) && kind_at(p, 1) == .Colon {
			arg.name = next(p).text
			next(p)
		} else if at(p, .Ident) && kind_at(p, 1) == .Assign {
			// `f(b = 1)` is a named argument written the wrong way, or a comparison: the checker knows which, from what `b` is.
			arg.name = next(p).text
			arg.eq_end = next(p).end
		}
		arg.value = parse_expr(p)
		arg.end = previous_end(p)
		short_append(&args, arg)
		if !accept_comma(p) do break
	}
	if !at(p, .RParen) && !at(p, .EOF) && on_its_line && open.kind == .LParen && token_at(p).newline_before {
		fixed(fail(p, open, "this `(` is never closed", "Add a `)` at the end of its line."), previous_end(p), previous_end(p), ")")
	} else {
		expect(p, .RParen)
	}
	return short_finish(&args)
}

// Whether type arguments are two or more lowercase names that aren't built-in types, as `b` and `c` in `f(a < b, c > (d))`, which are
// values being compared, split by the call's `,`: a type's name starts with a capital, unless it's one of the language's own.
@(private = "file")
reads_as_comparisons :: proc(args: []^Type_Expr) -> bool {
	// One alone, as in `b<c>(d)`, would be a type error read either way, so only a `,` between two makes it this.
	if len(args) < 2 do return false
	for arg in args {
		name, is_name := arg.v.(Type_Name)
		if !is_name || len(name.parts) != 1 || len(name.args) != 0 do return false
		word := name.parts[0]
		if word == "" || word[0] < 'a' || word[0] > 'z' do return false
		switch word {
		case "int", "float", "string", "bool", "void", "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "f32", "f64", "never":
			return false
		}
	}
	return true
}

// Reads `<A, B>` if what follows makes it a call's type arguments; otherwise leaves things as they were, so `a < b` stays a comparison.
@(private = "file")
try_type_args :: proc(p: ^Parser, before: Token_Kind = .LParen) -> ([]^Type_Expr, []Type_Arg_Name, bool) {
	saved := p.i
	saved_fail := p.speculation_fail
	p.speculating += 1
	p.speculation_fail = false
	defer {
		p.speculating -= 1
		p.speculation_fail = saved_fail
	}

	mark_in_type(p)
	next(p) // the `<`
	args := make([dynamic]^Type_Expr)
	names := make([dynamic]Type_Arg_Name)
	Colon_Named :: struct {
		name, colon: Token,
		type:        ^Type_Expr,
	}
	colons := make([dynamic]Colon_Named, context.temp_allocator)
	for !at(p, .Gt) && !at(p, .EOF) && !p.speculation_fail {
		// `<Body = NewUser>`: a type argument by name, for when there are several and most can be omitted.
		name: Type_Arg_Name
		if at(p, .Ident) && (kind_at(p, 1) == .Assign || (kind_at(p, 1) == .Colon && starts_uppercase(token_at(p).text))) {
			written := next(p)
			name = {written.text, written.pos}
			// `<Body: NewUser>`, as a value argument is named. An uppercase name is a type parameter's, so it isn't a value argument.
			colon := next(p)
			if colon.kind == .Colon do append(&colons, Colon_Named{written, colon, nil})
		}
		append(&names, name)
		append(&args, parse_type(p))
		if len(colons) > 0 && colons[len(colons) - 1].type == nil do colons[len(colons) - 1].type = args[len(args) - 1]
		if !accept_comma(p) do break
	}
	if !p.speculation_fail && at(p, .Gt) && kind_at(p, 1) == before && !token_at(p, 1).newline_before {
		mark_in_type(p)
		next(p)
		p.speculating -= 1
		for named in colons {
			written := fmt.tprintf("%s = %s", named.name.text, source_of(p, named.type.pos, named.type.end))
			fixed(fail(p, named.colon, "a type argument is named with `=`", fmt.tprintf("Write `%s`. Type arguments go by name with `=`, and value arguments with `:`.", written)), named.name.pos.offset, named.type.end, written)
		}
		p.speculating += 1
		return args[:], names[:], true
	}
	unmark_in_type(p, saved)
	p.i = saved
	return nil, nil, false
}

// In a condition, where a `{` starts the block, whether the braces here are followed on their line by another `{`. Then these can't be the
// block, and they're a record's literal, a pattern's fields or a trailing block, which needs brackets around it there.
@(private = "file")
braces_before_block :: proc(p: ^Parser) -> bool {
	// In a condition inside another, as a `match` in an `if let`, the `{` after it is the outer one's block.
	if p.conditions > 1 do return false
	depth := 0
	for i := p.i; i < len(p.tokens); i += 1 {
		#partial switch p.tokens[i].kind {
		case .LBrace:
			depth += 1
		case .RBrace:
			depth -= 1
			if depth > 0 do continue
			after := p.tokens[min(i + 1, len(p.tokens) - 1)]
			return after.kind == .LBrace && !after.newline_before
		case .EOF:
			return false
		}
	}
	return false
}

// Says that `what`, at `brace`, can't go straight in a condition, where `before` is what's written before it. It's read on as what it is.
@(private = "file")
in_condition :: proc(p: ^Parser, brace: Token, what, before: string) {
	written := fmt.tprintf("%s%s{{ ... }}", before, before == "." ? "" : " ")
	help := fmt.tprintf("Put it in brackets: `(%s)`.", written)
	if what == "a pattern's fields" do help = fmt.tprintf("Put the `is` and what it asks about in brackets: `(x is %s)`.", written)
	fail(p, brace, fmt.tprintf("%s can't go straight in a condition, as the `{{` would start the block", what), help)
}

@(private = "file")
parse_record_fields :: proc(p: ^Parser) -> []Record_Field {
	expect(p, .LBrace)
	saved, saved_arm, saved_brackets := p.no_record, p.arm_body, p.in_brackets
	p.no_record, p.arm_body, p.in_brackets = false, false, false
	defer p.no_record, p.arm_body, p.in_brackets = saved, saved_arm, saved_brackets

	fields := make([dynamic]Record_Field)
	saved_into := p.into_literal
	p.into_literal = false
	defer p.into_literal = saved_into
	rest, rest_at := false, Token{}
	defer p.saw_rest, p.rest_at = rest, rest_at
	// `T { inline for f in fieldsOf<T>() { f: value } }`: every field, each from the same expression.
	if at_inline_for(p) {
		append(&fields, parse_each(p, false))
		expect(p, .RBrace)
		return fields[:]
	}
	for !at(p, .RBrace) && !at(p, .EOF) {
		mark_item(p)
		before := p.i
		// `..`, last: the rest of the fields take their defaults, which only `into`'s braces say. Whoever reads these braces refuses it elsewhere.
		if at(p, .DotDot) {
			rest_at = next(p)
			rest = true
			accept_comma(p)
			if !at(p, .RBrace) do fail(p, rest_at, "`..` is the rest of the fields, so it goes last", "Move it to the end of the braces, after the fields they give.")
			continue
		}
		t := peek(p)
		field := Record_Field {
			pos = t.pos,
		}
		if (at(p, .Ident) || keyword_at(p)) && kind_at(p, 1) == .Colon {
			field.name = next(p).text
			next(p)
			field.value = parse_expr(p)
		} else if at(p, .Ident) && kind_at(p, 1) == .Assign {
			// `P { a = 1 }`
			field.name = next(p).text
			eq := next(p)
			field.value = parse_expr(p)
			fixed(fail(p, eq, "a field's value goes after a `:`", fmt.tprintf("Write `%s: %s`.", field.name, source_of(p, field.value.pos, field.value.end))), eq.pos.offset, eq.end, ":")
		} else if p.data && at_quoted_key(p) {
			field.name = quoted_key(p)
			field.value = parse_expr(p)
		} else {
			// `paymentId`, or `order.id`, which fills in the field `id`.
			value := parse_expr(p)
			field.value = value
			#partial switch v in value.v {
			case Ident:
				field.name = v.name
			case Field_Expr:
				field.name = v.name
			case:
				fail(p, t, "expected a field like `name: value`")
			}
		}
		field.end = previous_end(p)
		append(&fields, field)
		if p.i == before || (!accept_comma(p) && !token_at(p).newline_before) do break
	}
	expect(p, .RBrace)
	return fields[:]
}

@(private = "file")
at_inline_for :: proc(p: ^Parser) -> bool {
	return at(p, .Ident) && token_at(p).text == "inline" && kind_at(p, 1) == .For
}

// An `inline for` where values go: its header, and a body that's one value, named by the loop's own name in a record's literal.
@(private = "file")
parse_each :: proc(p: ^Parser, held: bool) -> Record_Field {
	first := next(p)
	next(p)
	each := new(Each)
	each.pos, each.held = first.pos, held
	name := expect_name(p, "a name for each field")
	if accept(p, .Comma) {
		each.index_name, each.index_pos = name.text, name.pos
		name = expect_name(p, "a name for each field")
	}
	each.name, each.name_pos = name.text, name.pos
	if !accept(p, .In) do fail(p, peek(p), fmt.tprintf("expected `in`, but found %s", describe(peek(p))), "Write `inline for f in fieldsOf<T>() { ... }`.")
	each.iterable = parse_condition(p)
	p.ast.reads_types = true
	field := Record_Field{pos = first.pos, each = each}
	expect(p, .LBrace)
	saved, saved_arm, saved_brackets := p.no_record, p.arm_body, p.in_brackets
	p.no_record, p.arm_body, p.in_brackets = false, false, false
	if !held {
		// `f: value`, where `f` is the loop's own name, and says which field the value is for: the one this pass is about.
		if at(p, .Ident) && kind_at(p, 1) == .Colon {
			named := next(p)
			next(p)
			field.name, each.field_pos = named.text, named.pos
			if named.text != each.name do fixed(fail(p, named, fmt.tprintf("each pass gives the field it's about, which is `%s`", each.name), fmt.tprintf("Write `%s: value`.", each.name)), named.pos.offset, named.end, each.name)
		} else {
			fail(p, peek(p), fmt.tprintf("expected the field each pass gives, as `%s: value`", each.name), "The value can ask about the field, as `f.name` and `f.Type` do.")
		}
	}
	field.value = parse_expr(p)
	p.no_record, p.arm_body, p.in_brackets = saved, saved_arm, saved_brackets
	if !at(p, .RBrace) do fail(p, peek(p), fmt.tprintf("expected `}`, but found %s", describe(peek(p))), "Call a function for more than one value. An `inline for` where a value goes gives one value for each field.")
	for !at(p, .RBrace) && !at(p, .EOF) do next(p)
	expect(p, .RBrace)
	field.end = previous_end(p)
	each.end = field.end
	return field
}

// An expression of a template, read again for a pass of its `inline for`, as `reparse_block` reads a block.
reparse_expr :: proc(file: ^Source_File, e: ^Expr) -> ^Expr {
	before := enter_phase(.Parse)
	defer enter_phase(before)
	p := Parser{file = file, tokens = kept_tokens(file, e.pos, e.end), ast = new(File_AST)}
	defer delete(p.tokens, runtime.default_allocator())
	return parse_expr(&p)
}

starts_uppercase :: proc(name: string) -> bool {
	name := strings.trim_left(name, "_$") // `$Wire`, the standard library's own, and a program's `__Wire` too
	return len(name) > 0 && name[0] >= 'A' && name[0] <= 'Z'
}

// `previous` is a name like any other, unless this is a library with a `with`. See keep_last_of_each.
@(private = "file")
note_previous :: proc(p: ^Parser, callee: ^Expr) {
	if name, is_name := callee.v.(Ident); is_name && name.name == "previous" do append(&p.ast.previous_calls, callee)
}

@(private = "file")
parse_postfix :: proc(p: ^Parser, start: ^Expr) -> ^Expr {
	e := start
	literal_args: []^Type_Expr // `Page<Job>`, read and waiting for the `{ ... }` that's next
	for {
		add_link(p)
		if p.row_end > 0 && p.i >= p.row_end do return e
		t := peek(p)
		#partial switch t.kind {
		case .Dot, .Question_Dot:
			// A chain can continue on the next line, except where that line starts the next match arm.
			if t.newline_before && p.arm_body && t.kind == .Dot && starts_arm(p) do return e
			// Nor is `.Done` or `.{ ... }` on a line of its own more of the line before: fields and methods start lowercase, so it's a
			// value, as the last one of a block or the next item of a list.
			if t.newline_before && t.kind == .Dot && starts_own_value(p) do return e
			// `1.`, which isn't a float, rather than `1.second()`.
			if number, is_int := e.v.(Int_Lit); is_int && t.kind == .Dot && t.pos.offset == e.end && (token_at(p, 1).newline_before || kind_at(p, 1) != .Ident) {
				fixed(fail(p, t, fmt.tprintf("`%s.` isn't a number", number.text), fmt.tprintf("Write `%s.0`.", number.text)), t.end, t.end, "0")
				next(p)
				e = new_expr(e.pos, t.end, Float_Lit{text = fmt.aprintf("%s.0", number.text)})
				continue
			}
			next(p)
			// A number names nothing after a `.`, so it's taken with the error, rather than left to start something else.
			if at(p, .Int) || at(p, .Float) {
				fail(p, peek(p), fmt.tprintf("expected a field or method's name, but found %s", describe(peek(p))))
				next(p)
				e = new_expr(e.pos, previous_end(p), Ident{"<error>"})
				continue
			}
			if t.kind == .Question_Dot && at(p, .LBracket) && token_at(p).pos.offset == t.end {
				// `pair?.[0]`, a part of a tuple that might be empty, as TypeScript writes it.
				next(p)
				saved, saved_arm := p.no_record, p.arm_body
				p.no_record, p.arm_body = false, false
				index := parse_bracketed(p)
				p.no_record, p.arm_body = saved, saved_arm
				expect(p, .RBracket)
				e = new_expr(e.pos, previous_end(p), Index_Expr{e, index, true})
				continue
			}
			// A keyword on the next line starts the next statement, so this `.` has nothing after it.
			if keyword_at(p) && token_at(p).newline_before {
				fail(p, peek(p), fmt.tprintf("expected a field or method's name, but found %s", describe(peek(p))))
				return new_expr(e.pos, previous_end(p), Ident{"<error>"})
			}
			name := next(p) if keyword_at(p) else expect_name(p, "a field or method's name")
			if name.text == "sql" && t.kind == .Dot {
				target := ""
				if at(p, .Lt) && kind_at(p, 1) == .Ident && kind_at(p, 2) == .Gt && kind_at(p, 3) == .Sql_Block {
					mark_in_type(p)
					next(p)
					target = next(p).text
					mark_in_type(p)
					next(p)
				}
				if at(p, .Sql_Block) && names_constraint(token_at(p).text, 1) {
					block := next(p)
					if target != "" {
						fail(p, block, "a constraint's name is a `string` already, so it has no type to give", fmt.tprintf("Take out `<%s>`.", target))
						e = new_expr(e.pos, block.end, Ident{"<error>"})
						continue
					}
					e = parse_sql_name(p, e, block)
					continue
				}
				if at(p, .Sql_Block) {
					e = parse_sql_query(p, e, next(p), target)
					e = parse_sql_modifiers(p, e)
					continue
				}
			}
			field := Field_Expr{e, name.text, name.pos, name.end, nil}
			if t.kind == .Question_Dot do field_extra_mut(&field).optional = true
			e = new_expr(e.pos, name.end, field)
		case .Literal_Block:
			e = literal_call(p, e, nil, nil)
		case .LParen:
			if t.newline_before do return e
			args := parse_args(p)
			note_previous(p, e)
			e = new_expr(e.pos, previous_end(p), Call{callee = e, args = args})
		case .Question:
			// `g()?`, as opposed to `a ? b : c`, which `parse_expr` handles.
			if t.newline_before || !ends_expression(peek(p, 1)) do return e
			next(p)
			fixed(fail(p, t, "a `?` doesn't go after a value", fmt.tprintf("Write `try %s`, which passes an error on to the caller. With a `T?`, use `??` or `let x = value else {{ ... }}`.", source_of(p, e.pos, e.end))), e.pos.offset, t.end, fmt.tprintf("try %s", source_of(p, e.pos, e.end)))
			e = new_expr(e.pos, t.end, Try_Expr{e})
		case .Bang:
			// `a!!` and `a!`, or `println!(...)`.
			if t.newline_before || t.pos.offset != previous_end(p) do return e
			next(p)
			if at(p, .Bang) && token_at(p).pos.offset == t.end do next(p)
			text := source_of(p, e.pos, e.end)
			if at(p, .LParen) {
				fixed(fail(p, t, "Sloppy has no macros", fmt.tprintf("Write `%s(...)`, without the `!`.", text)), t.pos.offset, token_at(p).pos.offset, "")
				continue
			}
			fail(p, t, "a `!` doesn't go after a value", fmt.tprintf("Write `%s.expect(\"why it can't be empty\")`, or use `??` or `match`.", text))
			e = new_expr(e.pos, previous_end(p), Ident{"<error>"})
		case .Plus, .Minus:
			// `x++`. Only at the end of an expression, since `a--b` is `a - (-b)`.
			if t.newline_before || kind_at(p, 1) != t.kind || token_at(p, 1).pos.offset != t.end || !ends_expression(peek(p, 2)) do return e
			text := source_of(p, e.pos, e.end)
			d := fail(p, t, fmt.tprintf("Sloppy has no `%s%s`", t.text, t.text), fmt.tprintf("Write `%s %s= 1`.", text, t.text))
			// Fixed only as a statement: in the middle of something else, it can't just become one.
			if starts_statement(p, e.pos.offset) do fixed(d, e.pos.offset, token_at(p, 1).end, fmt.tprintf("%s %s= 1", text, t.text))
			next(p)
			next(p)
			e = new_expr(e.pos, previous_end(p), Ident{"<error>"})
		case .Colon:
			// `Foo::bar`, read on as what it means here.
			if kind_at(p, 1) != .Colon || token_at(p, 1).pos.offset != t.end do return e
			fixed(fail(p, t, "paths are written with `.`, not `::`", fmt.tprintf("Write `%s.%s`.", source_of(p, e.pos, e.end), token_at(p, 2).text)), t.pos.offset, t.end + 1, ".")
			next(p)
			p.tokens[p.i].kind = .Dot
		case .Lt:
			if t.newline_before do return e
			// Only a name or method can take type arguments.
			switch _ in e.v {
			case Ident, Field_Expr:
			case Int_Lit, Char_Lit, Float_Lit, String_Lit, Bool_Lit, List_Lit, Dot_Name, Call, Record_Lit, With_Expr, Into_Expr, Lambda, Binary, Unary, Try_Expr, If_Expr, Match_Expr, Match_Type, Is_Expr, Block_Expr, Range_Expr, Index_Expr, Path_Expr:
				return e
			}
			before_args := p.i
			type_args, type_arg_names, ok := try_type_args(p)
			// `f(a < b, c > (d))`, where `a<b, c>(d)` would be a call with types, but `b` and `c` aren't names a type has.
			if ok && reads_as_comparisons(type_args) {
				names := make([dynamic]string, context.temp_allocator)
				for arg in type_args do append(&names, arg.v.(Type_Name).parts[0])
				callee := source_of(p, e.pos, e.end)
				joined := strings.join(names[:], ", ", context.temp_allocator)
				fail(p, t, fmt.tprintf("this reads as `%s<%s>(...)`, a call with the types `%s`", callee, joined, joined), fmt.tprintf("If these are comparisons, put each in brackets: `(%s < %s)`.", callee, names[0]))
				unmark_in_type(p, before_args)
				p.i = before_args
				return e
			}
			if !ok {
				// `Page<U> { ... }` or `queue.Kind<Mail> { ... }`, which would otherwise be read as two comparisons.
				callee := ""
				#partial switch v in e.v {
				case Ident: callee = v.name
				case Field_Expr: callee = v.name
				}
				if starts_uppercase(callee) {
					if args, _, on_literal := try_type_args(p, .LBrace); on_literal {
						literal_args = args
						continue
					}
					// `Page<Job>.empty()` is read on as `Page.empty()`, and checking says what to write.
					if _, _, before_dot := try_type_args(p, .Dot); before_dot do continue
				} else if args, names, block := try_type_args(p, .Literal_Block); block {
					e = literal_call(p, e, args, names)
					continue
				}
				return e
			}
			args := parse_args(p)
			note_previous(p, e)
			// `fieldsOf<T>().length` is only known once the function is made for a type, so this makes it a template too.
			if name, is_name := e.v.(Ident); is_name && (name.name == "fieldsOf" || name.name == "variantsOf" || name.name == "typeArgsOf" || name.name == "unionOf") {
				p.ast.reads_types = true
				if name.name == "variantsOf" do p.ast.asks_kind = true
			}
			e = new_expr(e.pos, previous_end(p), Call{callee = e, type_args = type_args, args = args, extra = call_extra(type_arg_names = type_arg_names)})
		case .LBrace:
			if p.no_record {
				if t.newline_before || !braces_before_block(p) do return e
				_, is_call := e.v.(Call)
				in_condition(p, t, is_call ? "a trailing block" : "a record's literal", source_of(p, e.pos, e.end))
			} else if t.newline_before {
				// `twice()` and `{ n => n + 3 }` on the next line, which would otherwise be a block that makes a closure and drops it.
				call, is_call := e.v.(Call)
				params := kind_at(p, 1) == .Ident && (kind_at(p, 2) == .Arrow || kind_at(p, 2) == .Comma && kind_at(p, 3) == .Ident && kind_at(p, 4) == .Arrow)
				if !is_call || call_trailing(call) != nil || !params do return e
				fixed(fail(p, t, "a trailing block starts on the line of its call", "Move the `{` to the end of the line before."), previous_end(p), t.pos.offset, " ")
			}
			// `Stack(gap: 8) { ... }`: a closure for the last parameter, so UI code reads as nesting.
			if call, is_call := &e.v.(Call); is_call && call_trailing(call^) == nil {
				written := source_of(p, e.pos, e.end)
				call_set_trailing(call, parse_trailing_block(p))
				extra := call_extra_mut(call)
				if lambda := &extra.trailing.v.(Lambda); len(lambda.params) == 0 {
					lambda.bare = true
					lambda_set_bare_call(lambda, strings.contains(written, "\n") ? fmt.aprintf("%s(...)", source_of(p, call.callee.pos, call.callee.end)) : written)
				}
				e.end = previous_end(p)
				continue
			}
			// `User { ... }`, `Order.Draft { ... }` or `.Draft { ... }`, but not a block after some other expression. `Span.of { ... }` is a
			// literal that asks the record's rule, which the checker tells from a variant.
			named := false
			#partial switch v in e.v {
			case Ident:
				named = starts_uppercase(v.name)
			case Field_Expr:
				named = starts_uppercase(v.name) || v.name == "of" && names_a_type(v.base) && looks_like_fields(p)
			case Dot_Name:
				named = true
			}
			if !named {
				// `xs.map { x => ... }` and `Box { Text("x") }` can't be anything else, so a mistake here is reported once.
				name := ""
				#partial switch v in e.v {
				case Ident:
					name = v.name
				case Field_Expr:
					name = v.name
				case:
					return e
				}
				if name == "loop" {
					fail(p, Token{pos = e.pos, end = e.end}, "Sloppy has no `loop`", "Write `while true { ... }`.")
				} else if name == "sql" {
					// `db.sql { selec 1 }`: braces after `.sql` are a query only when what's in them starts as SQL does. They're read past.
					first := peek(p, 1)
					// Or a constraint's name not quite as it's written: `Db.sql { check (age >= 18) }`.
					names := first.kind == .Ident
					if names {
						switch strings.to_lower(first.text, context.temp_allocator) {
						case "unique", "check", "primary", "foreign", "constraint":
						case: names = false
						}
					}
					// `//` is Sloppy's comment, not SQL's, so what's after it is the line SQL would read on.
					slashes := first.kind != .EOF && t.end <= first.pos.offset && strings.contains(p.file.text[t.end:first.pos.offset], "//")
					// The kind, typed so far, for `sloppy complete`: `Db.sql { uni }`.
					if first.kind == .Ident && strings.has_suffix(first.text, COMPLETING) && is_completing(first.text) {
						complete_sql({"unique", "check", "primary key", "foreign key"}, "constraint")
					} else if slashes do fail(p, first, "`//` isn't a comment inside SQL's braces, so what's in them isn't a constraint's name", "Write SQL's `--` or `/* */`.")
					else if names do fail(p, first, "this isn't a constraint's name, nor a query", "A constraint is named by its kind, its table, and its columns or its name, on one line as far as the table: `unique users (email)`, `unique users users_live_email`, `primary key users`, `foreign key members (team)`, `check users (age)` or `check users adult`.")
					else do fail(p, first.kind == .RBrace ? t : first, "this isn't a query, as it doesn't start as SQL does", "A query starts with a word such as `select`, `insert`, `update`, `delete` or `with`.")
					depth := 0
					for !at(p, .EOF) {
						k := next(p).kind
						if k == .LBrace do depth += 1
						if k == .RBrace {
							depth -= 1
							if depth == 0 do break
						}
					}
					e = new_expr(e.pos, previous_end(p), Ident{"<error>"})
					continue
				} else {
					fail(p, t, fmt.tprintf("`%s` needs parentheses before a block", name), fmt.tprintf("Write `%s() {{ ... }}`.", name))
				}
				parse_trailing_block(p)
				e = new_expr(e.pos, previous_end(p), Ident{"<error>"})
				continue
			}
			if ident, is_ident := e.v.(Ident); is_ident && !looks_like_fields(p) {
				fail(p, peek(p, 1), "expected a field like `name: value`", fmt.tprintf("If `%s` is a function, its block goes after parentheses: `%s() {{ ... }}`.", ident.name, ident.name))
				parse_trailing_block(p)
				e = new_expr(e.pos, previous_end(p), Ident{"<error>"})
				continue
			}
			fields := parse_record_fields(p)
			lit := Record_Lit{target = e, fields = fields, extra = record_lit_extra(type_args = literal_args), rest = p.saw_rest}
			if p.saw_rest do record_set_rest_pos(&lit, p.rest_at.pos)
			e = new_expr(e.pos, previous_end(p), lit)
			literal_args = nil
			if p.into_literal do return e
		case .With:
			if breaks_line(p, t) do return e
			next(p)
			fields := parse_record_fields(p)
			if p.saw_rest do fail(p, p.rest_at, "`..` is for `into`'s braces, where it gives the fields nothing gives their defaults", "A `with` keeps every field it doesn't give, so it has no rest to say. Take the `..` out.")
			e = new_expr(e.pos, previous_end(p), With_Expr{base = e, fields = fields})
		case .Ident:
			// `dto into User { ... }`: `into` is a word only between a value and a type's literal, so a method or a variable called `into` is
			// still one. A name after a value is a mistake anywhere else, so `into` with a line break on either side, which ends a statement
			// outside brackets, is said once here and read as the `into` it was meant to be.
			if t.text != "into" || kind_at(p, 1) != .Ident do return e
			if breaks_line(p, t) || breaks_line(p, token_at(p, 1)^) {
				fail(p, t, "`into` goes on one line with the value before it and the type after it", "Break the line inside the braces instead: `body into User {`, then a field on each line. Inside `( )` a line can break anywhere.")
			}
			next(p)
			saved_into := p.into_literal
			p.into_literal = true
			literal := parse_postfix(p, parse_primary(p))
			p.into_literal = saved_into
			if _, is_literal := literal.v.(Record_Lit); !is_literal {
				fail(p, Token{pos = literal.pos, end = literal.end}, "`into` is followed by a record's literal", "Write `value into Type { field: ... }`, with what the value doesn't have in the braces, or `{}` if it has every field. In a condition, put it in parentheses.")
			}
			e = new_expr(e.pos, previous_end(p), Into_Expr{base = e, literal = literal, word = t.pos})
		case .LBracket:
			if t.newline_before do return e
			next(p)
			saved, saved_arm := p.no_record, p.arm_body
			p.no_record, p.arm_body = false, false
			index := parse_bracketed(p)
			p.no_record, p.arm_body = saved, saved_arm
			expect(p, .RBracket)
			e = new_expr(e.pos, previous_end(p), Index_Expr{e, index, false})
		case:
			return e
		}
	}
}

// In a match arm's body, whether the line starting here with `.` is the next arm, like `.Paid { cents } if cents > 0 => ...`, rather than more
// of a chain: it is if a `=>` comes before the line ends, outside any bracket. A bracket opened on the line is followed to where it closes,
// since a field pattern, its alternatives and its guard can span several lines.
@(private = "file")
starts_arm :: proc(p: ^Parser) -> bool {
	depth := 0
	for i := p.i; i < len(p.tokens); i += 1 {
		t := p.tokens[i]
		if depth == 0 && i > p.i && t.newline_before && t.kind != .Pipe && t.kind != .If && t.kind != .Arrow do return false
		#partial switch t.kind {
		case .LParen, .LBracket, .LBrace:
			depth += 1
		case .RParen, .RBracket, .RBrace:
			depth -= 1
			if depth < 0 do return false
		case .Arrow:
			if depth == 0 do return true
		case .EOF:
			return false
		}
	}
	return false
}

// The pattern after a word that shouldn't be there, which is skipped.
@(private = "file")
parse_pattern_after :: proc(p: ^Parser, word: Token) -> ^Pattern {
	next(p)
	return parse_pattern(p)
}

// At a `.` that starts a line: whether what follows is a variant or a record typed by where it goes, and not a field or a method.
@(private = "file")
starts_own_value :: proc(p: ^Parser) -> bool {
	after := peek(p, 1)
	if after.newline_before do return false
	return after.kind == .LBrace || (after.kind == .Ident && starts_uppercase(after.text))
}

// `Span` or `geo.Span`, as written before `.of { ... }`: a name with a capital, after any package.
@(private = "file")
names_a_type :: proc(e: ^Expr) -> bool {
	#partial switch v in e.v {
	case Ident:
		return starts_uppercase(v.name)
	case Field_Expr:
		return starts_uppercase(v.name)
	}
	return false
}

// After `Name`, whether the `{` starts `{ a: 1 }`, `{ a, b }` or `{ order.id }`, rather than a block's statements.
@(private = "file")
looks_like_fields :: proc(p: ^Parser) -> bool {
	first, second := peek(p, 1), peek(p, 2)
	if first.kind == .RBrace do return true
	if first.kind == .DotDot && (second.kind == .RBrace || second.kind == .Comma) do return true // `body into User { .. }`
	if first.kind == .Ident && first.text == "inline" && second.kind == .For do return true
	if keyword_at(p, 1) do return second.kind == .Colon
	if first.kind != .Ident do return false
	#partial switch second.kind {
	case .Colon, .Comma, .RBrace, .Dot:
		return true
	case .Assign:
		return kind_at(p, 3) != .Assign // `{ a = 1 }`, written as an assignment, but not `{ a == b }`
	}
	return second.newline_before
}

// `{ statements }`, or `{ a, b => statements }` when the closure takes parameters.
@(private = "file")
parse_trailing_block :: proc(p: ^Parser) -> ^Expr {
	open := peek(p)
	params := make([dynamic]Lambda_Param)
	saved := p.i
	next(p)
	has_params := false
	// `{ a, b: int => ... }`: what's before a `=>` is parameters if it reads as them, otherwise the block's first statement.
	saved_fail := p.speculation_fail
	p.speculating += 1
	p.speculation_fail = false
	for at(p, .Ident) && !p.speculation_fail {
		name := next(p)
		param := Lambda_Param{name = name.text, pos = name.pos}
		if accept(p, .Colon) do param.type = parse_type(p)
		append(&params, param)
		if at(p, .Arrow) && !p.speculation_fail {
			next(p)
			has_params = true
			break
		}
		if !accept_comma(p) do break
	}
	p.speculating -= 1
	p.speculation_fail = saved_fail
	if !has_params {
		clear(&params)
		unmark_in_type(p, saved)
		p.i = saved
		next(p)
	}
	// What a closure returns isn't what the function around it returns.
	outer_returns := p.ast.returns_value
	block := parse_block_after_brace(p, open.pos)
	p.ast.returns_value = outer_returns
	body := new_expr(open.pos, previous_end(p), Block_Expr{block})
	return new_expr(open.pos, previous_end(p), Lambda{params = params[:], body = body})
}

// The position of an offset inside a token, for errors in `${...}`, counting columns in characters as the lexer does.
position_of :: proc(t: Token, offset: int) -> Pos {
	line, col := t.pos.line, t.pos.col
	for i in 0 ..< min(offset - t.pos.offset, len(t.text)) {
		if t.text[i] == '\n' {
			line += 1
			col = 1
		} else if t.text[i] & 0xC0 != 0x80 {
			col += 1
		}
	}
	return Pos{offset, line, col}
}

// `Db.sql { unique users (email) }`, `Db.sql { primary key users }`, `Db.sql { check users positive_age }`: a constraint, named by its kind, its
// table, and its columns or its name. It's a string, which lowering fills in once the schema's read: see `resolve_names` in sql_names.odin.
@(private = "file")
parse_sql_name :: proc(p: ^Parser, receiver: ^Expr, block: Token) -> ^Expr {
	n := new(Sql_Name)
	n.pos, n.end = receiver.pos, block.end
	n.receiver = receiver
	n.named_at, n.table_at, n.made_offset = -1, -1, -1
	value := new_expr(receiver.pos, block.end, String_Lit{segments = []string{""}, name = n})
	n.value = value
	body := block.text[1:max(len(block.text) - 1, 1)]
	base := block.pos.offset + 1
	// The words, quoted names and marks in it, each with where it starts. Comments are SQL's, as anywhere else in `.sql { }`.
	Word :: struct {
		text: string,
		at:   int,
	}
	words := make([dynamic]Word, context.temp_allocator)
	for i := 0; i < len(body); {
		c := body[i]
		switch {
		case c == ' ' || c == '\t' || c == '\r' || c == '\n':
			i += 1
		case strings.has_prefix(body[i:], "/*"):
			end := strings.index(body[i + 2:], "*/")
			i = end < 0 ? len(body) : i + 2 + end + 2
		case strings.has_prefix(body[i:], "--"):
			for i < len(body) && body[i] != '\n' do i += 1
		case c == '"':
			from := i
			i += 1
			for i < len(body) {
				if body[i] == '"' {
					if i + 1 < len(body) && body[i + 1] == '"' {
						i += 2
						continue
					}
					break
				}
				i += 1
			}
			i = min(i + 1, len(body))
			append(&words, Word{body[from:i], from})
		case c == '_' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c >= 0x80:
			from := i
			for i < len(body) && (body[i] == '_' || body[i] == '$' || body[i] >= 'a' && body[i] <= 'z' || body[i] >= 'A' && body[i] <= 'Z' || body[i] >= '0' && body[i] <= '9' || body[i] >= 0x80) do i += 1
			append(&words, Word{body[from:i], from})
		case:
			append(&words, Word{body[i:i + 1], i})
			i += 1
		}
	}
	FORMS :: "Write the kind, the table, and its columns or the constraint's name: `unique users (email)`, `unique users users_live_email`, `primary key users`, `foreign key members (team)`, `check users (age)` or `check users adult`."
	wrong :: proc(p: ^Parser, block: Token, base, at, length: int, message: string, help := FORMS) {
		offset := at < 0 ? block.pos.offset : base + at
		report(p.file, position_of(block, offset), offset + max(length, 1), message, help)
	}
	is :: proc(w: Word, word: string) -> bool {return strings.equal_fold(w.text, word)}
	is_name :: proc(w: Word) -> bool {return len(w.text) > 0 && (w.text[0] == '"' || w.text[0] == '_' || w.text[0] >= 0x80 || w.text[0] >= 'a' && w.text[0] <= 'z' || w.text[0] >= 'A' && w.text[0] <= 'Z')}
	failed :: proc(value: ^Expr) -> ^Expr {
		value.v = Ident{"<error>"}
		return value
	}
	// An unterminated quote, which the scan above runs to the end with.
	for w in words {
		if w.text[0] == '"' && (len(w.text) < 2 || w.text[len(w.text) - 1] != '"') {
			wrong(p, block, base, w.at, len(w.text), "this quoted name has no closing `\"`", "A name in quotes ends with `\"`, and a `\"` in it is written twice, as in SQL.")
			return failed(value)
		}
	}
	k := 0
	switch {
	case is(words[0], "unique"): n.kind, k = .Unique, 1
	case is(words[0], "check"): n.kind, k = .Check, 1
	case:
		n.kind = is(words[0], "primary") ? .Primary_Key : .Foreign_Key
		k = 2
	}
	if k >= len(words) || !is_name(words[k]) {
		wrong(p, block, base, k < len(words) ? words[k].at : -1, k < len(words) ? len(words[k].text) : 0, "expected the table the constraint is on")
		return failed(value)
	}
	n.table, n.table_at = words[k].text, base + words[k].at
	k += 1
	// Typed so far, for `sloppy complete`: the table, with nothing after it yet.
	if strings.has_suffix(n.table, COMPLETING) && k >= len(words) {
		n.file = p.file
		append(&p.ast.sql.names, n)
		return value
	}
	if k + 1 < len(words) && words[k].text == "." && is_name(words[k + 1]) {
		n.schema, n.table, n.table_at = n.table, words[k + 1].text, base + words[k + 1].at
		k += 2
	}
	if n.kind == .Primary_Key {
		// A table has one, so its table is all that names it.
		if k < len(words) {
			shown := n.schema != "" ? fmt.tprintf("%s.%s", n.schema, n.table) : n.table
			wrong(p, block, base, words[k].at, len(words[len(words) - 1].text) + words[len(words) - 1].at - words[k].at, "a table has one primary key, named by its table alone", fmt.tprintf("Write `primary key %s`.", shown))
			return failed(value)
		}
		n.file = p.file
		append(&p.ast.sql.names, n)
		return value
	}
	if k < len(words) && words[k].text == "(" {
		columns := make([dynamic]string)
		k += 1
		for k < len(words) && is_name(words[k]) {
			append(&columns, words[k].text)
			k += 1
			if k < len(words) && words[k].text == "," do k += 1
			else do break
		}
		if k < len(words) && words[k].text == ")" && len(columns) == 0 {
			wrong(p, block, base, words[k - 1].at, 2, "there are no columns in these brackets")
			return failed(value)
		}
		// A column typed so far, with no `)` yet, for `sloppy complete`.
		typing := len(columns) > 0 && strings.has_suffix(columns[len(columns) - 1], COMPLETING) && k >= len(words)
		if !typing && (k >= len(words) || words[k].text != ")" || len(columns) == 0) {
			wrong(p, block, base, k < len(words) ? words[k].at : -1, 1, "expected the constraint's columns, as `(team, handle)`")
			return failed(value)
		}
		n.columns = columns[:]
		if !typing do k += 1
	} else if k < len(words) && is_name(words[k]) {
		n.named, n.named_at = words[k].text, base + words[k].at
		k += 1
	} else {
		wrong(p, block, base, k < len(words) ? words[k].at : -1, 1, "expected the constraint's columns in brackets, or its name")
		return failed(value)
	}
	if k + 1 < len(words) && words[k].text == "/" && words[k + 1].text == "/" && words[k + 1].at == words[k].at + 1 {
		wrong(p, block, base, words[k].at, 2, "`//` isn't a comment inside SQL's braces", "Write SQL's `--` or `/* */`.")
		return failed(value)
	}
	if k < len(words) {
		wrong(p, block, base, words[k].at, len(words[k].text), "expected the end of the constraint's name here")
		return failed(value)
	}
	n.file = p.file
	append(&p.ast.sql.names, n)
	return value
}

// `db.sql { ... }`: the text is left for the SQL parser, except `${...}`, which is Sloppy and becomes a parameter.
// Interpolating can't build SQL out of a value, so an injection can't be written.
@(private = "file")
parse_sql_query :: proc(p: ^Parser, receiver: ^Expr, block: Token, target: string) -> ^Expr {
	body := block.text[1:max(len(block.text) - 1, 1)]
	body_offset := block.pos.offset + 1

	text := strings.builder_make()
	placeholders := make([dynamic]Sql_Placeholder)
	args := make([dynamic]Call_Arg)
	append(&args, Call_Arg{pos = receiver.pos, value = receiver})
	numbered := make(map[string]int, allocator = context.temp_allocator)
	param_count := 0
	batch: ^Sql_Batch
	broken := false
	copy_from := 0
	copy_upto :: proc(text: ^strings.Builder, body: string, from: ^int, to: int) {
		strings.write_string(text, body[from^:to])
		from^ = to
	}
	i := 0
	for i < len(body) {
		c := body[i]
		switch {
		case c == '\'':
			end := sql_skip_quoted(body, i, '\'')
			if at := strings.index(body[i:end], "${"); at >= 0 {
				offset := body_offset + i + at
				report(p.file, position_of(block, offset), offset + 2, "`${...}` doesn't work inside a SQL string: that would be text, not a value", "Write it outside the quotes: `name like ${pattern}`, or `'%' || ${x}`.")
			}
			i = end
			continue
		case c == '"':
			i = sql_skip_quoted(body, i, '"')
			continue
		case c == '-' && i + 1 < len(body) && body[i + 1] == '-':
			for i < len(body) && body[i] != '\n' do i += 1
			continue
		case c == '/' && i + 1 < len(body) && body[i + 1] == '*':
			i = sql_skip_comment(body, i)
			continue
		case c == '$' && i + 1 < len(body) && body[i + 1] == '{':
			from := i + 2
			end, _ := skip_interpolation(body, i)
			inner := strings.trim_space(body[from:max(end - 1, from)])
			offset := body_offset + from
			if inner == "" {
				report(p.file, position_of(block, offset), offset + 1, "`${}` needs an expression inside it")
				i = end
				continue
			}
			// `${for n in names} ... ${end}`, an older way to write many rows. Said once, and the query isn't checked further.
			if strings.has_prefix(inner, "for ") || inner == "end" {
				if !broken do report(p.file, position_of(block, offset), offset + 3, "a query has no `${for ...}`", "Give the rows as one list after `values`, as in `insert into t (name) values ${names}`, or `${rows.map(r => (r.a, r.b))}` for several columns.")
				broken = true
				copy_upto(&text, body, &copy_from, i)
				copy_from = end
				i = end
				continue
			}
			// Each way on starts by copying the query up to here, so that's done first, and what's before this is read where it is.
			copy_upto(&text, body, &copy_from, i)
			// `values ${rows}` and `in (${list})` are many rows, sent however the engine takes them.
			so_far := strings.trim_right_space(strings.to_string(text))
			values_at := sql_word_before(so_far, "values")
			in_list := values_at < 0 && strings.has_suffix(so_far, "(") && sql_word_before(strings.trim_right_space(so_far[:len(so_far) - 1]), "in") >= 0 && strings.has_prefix(strings.trim_left_space(body[end:]), ")")
			if values_at >= 0 || in_list {
				sub := sub_parser(p, tokenize(p.file, body[from:end - 1], position_of(block, offset), made = p.made))
				list := parse_expr(&sub)
				if !at(&sub, .EOF) do fail(&sub, peek(&sub), "expected the end of this `${...}`")
				p.height = max(p.height, sub.height)
				skip := false
				columns: []string
				switch {
				case batch != nil:
					report(p.file, position_of(block, offset), offset + 3, "a query can only have one list of rows")
					skip = true
				case values_at >= 0:
					ok: bool
					columns, ok = sql_column_list(so_far[:values_at])
					if !ok do columns, ok = sql_named_rows(so_far[:values_at], body[end:])
					if !ok {
						report(p.file, position_of(block, offset), body_offset + end - 1, "a list of rows needs the columns it's for, named before `values`", "Write `insert into items (sku, qty) values ${items}`, or `with r(sku, qty) as (values ${items})` to use it as a table.")
						skip = true
					}
				}
				if skip || list == nil {
					broken = true
					copy_from = end
					i = end
					continue
				}
				batch = new(Sql_Batch)
				batch.first, batch.width, batch.columns = param_count + 1, max(len(columns), 1), columns
				rows, values := sql_batch_values(list, batch)
				inject_at(&args, 1, Call_Arg{pos = rows.pos, value = rows})
				for value in values {
					param_count += 1
					append(&args, Call_Arg{pos = value.pos, value = value})
				}

				// Two identical rows, so the analyzer sees what it will be: many rows of parameters.
				row := strings.builder_make()
				strings.write_byte(&row, '(')
				for n in 0 ..< batch.width {
					if n > 0 do strings.write_string(&row, ", ")
					fmt.sbprintf(&row, "$%d", batch.first + n)
				}
				strings.write_byte(&row, ')')
				batch.values_at = values_at
				batch.sql_offset = strings.builder_len(text)
				if batch.values_at < 0 do strings.write_string(&text, "values ")
				fmt.sbprintf(&text, "%s, %s", strings.to_string(row), strings.to_string(row))
				batch.length = strings.builder_len(text) - batch.sql_offset
				append(&placeholders, Sql_Placeholder{batch.sql_offset, batch.length, batch.first, body_offset + i, body_offset + end})
				i = end
				copy_from = end
				continue
			}
			// The same variable twice is one parameter, so `${x} is null or a = ${x}` means what it says.
			is_path := true
			for ch in inner {
				if !(ch == '_' || ch == '.' || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9')) do is_path = false
			}
			number, seen := numbered[inner]
			if !seen || !is_path {
				param_count += 1
				number = param_count
				numbered[inner] = number
				sub := sub_parser(p, tokenize(p.file, body[from:end - 1], position_of(block, offset), made = p.made))
				value := parse_expr(&sub)
				if !at(&sub, .EOF) do fail(&sub, peek(&sub), "expected the end of this `${...}`")
				p.height = max(p.height, sub.height)
				append(&args, Call_Arg{pos = value.pos, value = value})
			}
			written := fmt.tprintf("$%d", number)
			append(&placeholders, Sql_Placeholder{strings.builder_len(text), len(written), number, body_offset + i, body_offset + end})
			strings.write_string(&text, written)
			i = end
			copy_from = end
			continue
		case c == '$' && i + 1 < len(body) && body[i + 1] >= '0' && body[i + 1] <= '9':
			offset := body_offset + i
			report(p.file, position_of(block, offset), offset + 2, "parameters are written `${value}` here, not `$1`", "Put the value itself in its place, as `${id}`.")
			i += 2
			continue
		case c == '$':
			if after := sql_skip_dollar_quote(body, i); after > i {
				// `$$...$$` is a string as `'...'` is.
				if at := strings.index(body[i + 1:after], "${"); at >= 0 {
					offset := body_offset + i + 1 + at
					report(p.file, position_of(block, offset), offset + 2, "`${...}` doesn't work inside a SQL string: that would be text, not a value", "Write it outside the quotes: `name like ${pattern}`, or `'%' || ${x}`.")
				}
				i = after
				continue
			}
		}
		i += 1
	}
	copy_upto(&text, body, &copy_from, len(body))

	q := new(Sql_Query)
	q.id = len(p.ast.sql.queries) + 1
	q.pos, q.end = block.pos, block.end
	q.text = strings.to_string(text)
	q.body_offset = body_offset
	q.placeholders = placeholders[:]
	q.target = target
	q.param_count = param_count
	q.batch = batch
	q.broken = broken
	append(&p.ast.sql.queries, q)
	callee := new_expr(block.pos, block.end, Ident{fmt.aprintf("$sql_%d", q.id)})
	q.call = new_expr(receiver.pos, block.end, Call{callee = callee, args = args[:]})
	return q.call
}

// `.stream(fetch: 500)` and `.timeout(d)` straight after a query say how it runs. They aren't methods on the query's result, since by then it
// has run and its rows have been read.
@(private = "file")
parse_sql_modifiers :: proc(p: ^Parser, call: ^Expr) -> ^Expr {
	q := p.ast.sql.queries[len(p.ast.sql.queries) - 1]
	fetch, timeout: ^Expr
	for at(p, .Dot) && kind_at(p, 2) == .LParen && (token_at(p, 1).text == "stream" || token_at(p, 1).text == "timeout") {
		next(p)
		name := next(p)
		args := parse_args(p)
		append(&q.words, [2]int{name.pos.offset, len(name.text)})
		if name.text == "stream" {
			if q.stream do report(p.file, name.pos, name.end, "this query already says `.stream`")
			q.stream = true
			for arg in args {
				if arg.name != "fetch" || fetch != nil {
					report(p.file, arg.pos, arg.value.end, "`.stream` only takes `fetch:`, which is how many rows come at a time", "Write `.stream()`, or `.stream(fetch: 500)`.")
					continue
				}
				append(&q.words, [2]int{arg.pos.offset, len(arg.name)})
				fetch = arg.value
			}
			if fetch == nil do fetch = new_expr(name.pos, name.end, Int_Lit{"1000"})
		} else {
			if q.timeout do report(p.file, name.pos, name.end, "this query already says `.timeout`")
			if len(args) != 1 || args[0].name != "" {
				report(p.file, name.pos, previous_end(p), "`.timeout` takes how long the query has, as `.timeout(Duration.seconds(2))`")
				if len(args) == 0 do continue
			}
			q.timeout = true
			millis := make([]Call_Arg, 1)
			millis[0] = Call_Arg{pos = args[0].pos, value = args[0].value}
			timeout = new_expr(args[0].pos, args[0].value.end, Call{callee = new_expr(name.pos, name.end, Ident{"$dbMillis"}), args = millis})
		}
	}
	if fetch == nil && timeout == nil do return call
	c := &call.v.(Call)
	extended := make([dynamic]Call_Arg)
	append(&extended, ..c.args)
	if fetch != nil do append(&extended, Call_Arg{pos = fetch.pos, value = fetch})
	if timeout != nil do append(&extended, Call_Arg{pos = timeout.pos, value = timeout})
	c.args = extended[:]
	call.end = previous_end(p)
	return call
}

// Each column's value as a function of the row, and the list the rows come from. `items.map(i => (i.sku, i.qty))` is read as what it
// maps and its tuple's values, so no list of tuples is made.
@(private = "file")
sql_batch_values :: proc(list: ^Expr, batch: ^Sql_Batch) -> (rows: ^Expr, values: []^Expr) {
	out := make([]^Expr, batch.width)
	if call, is_call := list.v.(Call); is_call && len(call.args) == 1 && call.args[0].name == "" && call_trailing(call) == nil && len(call.type_args) == 0 {
		callee, is_field := call.callee.v.(Field_Expr)
		lambda, is_lambda := call.args[0].value.v.(Lambda)
		if is_field && callee.name == "map" && !field_optional(callee) && is_lambda && len(lambda.params) == 1 && lambda.ret == nil && !lambda.bare {
			record, is_record := lambda.body.v.(Record_Lit)
			target, is_ident := Ident{}, false
			if is_record do target, is_ident = record.target.v.(Ident)
			if is_record && is_ident && target.name == tuple_name(batch.width) && len(record.fields) == batch.width {
				batch.same = make([]bool, batch.width)
				for field, i in record.fields {
					out[i] = new_expr(field.value.pos, field.value.end, Lambda{params = lambda.params, body = field.value})
					batch.same[i] = sql_same_each_row(field.value, lambda.params[0].name)
				}
				batch.rows, batch.map_at = callee.base, callee.name_pos.offset
				return callee.base, out
			}
		}
	}
	for i in 0 ..< batch.width {
		params := make([]Lambda_Param, 1)
		params[0] = Lambda_Param{name = "$row", pos = list.pos}
		base := new_expr(list.pos, list.end, Ident{"$row"})
		column := new(Sql_Row_Column)
		column^ = Sql_Row_Column{i, batch.columns}
		field := Field_Expr{base = base, name_pos = list.pos, name_end = list.end}
		field_extra_mut(&field).row = column
		read := new_expr(list.pos, list.end, field)
		out[i] = new_expr(list.pos, list.end, Lambda{params = params, body = read})
	}
	batch.rows = list
	return list, out
}

// Whether a column of `.map(row => (...))` is one value for every row, so it can be sent once. Only what can't differ from one evaluation to
// the next counts, as a name other than `row`, a literal, or a field of one: a call might, such as `Now.instant()`, and so might a string
// with `${...}` in it, through a `toString`.
@(private = "file")
sql_same_each_row :: proc(e: ^Expr, row: string) -> bool {
	#partial switch v in e.v {
	case Int_Lit, Float_Lit, Char_Lit, Bool_Lit, Dot_Name:
		return true
	case String_Lit:
		return len(v.parts) == 0
	case Ident:
		return v.name != row
	case Field_Expr:
		return !field_optional(v) && field_row(v) == nil && sql_same_each_row(v.base, row)
	case Unary:
		_, is_int := v.value.v.(Int_Lit)
		_, is_float := v.value.v.(Float_Lit)
		return is_int || is_float
	}
	return false
}

// Where `word` starts, if `text` ends with it as a whole word, in any case. -1 if not.
@(private = "file")
sql_word_before :: proc(text, word: string) -> int {
	if len(text) < len(word) || !strings.equal_fold(text[len(text) - len(word):], word) do return -1
	at := len(text) - len(word)
	if at > 0 {
		before := text[at - 1]
		if before == '_' || before == '"' || (before >= 'a' && before <= 'z') || (before >= 'A' && before <= 'Z') || (before >= '0' && before <= '9') do return -1
	}
	return at
}

// The columns of a list of rows that's a table of its own, in brackets with nothing else: `with r(sku, qty) as (values ${rows})`, or
// `(values ${rows}) as r(sku, qty)`. `before` ends where `values` starts, and `after` is what follows the list.
@(private = "file")
sql_named_rows :: proc(before, after: string) -> ([]string, bool) {
	is_name :: proc(c: u8) -> bool { return c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') }
	before := strings.trim_right_space(before)
	after := strings.trim_left_space(after)
	if !strings.has_suffix(before, "(") || !strings.has_prefix(after, ")") do return nil, false
	head := strings.trim_right_space(before[:len(before) - 1])
	if at := sql_word_before(head, "as"); at >= 0 do return sql_column_list(head[:at])
	rest := strings.trim_left_space(after[1:])
	if len(rest) > 2 && strings.equal_fold(rest[:2], "as") && !is_name(rest[2]) do rest = strings.trim_left_space(rest[2:])
	name := 0
	for name < len(rest) && is_name(rest[name]) do name += 1
	rest = strings.trim_left_space(rest[name:])
	close := strings.index_byte(rest, ')')
	if name == 0 || !strings.has_prefix(rest, "(") || close < 0 do return nil, false
	return sql_column_list(rest[:close + 1])
}

// The columns in brackets at the end of `insert into items (sku, qty)`, as SQL names them: lowercase unless quoted.
@(private = "file")
sql_column_list :: proc(text: string) -> ([]string, bool) {
	text := strings.trim_right_space(text)
	if !strings.has_suffix(text, ")") do return nil, false
	open := -1
	depth, quoted := 0, false
	#reverse for c, j in transmute([]u8)text {
		if c == '"' do quoted = !quoted
		if quoted do continue
		if c == ')' do depth += 1
		if c == '(' {
			depth -= 1
			if depth == 0 {
				open = j
				break
			}
		}
	}
	if open < 0 do return nil, false
	columns := make([dynamic]string)
	inside := text[open + 1:len(text) - 1]
	start := 0
	quoted = false
	for j := 0; j <= len(inside); j += 1 {
		if j < len(inside) && inside[j] == '"' do quoted = !quoted
		if j < len(inside) && (quoted || inside[j] != ',') do continue
		name := strings.trim_space(inside[start:j])
		start = j + 1
		if len(name) >= 2 && name[0] == '"' && name[len(name) - 1] == '"' {
			unquoted, _ := strings.replace_all(name[1:len(name) - 1], "\"\"", "\"")
			append(&columns, unquoted)
			continue
		}
		if name == "" do return nil, false
		for c, k in name {
			if !(c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (k > 0 && c >= '0' && c <= '9')) do return nil, false
		}
		append(&columns, strings.to_lower(name))
	}
	return columns[:], true
}

// Tries to read lambda parameters followed by `=>`. Otherwise leaves things as they were.
@(private = "file")
try_lambda :: proc(p: ^Parser) -> ^Expr {
	t := peek(p)
	if t.kind == .Ident && kind_at(p, 1) == .Arrow {
		next(p)
		next(p)
		return finish_lambda(p, t, slice.clone([]Lambda_Param{{name = t.text, pos = t.pos}}))
	}
	if t.kind != .LParen do return nil

	saved := p.i
	saved_fail := p.speculation_fail
	p.speculating += 1
	p.speculation_fail = false
	next(p)
	params := make([dynamic]Lambda_Param)
	for !at(p, .RParen) && !at(p, .EOF) && !p.speculation_fail {
		if !at(p, .Ident) {
			p.speculation_fail = true
			break
		}
		name := next(p)
		param := Lambda_Param {
			name = name.text,
			pos  = name.pos,
		}
		if accept(p, .Colon) do param.type = parse_type(p)
		// `(x + y)` isn't a parameter list. Don't allocate one just to
		// discard it at the failed closing-parenthesis check below.
		if !at(p, .RParen) && !at(p, .Comma) do break
		if len(params) == 0 do reserve(&params, 2)
		append(&params, param)
		if !accept_comma(p) do break
	}
	// `(x: int): int => x`, with its return type.
	ret: ^Type_Expr
	failed := p.speculation_fail || !at(p, .RParen)
	if !failed {
		next(p)
		if accept(p, .Colon) do ret = parse_type(p)
		failed = p.speculation_fail || !at(p, .Arrow)
	}
	p.speculating -= 1
	p.speculation_fail = saved_fail
	if failed {
		unmark_in_type(p, saved)
		p.i = saved
		return nil
	}
	next(p)
	lambda := finish_lambda(p, t, params[:])
	(&lambda.v.(Lambda)).ret = ret
	return lambda
}

// A match arm or lambda body: an expression, or an assignment, as in `Err(e) => message = e.text`.
@(private = "file")
parse_body_expr :: proc(p: ^Parser) -> ^Expr {
	value := parse_expr(p)
	t := peek(p)
	op, has_op := assign_op(t.kind)
	wrapping := at_wrapping_assign(p)
	if (!has_op && !wrapping) || t.newline_before do return value
	assign: Assign_Stmt
	if wrapping {
		assign = wrapping_assign(p, value)
	} else {
		next(p)
		assign = Assign_Stmt{value, op, parse_expr(p)}
	}
	right := assign.value
	stmts := make([]^Stmt, 1)
	stmts[0] = new_stmt(value.pos, right.end, assign)
	block := new(Block)
	block.pos, block.end, block.close, block.stmts = value.pos, right.end, right.pos, stmts
	return new_expr(value.pos, right.end, Block_Expr{block})
}

@(private = "file")
finish_lambda :: proc(p: ^Parser, t: Token, params: []Lambda_Param) -> ^Expr {
	outer_returns := p.ast.returns_value
	defer p.ast.returns_value = outer_returns
	body: ^Expr
	// `n => { a: n }`, which is a record without its type, not a block.
	if at(p, .LBrace) && kind_at(p, 2) == .Colon && (kind_at(p, 1) == .String || kind_at(p, 1) == .Raw_String || kind_at(p, 1) == .Ident) {
		body = untyped_braces(p)
	} else if at(p, .LBrace) {
		from := peek(p)
		block := parse_block(p)
		body = new_expr(from.pos, previous_end(p), Block_Expr{block})
	} else {
		body = parse_body_expr(p)
	}
	return new_expr(t.pos, previous_end(p), Lambda{params = params, body = body})
}

// The indentation a multi-line string removes: whatever comes before its closing quotes.
@(private = "file")
multiline_indent :: proc(p: ^Parser, t: Token, body: string, quotes: string) -> (indent: string, ok: bool) {
	if !strings.has_prefix(body, "\n") && !strings.has_prefix(body, "\r\n") {
		report(p.file, t.pos, t.pos.offset + 3, fmt.tprintf("the text of a multi-line string starts on the line after `%s`", quotes), "For a single line, use an ordinary string.")
		return "", false
	}
	last_break := strings.last_index_byte(body, '\n')
	indent = body[last_break + 1:]
	if len(strings.trim_left(indent, " \t")) > 0 {
		report(p.file, t.pos, t.pos.offset + 3, fmt.tprintf("the closing `%s` of a multi-line string goes on its own line", quotes), "Its indentation decides how much is removed from each line.")
		return "", false
	}
	return indent, true
}

@(private = "file")
literal_call :: proc(p: ^Parser, callee: ^Expr, types: []^Type_Expr, names: []Type_Arg_Name) -> ^Expr {
	t := next(p)
	args := make([]Call_Arg, 1)
	args[0] = Call_Arg{pos = t.pos, end = t.end, value = parse_string(p, t)}
	return new_expr(callee.pos, t.end, Call{callee = callee, args = args, literal_block = true, type_args = types, extra = call_extra(type_arg_names = names)})
}

// Spaces around a short block and the common margin of a long one frame the
// text. Its relative indentation belongs to the language inside.
literal_body :: proc(text: string) -> (body: string, start: int, indent: string) {
	inner := text[1:max(1, len(text) - 1)]
	left := strings.trim_left(inner, " \t\r")
	start = 1 + len(inner) - len(left)
	if !strings.has_prefix(left, "\n") do return strings.trim_right(left, " \t\r"), start, ""
	start += 1
	last := strings.last_index_byte(left, '\n')
	if last == 0 do return "", start, ""
	body = strings.trim_suffix(left[1:last], "\r")
	lines := body
	first := true
	for line in strings.split_lines_iterator(&lines) {
		rest := strings.trim_left(line, " \t")
		if rest == "" do continue
		prefix := line[:len(line) - len(rest)]
		if first {
			indent, first = prefix, false
		} else {
			n := 0
			for n < min(len(prefix), len(indent)) && prefix[n] == indent[n] do n += 1
			indent = indent[:n]
		}
	}
	return
}

// Splits a string token into its text and the expressions in `${...}`, decoding escapes as it goes. A raw string has nothing to decode.
@(private = "file")
parse_string :: proc(p: ^Parser, t: Token) -> ^Expr {
	raw := t.kind == .Raw_String
	block := t.kind == .Literal_Block
	quote := raw ? "`" : "\""
	quotes := raw ? "```" : "\"\"\""
	multiline := strings.has_prefix(t.text, quotes)
	quote_size := multiline ? 3 : 1
	body_end := len(t.text)
	closed := false
	if multiline {
		closed = len(t.text) >= 6 && strings.has_suffix(t.text, quotes)
	} else {
		closed = len(t.text) >= 2 && strings.has_suffix(t.text, quote)
	}
	if closed do body_end -= quote_size
	body := t.text[quote_size:body_end]

	indent := ""
	indent_ok := true
	first_break := 0
	if multiline && closed {
		indent, indent_ok = multiline_indent(p, t, body, quotes)
		// The line break after the opening quotes and the one before the closing quotes aren't part of the text.
		if indent_ok {
			first_break = strings.index_byte(body, '\n') + 1
			last_break := strings.last_index_byte(body, '\n')
			body = last_break >= first_break ? strings.trim_suffix(body[first_break:last_break], "\r") : ""
		}
	}
	body_offset := t.pos.offset + quote_size + first_break
	if block {
		start: int
		body, start, indent = literal_body(t.text)
		body_offset = t.pos.offset + start
		multiline = strings.contains(t.text, "\n")
	}

	segments := make([dynamic]string)
	parts := make([dynamic]^Expr)
	// Ordinary bytes stay in step with the file until the next change. A
	// hole starts a new piece whose byte zero follows its closing brace.
	edits: [dynamic]Literal_Edit
	if body_offset != t.pos.offset + 1 do append(&edits, Literal_Edit{0, 0, 0, t.pos.offset, body_offset})
	// A segment is a slice of the token from `start` for as long as it's the same as what's written, which most are: only an escape, a line break's `\r`
	// or a multi-line string's indentation make it differ, and from there it's built in `current`.
	current: strings.Builder
	start := 0
	building := false
	build :: proc(current: ^strings.Builder, building: ^bool, so_far: string) {
		if building^ do return
		strings.write_string(current, so_far)
		building^ = true
	}
	segment :: proc(segments: ^[dynamic]string, current: ^strings.Builder, building: ^bool, so_far: string) {
		if !building^ {
			append(segments, so_far)
			return
		}
		append(segments, strings.clone(strings.to_string(current^)))
		strings.builder_reset(current)
		building^ = false
	}
	at_line_start := multiline
	bad_escapes := 0
	i := 0
	for i < len(body) {
		if at_line_start {
			at_line_start = false
			if multiline && indent_ok {
				line_end := strings.index_byte(body[i:], '\n')
				line := body[i:] if line_end < 0 else body[i:i + line_end]
				switch {
				case strings.has_prefix(line, indent):
					if len(indent) > 0 {
						build(&current, &building, body[start:i])
						append(&edits, Literal_Edit{len(parts), strings.builder_len(current), 0, body_offset + i, body_offset + i + len(indent)})
					}
					i += len(indent)
				case len(strings.trim_space(line)) == 0:
					// A blank line can have less indentation than the rest.
					if len(line) > 0 do build(&current, &building, body[start:i])
					append(&edits, Literal_Edit{len(parts), strings.builder_len(current), 0, body_offset + i, body_offset + i + len(line)})
					i += len(line)
				case:
					at := body_offset + i
					report(p.file, position_of(t, at), at + max(len(line), 1), "this line of a multi-line string is indented less than its closing quotes", "Indent it at least as far, or move the closing quotes to the left.")
				}
				if i >= len(body) do break
			}
		}
		ch := body[i]
		// A file's `\r\n` line endings become `\n` in the text.
		if multiline && ch == '\r' && i + 1 < len(body) && body[i + 1] == '\n' {
			build(&current, &building, body[start:i])
			append(&edits, Literal_Edit{len(parts), strings.builder_len(current), 1, body_offset + i, body_offset + i + 2})
			strings.write_byte(&current, '\n')
			at_line_start = true
			i += 2
			continue
		}
		if raw {
			if building do strings.write_byte(&current, ch)
			if ch == '\n' do at_line_start = multiline
			i += 1
			continue
		}
		if !block && ch == '\\' && i + 1 < len(body) {
			build(&current, &building, body[start:i])
			if body[i + 1] == '$' {
				append(&edits, Literal_Edit{len(parts), strings.builder_len(current), 1, body_offset + i, body_offset + i + 2})
				strings.write_byte(&current, '$')
				i += 2
				continue
			}
			value, size, problem := decode_escape(body[i:])
			if problem != "" {
				// Locating each one takes time in proportion to the string, and a few of these say all there is to say.
				bad_escapes += 1
				at := body_offset + i
				if bad_escapes <= 8 do report(p.file, position_of(t, at), at + size, problem, "The escapes are `\\n`, `\\t`, `\\r`, `\\e`, `\\0`, `\\\\`, `\\\"`, `\\$`, `\\x41` and `\\u{1F600}`.")
			} else {
				before := strings.builder_len(current)
				strings.write_rune(&current, value)
				append(&edits, Literal_Edit{len(parts), before, strings.builder_len(current) - before, body_offset + i, body_offset + i + size})
			}
			i += size
			continue
		}
		if ch == '$' && i + 1 < len(body) && body[i + 1] == '{' {
			from := i + 2
			j, shut := skip_interpolation(body, i)
			inner := body[from:j - 1] if shut else body[from:j]
			base := position_of(t, body_offset + from)
			sub := sub_parser(p, tokenize(p.file, inner, base, made = p.made))
			if !shut {
				build(&current, &building, body[start:i])
				report(p.file, position_of(t, body_offset + i), body_offset + i + 2, "this `${` is never closed", "Add a `}` where its expression ends.")
			} else if len(strings.trim_space(inner)) == 0 {
				build(&current, &building, body[start:i])
				report(p.file, base, base.offset + 1, "`${}` needs an expression inside it")
			} else {
				segment(&segments, &current, &building, body[start:i])
				append(&parts, parse_expr(&sub))
				append(&edits, Literal_Edit{len(parts), 0, 0, body_offset + i, body_offset + j})
				if !at(&sub, .EOF) do fail(&sub, peek(&sub), "expected the end of this `${...}`")
				p.height = max(p.height, sub.height)
			}
			i = j
			if !building do start = i
			continue
		}
		if building do strings.write_byte(&current, ch)
		if ch == '\n' do at_line_start = multiline
		i += 1
	}
	segment(&segments, &current, &building, body[start:i])
	return new_expr(t.pos, t.end, String_Lit{segments = segments[:], parts = parts[:], edits = edits[:]})
}

// What the escape at the start of `text` means, and its length. A `string` is always valid UTF-8, so `\\x` stops where a byte stops being a character by itself.
@(private = "file")
decode_escape :: proc(text: string) -> (value: rune, size: int, problem: string) {
	switch text[1] {
	case 'n': return '\n', 2, ""
	case 't': return '\t', 2, ""
	case 'r': return '\r', 2, ""
	case 'e': return 0x1B, 2, ""
	case '0': return 0, 2, ""
	case '\\': return '\\', 2, ""
	case '"': return '"', 2, ""
	case 'x':
		digits := text[2:min(4, len(text))]
		if len(digits) < 2 || !is_hex(digits) do return 0, 2 + len(digits), "`\\x` takes two hex digits, as in `\\x1B`"
		code, _ := strconv.parse_int(digits, 16)
		if code > 0x7F do return 0, 4, fmt.tprintf("`\\x%s` is past what a byte can mean by itself in UTF-8, so it isn't a character", digits)
		return rune(code), 4, ""
	case 'u':
		if len(text) < 3 || text[2] != '{' do return 0, 2, "`\\u` takes a character's number in braces, as in `\\u{1F600}`"
		close := strings.index_byte(text, '}')
		if close < 0 do return 0, 3, "this `\\u{` is never closed"
		digits := text[3:close]
		if !is_hex(digits) do return 0, close + 1, "`\\u{...}` takes a character's number in hex, as in `\\u{1F600}`"
		code, _ := strconv.parse_i64(digits, 16) // not `parse_int`, which cuts `100000041` down to `41` where an `int` is 32 bits
		if code > 0x10FFFF || (code >= 0xD800 && code <= 0xDFFF) do return 0, close + 1, fmt.tprintf("`\\u{{%s}}` isn't a character", digits)
		return rune(code), close + 1, ""
	}
	return 0, 2, fmt.tprintf("`\\%c` isn't an escape Sloppy knows", rune(text[1]))
}

@(private = "file")
is_hex :: proc(text: string) -> bool {
	for c in transmute([]u8)text {
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) do return false
	}
	return len(text) > 0
}

// The one character between the quotes of a token the lexer has seen closed.
@(private = "file")
parse_char :: proc(p: ^Parser, t: Token) -> rune {
	body := t.text[1:len(t.text) - 1]
	help := "A character is one letter, digit or symbol, and text goes in double quotes."
	if body == "" {
		report(p.file, t.pos, t.end, "this character is empty", help)
		return 0
	}
	value: rune
	size := 2
	if body[0] == '\\' {
		if len(body) < 2 {
			report(p.file, t.pos, t.end, "this character is never closed", help)
			return 0
		}
		if body[1] == '\'' {
			value = '\''
		} else {
			problem: string
			value, size, problem = decode_escape(body)
			if problem != "" {
				report(p.file, t.pos, t.end, problem, "The escapes are `\\n`, `\\t`, `\\r`, `\\e`, `\\0`, `\\\\`, `\\'`, `\\\"`, `\\x41` and `\\u{1F600}`.")
				return 0
			}
		}
	} else {
		value, size = utf8.decode_rune_in_string(body)
	}
	if size < len(body) {
		report(p.file, t.pos, t.end, "this is more than one character", help)
		return 0
	}
	return value
}

@(private = "file")
parse_primary :: proc(p: ^Parser) -> ^Expr {
	t := peek(p)
	#partial switch t.kind {
	case .Int:
		next(p)
		if t.text == "0" && at(p, .Ident) && token_at(p).pos.offset == t.end do return other_base(p, t)
		return new_expr(t.pos, t.end, Int_Lit{t.text})
	case .Float:
		next(p)
		return new_expr(t.pos, t.end, Float_Lit{text = t.text})
	case .Char:
		next(p)
		return new_expr(t.pos, t.end, Char_Lit{parse_char(p, t)})
	case .String, .Raw_String:
		next(p)
		return parse_string(p, t)
	case .True, .False:
		next(p)
		return new_expr(t.pos, t.end, Bool_Lit{t.kind == .True})
	case .Ident:
		if habit := word_before_value(p); habit != nil do return habit
		if !p.in_guard {
			if lambda := try_lambda(p); lambda != nil do return lambda
		}
		next(p)
		return new_expr(t.pos, t.end, Ident{t.text})
	case .Fn:
		if kind_at(p, 1) == .LParen do return fn_as_closure(p)
		if kind_at(p, 1) == .Ident {
			nested_fn(p)
			return new_expr(t.pos, previous_end(p), Ident{"<error>"})
		}
	case .Pipe:
		return pipes_as_closure(p)
	case .LParen:
		if lambda := try_lambda(p); lambda != nil do return lambda
		next(p)
		if at(p, .RParen) {
			fail(p, t, "`()` isn't a value", "Write `Ok()` for a `Result` with nothing in it, or a bare `return` in a function that returns nothing.")
			next(p)
			return new_expr(t.pos, previous_end(p), Ident{"<error>"})
		}
		// `(inline for f in fieldsOf<T>() { value })`: a value for each field.
		if at_inline_for(p) {
			fields := make([]Record_Field, 1)
			fields[0] = parse_each(p, true)
			expect(p, .RParen)
			return new_expr(t.pos, previous_end(p), Record_Lit{fields = fields})
		}
		saved, saved_arm := p.no_record, p.arm_body
		p.no_record, p.arm_body = false, false
		inner := parse_bracketed(p)
		items: [dynamic]^Expr
		if at(p, .Comma) do append(&items, inner)
		for accept(p, .Comma) && !at(p, .RParen) && !at(p, .EOF) do append(&items, parse_bracketed(p))
		p.no_record, p.arm_body = saved, saved_arm
		expect(p, .RParen)
		if len(items) == 0 do return inner
		return tuple_literal(p, t, items[:])
	case .LBracket:
		next(p)
		saved, saved_arm := p.no_record, p.arm_body
		p.no_record, p.arm_body = false, false
		items := make([dynamic]^Expr)
		for !at(p, .RBracket) && !at(p, .EOF) {
			mark_item(p)
			before := p.i
			append(&items, parse_bracketed(p))
			minus_on_its_line(p, before)
			if p.i == before || (!accept_comma(p) && !token_at(p).newline_before) do break
			// `let xs = [1, 2` with `let y = 3` on the next line: a word that starts a statement can't be an item.
			if token_at(p).newline_before && starts_statement_word(peek(p)) {
				fixed(fail(p, t, "this `[` is never closed", "Add a `]` at the end of its line."), previous_end(p), previous_end(p), "]")
				p.no_record, p.arm_body = saved, saved_arm
				return new_expr(t.pos, previous_end(p), List_Lit{items[:]})
			}
		}
		p.no_record, p.arm_body = saved, saved_arm
		expect(p, .RBracket)
		return new_expr(t.pos, previous_end(p), List_Lit{items[:]})
	case .Dot:
		next(p)
		if at(p, .LBrace) {
			// In a condition, the `{` would start the block, which it can't be right after a `.`.
			if p.no_record {
				in_condition(p, peek(p), "a record's literal", ".")
				fields := parse_record_fields(p)
				lit := Record_Lit{target = new_expr(t.pos, t.end, Dot_Name{name = ""}), fields = fields, rest = p.saw_rest}
				if p.saw_rest do record_set_rest_pos(&lit, p.rest_at.pos)
				return new_expr(t.pos, previous_end(p), lit)
			}
			return new_expr(t.pos, t.end, Dot_Name{name = ""}) // parse_postfix reads the fields
		}
		// `.5`
		if at(p, .Int) && token_at(p).pos.offset == t.end {
			digits := next(p)
			fixed(fail(p, Token{pos = t.pos, end = digits.end}, "a number starts with a digit", fmt.tprintf("Write `0.%s`.", digits.text)), t.pos.offset, t.pos.offset, "0")
			return new_expr(t.pos, digits.end, Float_Lit{text = fmt.aprintf("0.%s",digits.text)})
		}
		name := expect_name(p, "a variant's name")
		return new_expr(t.pos, name.end, Dot_Name{name = name.text})
	case .At:
		return parse_path(p)
	case .If:
		return parse_if(p)
	case .Match:
		return parse_match(p)
	case .LBrace:
		if kind_at(p, 2) == .Colon && (kind_at(p, 1) == .String || kind_at(p, 1) == .Raw_String || kind_at(p, 1) == .Ident) do return untyped_braces(p)
		block := parse_block(p)
		return new_expr(t.pos, previous_end(p), Block_Expr{block})
	}
	// `let total = a` and `+ b` on the next line, which is two statements outside brackets. What it was to add is read past.
	if _, precedence, is_operator := binary_info(t.kind); is_operator && t.newline_before && !p.in_brackets {
		fail(p, t, fmt.tprintf("expected an expression, but found %s", describe(t)), fmt.tprintf("A line break ends an expression here. Put the `%s` at the end of the line before, or put the whole expression in `( )`.", t.text))
		next(p)
		parse_binary(p, precedence + 1)
		return new_expr(t.pos, previous_end(p), Ident{"<error>"})
	}
	// `let r = while ...`: the loop is read whole, so its `{ }` isn't taken for the end of what it's in.
	if t.kind == .While || t.kind == .For {
		fail(p, t, "a loop has no value, so it can't be used as one", "Put the loop on a line of its own, after a `var` that it changes.")
		parse_stmt(p)
		return new_expr(t.pos, previous_end(p), Ident{"<error>"})
	}
	fail(p, t, fmt.tprintf("expected an expression, but found %s", describe(t)))
	if t.kind != .RBrace && t.kind != .RParen && t.kind != .EOF do next(p)
	return new_expr(t.pos, t.end, Ident{"<error>"})
}

// `0XFF`, `0b101` or `0o17`, which the lexer reads as `0` and a name: Sloppy writes hex as `0x`, and has no other bases.
@(private = "file")
other_base :: proc(p: ^Parser, zero: Token) -> ^Expr {
	word := token_at(p).text
	base := 0
	switch word[0] {
	case 'X': base = 16
	case 'b', 'B': base = 2
	case 'o', 'O': base = 8
	}
	value: u64
	for c in word[1:] {
		digit := 99
		switch c {
		case '0' ..= '9': digit = int(c - '0')
		case 'a' ..= 'f': digit = int(c - 'a') + 10
		case 'A' ..= 'F': digit = int(c - 'A') + 10
		case '_': continue
		}
		if digit >= base do base = 0
		if base != 0 do value = value * u64(base) + u64(digit)
	}
	if base == 0 || len(word) < 2 do return new_expr(zero.pos, zero.end, Int_Lit{zero.text}) // `0` and a name after it, which the statement reports
	name := next(p)
	written := base == 16 ? fmt.tprintf("0x%s", word[1:]) : fmt.tprintf("0x%X", value)
	message := base == 16 ? "hex is written with a lowercase `0x`" : fmt.tprintf("Sloppy has no `0%c` numbers", word[0])
	help := base == 16 ? fmt.tprintf("Write `%s`.", written) : fmt.tprintf("Write `%s`, or `%d`.", written, value)
	fixed(fail(p, Token{pos = zero.pos, end = name.end}, message, help), zero.pos.offset, name.end, written)
	return new_expr(zero.pos, name.end, Int_Lit{fmt.aprintf("%d", value)})
}

// `@Order.lines[i].quantity`, `@Page<Job>.total`, or `@.total` where what it goes to says where it starts. A step is `.name` or `[index]`.
// The path ends before a `.name(`, which is a method called on it, as in `@.city.under(@.shipping)`: a step is never called. After `@.`,
// the first name is always a step. Whether the first name after `@` is a package, as in `@places.Address.city`, is the checker's to say, unless
// type arguments follow the second name, as in `@places.Page<Job>.total`.
@(private = "file")
parse_path :: proc(p: ^Parser) -> ^Expr {
	sign := next(p)
	help :: "A path names a place in a type, as `@Order.lines[0].quantity`, or `@.lines[0].quantity` where what it goes to says the type."
	after := peek(p)
	#partial switch after.kind {
	case .RParen, .RBracket, .RBrace, .Comma, .EOF:
		fail(p, sign, "`@` starts a path, and there's nothing after it", help)
		return new_expr(sign.pos, sign.end, Ident{"<error>"})
	}
	// Each check of what touches what asks the token, which knows it wherever it's been moved: text the compiler writes has every token where its
	// declaration is, and `@Own.home` written there is as one word as it is in a program.
	if !after.joined {
		if after.newline_before || (after.kind != .Ident && after.kind != .Dot) {
			fail(p, sign, "`@` starts a path, and there's nothing after it", help)
			return new_expr(sign.pos, sign.end, Ident{"<error>"})
		}
		fixed(fail(p, sign, "a path has nothing between its `@` and what follows", fmt.tprintf("Write `@%s`.", after.text)), sign.end, after.pos.offset, "")
	}
	path := Path_Expr{at = sign.pos}
	#partial switch after.kind {
	case .Dot:
	case .Ident:
		first := next(p)
		parts := make([dynamic]string)
		append(&parts, first.text)
		// `places.Page<Job>`: a package's generic type, with what it's given.
		if at(p, .Dot) && kind_at(p, 1) == .Ident && kind_at(p, 2) == .Lt && token_at(p, 2).joined {
			next(p)
			append(&parts, next(p).text)
		}
		args := make([dynamic]^Type_Expr)
		if at(p, .Lt) && token_at(p).joined {
			mark_in_type(p)
			next(p)
			for !at(p, .Gt) && !at(p, .EOF) {
				append(&args, parse_type(p))
				if !accept_comma(p) do break
			}
			mark_in_type(p)
			expect(p, .Gt)
		}
		root := new_type_expr()
		root.pos, root.end, root.v = first.pos, previous_end(p), Type_Name{parts[:], args[:]}
		path.root = root
	case .LParen:
		fail(p, after, "`@(` isn't anything in Sloppy yet", help)
		skip_parens(p)
		return new_expr(sign.pos, previous_end(p), Ident{"<error>"})
	case:
		fail(p, after, fmt.tprintf("expected a type or a `.` after `@`, but found %s", describe(after)), help)
		next(p)
		return new_expr(sign.pos, previous_end(p), Ident{"<error>"})
	}
	steps := make([dynamic]Path_Step)
	for {
		t := peek(p)
		if t.kind == .Dot || t.kind == .Question_Dot {
			if t.newline_before && p.arm_body && t.kind == .Dot && starts_arm(p) do break
			if t.newline_before && t.kind == .Dot && starts_own_value(p) do break
			name := peek(p, 1)
			if name.kind != .Ident && !keyword_at(p, 1) do break
			if keyword_at(p, 1) && name.newline_before do break
			// `.lines(2)`, a step into a list written as a call: an older way to write `.lines[2]`.
			if called := peek(p, 2); called.kind == .LParen && called.pos.offset == name.end && kind_at(p, 3) == .Int && kind_at(p, 4) == .RParen && name.text != "under" {
				next(p)
				next(p)
				open := next(p)
				number := next(p)
				close := next(p)
				fixed(fail(p, Token{pos = open.pos, end = close.end}, "a step into a list is written with `[ ]`", fmt.tprintf("Write `.%s[%s]`.", name.text, number.text)), open.pos.offset, close.end, fmt.tprintf("[%s]", number.text))
				append(&steps, Path_Step{name = name.text, pos = name.pos, end = name.end, variant = -1})
				append(&steps, Path_Step{pos = open.pos, end = close.end, index = new_expr(number.pos, number.end, Int_Lit{number.text}), variant = -1})
				continue
			}
			// `.under(...)`: the path's own method. Only after something that starts the path, as `@.items(2)` is a step written wrong.
			if called := peek(p, 2); called.kind == .LParen && !called.newline_before && (path.root != nil || len(steps) > 0) do break
			if t.kind == .Question_Dot {
				fixed(fail(p, t, "a path goes into what's optional as if it were there, so it has no `?.`", "Write `.`."), t.pos.offset, t.end, ".")
			}
			next(p)
			next(p)
			append(&steps, Path_Step{name = name.text, pos = name.pos, end = name.end, variant = -1})
			continue
		}
		if t.kind == .LBracket && !t.newline_before {
			next(p)
			saved, saved_arm := p.no_record, p.arm_body
			p.no_record, p.arm_body = false, false
			index := parse_bracketed(p)
			p.no_record, p.arm_body = saved, saved_arm
			expect(p, .RBracket)
			append(&steps, Path_Step{pos = t.pos, end = previous_end(p), index = index, variant = -1})
			continue
		}
		break
	}
	if path.root == nil && len(steps) == 0 {
		next(p)
		fail(p, peek(p), fmt.tprintf("expected a field's name after `@.`, but found %s", describe(peek(p))), help)
		return new_expr(sign.pos, previous_end(p), Ident{"<error>"})
	}
	path.steps = steps[:]
	return new_expr(sign.pos, previous_end(p), path)
}

// `@Override` or `@JsonProperty("id")` before a declaration or a field, out of habit. It's read past, so what it was on is still read.
@(private = "file")
skip_annotation :: proc(p: ^Parser) {
	sign := next(p)
	for at(p, .Ident) || at(p, .Dot) {
		next(p)
		if token_at(p).newline_before do break
	}
	if at(p, .LParen) && !token_at(p).newline_before do skip_parens(p)
	end := previous_end(p)
	to := end
	text := p.file.text
	for to < len(text) && (text[to] == ' ' || text[to] == '\t') do to += 1
	if to < len(text) && text[to] == '\n' do to += 1
	d := report(p.file, sign.pos, end, "Sloppy has no annotations", "Delete this. A type says what it is with `:`, as in `type Order: Marshal = { ... }`, and `@` starts a path, as `@Order.lines[0]`.")
	fixed(d, sign.pos.offset, to, "")
}

@(private = "file")
skip_parens :: proc(p: ^Parser) {
	depth := 0
	for !at(p, .EOF) {
		t := next(p)
		if t.kind == .LParen do depth += 1
		if t.kind == .RParen {
			depth -= 1
			if depth == 0 do return
		}
	}
}

// A tuple is an ordinary record underneath, one per size, with positions as field names. See `declare_tuples`.
MAX_TUPLE :: 8

tuple_name :: proc(size: int) -> string {
	return fmt.aprintf("$Tuple%d", size)
}

@(private = "file")
tuple_fits :: proc(p: ^Parser, at: Token, size: int) -> bool {
	switch {
	case size > MAX_TUPLE:
		fail(p, at, fmt.tprintf("a tuple can hold at most %d values, and this has %d", MAX_TUPLE, size), "Use a record, so that each one has a name.")
	case size < 2:
		fail(p, at, "a tuple needs at least two values")
	case:
		return true
	}
	return false
}

@(private = "file")
tuple_literal :: proc(p: ^Parser, open: Token, items: []^Expr) -> ^Expr {
	if !tuple_fits(p, open, len(items)) do return new_expr(open.pos, previous_end(p), Ident{"<error>"})
	fields := make([]Record_Field, len(items))
	for item, i in items do fields[i] = Record_Field{fmt.aprintf("%d", i), item.pos, item.end, item, false, nil, false}
	target := new_expr(open.pos, open.end, Ident{tuple_name(len(items))})
	return new_expr(open.pos, previous_end(p), Record_Lit{target = target, fields = fields})
}

// `let .Value { text } = x`, after an `if` or `while`, where the block's `{` comes after the value.
@(private = "file")
parse_let_clause :: proc(p: ^Parser, keyword: string) -> If_Clause {
	if at(p, .Assign) do fail(p, peek(p), "expected a name or a pattern, but found `=`")
	saved := p.no_record
	p.no_record = false
	pattern := at(p, .Assign) ? new_pattern(token_at(p).pos, token_at(p).end, Pat_Wild{}) : parse_pattern(p)
	p.no_record = saved
	if !accept(p, .Assign) {
		fail(p, peek(p), fmt.tprintf("expected `=`, but found %s", describe(peek(p))), fmt.tprintf("`%s let` needs a value, as in `%s let x = value`.", keyword, keyword))
		for !at(p, .LBrace) && !at(p, .EOF) && !token_at(p).newline_before do next(p)
		return If_Clause{pattern, new_expr(token_at(p).pos, token_at(p).end, Ident{"<error>"})}
	}
	return If_Clause{pattern, parse_condition(p)}
}

@(private = "file")
parse_if :: proc(p: ^Parser) -> ^Expr {
	t := next(p)
	e := If_Expr{}
	clauses := make([dynamic]If_Clause, 0, 1)
	for {
		if accept(p, .Let) {
			append(&clauses, parse_let_clause(p, "if"))
		} else {
			append(&clauses, If_Clause{nil, parse_condition(p)})
		}
		if !accept_comma(p) do break
	}
	first := clauses[0]
	bind: Pat_Bind
	is_bind := false
	if first.pattern != nil do bind, is_bind = first.pattern.v.(Pat_Bind)
	switch {
	case len(clauses) > 1:
		if_set_clauses(&e, clauses[:])
	case first.pattern == nil:
		e.cond = first.value
	case is_bind:
		e.let_name, e.cond = bind.name, first.value
		first_pos := first.pattern.pos
		if_set_let_pos(&e, first_pos)
	case:
		if_set_clauses(&e, clauses[:])
	}
	p.tokens[p.i].header_brace = true
	e.then = parse_block(p)
	if at(p, .Else) {
		next(p)
		if at(p, .If) {
			add_link(p)
			e.otherwise = parse_if(p)
		} else {
			from := peek(p)
			block := parse_block(p)
			e.otherwise = new_expr(from.pos, previous_end(p), Block_Expr{block})
		}
	}
	return new_expr(t.pos, previous_end(p), e)
}

// `.Closed => return`: the block around it is left out, and everything after this treats it as that block.
@(private = "file")
parse_arm_jump :: proc(p: ^Parser) -> ^Expr {
	t := peek(p)
	p.arm_jump = true
	stmt := parse_stmt(p)
	p.arm_jump = false
	block := new(Block)
	block.pos, block.end, block.close = t.pos, stmt.end, token_at(p).pos
	block.stmts = slice.clone([]^Stmt{stmt})
	return new_expr(t.pos, stmt.end, Block_Expr{block})
}

@(private = "file")
parse_match :: proc(p: ^Parser) -> ^Expr {
	t := next(p)
	if at(p, .Type) do return parse_match_type(p, t)
	subject := parse_condition(p)
	p.tokens[p.i].header_brace = true
	expect(p, .LBrace)
	saved, saved_arm, saved_brackets := p.no_record, p.arm_body, p.in_brackets
	p.no_record, p.in_brackets = false, false
	defer p.no_record, p.arm_body, p.in_brackets = saved, saved_arm, saved_brackets

	arms := make([dynamic]Match_Arm)
	for !at(p, .RBrace) && !at(p, .EOF) {
		mark_item(p)
		arm := Match_Arm{}
		// `case 1:` and `default:`, from a `switch`. The `:` after them is read as the `=>` it would be.
		habit := switch_habit(p)
		arm.pattern = habit != nil ? habit : parse_pattern(p)
		// `Db.sql { unique users (email) } => ...`: a pattern is a shape, and a constraint's name is a value, which a guard compares.
		if at(p, .Sql_Block) {
			block := next(p)
			written := source_of(p, arm.pattern.pos, block.end)
			fail(p, Token{pos = arm.pattern.pos, end = block.end}, "a constraint's name isn't a pattern, as a pattern is a shape and this is a value", fmt.tprintf("Compare it in a guard: `s if s == %s => ...`.", written))
			arm.pattern.end = block.end
			arm.pattern.v = Pat_Wild{failed = true}
		}
		if accept(p, .If) {
			p.arm_body = false
			p.in_guard = true
			arm.guard = parse_expr(p)
			p.in_guard = false
		}
		if at_thin_arrow(p) {
			fixed(fail(p, peek(p), "a `match` arm's arrow is `=>`", "Write `=>` in place of `->`."), token_at(p).pos.offset, token_at(p).end + 1, "=>")
			next(p)
			next(p)
		} else if habit != nil && at(p, .Colon) {
			next(p)
		} else {
			expect(p, .Arrow)
		}
		p.arm_body = true
		arm.body = at(p, .Return) || at(p, .Break) || at(p, .Continue) ? parse_arm_jump(p) : parse_body_expr(p)
		p.arm_body = false
		append(&arms, arm)
		arm_separator(p)
	}
	expect(p, .RBrace)
	return new_expr(t.pos, previous_end(p), Match_Expr{subject, arms[:]})
}

// After an arm: a `,`, a line break or the `}`, or nothing after a block, whose `}` ends it plainly. Two arms on one line with nothing
// between them read as one value running into the next.
@(private = "file")
arm_separator :: proc(p: ^Parser) {
	if accept(p, .Comma) || at(p, .RBrace) || at(p, .EOF) || token_at(p).newline_before || kind_at(p, -1) == .RBrace do return
	fixed(fail(p, peek(p), "two arms on one line need a `,` between them", "Write `,` before this arm, or start it on a line of its own."), previous_end(p), previous_end(p), ",")
}

// `case 1:` or `default:` where a `match` arm goes: reports it, and gives the pattern it stands for, or nil if this isn't one.
@(private = "file")
switch_habit :: proc(p: ^Parser) -> ^Pattern {
	t := peek(p)
	if t.kind != .Ident do return nil
	if t.text == "default" && kind_at(p, 1) == .Colon {
		next(p)
		fixed(fail(p, t, "a `match` has no `default`", "Write `_ => ...` for the rest."), t.pos.offset, token_at(p).end, "_ =>")
		return new_pattern(t.pos, t.end, Pat_Wild{})
	}
	#partial switch kind_at(p, 1) {
	case .Arrow, .Pipe, .If, .Colon:
		return nil // `case => ...`, a pattern that binds `case`, or `case: T =>`
	}
	if t.text != "case" do return nil
	next(p)
	pattern := parse_pattern(p)
	d := fail(p, t, "a `match` has no `case`", "Write the pattern and then `=>`, as in `1 => \"one\"`, an arm a line.")
	if at(p, .Colon) do fixed(d, t.pos.offset, token_at(p).end, fmt.tprintf("%s =>", source_of(p, pattern.pos, pattern.end)))
	return pattern
}

// `match type T { ... }`, which makes the function it's in a template. The checker reports what it refuses, so each is reported the same way.
@(private = "file")
parse_match_type :: proc(p: ^Parser, t: Token) -> ^Expr {
	next(p)
	p.ast.reads_types = true
	p.ast.asks_kind = true
	subject := parse_type(p)
	p.tokens[p.i].header_brace = true
	expect(p, .LBrace)
	saved, saved_arm, saved_brackets := p.no_record, p.arm_body, p.in_brackets
	p.no_record, p.in_brackets = false, false
	defer p.no_record, p.arm_body, p.in_brackets = saved, saved_arm, saved_brackets

	arms := make([dynamic]Type_Arm)
	for !at(p, .RBrace) && !at(p, .EOF) {
		before := p.i
		defer if p.i == before do next(p) // always make progress, whatever went wrong
		mark_item(p)
		arm := Type_Arm{pos = token_at(p).pos}
		word := peek(p)
		ends_arm :: proc(p: ^Parser, ahead: int) -> bool {return kind_at(p, ahead) == .Arrow || kind_at(p, ahead) == .If}
		switch {
		case word.kind == .Ident && word.text == "_" && ends_arm(p, 1):
			next(p)
			arm.kind = .Rest
		case word.kind == .Ident && (word.text == "record" || word.text == "union" || word.text == "tuple") && ends_arm(p, 1):
			next(p)
			arm.kind = .Record if word.text == "record" else .Union if word.text == "union" else .Tuple
		case word.kind == .Interface && ends_arm(p, 1):
			next(p)
			arm.kind = .Interface
		case word.kind == .Ident && word.text == "has" && (ends_arm(p, 1) || kind_at(p, 1) == .Ident):
			next(p)
			arm.kind = .Has
			if at(p, .Ident) {
				name := next(p)
				arm.name, arm.name_pos = name.text, name.pos
			}
		case:
			if word.kind == .Ident && kind_at(p, 1) == .Colon {
				arm.binder, arm.binder_pos = word.text, word.pos
				next(p)
				next(p)
			}
			arm.type = parse_type(p)
		}
		arm.end = previous_end(p)
		if accept(p, .If) {
			p.in_guard = true
			arm.guard = parse_expr(p)
			p.in_guard = false
		}
		expect(p, .Arrow)
		p.arm_body = true
		arm.body = at(p, .Return) || at(p, .Break) || at(p, .Continue) ? parse_arm_jump(p) : parse_body_expr(p)
		p.arm_body = false
		append(&arms, arm)
		arm_separator(p)
	}
	expect(p, .RBrace)
	return new_expr(t.pos, previous_end(p), Match_Type{subject, arms[:]})
}

@(private = "file")
new_pattern :: proc(pos: Pos, end: int, v: Pattern_Variant) -> ^Pattern {
	pat := new(Pattern)
	pat.pos, pat.end, pat.v = pos, end, v
	return pat
}

parse_pattern :: proc(p: ^Parser) -> ^Pattern {
	first := parse_pattern_atom(p)
	if !at(p, .Pipe) do return first
	options := make([dynamic]^Pattern)
	append(&options, first)
	for accept(p, .Pipe) do append(&options, parse_pattern_atom(p))
	return new_pattern(first.pos, previous_end(p), Pat_Alt{options[:]})
}

@(private = "file")
parse_pattern_atom :: proc(p: ^Parser) -> ^Pattern {
	enter_nesting(p)
	defer p.depth -= 1
	t := peek(p)
	#partial switch t.kind {
	case .Char, .Int, .Minus:
		value := parse_unary(p)
		if !at(p, .DotDot) && !at(p, .DotDot_Eq) do return new_pattern(t.pos, value.end, Pat_Lit{value})
		dots := next(p)
		to := parse_unary(p)
		// A pattern can't stop before its end yet, so it says it includes it.
		if dots.kind == .DotDot {
			from_text, to_text := source_of(p, value.pos, value.end), source_of(p, to.pos, to.end)
			fail(p, dots, "a range in a pattern is written with `..=`, which includes its end", fmt.tprintf("Write `%s..=%s` to include `%s`, or end it one sooner. A pattern can't stop before its end yet.", from_text, to_text, to_text))
		}
		return new_pattern(t.pos, to.end, Pat_Range{value, to})
	case .Float, .String, .Raw_String, .True, .False:
		value := parse_unary(p)
		return new_pattern(t.pos, value.end, Pat_Lit{value})
	case .Dot:
		next(p)
		name := expect_name(p, "a variant's name")
		parts := make([]string, 1)
		parts[0] = name.text
		return finish_ctor_pattern(p, t, parts, true)
	case .LParen:
		next(p)
		items := make([dynamic]^Pattern)
		for !at(p, .RParen) && !at(p, .EOF) {
			append(&items, parse_pattern(p))
			if !accept_comma(p) do break
		}
		expect(p, .RParen)
		if len(items) == 1 do return items[0]
		if !tuple_fits(p, t, len(items)) do return new_pattern(t.pos, previous_end(p), Pat_Wild{failed = true})
		fields := make([]Pat_Field, len(items))
		for item, i in items do fields[i] = Pat_Field{fmt.aprintf("%d", i), item.pos, item.end, item}
		parts := make([]string, 1)
		parts[0] = tuple_name(len(items))
		return new_pattern(t.pos, previous_end(p), Pat_Ctor{parts = parts, has_fields = true, fields = fields})
	case .Ident:
		next(p)
		// `_: int` tests the type and doesn't bind the value.
		if t.text == "_" && !at(p, .Colon) do return new_pattern(t.pos, t.end, Pat_Wild{})
		// A lowercase name binds, unless a dot makes it a package's: `time.Weekday.Monday`.
		if !starts_uppercase(t.text) && !(at(p, .Dot) && kind_at(p, 1) == .Ident && !token_at(p).newline_before) {
			if accept(p, .Colon) {
				type := parse_type(p)
				return new_pattern(t.pos, previous_end(p), Pat_Typed{name = t.text, type = type})
			}
			return new_pattern(t.pos, t.end, Pat_Bind{t.text})
		}
		parts := make([dynamic]string)
		append(&parts, t.text)
		for at(p, .Dot) && kind_at(p, 1) == .Ident {
			next(p)
			append(&parts, next(p).text)
		}
		return finish_ctor_pattern(p, t, parts[:], false)
	}
	fail(p, t, fmt.tprintf("expected a pattern, but found %s", describe(t)))
	if t.kind != .RBrace && t.kind != .Arrow && t.kind != .EOF do next(p)
	return new_pattern(t.pos, t.end, Pat_Wild{failed = true})
}

@(private = "file")
finish_ctor_pattern :: proc(p: ^Parser, t: Token, parts: []string, dotted: bool) -> ^Pattern {
	ctor := Pat_Ctor {
		parts  = parts,
		dotted = dotted,
	}
	if at(p, .LParen) && !token_at(p).newline_before {
		next(p)
		ctor.has_args = true
		args := make([dynamic]^Pattern)
		for !at(p, .RParen) && !at(p, .EOF) {
			append(&args, parse_pattern(p))
			if !accept_comma(p) do break
		}
		expect(p, .RParen)
		ctor.args = args[:]
	} else if at(p, .LBrace) && !token_at(p).newline_before && (!p.no_record || braces_before_block(p)) {
		// In `if r is .N {`, as with a record literal, the `{` starts the block, unless another `{` follows its `}`.
		if p.no_record do in_condition(p, peek(p), "a pattern's fields", source_of(p, t.pos, previous_end(p)))
		next(p)
		ctor.has_fields = true
		fields := make([dynamic]Pat_Field)
		for !at(p, .RBrace) && !at(p, .EOF) {
			mark_item(p)
			before := p.i
			// `..`, last: the rest of the fields, which the pattern says nothing of.
			if at(p, .DotDot) {
				dots := next(p)
				ctor.rest = true
				accept_comma(p)
				if !at(p, .RBrace) do fail(p, dots, "`..` is the rest of the fields, so it goes last")
				continue
			}
			if keyword_at(p) && kind_at(p, 1) != .Colon {
				keyword := next(p)
				fail(p, keyword, fmt.tprintf("`%s` is a keyword, so it can't be a variable", keyword.text), fmt.tprintf("Give it another name, as in `%s: value`.", keyword.text))
				ctor.rest = true // the field that was meant is lost, so nothing more is said of the ones not named
				if p.i == before || (!accept_comma(p) && !token_at(p).newline_before) do break
				continue
			}
			name := expect_field_name(p)
			field := Pat_Field {
				name = name.text,
				pos  = name.pos,
				end  = name.end,
			}
			if accept(p, .Colon) do field.pattern = parse_pattern(p)
			append(&fields, field)
			if p.i == before || (!accept_comma(p) && !token_at(p).newline_before) do break
		}
		expect(p, .RBrace)
		ctor.fields = fields[:]
	}
	return new_pattern(t.pos, previous_end(p), ctor)
}
