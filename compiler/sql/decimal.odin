// Where the pieces of a statement end, for the edits a SQLite statement with a `Decimal` needs (see `Edit`). The parser says where an expression starts
// and not where it ends, so these read the text from there, past strings, quoted names, comments and brackets.
package sql

import "core:strings"

@(private = "file")
Token :: struct {
	from, to: int,
}

// The next token from `at`: a word, a string or quoted name, or one other character. Space and comments are skipped.
@(private = "file")
token_from :: proc(text: string, at: int) -> (Token, bool) {
	i := at
	for i < len(text) {
		ch := text[i]
		switch {
		case ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r':
			i += 1
		case ch == '-' && i + 1 < len(text) && text[i + 1] == '-':
			for i < len(text) && text[i] != '\n' do i += 1
		case ch == '/' && i + 1 < len(text) && text[i + 1] == '*':
			end := strings.index(text[i + 2:], "*/")
			i = end < 0 ? len(text) : i + end + 4
		case ch == '\'' || ch == '"' || ch == '`' || ch == '[':
			close: u8 = ch == '[' ? ']' : ch
			j := i + 1
			for j < len(text) {
				if text[j] == close {
					// A quote written twice is one quote.
					if close != ']' && j + 1 < len(text) && text[j + 1] == close {
						j += 2
						continue
					}
					break
				}
				j += 1
			}
			return Token{i, min(j + 1, len(text))}, true
		case word_char(ch):
			j := i
			for j < len(text) && word_char(text[j]) do j += 1
			return Token{i, j}, true
		case:
			return Token{i, i + 1}, true
		}
	}
	return {}, false
}

@(private = "file")
word_char :: proc(ch: u8) -> bool {
	return ch == '_' || ch == '$' || ch >= '0' && ch <= '9' || ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z' || ch >= 0x80
}

// Past the bracket that opens at `at`, to the one that closes it.
@(private = "file")
past_brackets :: proc(text: string, at: int) -> (end: int, ok: bool) {
	depth := 0
	i := at
	for {
		t := token_from(text, i) or_return
		i = t.to
		switch text[t.from:t.to] {
		case "(": depth += 1
		case ")":
			depth -= 1
			if depth == 0 do return i, true
		}
	}
}

// Where an expression that starts at `at` ends: before the `,`, `)` or word that comes after it, as `desc` or `limit` does, outside its own brackets and
// `case ... end`. Space and a comment after it are left out.
expression_end :: proc(text: string, at: int) -> int {
	depth, cases := 0, 0
	end, i := at, at
	for {
		t, ok := token_from(text, i)
		if !ok do return end
		piece := text[t.from:t.to]
		switch piece {
		case "(":
			depth += 1
		case ")":
			if depth == 0 do return end
			depth -= 1
		case ",", ";":
			if depth == 0 do return end
		case:
			if depth == 0 && word_char(piece[0]) {
				switch strings.to_lower(piece, context.temp_allocator) {
				case "case":
					cases += 1
				case "end":
					if cases == 0 do return end
					cases -= 1
				case "asc", "desc", "nulls", "collate", "limit", "offset", "rows", "range", "groups", "union", "intersect", "except", "having", "window", "order", "from", "where", "group", "returning", "as", "and", "or", "not", "is", "in", "like", "glob", "between", "escape", "filter", "over", "using", "on", "join", "then", "when", "else":
					if cases == 0 do return end
				}
			}
		}
		end, i = t.to, t.to
	}
}

// From a PostgreSQL TypeName's location through its last token, including
// modifiers, array bounds and multiword types, but not a column constraint.
written_type :: proc(text: string, at: int) -> string {
	end := at
	for {
		t, ok := token_from(text, end)
		if !ok do break
		word := strings.to_lower(text[t.from:t.to], context.temp_allocator)
		switch word {
		case "(":
			stop, found := past_brackets(text, t.from)
			if !found do return ""
			end = stop
			continue
		case ",", ")", ";", "constraint", "not", "null", "default", "primary", "unique", "references", "check", "generated", "collate", "using", "compression", "storage":
			return text[at:end]
		}
		end = t.to
	}
	return text[at:end]
}

// A call that starts at `at`, as `sum(x) filter (where y) over (partition by z)`: where its name ends, and where all of it does.
call_end :: proc(text: string, at: int) -> (name_end, end: int, ok: bool) {
	if at < 0 || at >= len(text) do return
	name := token_from(text, at) or_return
	if !word_char(text[name.from]) do return
	open := token_from(text, name.to) or_return
	if text[open.from:open.to] != "(" do return
	end = past_brackets(text, open.from) or_return
	if t, more := token_from(text, end); more && strings.equal_fold(text[t.from:t.to], "filter") {
		bracket := token_from(text, t.to) or_return
		if text[bracket.from:bracket.to] != "(" do return
		end = past_brackets(text, bracket.from) or_return
	}
	if t, more := token_from(text, end); more && strings.equal_fold(text[t.from:t.to], "over") {
		window := token_from(text, t.to) or_return
		end = text[window.from:window.to] == "(" ? (past_brackets(text, window.from) or_return) : window.to
	}
	return name.to, end, true
}
