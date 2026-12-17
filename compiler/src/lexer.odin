package sloppy

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

Pos :: struct {
	offset: int,
	line:   i32,
	col:    i32,
}

// U+FEFF in UTF-8, which some editors on Windows start a file with.
BYTE_ORDER_MARK :: "\xEF\xBB\xBF"

Token_Kind :: enum u8 {
	EOF,
	Ident,
	Int,
	Float,
	String,
	Raw_String, // `...`, with nothing in it read specially
	Char,
	Sql_Block, // the raw `{ ... }` after `.sql` or `schema`, including its braces
	Literal_Block, // `client.query<T> { ... }`: only the `${...}` inside is Sloppy
	Comment, // only for `sloppy fmt`, which asks for them separately

	// Keywords
	Fn,
	Type,
	Mutable,
	Opaque,
	Interface,
	Pub,
	Import,
	Let,
	Var,
	If,
	Else,
	Match,
	For,
	In,
	While,
	Return,
	Break,
	Continue,
	Defer,
	Try,
	With,
	Is,
	Assert,
	Extern,
	True,
	False,

	// Punctuation
	LParen,
	RParen,
	LBrace,
	RBrace,
	LBracket,
	RBracket,
	Comma,
	Colon,
	Semicolon,
	Dot,
	DotDot,
	DotDot_Eq, // `..=`, a range that includes its end
	Arrow,
	Assign,
	Eq,
	Ne,
	Lt,
	Gt,
	Le,
	Ge,
	Plus,
	Minus,
	Star,
	Slash,
	Percent,
	Plus_Wrap,
	Minus_Wrap,
	Star_Wrap,
	Bang,
	And,
	Or,
	Coalesce,
	Question,
	Question_Dot,
	Pipe,
	Bar, // a `|` between the cells of a `cases` table: the parser turns a `Pipe` there into this, so one in a cell is never an operator
	Plus_Assign,
	Minus_Assign,
	Star_Assign,
	Slash_Assign,
	Amp,
	Caret,
	Tilde,
	Shl,
	Percent_Assign,
	Amp_Assign,
	Pipe_Assign,
	Caret_Assign,
	Shl_Assign,
	Shr_Assign,
	At, // `@`, which starts a path: `@Order.lines[0]`, or `@.lines[0]` where what's expected says where it starts
}

// Each keyword's text, by its kind. A token of one of these kinds whose text isn't this is a word the parser read on as the keyword, as `const` for `let`.
@(rodata)
KEYWORD_TEXT := #partial [Token_Kind]string {
	.Fn        = "fn",
	.Type      = "type",
	.Mutable   = "mutable",
	.Opaque    = "opaque",
	.Interface = "interface",
	.Pub       = "pub",
	.Import    = "import",
	.Let       = "let",
	.Var       = "var",
	.If        = "if",
	.Else      = "else",
	.Match     = "match",
	.For       = "for",
	.In        = "in",
	.While     = "while",
	.Return    = "return",
	.Break     = "break",
	.Continue  = "continue",
	.Defer     = "defer",
	.Try       = "try",
	.With      = "with",
	.Is        = "is",
	.Assert    = "assert",
	.Extern    = "extern",
	.True      = "true",
	.False     = "false",
}

keyword_kind :: proc(word: string) -> (Token_Kind, bool) {
	// Most words aren't keywords, and in a debug build each string comparison is a call, so the first letter rules most out.
	if len(word) < 2 || len(word) > 9 do return .Ident, false
	is :: proc(word, keyword: string, kind: Token_Kind) -> (Token_Kind, bool) {
		return word == keyword ? kind : .Ident, word == keyword
	}
	switch word[0] {
	case 'a': return is(word, "assert", .Assert)
	case 'b': return is(word, "break", .Break)
	case 'c': return is(word, "continue", .Continue)
	case 'd': return is(word, "defer", .Defer)
	case 'm':
		if word == "match" do return .Match, true
		return is(word, "mutable", .Mutable)
	case 'l': return is(word, "let", .Let)
	case 'o': return is(word, "opaque", .Opaque)
	case 'p': return is(word, "pub", .Pub)
	case 'r': return is(word, "return", .Return)
	case 'v': return is(word, "var", .Var)
	case 'e':
		if word == "else" do return .Else, true
		return is(word, "extern", .Extern)
	case 'f':
		if word == "fn" do return .Fn, true
		if word == "for" do return .For, true
		return is(word, "false", .False)
	case 'i':
		switch word {
		case "if": return .If, true
		case "in": return .In, true
		case "is": return .Is, true
		case "import": return .Import, true
		case "interface": return .Interface, true
		}
	case 't':
		switch word {
		case "type": return .Type, true
		case "try": return .Try, true
		case "true": return .True, true
		}
	case 'w':
		if word == "while" do return .While, true
		return is(word, "with", .With)
	}
	return .Ident, false
}

// 48 bytes, which the order of its fields keeps it to: a program is hundreds of thousands of these, written once and read by everything
// the parser asks. The kind is with the flags at the end, where one byte doesn't cost eight, and a position's line and column are 32 bits.
Token :: struct {
	text:           string,
	pos:            Pos,
	end:            int,
	kind:           Token_Kind,
	// The parser decides what a line break means, since `.map(...)` continues a statement but a match arm's `.Draft` doesn't.
	newline_before: bool,
	// Nothing between it and the token before it, as the `<` of `@Page<Job>.total` and not of `a < b`. Text the compiler writes keeps this when
	// each of its tokens is moved to where its declaration is, where their positions no longer say.
	joined:         bool,
	// Set by the parser for `sloppy fmt` only, which can't work these out from the tokens alone.
	starts_item:    bool, // a statement, match arm, field or declaration, rather than more of the one before
	in_type:        bool, // the `<` and `>` of `List<int>`
	header_brace:   bool, // the `{` after the condition of an `if`, `while`, `for` or `match`
	rule_else:      bool, // the `else` of a `where`: part of the rule, not the other half of an `if`
	word_keyword:   bool, // `where` or `provide` where it's the language's, so a `(` after it isn't a call
}

#assert(size_of(Token) == 48 || size_of(int) != 8) // 32 bytes where a pointer is four

// Turns source text into tokens. Errors go to `file`, and lexing carries on so that one typo doesn't hide everything else.
// Comments aren't tokens, since nothing reading the program should see them, but `comments` collects them if given.
// With `scratch`, the result lasts until that buffer is reused or freed.
// The prelude's and a standard library's text (`file.internal`), and what the compiler writes for a program (`made`, or `file.made`), can have names
// with `$` in them, as `$marshal` or `$marshal$Tuple2`, which no program can write: see `is_made_name`. Any other name, `__x` too, is only ever the
// program's own.
tokenize :: proc(file: ^Source_File, text: string, start: Pos = {0, 1, 1}, comments: ^[dynamic]Token = nil, made := false, scratch: ^[dynamic]Token = nil) -> []Token {
	internal := made || file != nil && (file.internal || file.made)
	before := enter_phase(.Lex)
	defer enter_phase(before)
	// About one token per five bytes, so the list seldom has to grow and copy itself.
	tokens: [dynamic]Token
	if scratch != nil {
		tokens = scratch^
		clear(&tokens)
	}
	reserve(&tokens, len(text) / 5)
	i := 0
	line := start.line
	col := start.col
	newline := false

	advance :: proc(text: string, i: ^int, line: ^i32, col: ^i32, n: int = 1) {
		for _ in 0 ..< n {
			if i^ >= len(text) do return
			if text[i^] == '\n' {
				line^ += 1
				col^ = 1
			} else if text[i^] & 0xC0 != 0x80 {
				col^ += 1 // whole characters, not bytes
			}
			i^ += 1
		}
	}

	push :: proc(tokens: ^[dynamic]Token, kind: Token_Kind, text: string, from, to: int, base: Pos, line, col: i32, newline: ^bool) {
		joined := len(tokens) > 0 && tokens[len(tokens) - 1].end == base.offset + from
		append(tokens, Token{kind = kind, text = text[from:to], pos = {base.offset + from, line, col}, end = base.offset + to, newline_before = newline^, joined = joined})
		newline^ = false
	}

	sql_open := -1 // where a SQL block starts: its text isn't Sloppy, so it's kept whole
	// A brace in `if let Shape.Box { item } = x, item.visible {` belongs
	// to the pattern until `=`, then to the body. Parentheses start afresh.
	Header :: struct { depth: int, pattern: bool }
	headers := make([dynamic]Header, context.temp_allocator)
	nesting := 0
	depth := 0 // how many `{` are open, which says whether a `schema` is a declaration. Braces in strings and SQL blocks don't count: those are tokens of their own
	// A byte order mark isn't part of what's written, so columns count from after it.
	if start.line == 1 && start.col == 1 && strings.has_prefix(text, BYTE_ORDER_MARK) do i = len(BYTE_ORDER_MARK)
	for i < len(text) {
		c := text[i]
		in_head := len(headers) > 0 && headers[len(headers) - 1].depth == nesting
		if i == sql_open || c == '{' && !newline && !in_head && after_literal_name(tokens[:]) {
			from, from_line, from_col := i, line, col
			kind := i == sql_open ? Token_Kind.Sql_Block : Token_Kind.Literal_Block
			end: int
			// SQL still accepts a query directly in a condition and a line
			// break after its first word. Migrate those callers together.
			if i == sql_open {
				end = sql_block_end(text, i)
				if end < 0 {
					report(file, Pos{start.offset + i, line, col}, start.offset + i + 1, "this SQL block is never closed")
					end = len(text)
				}
			} else {
				end = literal_block_end(file, text, i, Pos{start.offset + i, line, col})
			}
			advance(text, &i, &line, &col, end - i)
			push(&tokens, kind, text, from, i, start, from_line, from_col, &newline)
			continue
		}
		switch {
		case c == '\n':
			newline = true
			advance(text, &i, &line, &col)
			continue
		case c == ' ' || c == '\t' || c == '\r':
			// A run of them at once: indentation is most of what's between tokens.
			#no_bounds_check for i < len(text) && (text[i] == ' ' || text[i] == '\t' || text[i] == '\r') {
				i += 1
				col += 1
			}
			continue
		case c == '/' && i + 1 < len(text) && text[i + 1] == '/':
			if len(file.samples) > 0 && starts_sample_line(file, text, i, start.offset) {
				i += 2
				col += 2
				continue
			}
			from := i
			from_pos := Pos{start.offset + i, line, col}
			// To the end of the line in one step. The column only matters if the file ends here, as a line break starts it again.
			if to := strings.index_byte(text[i:], '\n'); to >= 0 {
				i += to
			} else {
				for i < len(text) do advance(text, &i, &line, &col)
			}
			if comments != nil do append(comments, Token{kind = .Comment, text = text[from:i], pos = from_pos, end = start.offset + i})
			continue
		case c == '/' && i + 1 < len(text) && text[i + 1] == '*':
			depth := 1
			from := Pos{start.offset + i, line, col}
			advance(text, &i, &line, &col, 2)
			for i < len(text) && depth > 0 {
				if strings.has_prefix(text[i:], "/*") {
					depth += 1
					advance(text, &i, &line, &col, 2)
				} else if strings.has_prefix(text[i:], "*/") {
					depth -= 1
					advance(text, &i, &line, &col, 2)
				} else {
					advance(text, &i, &line, &col)
				}
			}
			if depth > 0 do report(file, from, from.offset + 2, "this comment is never closed")
			if comments != nil do append(comments, Token{kind = .Comment, text = text[from.offset - start.offset:i], pos = from, end = start.offset + i})
			continue
		}

		from := i
		from_line, from_col := line, col

		made_start := internal && c == '$' && i + 1 < len(text) && is_ident_start(text, i + 1)
		if made_start || is_ident_start(text, i) {
			if made_start {
				i += 1
				col += 1
			}
			#no_bounds_check for i < len(text) {
				// Nearly every name is ASCII, which a table answers.
				if ch := text[i]; ch < 0x80 {
					// `$marshal$Tuple2`: one of their names made of two
					if ch == '$' && internal && i + 1 < len(text) && is_ident_start(text, i + 1) {
						i += 1
						col += 1
						continue
					}
					if !NAME_BYTE[ch] do break
					i += 1
					col += 1
					continue
				}
				width := ident_part_width(text, i)
				if width == 0 do break
				advance(text, &i, &line, &col, width)
			}
			word := text[from:i]
			kind, is_keyword := keyword_kind(word)
			after_dot := len(tokens) > 0 && tokens[len(tokens) - 1].kind == .Dot
			if is_keyword && !after_dot && (len(tokens) == 0 || tokens[len(tokens) - 1].kind != .Question_Dot && tokens[len(tokens) - 1].kind != .Fn) {
				#partial switch kind {
				case .If, .While, .For, .Match: append(&headers, Header{nesting, kind == .For})
				case .Let, .In:
					if in_head do headers[len(headers) - 1].pattern = kind == .Let
				}
			}
			push(&tokens, is_keyword ? kind : .Ident, text, from, i, start, from_line, from_col, &newline)
			if word == "sql" && after_dot {
				sql_open = find_sql_open(text, i)
			} else if word == "schema" && depth <= 0 && (tokens[len(tokens) - 1].newline_before || len(tokens) == 1 || tokens[len(tokens) - 2].kind == .Pub || tokens[len(tokens) - 2].kind == .Semicolon) {
				sql_open = find_schema_open(text, i)
			}
			continue
		}

		if c == '0' && i + 1 < len(text) && text[i + 1] == 'x' {
			advance(text, &i, &line, &col, 2)
			for i < len(text) && (is_digit(text[i]) || (text[i] >= 'a' && text[i] <= 'f') || (text[i] >= 'A' && text[i] <= 'F') || text[i] == '_') do advance(text, &i, &line, &col)
			push(&tokens, .Int, text, from, i, start, from_line, from_col, &newline)
			continue
		}

		if c >= '0' && c <= '9' {
			is_float := false
			for i < len(text) && (is_digit(text[i]) || text[i] == '_') do advance(text, &i, &line, &col)
			// `1..3` is a range and `1.second` is a call, so a dot only continues a number when a digit follows it. `pair.0.1` is two numbers,
			// each an error after its `.`, as the editors' highlighters read it.
			after_dot := len(tokens) > 0 && tokens[len(tokens) - 1].kind == .Dot
			if !after_dot && i + 1 < len(text) && text[i] == '.' && is_digit(text[i + 1]) {
				is_float = true
				advance(text, &i, &line, &col)
				for i < len(text) && (is_digit(text[i]) || text[i] == '_') do advance(text, &i, &line, &col)
			}
			// `1e21` and `1.5e-7`. Only with a digit to follow, so `2.else` and `1e` stay what they were.
			if i + 1 < len(text) && (text[i] == 'e' || text[i] == 'E') {
				sign := text[i + 1] == '+' || text[i + 1] == '-' ? 1 : 0
				if i + 1 + sign < len(text) && is_digit(text[i + 1 + sign]) {
					is_float = true
					advance(text, &i, &line, &col, 1 + sign)
					for i < len(text) && (is_digit(text[i]) || text[i] == '_') do advance(text, &i, &line, &col)
				}
			}
			push(&tokens, is_float ? .Float : .Int, text, from, i, start, from_line, from_col, &newline)
			number_mistakes(file, text[from:i], Pos{start.offset + from, from_line, from_col})
			continue
		}

		if c == '"' {
			triple := strings.has_prefix(text[i:], "\"\"\"")
			end, closed := skip_string(text, i)
			if !closed && !triple {
				if shorter := open_interpolation_end(text, i); shorter > 0 do end, closed = shorter, true
			}
			advance(text, &i, &line, &col, end - i)
			if !closed {
				if triple {
					report(file, Pos{start.offset + from, from_line, from_col}, start.offset + from + 3, "this multi-line string is never closed")
				} else {
					report(file, Pos{start.offset + from, from_line, from_col}, start.offset + i, "this string is never closed")
				}
			}
			push(&tokens, .String, text, from, i, start, from_line, from_col, &newline)
			continue
		}

		if c == '`' {
			triple := strings.has_prefix(text[i:], "```")
			end, closed := skip_raw_string(text, i)
			advance(text, &i, &line, &col, end - i)
			if !closed {
				if triple {
					report(file, Pos{start.offset + from, from_line, from_col}, start.offset + from + 3, "this multi-line raw string is never closed")
				} else {
					report(file, Pos{start.offset + from, from_line, from_col}, start.offset + i, "this raw string is never closed", "End it on this line, or start it with three backticks for one that spans lines.")
				}
			}
			push(&tokens, .Raw_String, text, from, i, start, from_line, from_col, &newline)
			continue
		}

		if c == '\'' {
			end, closed := skip_char(text, i)
			advance(text, &i, &line, &col, end - i)
			if !closed do report(file, Pos{start.offset + from, from_line, from_col}, start.offset + i, "this character is never closed", "Close it with `'`, as in `'a'`, or use double quotes for text.")
			push(&tokens, closed ? .Char : .Ident, text, from, i, start, from_line, from_col, &newline)
			if !closed do tokens[len(tokens) - 1].text = "<error>"
			continue
		}

		kind, width := punctuation(text[i:])
		if width == 0 {
			size, meant := not_syntax(file, text, i, start, line, col)
			advance(text, &i, &line, &col, size)
			// `“hello”` stands for a value, and `−` for a `-`, as what was meant does, so what comes after reads as it would.
			if meant != .EOF {
				push(&tokens, meant, text, from, i, start, from_line, from_col, &newline)
				if meant == .Ident do tokens[len(tokens) - 1].text = "<error>"
			} else if n := len(tokens); n > 0 && tokens[n - 1].kind == .Ident && tokens[n - 1].end == start.offset + from && i < len(text) && ident_part_width(text, i) > 0 {
				// Inside a name, as `ma​in` pasted from a web page: the rest of the name is read on as part of it, as if the character
				// weren't there, which is what the error says to make it.
				rest := i
				for i < len(text) {
					width := ident_part_width(text, i)
					if width == 0 do break
					advance(text, &i, &line, &col, width)
				}
				tokens[n - 1].text = strings.concatenate({tokens[n - 1].text, text[rest:i]})
				tokens[n - 1].end = start.offset + i
			}
			continue
		}
		advance(text, &i, &line, &col, width)
		push(&tokens, kind, text, from, i, start, from_line, from_col, &newline)
		if kind == .LBrace do depth += 1
		if kind == .RBrace do depth -= 1
		if in_head {
			if kind == .Assign do headers[len(headers) - 1].pattern = false
			if kind == .Arrow || kind == .LBrace && !headers[len(headers) - 1].pattern do pop(&headers)
		}
		#partial switch kind {
		case .LBrace, .LParen, .LBracket: nesting += 1
		case .RBrace, .RParen, .RBracket:
			nesting -= 1
			for len(headers) > 0 && headers[len(headers) - 1].depth > nesting do pop(&headers)
		}
	}

	append(&tokens, Token{kind = .EOF, text = "", pos = {start.offset + i, line, col}, end = start.offset + i, newline_before = true})
	if scratch != nil do scratch^ = tokens
	return tokens[:]
}

// Whether the `//` at `i` is what a line of a sample in a comment starts with, and so not a comment: `text` has to be the file's own, as
// what's generated has offsets of its own.
@(private = "file")
starts_sample_line :: proc(file: ^Source_File, text: string, i: int, base: int) -> bool {
	offset := base + i
	if offset + len(text) - i > len(file.text) || raw_data(file.text)[offset:] != raw_data(text)[i:] do return false
	// Only for text that starts in the sample: a function around one that's read again, as a template is, still has the sample as a comment.
	inside := false
	for sample in file.samples do if base >= sample[0] && offset < sample[1] {
		inside = true
		break
	}
	if !inside do return false
	for at := offset; at > 0 && file.text[at - 1] != '\n'; at -= 1 {
		if file.text[at - 1] != ' ' && file.text[at - 1] != '\t' do return false
	}
	return true
}

// A `_` in a number only goes between two digits, as in `1_000`.
@(private = "file")
number_mistakes :: proc(file: ^Source_File, written: string, pos: Pos) {
	if strings.index_byte(written, '_') < 0 do return // most numbers, which have nothing to look at
	misplaced := false
	for k in 0 ..< len(written) {
		if written[k] != '_' do continue
		before_digit := k > 0 && is_digit(written[k - 1])
		after_digit := k + 1 < len(written) && is_digit(written[k + 1])
		if !before_digit || !after_digit do misplaced = true
	}
	if misplaced {
		// Each run of `_` becomes one, and one that isn't between digits goes.
		fixed_text := strings.builder_make(context.temp_allocator)
		for k in 0 ..< len(written) {
			if written[k] != '_' {
				strings.write_byte(&fixed_text, written[k])
			} else if k > 0 && is_digit(written[k - 1]) {
				next := k + 1
				for next < len(written) && written[next] == '_' do next += 1
				if next < len(written) && is_digit(written[next]) do strings.write_byte(&fixed_text, '_')
			}
		}
		want := strings.to_string(fixed_text)
		d := report(file, pos, pos.offset + len(written), "a `_` in a number goes between two digits", fmt.tprintf("Write `%s`.", want))
		fixed(d, pos.offset, pos.offset + len(written), want)
		return
	}
}

// Past a string, from its opening quote. It ends at its own closing quotes; an ordinary string also ends with its line.
skip_string :: proc(text: string, from: int) -> (end: int, closed: bool) {
	triple := strings.has_prefix(text[from:], "\"\"\"")
	return skip_nested(text, from + (triple ? 3 : 1), triple ? IN_TRIPLE : IN_STRING)
}

// Where a one-line string ends when it's a `${` in it that's never closed, as in `"a ${x b"`, and not the string: its line's quotes pair up,
// and there's an unclosed `${` before the last of them. The string is taken to end there, for the parser to say which `${` it is. 0 otherwise.
@(private = "file")
open_interpolation_end :: proc(text: string, from: int) -> int {
	line_end := strings.index_byte(text[from:], '\n')
	line_end = line_end < 0 ? len(text) : from + line_end
	quotes, last := 0, -1
	for k := from; k < line_end; k += 1 {
		if text[k] == '\\' {
			k += 1
		} else if text[k] == '"' {
			quotes, last = quotes + 1, k
		}
	}
	if quotes < 2 || quotes % 2 != 0 do return 0
	body := text[from + 1:last]
	for k := 0; k < len(body); k += 1 {
		if body[k] == '\\' {
			k += 1
		} else if strings.has_prefix(body[k:], "${") {
			end, shut := skip_interpolation(body, k)
			if !shut do return last + 1
			k = end - 1
		}
	}
	return 0
}

// Past `${ ... }`, from its `$`.
skip_interpolation :: proc(text: string, from: int) -> (end: int, closed: bool) {
	return skip_nested(text, from + 2, 0)
}

@(private = "file")
IN_STRING :: -1
@(private = "file")
IN_TRIPLE :: -2

// What `skip_nested` has open, kept on the heap between strings. A fresh one per string meant the token list was no longer the last allocation,
// so it was copied every time it grew.
@(private = "file", thread_local)
nested_open: [dynamic]int

// `start` says what's open at `from`: a kind of string, or code inside a `${` with that many `{` of its own still open. What's inside is read for what it is,
// so a `}` in a nested string, a character or a comment closes nothing. A loop, not recursion, because strings can nest as deep as a file likes.
@(private = "file")
skip_nested :: proc(text: string, from: int, start: int) -> (end: int, closed: bool) {
	open := nested_open
	if open.allocator.procedure == nil do open = make([dynamic]int, 0, 64, runtime.default_allocator()) // the heap, or WASM's own, as WASI has no heap allocator
	defer nested_open = open
	clear(&open)
	append(&open, start)
	i := from
	for i < len(text) {
		top := open[len(open) - 1]
		c := text[i]
		if top < 0 {
			triple := top == IN_TRIPLE
			switch {
			case c == '\n' && !triple:
				pop(&open) // unclosed: it goes no further than this line
				if len(open) == 0 do return i, false
			case c == '\\' && i + 1 < len(text):
				i += 2
			case c == '$' && i + 1 < len(text) && text[i + 1] == '{':
				append(&open, 0)
				i += 2
			case c == '"' && (!triple || strings.has_prefix(text[i:], "\"\"\"")):
				i += triple ? 3 : 1
				pop(&open)
				if len(open) == 0 do return i, true
			case:
				i += 1
			}
			continue
		}
		switch {
		case c == '{':
			open[len(open) - 1] += 1
			i += 1
		case c == '}':
			i += 1
			if top > 0 {
				open[len(open) - 1] -= 1
			} else {
				pop(&open)
				if len(open) == 0 do return i, true
			}
		case c == '"':
			triple := strings.has_prefix(text[i:], "\"\"\"")
			append(&open, triple ? IN_TRIPLE : IN_STRING)
			i += triple ? 3 : 1
		case c == '`':
			i, _ = skip_raw_string(text, i)
		case c == '\'':
			i, _ = skip_char(text, i)
		case c == '/' && i + 1 < len(text) && text[i + 1] == '/':
			for i < len(text) && text[i] != '\n' do i += 1
		case c == '/' && i + 1 < len(text) && text[i + 1] == '*':
			i = sql_skip_comment(text, i)
		case:
			i += 1
		}
	}
	return i, false
}

// Past `...`, or ```...``` over several lines, where nothing inside means anything.
skip_raw_string :: proc(text: string, from: int) -> (end: int, closed: bool) {
	if strings.has_prefix(text[from:], "```") {
		close := strings.index(text[from + 3:], "```")
		if close < 0 do return len(text), false
		return from + 3 + close + 3, true
	}
	i := from + 1
	for i < len(text) && text[i] != '\n' {
		if text[i] == '`' do return i + 1, true
		i += 1
	}
	return i, false
}

// Past a character, which goes no further than its line.
skip_char :: proc(text: string, from: int) -> (end: int, closed: bool) {
	i := from + 1
	for i < len(text) && text[i] != '\n' {
		if text[i] == '\\' && i + 1 < len(text) && text[i + 1] != '\n' {
			i += 2
			continue
		}
		i += 1
		if text[i - 1] == '\'' do return i, true
	}
	return i, false
}

// Where the `{` of `.sql {` or `.sql<User> {` is, or -1. It has to be on the same line. Without a type, what's in the braces has to start
// as SQL does, so `if opts.sql { print("x") }` is a field and a block, not a query. See `starts_sql`.
@(private = "file")
find_sql_open :: proc(text: string, from: int) -> int {
	i := from
	skip_spaces :: proc(text: string, i: ^int) {
		for i^ < len(text) && (text[i^] == ' ' || text[i^] == '\t') do i^ += 1
	}
	skip_spaces(text, &i)
	if i < len(text) && text[i] == '{' do return starts_sql(text, i + 1) ? i : -1
	if i < len(text) && text[i] == '<' {
		i += 1
		for i < len(text) && text[i] != '>' {
			if text[i] == '.' || text[i] == ' ' {
				i += 1
				continue
			}
			width := ident_part_width(text, i)
			if width == 0 do return -1
			i += width
		}
		i += 1
		skip_spaces(text, &i)
	}
	return i < len(text) && text[i] == '{' ? i : -1
}

// Whether a block's text from `from` starts as a statement of SQL does: with a word such as `select`, `insert` or `begin`, followed by
// what can't follow a name in Sloppy, or with `(`, `$` or `--`. Spaces, line breaks and `/* */` before it don't count. An empty block
// isn't a query, and neither is the end of the file.
starts_sql :: proc(text: string, from: int) -> bool {
	i := from
	for i < len(text) {
		switch {
		case text[i] == ' ' || text[i] == '\t' || text[i] == '\r' || text[i] == '\n':
			i += 1
			continue
		case strings.has_prefix(text[i:], "/*"):
			i = sql_skip_comment(text, i)
			continue
		}
		break
	}
	if i >= len(text) do return false
	switch text[i] {
	case '(', '$': return true
	case '-': return strings.has_prefix(text[i:], "--")
	}
	if names_constraint(text, i) do return true
	from := i
	for i < len(text) && (text[i] >= 'a' && text[i] <= 'z' || text[i] >= 'A' && text[i] <= 'Z') do i += 1
	if i == from || i - from > 10 do return false
	if i < len(text) {
		switch text[i] {
		case ' ', '\t', '\r', '\n', '*', ';', '}': // `select *`, `begin;`
		case:
			return false
		}
	}
	word: [10]u8
	for k in 0 ..< i - from do word[k] = text[from + k] | 0x20 // lower case
	switch string(word[:i - from]) {
	case "select", "insert", "update", "delete", "with", "values", "table", "create", "alter", "drop", "truncate", "begin", "start", "commit",
	     "rollback", "end", "abort", "savepoint", "release", "set", "reset", "show", "explain", "analyze", "vacuum", "pragma", "checkpoint",
	     "lock", "merge", "replace", "upsert", "grant", "revoke", "comment", "copy", "call", "do", "listen", "notify", "unlisten", "refresh",
	     "reindex", "cluster", "discard", "prepare", "execute", "deallocate", "declare", "fetch", "move", "close", "attach", "detach", "load":
		return true
	}
	return false
}

// Whether a block's text from `from` names a constraint, as `Db.sql { unique users (email) }` does, rather than running a statement: `unique`
// or `check` followed on its line by a name, or `primary key` or `foreign key`. A word followed by a name is never Sloppy, but for the
// words that follow a value, so a block such as `if o.sql { unique = true }` or `{ check is Ok(_) }` stays a block. Spaces, line breaks,
// `/* */` and `--` before it don't count.
names_constraint :: proc(text: string, from: int) -> bool {
	i := from
	for i < len(text) {
		switch {
		case text[i] == ' ' || text[i] == '\t' || text[i] == '\r' || text[i] == '\n':
			i += 1
			continue
		case strings.has_prefix(text[i:], "/*"):
			i = sql_skip_comment(text, i)
			continue
		case strings.has_prefix(text[i:], "--"):
			for i < len(text) && text[i] != '\n' do i += 1
			continue
		}
		break
	}
	word :: proc(text: string, i: ^int) -> string {
		from := i^
		for i^ < len(text) && (text[i^] >= 'a' && text[i^] <= 'z' || text[i^] >= 'A' && text[i^] <= 'Z') do i^ += 1
		return text[from:i^]
	}
	// Spaces, and `/* */` that doesn't end the line, as far as the table.
	gap :: proc(text: string, i: ^int) -> bool {
		from := i^
		for i^ < len(text) {
			switch {
			case text[i^] == ' ' || text[i^] == '\t':
				i^ += 1
				continue
			case strings.has_prefix(text[i^:], "/*"):
				end := strings.index(text[i^ + 2:], "*/")
				if end < 0 || strings.contains(text[i^:i^ + 2 + end], "\n") do return false
				i^ += 2 + end + 2
				continue
			}
			break
		}
		return i^ > from
	}
	kind := word(text, &i)
	if len(kind) == 0 || !gap(text, &i) do return false
	if strings.equal_fold(kind, "primary") || strings.equal_fold(kind, "foreign") {
		key := word(text, &i)
		return strings.equal_fold(key, "key") && (i >= len(text) || ident_part_width(text, i) == 0)
	}
	if !strings.equal_fold(kind, "unique") && !strings.equal_fold(kind, "check") do return false
	if i >= len(text) || !(text[i] == '"' || text[i] == '_' || text[i] >= 'a' && text[i] <= 'z' || text[i] >= 'A' && text[i] <= 'Z' || text[i] >= 0x80) do return false
	// A word that follows a value in Sloppy, or that Sloppy says it has no such thing as there, is Sloppy's: `if o.sql { check is Ok(_) }`,
	// and `if` after a binding in a `match`: `match o.sql { check if check > 3 => 1, _ => 0 }`. A table called one of them is named in quotes.
	switch word(text, &i) {
	case "is", "with", "in", "as", "and", "or", "not", "if":
		return i < len(text) && ident_part_width(text, i) > 0
	}
	return true
}

// The same for `schema {` or `schema sqlite {`, either with a name first, as in `schema Orders {`.
@(private = "file")
find_schema_open :: proc(text: string, from: int) -> int {
	i := from
	for i < len(text) && (text[i] == ' ' || text[i] == '\t') do i += 1
	if i < len(text) && text[i] >= 'A' && text[i] <= 'Z' {
		for i < len(text) && ident_part_width(text, i) > 0 do i += ident_part_width(text, i)
		for i < len(text) && (text[i] == ' ' || text[i] == '\t') do i += 1
	}
	if strings.has_prefix(text[i:], "sqlite") do i += len("sqlite")
	for i < len(text) && (text[i] == ' ' || text[i] == '\t') do i += 1
	return i < len(text) && text[i] == '{' ? i : -1
}

// A qualified call without parentheses. `Type.of { ... }` and `pkg.Record<T> { ... }`
// already mean record construction. The parser checks the type arguments themselves.
@(private = "file")
after_literal_name :: proc(tokens: []Token) -> bool {
	i := len(tokens) - 1
	if i >= 0 && tokens[i].kind == .Gt {
		depth := 1
		for i -= 1; i >= 0; i -= 1 {
			#partial switch tokens[i].kind {
			case .Gt: depth += 1
			case .Lt: depth -= 1
			case .Semicolon, .LBrace, .RBrace: return false
			}
			if depth == 0 do break
		}
		i -= 1
	}
	if i < 2 || tokens[i - 1].kind != .Dot || tokens[i].kind != .Ident do return false
	name := tokens[i].text
	return !starts_uppercase(name) && name != "sql" && !(name == "of" && starts_uppercase(tokens[i - 2].text))
}

// Multi-line blocks have a margin, not a grammar. In particular, a quote or
// brace in a comment cannot hide the next line. A short block needs balancing.
@(private = "file")
literal_block_end :: proc(file: ^Source_File, text: string, open: int, pos: Pos) -> int {
	token := Token{pos = pos, text = text[open:], end = pos.offset + len(text) - open}
	at :: proc(t: Token, open, i: int) -> Pos {return position_of(t, t.pos.offset + i - open)}
	i := open + 1
	space :: proc(ch: u8) -> bool {return ch == ' ' || ch == '\t' || ch == '\r'}
	for i < len(text) && space(text[i]) do i += 1
	if i < len(text) && text[i] == '\n' {
		start := strings.last_index_byte(text[:open], '\n') + 1
		margin := 0
		for space(text[start + margin]) do margin += 1
		bad := false
		for i < len(text) {
			i += 1
			line := i
			for i < len(text) && space(text[i]) do i += 1
			if i == len(text) do break
			if i - line <= margin && text[i] != '\n' {
				if text[i] == '}' do return i + 1
				if !bad {
					p := at(token, open, i)
					report(file, p, p.offset + 1, "indent this line further than the line that opened the block", fmt.tprintf("Only the closing `}}` should be this far left. The block starts on line %d.", pos.line))
					bad = true
				}
			}
			for i < len(text) && text[i] != '\n' do i += 1
		}
		report(file, pos, pos.offset + 1, "this literal block is never closed", "Start a line with `}` indented no further than the opening line. Comments aren't recognised inside a block.")
		return len(text)
	}

	stack := make([dynamic]int, context.temp_allocator)
	append(&stack, open)
	quote := u8(0)
	scan: for ; i < len(text) && text[i] != '\n'; i += 1 {
		ch := text[i]
		if ch == '$' && i + 1 < len(text) && text[i + 1] == '{' {
			end, closed := skip_interpolation(text, i)
			if !closed || strings.contains(text[i:end], "\n") {
				append(&stack, i + 1)
				break
			}
			i = end - 1
			continue
		}
		if quote != 0 {
			if ch == quote {
				quote = 0
				pop(&stack)
			} else if ch == '\\' && i + 1 < len(text) && (text[i + 1] == quote || text[i + 1] == '\\') {
				i += 1
			}
			continue
		}
		switch ch {
		case '"', '\'', '`':
			if ch == '\'' {
				before := i - 1
				for before > open && text[before] & 0xc0 == 0x80 do before -= 1
				r, _ := utf8.decode_rune_in_string(text[before:i])
				if unicode.is_letter(r) do continue
			}
			quote = ch
			append(&stack, i)
		case '{', '(', '[': append(&stack, i)
		case '}', ')', ']':
			left := text[stack[len(stack) - 1]]
			if !(ch == '}' && left == '{' || ch == ')' && left == '(' || ch == ']' && left == '[') do break scan
			pop(&stack)
			if len(stack) == 0 do return i + 1
		}
	}
	last := stack[len(stack) - 1]
	p := at(token, open, last)
	report(file, p, p.offset + 1, fmt.tprintf("unclosed `%c` in the literal block starting at %d:%d", rune(text[last]), pos.line, pos.col), "Comments aren't recognised inside a block. For several lines, break the line immediately after `{`.")
	for i < len(text) && text[i] != '\n' do i += 1
	return i
}

// Finds the `}` closing a SQL block. Braces in SQL only appear in strings and comments, and `${...}` holds Sloppy.
sql_block_end :: proc(text: string, open: int) -> int {
	i := open + 1
	for i < len(text) {
		c := text[i]
		switch {
		case c == '}':
			return i + 1
		case c == '\'':
			i = sql_skip_quoted(text, i, '\'')
			continue
		case c == '"':
			i = sql_skip_quoted(text, i, '"')
			continue
		case c == '-' && i + 1 < len(text) && text[i + 1] == '-':
			for i < len(text) && text[i] != '\n' do i += 1
			continue
		case c == '/' && i + 1 < len(text) && text[i + 1] == '*':
			i = sql_skip_comment(text, i)
			continue
		case c == '$' && i + 1 < len(text) && text[i + 1] == '{':
			i, _ = skip_interpolation(text, i)
			continue
		case c == '$':
			if after := sql_skip_dollar_quote(text, i); after > i {
				i = after
				continue
			}
		}
		i += 1
	}
	return -1
}

sql_skip_quoted :: proc(text: string, from: int, quote: u8) -> int {
	i := from + 1
	for i < len(text) {
		if text[i] == quote {
			if i + 1 < len(text) && text[i + 1] == quote {
				i += 2
				continue
			}
			return i + 1
		}
		i += 1
	}
	return i
}

sql_skip_comment :: proc(text: string, from: int) -> int {
	depth := 1
	i := from + 2
	for i < len(text) && depth > 0 {
		if strings.has_prefix(text[i:], "/*") {
			depth += 1
			i += 2
		} else if strings.has_prefix(text[i:], "*/") {
			depth -= 1
			i += 2
		} else {
			i += 1
		}
	}
	return i
}

// Past `$tag$ ... $tag$`, or `from` if this isn't one.
sql_skip_dollar_quote :: proc(text: string, from: int) -> int {
	i := from + 1
	for i < len(text) && (text[i] == '_' || (text[i] >= 'a' && text[i] <= 'z') || (text[i] >= 'A' && text[i] <= 'Z')) do i += 1
	if i >= len(text) || text[i] != '$' do return from
	tag := text[from:i + 1]
	close := strings.index(text[i + 1:], tag)
	if close < 0 do return len(text)
	return i + 1 + close + len(tag)
}

@(private = "file")
is_digit :: proc(c: u8) -> bool {return c >= '0' && c <= '9'}

// The ASCII bytes a name can have after its first: letters, digits and `_`.
@(private = "file", rodata)
NAME_BYTE := [128]bool {
	'0' ..= '9' = true,
	'A' ..= 'Z' = true,
	'a' ..= 'z' = true,
	'_' = true,
}

@(private = "file")
is_ident_start :: proc(text: string, i: int) -> bool {
	c := text[i]
	if c < 0x80 do return c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
	r, _ := utf8.decode_rune_in_string(text[i:])
	return unicode.is_letter(r)
}

// How many bytes the character at `i` takes, if it can be part of a name, or 0. A name is letters, digits and `_`, in any script, as
// Unicode's XID_Continue has it, near enough: the letters, decimal digits and the marks that combine with them.
@(private = "file")
ident_part_width :: proc(text: string, i: int) -> int {
	c := text[i]
	if c < 0x80 do return 1 if c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || is_digit(c) else 0
	r, size := utf8.decode_rune_in_string(text[i:])
	return size if unicode.is_letter(r) || unicode.is_digit(r) || unicode.is_nonspacing_mark(r) || unicode.is_spacing_mark(r) else 0
}

// What a character that looks like part of Sloppy's syntax, or can't be seen, should be. Editors, word processors and chat apps put these in.
@(private = "file")
lookalike :: proc(r: rune) -> (shown: string, write: string, ok: bool) {
	switch r {
	case '\u201C', '\u201D', '\u201E', '\u201F', '\u00AB', '\u00BB': return "a curly quote", "\"", true
	case '\u2018', '\u2019', '\u201A', '\u201B': return "a curly quote", "'", true
	case '\u2212': return "a minus sign", "-", true
	case '\u2010', '\u2011', '\u2012', '\u2013', '\u2014', '\u2015': return "a dash", "-", true
	case '\u00D7': return "a multiplication sign", "*", true
	case '\u00F7', '\u2215': return "a division sign", "/", true
	case '\u2260': return "a not-equal sign", "!=", true
	case '\u2264': return "a less-than-or-equal sign", "<=", true
	case '\u2265': return "a greater-than-or-equal sign", ">=", true
	case '\u2192', '\u21D2': return "an arrow", "=>", true
	case '\u2026': return "an ellipsis", "..", true
	case '\uFF08': return "a full-width bracket", "(", true
	case '\uFF09': return "a full-width bracket", ")", true
	case '\uFF0C': return "a full-width comma", ",", true
	case '\uFF1A': return "a full-width colon", ":", true
	case '\uFF1B': return "a full-width semicolon", ";", true
	case '\uFF1D': return "a full-width equals sign", "=", true
	case '\u00A0', '\u2000' ..= '\u200A', '\u202F', '\u205F', '\u3000': return "an unusual space", " ", true
	case '\u200B', '\u200C', '\u200D', '\u2060', '\uFEFF', '\u00AD', '\u200E', '\u200F', '\u202A' ..= '\u202E', '\u2066' ..= '\u2069': return "an invisible character", "", true
	}
	return "", "", false
}

// Reports a character that isn't part of Sloppy's syntax, and returns how many bytes to skip, and the token it stands for, if any. A curly
// quote that has its pair on the same line is reported once for both, and what's between is skipped, so `“hello”` is one mistake, which stands
// for a value. A lookalike of an operator stands for that operator.
@(private = "file")
not_syntax :: proc(file: ^Source_File, text: string, at: int, base: Pos, line, col: i32) -> (skip: int, meant: Token_Kind) {
	r, size := utf8.decode_rune_in_string(text[at:])
	pos := Pos{base.offset + at, line, col}
	if r == '#' {
		d := report(file, pos, pos.offset + 1, "this character isn't part of Sloppy's syntax", "Comments start with `//`.")
		fixed(d, pos.offset, pos.offset + 1, "//")
		return 1, .EOF
	}
	shown, write, known := lookalike(r)
	if !known {
		// Said as `check_source_is_text` says it, and only once, whichever of the two comes to it first.
		if r == utf8.RUNE_ERROR && size == 1 {
			for d in file.diagnostics do if d.pos.offset == pos.offset && d.message == NOT_UTF8 do return size, .EOF
			report(file, pos, pos.offset + 1, NOT_UTF8, NOT_UTF8_HELP)
			return size, .EOF
		}
		report(file, pos, pos.offset + size, "this character isn't part of Sloppy's syntax")
		return size, .EOF
	}
	code := fmt.tprintf("U+%04X", r)
	// `“text”` or `‘a’`, closed on the same line.
	if write == "\"" || write == "'" {
		line_end := strings.index_byte(text[at:], '\n')
		line_end = line_end < 0 ? len(text) : at + line_end
		for k := at + size; k < line_end; {
			q, width := utf8.decode_rune_in_string(text[k:])
			if _, closing, is_quote := lookalike(q); is_quote && (closing == "\"" || closing == "'") {
				inside := text[at + size:k]
				quote := utf8.rune_count(inside) == 1 && write == "'" ? "'" : "\""
				d := report(file, pos, base.offset + k + width, fmt.tprintf("these are curly quotes (%s), which Sloppy doesn't read", code), fmt.tprintf("Type `%s` for each of them. Editors and chat apps often turn straight quotes into curly ones.", quote))
				fixed(d, pos.offset, base.offset + k + width, fmt.tprintf("%s%s%s", quote, inside, quote))
				return k + width - at, .Ident
			}
			k += width
		}
	}
	if write == "" {
		d := report(file, pos, pos.offset + size, fmt.tprintf("this is %s (%s)", shown, code), "Delete it.")
		fixed(d, pos.offset, pos.offset + size, "")
	} else if write == " " {
		d := report(file, pos, pos.offset + size, fmt.tprintf("this is %s (%s)", shown, code), "Type an ordinary space in its place.")
		fixed(d, pos.offset, pos.offset + size, " ")
	} else {
		d := report(file, pos, pos.offset + size, fmt.tprintf("this is %s (%s), which Sloppy doesn't read", shown, code), fmt.tprintf("Type `%s` in its place.", write))
		fixed(d, pos.offset, pos.offset + size, write)
		if kind, width := punctuation(write); width == len(write) do return size, kind
	}
	return size, .EOF
}

@(private = "file")
punctuation :: proc(s: string) -> (Token_Kind, int) {
	// By byte, since in a debug build each string comparison is a call. The longest match wins.
	b1 := len(s) > 1 ? s[1] : 0
	b2 := len(s) > 2 ? s[2] : 0
	switch s[0] {
	case '(': return .LParen, 1
	case ')': return .RParen, 1
	case '{': return .LBrace, 1
	case '}': return .RBrace, 1
	case '[': return .LBracket, 1
	case ']': return .RBracket, 1
	case ',': return .Comma, 1
	case ':': return .Colon, 1
	case ';': return .Semicolon, 1
	case '%':
		if b1 == '=' do return .Percent_Assign, 2
		return .Percent, 1
	case '~': return .Tilde, 1
	case '@': return .At, 1
	case '.':
		if b1 == '.' && b2 == '=' do return .DotDot_Eq, 3
		if b1 == '.' do return .DotDot, 2
		return .Dot, 1
	case '=':
		if b1 == '>' do return .Arrow, 2
		if b1 == '=' do return .Eq, 2
		return .Assign, 1
	case '!':
		if b1 == '=' do return .Ne, 2
		return .Bang, 1
	case '<':
		if b1 == '<' && b2 == '=' do return .Shl_Assign, 3
		if b1 == '=' do return .Le, 2
		if b1 == '<' do return .Shl, 2 // `>>` is two tokens, because `List<List<int>>` is too. The parser puts them together.
		return .Lt, 1
	case '>':
		if b1 == '>' && b2 == '=' do return .Shr_Assign, 3
		if b1 == '=' do return .Ge, 2
		return .Gt, 1
	case '&':
		if b1 == '&' do return .And, 2
		if b1 == '=' do return .Amp_Assign, 2
		return .Amp, 1
	case '|':
		if b1 == '|' do return .Or, 2
		if b1 == '=' do return .Pipe_Assign, 2
		return .Pipe, 1
	case '?':
		if b1 == '?' do return .Coalesce, 2
		if b1 == '.' do return .Question_Dot, 2
		return .Question, 1
	case '+':
		if b1 == '%' do return .Plus_Wrap, 2
		if b1 == '=' do return .Plus_Assign, 2
		return .Plus, 1
	case '-':
		if b1 == '%' do return .Minus_Wrap, 2
		if b1 == '=' do return .Minus_Assign, 2
		return .Minus, 1
	case '*':
		if b1 == '%' do return .Star_Wrap, 2
		if b1 == '=' do return .Star_Assign, 2
		return .Star, 1
	case '/':
		if b1 == '=' do return .Slash_Assign, 2
		return .Slash, 1
	case '^':
		if b1 == '=' do return .Caret_Assign, 2
		return .Caret, 1
	}
	return .EOF, 0
}
