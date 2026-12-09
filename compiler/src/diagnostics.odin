package sloppy

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:unicode"

Diagnostic :: struct {
	pos:     Pos,
	end:     int,
	message: string,
	help:    string,
	fix:     Fix,
	also:    []Fix, // what has to change with `fix`, elsewhere in the same text, for the program to still compile; `sloppy fix` applies them together
	lint:    string, // the `sloppy lint` rule that found it, which makes it a finding to look at, not an error
	rename:  Fix, // a name proposed for what's between these offsets, offered as an editor rename of it and its uses; `sloppy fix` skips it, as a name is a choice
	// About code made from a query, whose positions are in a text nobody sees: where the query is, which is where it's shown. A fix's
	// offsets would be into that text, so it has none. Zero for anything else.
	moved_to: Pos,
	related:  [dynamic]Related, // other places it's about, shown under it
	// Offsets of what it's about, when it's only said if no other error is between them, as it's likely to come of that one. See
	// `drop_yielding`. Both zero for most.
	yields_to: [2]int,
	syntax:   bool, // found while reading the text, before anything was checked
	broken_rule: bool, // a value written out that breaks its type's rule, which leaves the program of rules as it is: see `run_pending_rules`
}

// Takes out each error that yields to another inside its span, or one around it: a value nobody uses, when what makes it has an error of
// its own, or when it's a branch of what's said to be missing its `return`.
drop_yielding :: proc(file: ^Source_File) {
	kept := 0
	for d, i in file.diagnostics {
		gives_way := false
		if d.yields_to[1] > 0 {
			for other in file.diagnostics {
				if other.yields_to[1] != 0 || other.lint != "" do continue
				inside := other.pos.offset >= d.yields_to[0] && other.pos.offset < d.yields_to[1]
				around := other.pos.offset <= d.yields_to[0] && other.end >= d.yields_to[1]
				if inside || around do gives_way = true
			}
		}
		if gives_way do continue
		file.diagnostics[kept] = file.diagnostics[i]
		kept += 1
	}
	resize(&file.diagnostics, kept)
}

// Another place a diagnostic is about, as where a name was first declared, with a few words saying what's there: "first declared here".
Related :: struct {
	pos:   Pos,
	end:   int,
	label: string,
	file:  ^Source_File, // when it's in another package or a library, whose positions are in their own text; nil for the diagnostic's own
}

// Points a diagnostic at another place as well. `d` can be nil, which is what `report` gives for one said already.
relate :: proc(d: ^Diagnostic, pos: Pos, end: int, label: string, file: ^Source_File = nil) {
	if d == nil || d.moved_to.line != 0 do return
	append(&d.related, Related{pos, end, label, file})
}

// The text a related place's positions are in.
related_file :: proc(file: ^Source_File, r: Related) -> ^Source_File {
	return r.file != nil ? r.file : file
}

// Puts each diagnostic about code made from a query at the query, for showing, once checking is over.
move_to_queries :: proc(file: ^Source_File) {
	for &d in file.diagnostics {
		if d.moved_to.line == 0 do continue
		d.pos, d.end, d.fix, d.related = d.moved_to, d.moved_to.offset + 1, {}, {}
		d.message = fmt.aprintf("in the code made for this query: %s", d.message)
		d.moved_to = {}
	}
}

// When an error has one answer: replace what's between these offsets with `text`. `--machine` reports it, and `sloppy fix` applies it.
Fix :: struct {
	from, to: int,
	text:     string,
	has:      bool,
}

fixed :: proc(d: ^Diagnostic, from, to: int, text: string) {
	if d != nil && d.moved_to.line == 0 do d.fix = Fix{from, to, text, true}
}

// A program. A directory's files are joined into one `text`, each lexed separately from its own start, so a `Pos` still only needs
// an offset: lines stay per file, offsets are unique across the program, and `part_at` finds the file.
Source_File :: struct {
	path:        string,
	text:        string,
	parts:       []Source_Part, // empty for a single file, whose one part is all of `text`
	diagnostics: [dynamic]Diagnostic,
	samples:     [dynamic][2]int, // where each ```slop fence in a comment has its lines, from and to: a `//` that starts a line there isn't a comment
	gave_up:     bool, // nested too deeply to read, so the rest of it wasn't read
	overridden:  []Related, // its project's `Project.overridden`, shown under the first error in it
	made_by:     Related, // for a package a build function made, the `let` that made it, which each of its errors points back to; empty for any other
	internal:    bool, // the prelude's or a standard library's, whose `$x` names are its own: see `tokenize`
	made:        bool, // text the compiler wrote, whose own names are written `$x`: see `tokenize`
}

Source_Part :: struct {
	path:       string,
	start, end: int,
	not_sloppy: bool, // a `.feature` file of the package, whose text errors can point into: see gherkin.odin
}

parts_of :: proc(file: ^Source_File) -> []Source_Part {
	if len(file.parts) > 0 do return file.parts
	return slice.clone([]Source_Part{{path = file.path, start = 0, end = len(file.text)}})
}

// The file holding an offset. Library code has its own Source_File, and so its own offsets.
path_at :: proc(file: ^Source_File, offset: int) -> string {
	path := file.path
	for part in file.parts {
		if part.start > offset do break
		path = part.path
	}
	return path
}

// A program of several files. A newline between files keeps a line from running into the next file.
join_files :: proc(path: string, paths, texts: []string) -> ^Source_File {
	file := new(Source_File)
	file.path = path
	file.parts = make([]Source_Part, len(paths))
	b := strings.builder_make()
	for text, i in texts {
		start := strings.builder_len(b)
		strings.write_string(&b, text)
		file.parts[i] = {path = paths[i], start = start, end = strings.builder_len(b)}
		strings.write_byte(&b, '\n')
	}
	file.text = strings.to_string(b)
	return file
}

report :: proc(file: ^Source_File, pos: Pos, end: int, message: string, help: string = "") -> ^Diagnostic {
	if file.gave_up do return nil
	// Recovering from one mistake can trip over the same spot again; reporting it once is enough.
	for d in file.diagnostics {
		if d.pos.offset == pos.offset && d.message == message do return nil
	}
	phase := current_phase()
	append(&file.diagnostics, Diagnostic{pos = pos, end = end, message = message, help = help, syntax = phase == .Lex || phase == .Parse})
	d := &file.diagnostics[len(file.diagnostics) - 1]
	if file.made_by.label != "" do append(&d.related, file.made_by)
	note_default_taker(d, file)
	return d
}

// A position from a byte offset in a file's text.
pos_of_offset :: proc(text: string, offset: int) -> Pos {
	line, col := 1, 1
	for i in 0 ..< min(offset, len(text)) {
		if text[i] == '\n' {
			line += 1
			col = 1
		} else if text[i] & 0xC0 != 0x80 {
			col += 1
		}
	}
	return Pos{offset, i32(line), i32(col)}
}

// Whether output for a person is coloured, which `main` decides from where it's going. Off for anything that reads it back.
colour_errors := false

@(private = "file")
paint :: proc(b: ^strings.Builder, code, text: string) {
	if !colour_errors {
		strings.write_string(b, text)
		return
	}
	fmt.sbprintf(b, "\x1b[%sm%s\x1b[0m", code, text)
}

// A path as shown to a person: relative to where they are when the file is under it, however it was given, and otherwise as given.
@(private = "file")
shown_path :: proc(path, here: string) -> string {
	if here != "" && here != "/" && len(path) > len(here) + 1 && strings.has_prefix(path, here) && path[len(here)] == '/' do return path[len(here) + 1:]
	return path
}

// A line wider than this is cut to the stretch around the mistake, since a wrapped line puts the marker under something else.
SHOWN_WIDTH :: 110

// How many columns of a terminal a character takes: two for most Chinese, Japanese and Korean and for emoji, none for an accent that goes
// on the one before. A tab is copied as it is, so it lines up whatever its width, and counts as one where a line is cut.
@(private = "file")
char_width :: proc(r: rune) -> int {
	if r == '\t' do return 1
	if unicode.is_grapheme_extend(r) || unicode.is_emoji_modifier(r) do return 0
	return unicode.normalized_east_asian_width(r)
}

@(private = "file")
text_width :: proc(s: string) -> int {
	n := 0
	for r in s do n += char_width(r)
	return n
}

// Shows the line that `from` is on, `line`, with a marker under `from` to `to`, or under one character if that's empty. A long line is cut
// to the stretch around the marker. A marker going on past what's shown ends in `…`, and when it goes on to another line, says which.
@(private = "file")
show_source :: proc(b: ^strings.Builder, file: ^Source_File, line, from, to: int, colour: string, indent := "  ") {
	text := file.text
	if from < 0 || from > len(text) do return
	start := from
	for start > 0 && text[start - 1] != '\n' do start -= 1
	end := from
	for end < len(text) && text[end] != '\n' do end += 1
	continues := to > end
	// A line ending in CRLF is shown without its CR, which a terminal would take as going back to the start of the line.
	if end > start && text[end - 1] == '\r' do end -= 1
	// A byte order mark at the start of a file isn't part of what's written.
	if strings.has_prefix(text[start:], BYTE_ORDER_MARK) && from >= start + len(BYTE_ORDER_MARK) do start += len(BYTE_ORDER_MARK)
	shown := text[start:end]
	at := min(from, end) - start
	stop := clamp(to, from, end) - start
	first, last := 0, len(shown)
	if total := text_width(shown); total > SHOWN_WIDTH {
		width := clamp(text_width(shown[at:stop]), 1, SHOWN_WIDTH)
		left := clamp(text_width(shown[:at]) - (SHOWN_WIDTH - width) / 2, 0, total - SHOWN_WIDTH)
		// Whole characters, from the first at column `left` or after, for as many as fit.
		first = at
		column := 0
		for r, i in shown {
			if i >= at do break
			if column >= left {
				first = i
				break
			}
			column += char_width(r)
		}
		column = 0
		for r, i in shown[first:] {
			column += char_width(r)
			if column > SHOWN_WIDTH {
				last = first + i
				break
			}
		}
	}
	strings.write_string(b, indent)
	if first > 0 do paint(b, "2", "…")
	strings.write_string(b, shown[first:last])
	if last < len(shown) do paint(b, "2", "…")
	strings.write_byte(b, '\n')
	strings.write_string(b, indent)
	if first > 0 do strings.write_byte(b, ' ')
	for r in shown[first:at] {
		if r == '\t' {
			strings.write_byte(b, '\t')
		} else {
			for _ in 0 ..< char_width(r) do strings.write_byte(b, ' ')
		}
	}
	marker := strings.repeat("^", max(text_width(shown[at:max(min(stop, last), at)]), 1), context.temp_allocator)
	if continues {
		marker = fmt.tprintf("%s… to line %d", marker, line + strings.count(text[from:min(to, len(text))], "\n"))
	} else if stop > last {
		marker = fmt.tprintf("%s…", marker)
	}
	paint(b, colour, marker)
	strings.write_byte(b, '\n')
}

// Whether two diagnostics are the same mistake made in more than one place, as a missing name is at each use, which is shown once. What
// they point at as well has to be the same, as it's shown once too.
@(private = "file")
same_mistake :: proc(a, b: Diagnostic) -> bool {
	if a.message != b.message || a.help != b.help || len(a.related) != len(b.related) do return false
	for r, i in a.related {
		s := b.related[i]
		if r.pos.offset != s.pos.offset || r.label != s.label || r.file != s.file do return false
	}
	return true
}

// How many mistakes `format_diagnostics` shows, with those it shows once for several places counted once.
shown_count :: proc(file: ^Source_File) -> int {
	move_to_queries(file)
	count := 0
	outer: for d, i in file.diagnostics {
		for earlier in file.diagnostics[:i] do if same_mistake(earlier, d) do continue outer
		count += 1
	}
	return count
}

// The length of a diagnostic's span in characters, as its column counts them, for `--machine`.
machine_length :: proc(file: ^Source_File, d: Diagnostic) -> int {
	from := clamp(d.pos.offset, 0, len(file.text))
	return max(strings.rune_count(file.text[from:clamp(d.end, from, len(file.text))]), 1)
}

@(private = "file")
sorted_text: string

@(private = "file")
line_start :: proc(text: string, offset: int) -> int {
	if offset > len(text) do return offset
	return strings.last_index_byte(text[:offset], '\n') + 1
}

// file:line:col: error: message, then the line, a marker under the mistake, the other places it's about, each with its line, and any help,
// with an empty line after each. A repeated mistake, as a missing name is at each use, is reported once, with the other places it's made under it.
format_diagnostics :: proc(file: ^Source_File) -> string {
	b := strings.builder_make()
	move_to_queries(file)
	// Checking runs in phases, which would make messages jump around a file and between a directory's files. What comes first usually causes what follows.
	// On one line, a mistake in how it's written comes first, as what checking finds there is most likely because of it.
	sorted_text = file.text
	slice.stable_sort_by(file.diagnostics[:], proc(a, b: Diagnostic) -> bool {
		a_line, b_line := line_start(sorted_text, a.pos.offset), line_start(sorted_text, b.pos.offset)
		if a_line != b_line || a.syntax == b.syntax do return a.pos.offset < b.pos.offset
		return a.syntax
	})
	said := make([]bool, len(file.diagnostics), context.temp_allocator)
	here, _ := os.get_working_directory(context.temp_allocator)
	overridden := file.overridden
	for d, i in file.diagnostics {
		if said[i] do continue
		related := d.related[:]
		if d.lint == "" && len(overridden) > 0 {
			related = slice.concatenate([][]Related{related, overridden}, context.temp_allocator)
			overridden = nil
		}
		colour := d.lint != "" ? "1;33" : "1;31"
		paint(&b, "1", fmt.tprintf("%s:%d:%d:", shown_path(path_at(file, d.pos.offset), here), d.pos.line, d.pos.col))
		strings.write_byte(&b, ' ')
		paint(&b, colour, d.lint != "" ? "lint:" : "error:")
		strings.write_byte(&b, ' ')
		paint(&b, "1", d.message)
		strings.write_byte(&b, '\n')
		show_source(&b, file, int(d.pos.line), d.pos.offset, d.end, colour)
		for r in related {
			in_file := related_file(file, r)
			fmt.sbprintf(&b, "  %s:%d:%d: ", shown_path(path_at(in_file, r.pos.offset), here), r.pos.line, r.pos.col)
			paint(&b, "1;36", r.label)
			strings.write_byte(&b, '\n')
			show_source(&b, in_file, int(r.pos.line), r.pos.offset, r.end, "1;36", "    ")
		}
		if d.help != "" {
			strings.write_string(&b, "  ")
			paint(&b, "1;36", "help:")
			fmt.sbprintf(&b, " %s\n", d.help)
		}
		for other, j in file.diagnostics[i + 1:] {
			if !same_mistake(other, d) do continue
			said[i + 1 + j] = true
			strings.write_string(&b, "  ")
			paint(&b, "1;36", "also at")
			fmt.sbprintf(&b, " %s:%d:%d\n", shown_path(path_at(file, other.pos.offset), here), other.pos.line, other.pos.col)
			show_source(&b, file, int(other.pos.line), other.pos.offset, other.end, colour, "    ")
		}
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b)
}
