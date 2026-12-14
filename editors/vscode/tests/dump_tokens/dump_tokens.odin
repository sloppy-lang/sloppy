// Prints what the compiler's real lexer makes of each file, for `compare.js` to hold the grammar to. It's a test tool: it imports the
// compiler's package and changes nothing in it. Strings and SQL blocks are one token to the lexer, so this cuts them up the way the parser does.
//
// Each file is `F path`, then one `class from to` per piece, in order. Spaces, comments and characters the lexer skips have no line.
//   K keyword   I name     N number   C character   E unclosed character   O operator   P punctuation
//   S a string's text   D `${` or its `}`   Q SQL   B a SQL block's braces   L literal text   A a literal block's braces
package dump_tokens

import "core:fmt"
import "core:os"
import "core:reflect"
import "core:strings"
import sloppy "../../../../compiler/src"

Dumper :: struct {
	file: ^sloppy.Source_File,
	out:  strings.Builder,
}

piece :: proc(d: ^Dumper, class: string, from, to: int) {
	if to > from do fmt.sbprintf(&d.out, "%s %d %d\n", class, from, to)
}

// Where an offset is, as a tokenizer starting there needs to know: `schema` only counts at the start of a line.
pos_at :: proc(text: string, at: int) -> sloppy.Pos {
	line, col := 1, 1
	for i in 0 ..< at {
		if text[i] == '\n' {
			line += 1
			col = 1
		} else if text[i] & 0xC0 != 0x80 {
			col += 1
		}
	}
	return {at, i32(line), i32(col)}
}

// Inner offsets are from the start of the file, since `tokenize` adds its starting position to them.
tokens :: proc(d: ^Dumper, text: string, at: int) {
	base := pos_at(d.file.text, at)
	for t in sloppy.tokenize(d.file, text, base) {
		from, to := t.pos.offset, t.end
		// A lookalike of an operator, such as `−`, which the lexer reports and reads on as the operator.
		if t.kind != .Ident && t.kind != .EOF && len(t.text) > 0 && t.text[0] >= 0x80 {
			piece(d, "E", from, to)
			continue
		}
		#partial switch t.kind {
		case .EOF:
		case .Ident:
			piece(d, t.text == "<error>" ? "E" : "I", from, to)
		case .Int, .Float:
			piece(d, "N", from, to)
		case .Char:
			piece(d, "C", from, to)
		case .String, .Literal_Block:
			string_token(d, t)
		case .Raw_String:
			piece(d, "S", from, to)
		case .Sql_Block:
			sql_token(d, t)
		case .LParen, .RParen, .LBrace, .RBrace, .LBracket, .RBracket, .Comma, .Colon, .Semicolon, .Dot:
			piece(d, "P", from, to)
		case:
			if _, is_keyword := sloppy.keyword_kind(t.text); is_keyword {
				piece(d, "K", from, to)
			} else {
				piece(d, "O", from, to)
			}
		}
	}
}

// As `parse_string` reads one.
string_token :: proc(d: ^Dumper, t: sloppy.Token) {
	text := t.text
	start := t.pos.offset
	open := strings.has_prefix(text, "\"\"\"") ? 3 : 1
	close := 0
	if len(text) >= open * 2 && strings.has_suffix(text, open == 3 ? "\"\"\"" : "\"") do close = open
	end := len(text) - close
	literal := 0
	class := "S"
	if t.kind == .Literal_Block {
		class, literal = "L", 1
		piece(d, "A", start, start + 1)
		end = len(text)
		if strings.has_suffix(text, "}") do end -= 1
	}
	i := open
	for i < end {
		if t.kind == .String && text[i] == '\\' && i + 1 < end {
			i += 2
			continue
		}
		if text[i] == '$' && i + 1 < end && text[i + 1] == '{' {
			piece(d, class, start + literal, start + i)
			piece(d, "D", start + i, start + i + 2)
			from := i + 2
			j, shut := sloppy.skip_interpolation(text[:end], i)
			tokens(d, text[from:shut ? j - 1 : j], start + from)
			if shut do piece(d, "D", start + j - 1, start + j)
			literal = j
			i = j
			continue
		}
		i += 1
	}
	if t.kind == .Literal_Block {
		piece(d, class, start + literal, start + end)
		piece(d, "A", start + end, start + len(text))
	} else {
		piece(d, class, start + literal, start + len(text))
	}
}

// As `sql_block_end` walks one.
sql_token :: proc(d: ^Dumper, t: sloppy.Token) {
	text := t.text
	start := t.pos.offset
	closed := sloppy.sql_block_end(text, 0) == len(text)
	end := closed ? len(text) - 1 : len(text)
	piece(d, "B", start, start + 1)
	literal := 1
	i := 1
	for i < end {
		c := text[i]
		switch {
		case c == '\'' || c == '"':
			i = sloppy.sql_skip_quoted(text, i, c)
		case c == '-' && i + 1 < len(text) && text[i + 1] == '-':
			for i < len(text) && text[i] != '\n' do i += 1
		case c == '/' && i + 1 < len(text) && text[i + 1] == '*':
			i = sloppy.sql_skip_comment(text, i)
		case c == '$' && i + 1 < len(text) && text[i + 1] == '{':
			after, shut := sloppy.skip_interpolation(text, i)
			piece(d, "Q", start + literal, start + i)
			piece(d, "D", start + i, start + i + 2)
			tokens(d, text[i + 2:shut ? after - 1 : after], start + i + 2)
			if shut do piece(d, "D", start + after - 1, start + after)
			literal = after
			i = after
		case c == '$':
			after := sloppy.sql_skip_dollar_quote(text, i)
			i = after > i ? after : i + 1
		case:
			i += 1
		}
	}
	piece(d, "Q", start + literal, start + end)
	if closed do piece(d, "B", start + end, start + end + 1)
}

main :: proc() {
	if len(os.args) == 2 && os.args[1] == "--keywords" {
		for name in reflect.enum_field_names(sloppy.Token_Kind) {
			word := strings.to_lower(name)
			if _, is_keyword := sloppy.keyword_kind(word); is_keyword do fmt.println(word)
		}
		return
	}
	for path in os.args[1:] {
		data, err := os.read_entire_file(path, context.allocator)
		if err != nil {
			fmt.eprintln("can't read", path)
			os.exit(1)
		}
		file := sloppy.Source_File{path = path, text = string(data), internal = sloppy.source_is_internal(path)}
		d := Dumper{file = &file, out = strings.builder_make()}
		tokens(&d, file.text, 0)
		fmt.printf("F %s\n%s", path, strings.to_string(d.out))
	}
}
