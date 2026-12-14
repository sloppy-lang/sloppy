package sloppy

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

// `sloppy fmt`: one style, nothing to configure. It rewrites only what's between tokens: no token is added, removed or changed, line breaks
// stay where they were, and strings and SQL stay byte for byte. So it can't change what a program means, and the output is checked for that
// anyway. What it needs from parsing is marked on the tokens: see `Token`.

INDENT :: "  "

// A file's text in the one style, or false with its mistakes in `file.diagnostics`.
format_source :: proc(file: ^Source_File) -> (out: string, ok: bool) {
	check_source_is_text(file)
	if len(file.diagnostics) > 0 do return "", false
	tokens, comments := parse_for_format(file)
	if len(file.diagnostics) > 0 do return "", false
	out = lay_out(file.text, tokens, comments)
	if !same_tokens(tokens, comments, out, file.internal) {
		report(file, Pos{0, 1, 1}, 1, "`sloppy fmt` would change what this file means, so it's left as it is", "That's a bug in `sloppy fmt`.")
		return "", false
	}
	return out, true
}

@(private = "file")
is_open :: proc(t: Token) -> bool {
	#partial switch t.kind {
	case .LParen, .LBrace, .LBracket: return true
	case .Lt: return t.in_type
	}
	return false
}

@(private = "file")
is_close :: proc(t: Token) -> bool {
	#partial switch t.kind {
	case .RParen, .RBrace, .RBracket: return true
	case .Gt: return t.in_type
	}
	return false
}

// A keyword after a dot is a name: `event.type`. So is one after `fn`, which an interface's method can be called, as in `fn match(self)`.
@(private = "file")
after_dot :: proc(items: []Token, i: int) -> bool {
	return i > 0 && (items[i - 1].kind == .Dot || items[i - 1].kind == .Question_Dot || items[i - 1].kind == .Fn)
}

// Whether what comes next applies to this: it tells `xs[i]` from `in [1]` and `a - b` from `= -b`.
@(private = "file")
ends_value :: proc(items: []Token, i: int) -> bool {
	if items[i].word_keyword do return false
	#partial switch items[i].kind {
	case .Ident, .Int, .Float, .String, .Raw_String, .Char, .True, .False, .RParen, .RBracket, .RBrace, .Question, .Sql_Block, .Literal_Block:
		return true
	case .Gt:
		return items[i].in_type
	}
	return after_dot(items, i)
}

@(private = "file")
is_line_comment :: proc(t: Token) -> bool {
	return strings.has_prefix(t.text, "//")
}

// Whether a space goes between `items[i - 1]` and `items[i]`, on the same line.
@(private = "file")
needs_space :: proc(items: []Token, i: int, a_is_prefix, in_import: bool) -> bool {
	a, b := items[i - 1], items[i]
	if a.kind == .Comment {
		#partial switch b.kind {
		case .Comma, .Semicolon, .RParen, .RBracket: return false
		}
		return !(b.kind == .Gt && b.in_type)
	}
	if b.kind == .Comment do return is_line_comment(b) || (a.kind != .LParen && a.kind != .LBracket && !(a.kind == .Lt && a.in_type))
	if a.kind == .Question && b.kind == .Dot do return true
	// `.Paid { cents, .. }`: the rest of a pattern's fields, which stands apart as a field would.
	if b.kind == .DotDot && (a.kind == .Comma || a.kind == .LBrace) do return true
	if a.kind == .DotDot && b.kind == .RBrace do return true
	#partial switch b.kind {
	case .Comma, .Semicolon, .RParen, .RBracket, .Colon, .Question_Dot, .DotDot, .DotDot_Eq, .Question:
		return false
	}
	#partial switch a.kind {
	case .LParen, .LBracket, .Dot, .Question_Dot, .DotDot, .DotDot_Eq, .At: // `@Order.lines`, where nothing comes between `@` and the path
		return false
	case .Comma, .Semicolon, .Colon:
		return true
	case .LBrace:
		return b.kind != .RBrace
	}
	if b.kind == .RBrace do return true
	if (is_open(a) && a.in_type) || (b.in_type && (b.kind == .Lt || b.kind == .Gt)) do return false
	if a.kind == .Gt && b.kind == .Gt do return false // `>>`, which is two tokens
	if a_is_prefix do return false
	if in_import && (a.kind == .Slash || b.kind == .Slash) do return false
	#partial switch b.kind {
	case .LParen, .LBracket:
		if b.kind == .LParen && a.kind == .String && i >= 2 && items[i - 2].kind == .Ident && (items[i - 2].text == "test" || items[i - 2].text == "step") do return true // `test "name" (timeout: "30s")`, `step "a cart" (cart: Cart)`
		if b.kind == .LBracket && a.kind == .Ident && a.text == "defines" && i >= 3 && items[i - 2].kind == .String && items[i - 3].kind == .Ident && items[i - 3].text == "link" do return true // `link "one.h" defines ["ONE_IMPLEMENTATION"]`
		return a.kind != .Fn && !ends_value(items, i - 1)
	case .Dot:
		// `1 .5` is a field of a number, and `1.5` isn't.
		if a.kind == .Int && !after_dot(items, i - 1) && items[i + 1].kind == .Int do return true
		return !ends_value(items, i - 1)
	}
	return true
}

// How far to indent a line starting with `items[i]`, and whether it starts an item: a statement, an argument, a field. Each open bracket's
// lines go one level past the line that opened it, however many brackets that line opened. A line that carries on an item goes one level
// past the line the item started on, wherever that is, so `(a` and `+ b)` on the next line is indented as `a` and `+ b` would be without
// brackets. In the condition of an `if`, `while`, `for` or `match`, it goes one level more, so it doesn't line up with the block.
@(private = "file")
indent_of :: proc(items: []Token, i: int, stack: []int, chains: []bool, previous: int, item_from: int, in_header: bool) -> (indent: int, starts: bool) {
	inner := len(stack) > 0 ? stack[len(stack) - 1] + 1 : 0
	// A comment goes with what comes after it, unless that closes the bracket it's inside.
	first := i
	for items[first].kind == .Comment do first += 1
	t := items[first]
	if is_close(t) || t.kind == .EOF {
		return first == i && len(stack) > 0 ? stack[len(stack) - 1] : inner, false
	}
	if t.starts_item || previous < 0 do return inner, true
	// `} else {` lines up with its `if`. Any other `else`, as after `let x = value`, carries on the line before.
	if t.kind == .Else && !t.rule_else && items[previous].kind == .RBrace do return inner, false
	// `{ g => g` and a chain after it, which started on the line with the bracket, and is all there is in it.
	if t.kind == .Dot && len(chains) > 0 && chains[len(chains) - 1] do return inner, false
	#partial switch items[previous].kind {
	case .Comma, .Semicolon:
		return inner, true
	}
	if is_open(items[previous]) do return inner, true
	return item_from + (in_header ? 2 : 1), false
}

// Whether the `if`, `while`, `for` or `match` at `i` has a block of its own, as a match arm's guard and `column if` don't.
@(private = "file")
opens_block :: proc(items: []Token, i: int) -> bool {
	depth := 0
	for k := i + 1; k < len(items); k += 1 {
		t := items[k]
		if t.kind == .Comment do continue
		if depth == 0 && t.header_brace do return true
		if depth == 0 && (t.starts_item || t.kind == .Arrow || t.kind == .EOF) do return false
		if is_open(t) {
			depth += 1
		} else if is_close(t) {
			depth -= 1
			if depth < 0 do return false
		}
	}
	return false
}

// A comment's text doesn't change, except for what can't be seen: spaces at the end of a line comment, and a CR at the end of any line.
@(private = "file")
clean_comment :: proc(t: Token) -> string {
	if is_line_comment(t) do return strings.trim_right_space(t.text)
	out, _ := strings.replace_all(t.text, "\r\n", "\n")
	return out
}

// Strings and SQL keep everything but their line endings. A literal block
// also moves with the call. Compare at level zero in `same_tokens`.
@(private = "file")
clean_token :: proc(t: Token, level := 0) -> string {
	if t.kind == .Literal_Block {
		body, _, margin := literal_body(t.text)
		if !strings.contains(t.text, "\n") do return strings.concatenate({"{ ", body, " }"})
		b := strings.builder_make()
		strings.write_string(&b, "{\n")
		pad := strings.repeat(INDENT, level)
		// Keep the final empty line too: it contributes a newline to the text.
		for line in strings.split(body, "\n", context.temp_allocator) {
			// As in parse_string, a blank line shorter than the margin
			// contributes just its line break.
			content := strings.has_prefix(line, margin) ? strings.trim_suffix(line[len(margin):], "\r") : ""
			if content != "" {
				strings.write_string(&b, pad)
				strings.write_string(&b, INDENT)
				strings.write_string(&b, content)
			}
			strings.write_byte(&b, '\n')
		}
		strings.write_string(&b, pad)
		strings.write_byte(&b, '}')
		return strings.to_string(b)
	}
	if t.kind != .String && t.kind != .Raw_String && t.kind != .Sql_Block do return t.text
	out, _ := strings.replace_all(t.text, "\r\n", "\n")
	return out
}

@(private = "file")
lay_out :: proc(text: string, tokens, comments: []Token) -> string {
	Header :: struct {
		depth, indent: int,
	}
	// A `|` of a `cases` table: where the cell before it ends in the output so far, that cell's width in characters, and which column of
	// which table it closes.
	Bar :: struct {
		at, width, table, column: int,
	}
	bars := make([dynamic]Bar)
	cell_from, column, table, table_depth := 0, 0, 0, -1
	items := slice.concatenate([][]Token{tokens, comments})
	slice.stable_sort_by(items, proc(a, b: Token) -> bool {return a.pos.offset < b.pos.offset})
	b := strings.builder_make()
	stack := make([dynamic]int) // for each open bracket, how far the line it should line up with is indented
	chains := make([dynamic]bool) // and whether it's `{ g => g`
	braces := make([dynamic]bool) // and whether it's a `{`
	// For each open bracket, and outside them all, how far the line its item so far started on is indented.
	item_from := make([dynamic]int)
	append(&item_from, 0)
	headers := make([dynamic]Header) // the `if`s and so on still waiting for their `{`
	line_indent := 0
	previous := -1 // the last thing that wasn't a comment
	is_prefix := false
	in_import := false

	for t, i in items {
		if t.kind == .EOF do break
		gap_from := i > 0 ? items[i - 1].end : 0
		breaks := strings.count(text[gap_from:t.pos.offset], "\n")
		is_first_on_line := i == 0 || breaks > 0
		if i > 0 && breaks > 0 {
			strings.write_byte(&b, '\n')
			if breaks > 1 && !is_open(items[i - 1]) && !is_close(t) do strings.write_byte(&b, '\n')
		}
		if is_first_on_line {
			// In a condition, unless a `{` inside it has opened since: `if xs.any(x => {`. A guard's `if`, which has no `{`, is over once
			// its bracket is.
			for len(headers) > 0 && headers[len(headers) - 1].depth > len(stack) do pop(&headers)
			in_header := len(headers) > 0 && headers[len(headers) - 1].depth <= len(stack) && !slice.contains(braces[headers[len(headers) - 1].depth:], true)
			starts: bool
			line_indent, starts = indent_of(items, i, stack[:], chains[:], previous, item_from[len(item_from) - 1], in_header)
			if starts do item_from[len(item_from) - 1] = line_indent
			in_import = false
			for _ in 0 ..< line_indent do strings.write_string(&b, INDENT)
			cell_from, column = strings.builder_len(b), 0
		}
		if t.kind == .Bar {
			at := strings.builder_len(b)
			width := utf8.rune_count(b.buf[cell_from:at])
			// A comment can still make the cell span lines, and then it has no width.
			if strings.contains(string(b.buf[cell_from:at]), "\n") do width = -1
			append(&bars, Bar{at, width, table, column})
			cell_from, column, table_depth = at + 3, column + 1, len(stack)
		}
		if is_first_on_line {
		} else if needs_space(items, i, is_prefix, in_import) {
			strings.write_byte(&b, ' ')
		}
		if t.kind == .Comment {
			strings.write_string(&b, clean_comment(t))
			is_prefix = false
			continue
		}
		strings.write_string(&b, clean_token(t, line_indent))

		#partial switch t.kind {
		case .Bang, .Tilde:
			is_prefix = true
		case .Minus:
			// A line break ends a value before a `-`, except inside `( )` and `[ ]`.
			in_brackets := len(braces) > 0 && !braces[len(braces) - 1]
			is_prefix = (is_first_on_line && !in_brackets) || previous < 0 || !ends_value(items, previous)
		case:
			is_prefix = false
		}
		if t.kind == .Import && !after_dot(items, i) do in_import = true
		if is_open(t) {
			base := line_indent
			// `if a ||\n  b {`: what's in the block lines up with the `if`, not with the line the `{` happens to be on.
			if t.header_brace {
				for len(headers) > 0 && headers[len(headers) - 1].depth > len(stack) do pop(&headers)
				if len(headers) > 0 && headers[len(headers) - 1].depth == len(stack) do base = pop(&headers).indent
			}
			append(&stack, base)
			append(&chains, t.kind == .LBrace && i + 3 < len(items) && items[i + 1].kind == .Ident && items[i + 2].kind == .Arrow && items[i + 3].kind == .Ident && !items[i + 3].newline_before)
			append(&braces, t.kind == .LBrace)
			append(&item_from, line_indent)
		} else if is_close(t) && len(stack) > 0 {
			if len(stack) == table_depth do table, table_depth = table + 1, -1
			pop(&stack)
			pop(&chains)
			pop(&braces)
			pop(&item_from)
		} else if t.kind == .Comma || t.kind == .Semicolon {
			item_from[len(item_from) - 1] = line_indent
		}
		#partial switch t.kind {
		case .If, .While, .For, .Match:
			if !after_dot(items, i) && opens_block(items, i) do append(&headers, Header{len(stack), line_indent})
		}
		previous = i
	}
	if strings.builder_len(b) > 0 do strings.write_byte(&b, '\n')
	return pad_cells(strings.to_string(b), bars[:], table)
}

// A table's bars line up: each cell but a row's last is padded with spaces to the widest in its column. The parser keeps each row on one
// line, so a column's width is never a guess.
@(private = "file")
pad_cells :: proc(text: string, bars: []$Bar, tables: int) -> string {
	if len(bars) == 0 do return text
	widths := make([dynamic]int, context.temp_allocator)
	starts := make([]int, tables + 2, context.temp_allocator) // where each table's columns are in `widths`
	for bar in bars {
		for len(widths) <= starts[bar.table] + bar.column do append(&widths, 0)
		starts[bar.table + 1] = max(starts[bar.table + 1], starts[bar.table] + bar.column + 1)
		widths[starts[bar.table] + bar.column] = max(widths[starts[bar.table] + bar.column], bar.width)
	}
	b := strings.builder_make()
	from := 0
	for bar in bars {
		strings.write_string(&b, text[from:bar.at])
		if bar.width >= 0 {
			for _ in bar.width ..< widths[starts[bar.table] + bar.column] do strings.write_byte(&b, ' ')
		}
		from = bar.at
	}
	strings.write_string(&b, text[from:])
	return strings.to_string(b)
}

// Whether `out` still reads as exactly these tokens and comments, with line breaks in all the same places.
same_tokens :: proc(tokens, comments: []Token, out: string, internal := false) -> bool {
	check := new(Source_File)
	check.text, check.internal = out, internal
	found := make([dynamic]Token)
	again := tokenize(check, out, Pos{0, 1, 1}, &found)
	if len(check.diagnostics) > 0 || len(again) != len(tokens) || len(found) != len(comments) do return false
	for t, i in tokens {
		// Blank lines at the top of a file are the only break that goes away, and nothing depends on them.
		// A table's `|` is the parser's doing: see `Bar`.
		if again[i].kind != (t.kind == .Bar ? .Pipe : t.kind) || clean_token(again[i]) != clean_token(t) || (i > 0 && again[i].newline_before != t.newline_before) do return false
	}
	for n, i in comments {
		if clean_comment(found[i]) != clean_comment(n) do return false
	}
	return true
}

// `sloppy fmt [--check] [PATH | -]`. Exits 1 if a file has a mistake or, with `--check`, isn't formatted.
run_fmt :: proc(args: []string) -> int {
	check := false
	path := ""
	for arg in args {
		if arg == "--check" {
			check = true
		} else if path == "" {
			path = arg
		} else {
			usage()
		}
	}
	if path == "-" do return fmt_stdin(check)

	files: []string
	switch {
	case path == "":
		root := find_project_root(".")
		if root == "" {
			fmt.eprintln("sloppy: there's no `sloppy.scoop` here or above, so there's no project to format. Name a file or directory.")
			return 1
		}
		found := make([dynamic]string)
		append(&found, ..slop_files_under(shown_path(root)))
		append(&found, ..feature_files_of(package_dirs_under(shown_path(root))))
		append(&found, fmt.aprintf("%s/sloppy.scoop", shown_path(root)))
		files = found[:]
	case path_is_dir(path):
		files = every_slop_file_under(path)
	case:
		files = {path}
	}

	status := 0
	for name in files {
		file := new(Source_File)
		file.path, file.text = name, read_source(name)
		out, ok := format_file(file)
		if !ok {
			fmt.eprint(format_diagnostics(file))
			status = 1
		} else if out == file.text {
			continue
		} else if check {
			fmt.println(name)
			status = 1
		} else {
			rewrite(name, out)
		}
	}
	return status
}

// A file's text in the one style for what it is: a `.feature` file's is Gherkin's.
format_file :: proc(file: ^Source_File) -> (out: string, ok: bool) {
	if strings.has_suffix(file.path, ".feature") do return format_feature(file)
	return format_source(file)
}

// Every `.slop` and `.feature` file from a directory down, with the projects inside it, as `fmt DIR` covers whatever's there. Hidden directories, `build`
// and `vendor` are left out: what's in them is made, or someone else's.
@(private = "file")
every_slop_file_under :: proc(root: string) -> []string {
	out := make([dynamic]string)
	walk :: proc(out: ^[dynamic]string, dir: string) {
		append(out, ..slop_files_in(dir))
		append(out, ..feature_files_in(dir, ""))
		entries, err := read_directory(dir, context.allocator)
		if err != nil do return
		names := make([dynamic]string, 0, len(entries))
		for e in entries {
			if e.type == .Directory && !strings.has_prefix(e.name, ".") && e.name != "build" && e.name != "vendor" do append(&names, e.name)
		}
		slice.sort(names[:])
		for name in names do walk(out, fmt.aprintf("%s/%s", strings.trim_right(dir, "/"), name))
	}
	walk(&out, root)
	return out[:]
}

@(private = "file")
fmt_stdin :: proc(check: bool) -> int {
	data, err := os.read_entire_file(os.stdin, context.allocator)
	if err != nil {
		fmt.eprintfln("sloppy: can't read stdin: %s", os.error_string(err))
		return 1
	}
	file := new(Source_File)
	file.path, file.text = "<stdin>", string(data)
	out, ok := format_source(file)
	if !ok {
		fmt.eprint(format_diagnostics(file))
		return 1
	}
	if check {
		if out == file.text do return 0
		fmt.println(file.path)
		return 1
	}
	fmt.print(out)
	return 0
}

// All at once, so a full disk or a crash can't leave half a file. Keeps the file's permissions, and writes through a link rather than over it.
@(private = "file")
rewrite :: proc(path, text: string) {
	target, err := absolute_path(path, context.allocator)
	if err != nil do target = path
	info, stat_err := os.stat(target, context.allocator)
	unfinished := private_name(target)
	if write_err := os.write_entire_file(unfinished, text); write_err != nil {
		fmt.eprintfln("sloppy: can't write %s: %s", unfinished, os.error_string(write_err))
		os.exit(1)
	}
	if stat_err == nil do _ = os.chmod(unfinished, info.mode)
	publish(unfinished, target)
}
