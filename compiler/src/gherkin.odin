package sloppy

import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"

// Gherkin's `.feature` files, with `import std/gherkin`. A package's `step` declarations each have a sentence with `{name}` holes, and every
// line of a scenario in a `.feature` file beside it is bound to the one step whose sentence it matches, once the step's parameters have
// types. Each scenario becomes a `test` whose statements call those steps, written as Sloppy and read back by the parser with every token
// placed in the `.feature` file: a value in a hole sits where it's written there, and the call itself on its line. So the checker's own
// errors about them, as a broken `where` rule or a `${...}` of the wrong type, are said in the `.feature` file without anything here
// knowing about them, and a failed `try` names the line too.
//
// For that, each `.feature` file is a part of its package's text, after the `.slop` files, as another file of a directory is. Its part
// has the package's imports, so a name in a `${...}` means what it would in the package. A program with no `import std/gherkin` never
// gets here: nothing reads a directory for `.feature` files or looks at a step.

// Whether to read `.feature` files at all: for `check`, `test` and an editor, and not for building or running a program, which leaves its
// tests out. `main` says.
features_bound := true

// Whether a package whose steps have no `.feature` file to run is an error, as it is for `sloppy test`, where it would otherwise run
// nothing and say nothing. `check` leaves it, as steps are written before what uses them.
features_required := false

// Steps that nothing runs aren't a mistake, as they're often written before their scenarios. A test run still says so, once, since
// "0 passed" alone reads as if there had been nothing to find.
@(private = "file")
idle_steps_said := false

// What binding found, for `sloppy lint`: whether the package's `.feature` files were read at all, how many scenarios they have, and each
// step a line of one matched.
features_read: bool
scenarios_read: int
steps_bound: map[^Step_Decl]bool

@(private = "file")
warn_of_idle_steps :: proc(file: ^Source_File, at: Pos, what, help: string) {
	if idle_steps_said do return
	idle_steps_said = true
	fmt.eprintfln("%s:%d: warning: %s\n  help: %s", path_at(file, at.offset), at.line, what, help)
}

// A `.feature` file as it was read: lines and what's on them, by byte offset in `text`.
G_Feature :: struct {
	name:       string,
	at, end:    int, // the `Feature:` line
	found:      bool,
	tags:       []G_Tag,
	background: ^G_Scenario,
	scenarios:  [dynamic]^G_Scenario,
}

G_Scenario :: struct {
	name:       string,
	at, end:    int, // its keyword's line
	outline:    bool,
	steps:      [dynamic]^G_Step,
	examples:   [dynamic]^G_Examples,
	background: ^G_Scenario, // a `Rule:`'s own, which comes after the feature's
	tags:       []G_Tag,
	rule_tags:  []G_Tag, // the `Rule:`'s it's under
}

// `@smoke` on the line above a `Feature:`, `Rule:`, scenario or `Examples:`, without its `@`.
G_Tag :: struct {
	name:    string,
	at, end: int,
}

G_Step :: struct {
	keyword: string,
	at, end: int, // its line, from the keyword
	text:    string, // after the keyword
	text_at: int,
	table:   ^G_Table,
	doc:     ^G_Doc,
	lost:    bool, // what was under it was wrong, which has been said, so it isn't bound
}

G_Table :: struct {
	rows: [dynamic][]G_Cell,
}

G_Cell :: struct {
	text:    string, // with `\|`, `\\` and `\n` read
	at, end: int, // without the spaces around it
	escaped: bool, // so `text` isn't what's written at `at`
}

G_Doc :: struct {
	text:    string,
	at, end: int, // its opening `"""`
}

G_Examples :: struct {
	name:    string,
	at, end: int,
	table:   ^G_Table,
	said:    bool, // its table's first row was wrong, which has been said
	tags:    []G_Tag,
}

G_Mistake :: struct {
	at, end:       int,
	message, help: string,
}

STEP_HELP :: "A step starts with `Given`, `When`, `Then`, `And`, `But` or `*`. Words that describe go under `Feature:` or a scenario's name, before its steps."

// Reads a `.feature` file. Everything is English, as `# language:` would choose another. What's wrong is in `mistakes`, and what was read
// around it is kept, so one mistake doesn't hide the rest.
parse_feature :: proc(text: string) -> (f: G_Feature, mistakes: [dynamic]G_Mistake) {
	Last :: enum {
		Nothing,
		Header, // a keyword's line, or the words under it
		Step,
		Row,
		Doc,
	}
	say :: proc(m: ^[dynamic]G_Mistake, at, end: int, message: string, help := "") {
		append(m, G_Mistake{at, end, message, help})
	}
	last := Last.Nothing
	scenario: ^G_Scenario // what a step goes into: a scenario or a background
	rule_background: ^G_Scenario
	in_rule := false
	examples: ^G_Examples
	table: ^G_Table
	doc: ^G_Doc
	doc_step: ^G_Step
	doc_mark := ""
	doc_indent := 0
	doc_lines := make([dynamic]string, context.temp_allocator)
	no_feature_said := false // that the file doesn't start with `Feature:`, which is said once
	lost_table := false // the rows under something said to be wrong, which aren't said to be wrong too
	tags := make([dynamic]G_Tag) // read, for the next keyword's line
	tags_at := -1 // where the first of those is
	rule_tags: []G_Tag
	start := 0
	if strings.has_prefix(text, BYTE_ORDER_MARK) do start = len(BYTE_ORDER_MARK)
	for start < len(text) {
		newline := strings.index_byte(text[start:], '\n')
		line_end := newline < 0 ? len(text) : start + newline
		line := text[start:line_end]
		line_start := start
		start = newline < 0 ? len(text) : line_end + 1
		if strings.has_suffix(line, "\r") do line = line[:len(line) - 1]
		indent := 0
		for indent < len(line) && (line[indent] == ' ' || line[indent] == '\t') do indent += 1
		content := strings.trim_right(line[indent:], " \t")
		at := line_start + indent
		end := at + len(content)

		if doc != nil {
			if content == doc_mark {
				doc.text = strings.join(doc_lines[:], "\n")
				doc_step.doc = doc
				doc = nil
				last = .Doc
				continue
			}
			// Indented as far as its opening mark is what isn't part of it.
			kept := line[min(indent, doc_indent):]
			escaped := doc_mark == `"""` ? `\"\"\"` : "\\`\\`\\`"
			kept, _ = strings.replace_all(kept, escaped, doc_mark)
			append(&doc_lines, kept)
			continue
		}
		if content == "" || content[0] == '#' do continue
		if content[0] != '|' do table, lost_table = nil, false
		if content[0] == '@' {
			if tags_at < 0 do tags_at = at
			rest := content
			for len(rest) > 0 {
				rest = strings.trim_left(rest, " \t")
				if len(rest) == 0 || rest[0] == '#' do break
				word_end := strings.index_any(rest, " \t")
				if word_end < 0 do word_end = len(rest)
				word := rest[:word_end]
				word_at := at + len(content) - len(rest)
				if len(word) < 2 || word[0] != '@' || strings.index_byte(word[1:], '@') >= 0 {
					say(&mistakes, word_at, word_at + len(word), fmt.tprintf("`%s` isn't a tag", word), "A tag is `@` and a word, as `@smoke`, and a line of them holds nothing else.")
				} else {
					append(&tags, G_Tag{word[1:], word_at, word_at + len(word)})
				}
				rest = rest[word_end:]
			}
			continue
		}
		// What tags go on: anything else leaves them on nothing.
		taken, _, is_tagged_line := feature_header(content)
		if len(tags) > 0 && (!is_tagged_line || taken == "Background") {
			say(&mistakes, tags_at, tags[len(tags) - 1].end, "these tags are on nothing", "Put tags on the line above `Feature:`, `Rule:`, a scenario or `Examples:`.")
			clear(&tags)
			tags_at = -1
		}
		took := slice.clone(tags[:])
		clear(&tags)
		tags_at = -1

		if word, rest, is_header := feature_header(content); is_header {
			last = .Header
			if word != "Feature" && !f.found && !no_feature_said {
				say(&mistakes, at, end, "a `.feature` file starts with `Feature:`", "Write `Feature: what it's about` above the rest.")
				no_feature_said = true
			}
			switch word {
			case "Feature":
				if f.found {
					say(&mistakes, at, end, "a `.feature` file has one `Feature:`", "Put the other feature in a file of its own.")
					continue
				}
				f.found, f.name, f.at, f.end = true, rest, at, end
				f.tags = took
			case "Rule":
				in_rule, rule_background, scenario, examples = true, nil, nil, nil
				rule_tags = took
			case "Background":
				scenario = new(G_Scenario)
				scenario.name, scenario.at, scenario.end = rest, at, end
				examples = nil
				if in_rule {
					if rule_background != nil do say(&mistakes, at, end, "a `Rule:` has one `Background:`")
					rule_background = scenario
				} else if len(f.scenarios) > 0 {
					say(&mistakes, at, end, "a `Background:` goes before the first scenario", "Move it up, under `Feature:`.")
				} else if f.background != nil {
					say(&mistakes, at, end, "a feature has one `Background:`", "Put its steps in the first one.")
				} else {
					f.background = scenario
				}
			case "Scenario", "Example", "Scenario Outline", "Scenario Template":
				scenario = new(G_Scenario)
				scenario.name, scenario.at, scenario.end = rest, at, end
				scenario.outline = word == "Scenario Outline" || word == "Scenario Template"
				scenario.background = rule_background
				scenario.tags, scenario.rule_tags = took, rule_tags
				examples = nil
				append(&f.scenarios, scenario)
			case "Examples", "Scenarios":
				if scenario == nil || !scenario.outline {
					say(&mistakes, at, end, fmt.tprintf("`%s:` goes under a `Scenario Outline:`", word), "Write `Scenario Outline:` for a scenario that runs once for each row of its examples.")
					examples = nil
					lost_table = true
					continue
				}
				examples = new(G_Examples)
				examples.name, examples.at, examples.end = rest, at, end
				examples.tags = took
				append(&scenario.examples, examples)
			}
			continue
		}

		if keyword, rest, is_step := step_keyword(content); is_step {
			last = .Step
			if rest == "" {
				say(&mistakes, at, end, fmt.tprintf("a step says something after `%s`", keyword))
				continue
			}
			if !f.found {
				if !no_feature_said do say(&mistakes, at, end, "a `.feature` file starts with `Feature:`", "Write `Feature: what it's about` above the rest.")
				no_feature_said = true
				continue
			}
			if scenario == nil {
				say(&mistakes, at, end, "a step goes under a `Scenario:` or a `Background:`", "Write `Scenario: what it shows` above it.")
				continue
			}
			if examples != nil {
				say(&mistakes, at, end, "a scenario's steps go before its `Examples:`", "Move this line up, above `Examples:`.")
				continue
			}
			step := new(G_Step)
			step.keyword, step.at, step.end = keyword, at, end
			step.text = rest
			step.text_at = end - len(rest)
			append(&scenario.steps, step)
			continue
		}

		if content[0] == '|' {
			if lost_table do continue
			said := len(mistakes)
			row := table_row(text, at, end, &mistakes)
			// A lone `|` is a row with no cells, which no table has, so there's never one with no rows either.
			if len(row) == 0 {
				if len(mistakes) == said do say(&mistakes, at, end, "this row has no cells", "A row is cells between `|`s, as `| apple | 2 |`.")
				if table == nil {
					lost_table = true
					if examples != nil && examples.table == nil do examples.said = true
					if last == .Step && scenario != nil && len(scenario.steps) > 0 do scenario.steps[len(scenario.steps) - 1].lost = true
				}
				continue
			}
			if table == nil {
				if examples != nil && examples.table == nil && last == .Header {
					table = new(G_Table)
					examples.table = table
				} else if last == .Step && scenario != nil && len(scenario.steps) > 0 && scenario.steps[len(scenario.steps) - 1].doc == nil {
					table = new(G_Table)
					scenario.steps[len(scenario.steps) - 1].table = table
				} else {
					say(&mistakes, at, end, "a table goes right under a step, or under `Examples:`")
					lost_table = true
					continue
				}
			}
			if len(table.rows) > 0 && len(row) != len(table.rows[0]) {
				say(&mistakes, at, end, fmt.tprintf("this row has %d cell%s, and the table's first row has %d", len(row), len(row) == 1 ? "" : "s", len(table.rows[0])), "Every row of a table has as many cells as its first.")
				continue
			}
			append(&table.rows, row)
			last = .Row
			continue
		}

		if strings.has_prefix(content, `"""`) || strings.has_prefix(content, "```") {
			if last != .Step || scenario == nil || len(scenario.steps) == 0 {
				say(&mistakes, at, end, "a doc string goes right under a step")
			}
			doc = new(G_Doc)
			doc.at, doc.end = at, at + 3
			doc_mark, doc_indent = content[:3], indent
			doc_step = scenario != nil && len(scenario.steps) > 0 ? scenario.steps[len(scenario.steps) - 1] : new(G_Step)
			clear(&doc_lines)
			continue
		}

		// Words under a keyword's line describe it.
		if last == .Header do continue
		if !f.found {
			if !no_feature_said do say(&mistakes, at, end, "a `.feature` file starts with `Feature:`", "Write `Feature: what it's about` above the rest.")
			no_feature_said = true
			continue
		}
		say(&mistakes, at, end, "this line isn't a step", STEP_HELP)
	}
	if len(tags) > 0 do say(&mistakes, tags_at, tags[len(tags) - 1].end, "these tags are on nothing", "Put tags on the line above `Feature:`, `Rule:`, a scenario or `Examples:`.")
	if doc != nil do say(&mistakes, doc.at, doc.end, fmt.tprintf("this doc string has no `%s` to end it", doc_mark), fmt.tprintf("Put `%s` on a line of its own after its last line.", doc_mark))

	for s in f.scenarios {
		if !s.outline do continue
		if len(s.examples) == 0 {
			say(&mistakes, s.at, s.end, "a `Scenario Outline:` runs once for each row of its `Examples:`, and this one has none", "Add `Examples:` under its steps, with a table whose first row names the `<columns>`.")
			continue
		}
		for e in s.examples {
			if e.table == nil || len(e.table.rows) == 0 {
				if e.said do continue
				say(&mistakes, e.at, e.end, "these `Examples:` have no table", "Put a table under it, whose first row names the `<columns>` its steps use.")
				continue
			}
			// Each `<name>` its steps use is a column, or the scenario would run with the words `<name>` in it.
			for step in s.steps {
				for i := 0; i < len(step.text); i += 1 {
					if step.text[i] != '<' do continue
					close := strings.index_byte(step.text[i:], '>')
					if close <= 1 do continue
					name := step.text[i + 1:i + close]
					if strings.contains_any(name, "<\n") do continue
					found := false
					for cell in e.table.rows[0] do found = found || cell.text == name
					if !found {
						at := step.text_at + i
						columns := make([dynamic]string, context.temp_allocator)
						for cell in e.table.rows[0] do append(&columns, fmt.tprintf("`%s`", cell.text))
						say(&mistakes, at, at + close + 1, fmt.tprintf("`<%s>` isn't a column of the examples at line %d", name, line_of(text, e.at)), fmt.tprintf("Its columns are %s.", strings.join(columns[:], ", ", context.temp_allocator)))
					}
					i += close
				}
			}
		}
	}
	return
}

@(private = "file")
line_of :: proc(text: string, at: int) -> int {
	return strings.count(text[:min(at, len(text))], "\n") + 1
}

@(private = "file")
feature_header :: proc(content: string) -> (word, rest: string, ok: bool) {
	for w in ([]string{"Feature", "Background", "Scenario Outline", "Scenario Template", "Scenario", "Example", "Examples", "Scenarios", "Rule"}) {
		if strings.has_prefix(content, w) && len(content) > len(w) && content[len(w)] == ':' do return w, strings.trim_space(content[len(w) + 1:]), true
	}
	return
}

@(private = "file")
step_keyword :: proc(content: string) -> (word, rest: string, ok: bool) {
	for w in ([]string{"Given", "When", "Then", "And", "But", "*"}) {
		if content == w do return w, "", true
		if strings.has_prefix(content, w) && len(content) > len(w) && (content[len(w)] == ' ' || content[len(w)] == '\t') do return w, strings.trim_space(content[len(w):]), true
	}
	return
}

// `| a | b\|c |`, from its first `|` at `at` to `end`, with each cell's place.
@(private = "file")
table_row :: proc(text: string, at, end: int, mistakes: ^[dynamic]G_Mistake) -> []G_Cell {
	cells := make([dynamic]G_Cell)
	b := strings.builder_make()
	from := at + 1
	escaped := false
	finish :: proc(cells: ^[dynamic]G_Cell, text: string, from, to: int, b: ^strings.Builder, escaped: bool) {
		s, e := from, to
		for s < e && (text[s] == ' ' || text[s] == '\t') do s += 1
		for e > s && (text[e - 1] == ' ' || text[e - 1] == '\t') do e -= 1
		// An empty cell is the room between its `|`s, which is where something goes.
		if s == e do s, e = from, to
		value := escaped ? strings.trim_space(strings.clone(strings.to_string(b^))) : strings.trim_space(text[s:e])
		append(cells, G_Cell{value, s, e, escaped})
		strings.builder_reset(b)
	}
	i := at + 1
	for i < end {
		ch := text[i]
		if ch == '\\' && i + 1 < end {
			switch text[i + 1] {
			case '|': strings.write_byte(&b, '|')
			case '\\': strings.write_byte(&b, '\\')
			case 'n': strings.write_byte(&b, '\n')
			case:
				strings.write_byte(&b, '\\')
				strings.write_byte(&b, text[i + 1])
			}
			escaped = true
			i += 2
			continue
		}
		if ch == '|' {
			finish(&cells, text, from, i, &b, escaped)
			from, escaped = i + 1, false
		} else {
			strings.write_byte(&b, ch)
		}
		i += 1
	}
	if strings.trim_space(text[from:end]) != "" {
		append(mistakes, G_Mistake{from, end, "a table's row ends with `|`", "Put `|` after its last cell, or `\\|` for one inside a cell."})
	}
	return cells[:]
}

// What the checker needs about a `.feature` file: where it is in its package's text, and where each of its lines starts.
Feature_Source :: struct {
	path:    string,
	text:    string,
	base:    int,
	lines:   []int,
	feature: G_Feature,
}

@(private = "file")
place :: proc(src: ^Feature_Source, local: int) -> Pos {
	local := clamp(local, 0, len(src.text))
	lo, hi := 0, len(src.lines) - 1
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if src.lines[mid] <= local do lo = mid
		else do hi = mid - 1
	}
	from := src.lines[lo]
	// A byte order mark before the first line isn't a column.
	if lo == 0 && strings.has_prefix(src.text, BYTE_ORDER_MARK) && local >= len(BYTE_ORDER_MARK) do from = len(BYTE_ORDER_MARK)
	return Pos{src.base + local, i32(lo + 1), i32(1 + strings.rune_count(src.text[from:local]))}
}

// A line of a `.feature` file and the step it runs: where the line's words are in the package's text, after its `Given` or `When`. The
// checker needs none of this, as the call is all it sees. An editor does, to go from the line to the step and back, since nothing in
// the line is the step's name. A line of a `Background` or an outline is bound once for each scenario it's in, and is here each time.
Step_Line :: struct {
	offset, length: int,
	step:           ^Step_Decl,
}

// A step's sentence, in pieces: words to match as they are, and `{name}` holes.
Step_Piece :: struct {
	text: string, // the words, or empty for a hole
	hole: string,
	at:   int, // in the sentence, where the piece starts
}

Step_Input :: enum {
	Hole, // read from what the line says there
	Fixture, // `use(name)`
	Table,
	Doc,
	Named, // what an earlier line of the scenario named
}

Step_Param :: struct {
	input: Step_Input,
	piece: int, // its hole's piece
	type:  ^Type,
	name:  string,
}

Step :: struct {
	decl:     ^Step_Decl,
	fn:       ^Fn_Info,
	pieces:   []Step_Piece,
	params:   []Step_Param,
	takes:    Step_Input, // `.Table` or `.Doc` if it takes either, and `.Hole` if neither
	names:    int, // the piece of the hole that names what it gives, or -1
	result:   bool, // it gives a `Result`, so a call is `try`
	gives:    ^Type, // what it gives, if anything, from inside its `Result`
	ok:       bool,
	sentence: string, // as it's shown, trimmed
}

// Where a step's sentence has a character, as the sentence is on one line inside its quotes.
@(private = "file")
sentence_pos :: proc(s: ^Step_Decl, k: int) -> Pos {
	return Pos{s.pos.offset + 1 + k, s.pos.line, s.pos.col + 1 + i32(strings.rune_count(s.sentence[:k]))}
}

@(private = "file")
is_word_start :: proc(ch: u8) -> bool {
	return ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z' || ch == '_'
}

@(private = "file")
is_word_char :: proc(ch: u8) -> bool {
	return is_word_start(ch) || ch >= '0' && ch <= '9'
}

// A name, as a hole's or one a scenario gives a value: a letter or `_`, then letters, digits and `_`.
@(private = "file")
is_name_word :: proc(text: string) -> bool {
	if len(text) == 0 || !is_word_start(text[0]) do return false
	for ch in transmute([]u8)text do if !is_word_char(ch) do return false
	return true
}

@(private = "file")
step_pieces :: proc(s: ^Step_Decl) -> (pieces: []Step_Piece, ok: bool) {
	out := make([dynamic]Step_Piece)
	text := s.sentence
	ok = true
	bad :: proc(s: ^Step_Decl, from, to: int, message, help: string) {
		report(c.file, sentence_pos(s, from), sentence_pos(s, to).offset, message, help)
	}
	if strings.trim_space(text) == "" {
		report(c.file, s.pos, s.end, "a step's sentence says something", "Write what a line of a scenario says, as `step \"an empty cart\" { ... }`.")
		return nil, false
	}
	if at := strings.index_any(text, "\\$"); at >= 0 {
		bad(s, at, at + 1, "a step's sentence is plain words and `{name}` holes", "Take this out: nothing in a sentence is read specially but a hole.")
		return nil, false
	}
	words_from := 0
	for i := 0; i < len(text); i += 1 {
		if text[i] == '}' {
			bad(s, i, i + 1, "this `}` closes no hole", "A hole is a name in braces, as `{count}`.")
			ok = false
			continue
		}
		if text[i] != '{' do continue
		close := strings.index_byte(text[i:], '}')
		if close < 0 {
			bad(s, i, len(text), "this hole isn't closed", "End it with `}`, as in `{count}`.")
			return nil, false
		}
		name := text[i + 1:i + close]
		if !is_name_word(name) {
			bad(s, i, i + close + 1, fmt.tprintf("`{{%s}}` isn't a hole: a hole is a name in braces", name), "Write a parameter's name, as `{count}`.")
			ok = false
			i += close
			words_from = i + 1
			continue
		}
		if i > words_from {
			append(&out, Step_Piece{text = text[words_from:i], at = words_from})
		} else if len(out) > 0 && out[len(out) - 1].hole != "" {
			bad(s, i, i + close + 1, "two holes side by side can't tell where one ends", "Put a word or a space between them.")
			ok = false
		}
		twice := false
		for p in out do twice = twice || p.hole == name
		if twice {
			bad(s, i, i + close + 1, fmt.tprintf("`{{%s}}` is in this sentence twice", name), "Give each hole a name of its own.")
			ok = false
			append(&out, Step_Piece{text = text[i:i + close + 1], at = i})
		} else {
			append(&out, Step_Piece{hole = name, at = i})
		}
		i += close
		words_from = i + 1
	}
	if words_from < len(text) do append(&out, Step_Piece{text = text[words_from:], at = words_from})
	// A line is trimmed, so the sentence is too.
	if len(out) > 0 && out[0].hole == "" do out[0].text = strings.trim_left_space(out[0].text)
	if len(out) > 0 && out[len(out) - 1].hole == "" do out[len(out) - 1].text = strings.trim_right_space(out[len(out) - 1].text)
	kept := 0
	for piece in out {
		if piece.hole == "" && piece.text == "" do continue
		out[kept] = piece
		kept += 1
	}
	return out[:kept], ok
}

@(private = "file")
unwrap_option :: proc(t: ^Type) -> (^Type, bool) {
	t := prune(t)
	if t != nil && t.kind == .Named && t.info == option_info && len(t.args) == 1 do return prune(t.args[0]), true
	return t, false
}

@(private = "file")
is_record_type :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Named && t.info.kind == .Record && !t.info.is_tuple
}

@(private = "file")
is_list_type :: proc(t: ^Type) -> (^Type, bool) {
	t := prune(t)
	if t != nil && t.kind == .Named && t.info == list_info && len(t.args) == 1 do return prune(t.args[0]), true
	return nil, false
}

@(private = "file")
field_change_of :: proc(t: ^Type) -> (^Type, bool) {
	t := prune(t)
	if t != nil && t.kind == .Named && t.info.is_prelude && t.info.name == "FieldChange" && len(t.args) == 1 do return prune(t.args[0]), true
	return nil, false
}

// The `C` of a `NestedChange<C>`, a change of a record that can be missing.
@(private = "file")
nested_change_of :: proc(t: ^Type) -> (^Type, bool) {
	t := prune(t)
	if t != nil && t.kind == .Named && t.info.is_prelude && t.info.name == "NestedChange" && len(t.args) == 1 do return prune(t.args[0]), true
	return nil, false
}

// Whether it's a `changes T`, or one made for a record inside one, as `UpdateUserAddress`.
@(private = "file")
is_change_type :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Named && t.info.type_decl != nil && t.info.type_decl.derived != nil && t.info.type_decl.derived.changes
}

// What a path goes on into: past an optional, a `FieldChange` and a `NestedChange`'s `.Merge`, as a header names the record's own fields.
@(private = "file")
inside :: proc(t: ^Type) -> ^Type {
	t := prune(t)
	for _ in 0 ..< 8 {
		if inner, ok := unwrap_option(t); ok {
			t = inner
		} else if inner, ok := field_change_of(t); ok {
			t = inner
		} else if inner, ok := nested_change_of(t); ok {
			t = inner
		} else {
			break
		}
	}
	return t
}

// Each path a change can set, as `address.city`, for saying what it can when a header names something else.
@(private = "file")
settable_paths :: proc(t: ^Type, prefix: string, out: ^[dynamic]string, depth := 0) {
	if depth > 8 do return
	for f in record_fields(prune(t)) {
		inner := prune(f.type)
		if nested, ok := nested_change_of(inner); ok do inner = nested
		if is_change_type(inner) {
			settable_paths(inner, fmt.tprintf("%s%s.", prefix, f.name), out, depth + 1)
		} else {
			append(out, fmt.tprintf("`%s%s`", prefix, f.name))
		}
	}
}

@(private = "file")
is_enum_type :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || t.kind != .Named || t.info.kind != .Union || len(t.info.variants) == 0 do return false
	for v in t.info.variants do if len(v.fields) > 0 || len(v.payload) > 0 do return false
	return true
}

@(private = "file")
record_fields :: proc(t: ^Type) -> []Field {
	t := prune(t)
	out := make([]Field, len(t.info.fields))
	for f, i in t.info.fields do out[i] = Field{f.name, subst(f.type, t.info.params, t.args), f.is_var, f.default}
	return out
}

// Whether text on a line can be read as one, which is what a hole and a table's cell need.
@(private = "file")
readable :: proc(t: ^Type, depth := 0) -> bool {
	t := prune(t)
	if t == nil || depth > 8 do return false
	if t.kind == .Prim do return true
	if inner, is_option := unwrap_option(t); is_option do return readable(inner, depth + 1)
	if inner, is_change := field_change_of(t); is_change do return readable(inner, depth + 1)
	if t.kind != .Named do return false
	if t.info.kind == .Distinct && t.info.base != nil do return readable(subst(t.info.base, t.info.params, t.args), depth + 1)
	return is_enum_type(t)
}

// Whether `text` can be read as a `t`, as `text_as` says, without making anything: matching asks this at many places in a line.
@(private = "file")
text_fits :: proc(t: ^Type, text: string, depth := 0) -> bool {
	t := prune(t)
	if t == nil || depth > 8 do return false
	if inner, is_change := field_change_of(t); is_change do return text_fits(inner, text, depth + 1)
	if inner, is_option := unwrap_option(t); is_option do return text_fits(inner, text, depth + 1)
	if t.kind == .Prim {
		#partial switch t.prim {
		case .Float, .F32, .Decimal: return is_number_text(text, true)
		case .Bool: return text == "true" || text == "false"
		case .String: return true
		case .Char: return strings.rune_count(text) == 1
		case: return is_number_text(text, false)
		}
	}
	if t.kind == .Named && t.info.kind == .Distinct && t.info.base != nil do return text_fits(subst(t.info.base, t.info.params, t.args), text, depth + 1)
	if is_enum_type(t) {
		word := unquoted(text)
		for v in t.info.variants do if strings.equal_fold(v.name, word) do return true
	}
	return false
}

// The Sloppy that `text` is, read as a `t`, or why it can't be and what to write. A type made of itself, as a broken `type Age(years: Age(...` is,
// is read no deeper than `text_fits` reads one, where it would otherwise go on until the stack ran out.
@(private = "file")
text_as :: proc(t: ^Type, text: string, depth := 0) -> (code, why, help: string) {
	t := prune(t)
	if t == nil || depth > 8 do return "", "can't be read as a type made of itself", "Give the type something other than itself to hold."
	if inner, is_change := field_change_of(t); is_change {
		inner_code, inner_why, inner_help := text_as(inner, text, depth + 1)
		if inner_why != "" do return "", inner_why, inner_help
		return fmt.tprintf(".Set(%s)", inner_code), "", ""
	}
	if inner, is_option := unwrap_option(t); is_option do return text_as(inner, text, depth + 1)
	if t.kind == .Prim {
		#partial switch t.prim {
		case .Float, .F32, .Decimal:
			if is_number_text(text, true) do return text, "", ""
			return "", "isn't a number", "Write a number, as `2.5`."
		case .Bool:
			if text == "true" || text == "false" do return text, "", ""
			return "", "isn't `true` or `false`", "Write `true` or `false`."
		case .String:
			return quoted(unquoted(text)), "", ""
		case .Char:
			if strings.rune_count(text) == 1 do return char_literal(text), "", ""
			return "", "isn't one character", "Write one character."
		case:
			if is_number_text(text, false) do return text, "", ""
			return "", "isn't a whole number", "Write a whole number, as `3`."
		}
	}
	if t.kind == .Named && t.info.kind == .Distinct && t.info.base != nil {
		inner_code, inner_why, inner_help := text_as(subst(t.info.base, t.info.params, t.args), text, depth + 1)
		if inner_why != "" do return "", inner_why, inner_help
		return fmt.tprintf("%s(%s)", qualified_name(t.info), inner_code), "", ""
	}
	if is_enum_type(t) {
		names := make([dynamic]string, context.temp_allocator)
		for v in t.info.variants {
			if strings.equal_fold(v.name, unquoted(text)) do return fmt.tprintf(".%s", v.name), "", ""
			append(&names, fmt.tprintf("`%s`", v.name))
		}
		return "", fmt.tprintf("isn't one of `%s`'s variants", type_name(t)), fmt.tprintf("Write one of %s.", strings.join(names[:], ", ", context.temp_allocator))
	}
	return "", fmt.tprintf("can't be read as a `%s`", type_name(t)), "Write `${...}` around a Sloppy expression for it."
}

@(private = "file")
is_number_text :: proc(text: string, fraction: bool) -> bool {
	s := text
	if strings.has_prefix(s, "-") do s = s[1:]
	digits, point, exponent := 0, false, false
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		switch {
		case ch >= '0' && ch <= '9': digits += 1
		case ch == '_' && digits > 0 && i + 1 < len(s) && s[i + 1] >= '0' && s[i + 1] <= '9':
		case ch == '.' && fraction && !point && !exponent && digits > 0 && i + 1 < len(s) && s[i + 1] >= '0' && s[i + 1] <= '9': point = true
		case (ch == 'e' || ch == 'E') && fraction && !exponent && digits > 0 && i + 1 < len(s):
			exponent = true
			if s[i + 1] == '-' || s[i + 1] == '+' do i += 1
			if i + 1 >= len(s) do return false
		case: return false
		}
	}
	return digits > 0
}

// `"Alice"` or `'Alice'` on a line is the text `Alice`, as Cucumber's `{string}` reads it, with `\"`, `\'` and `\\` read as the character.
@(private = "file")
unquoted :: proc(text: string) -> string {
	if len(text) < 2 || quote_end(text, 0) != len(text) do return text
	if strings.index_byte(text, '\\') < 0 do return text[1:len(text) - 1]
	b := strings.builder_make()
	for i := 1; i < len(text) - 1; i += 1 {
		if text[i] == '\\' && i + 1 < len(text) - 1 && strings.index_byte(`"'\`, text[i + 1]) >= 0 do i += 1
		strings.write_byte(&b, text[i])
	}
	return strings.to_string(b)
}

// Where a quoted value that starts at `at` ends, after its closing quote, or -1 if it isn't quoted or isn't closed.
@(private = "file")
quote_end :: proc(text: string, at: int) -> int {
	if at >= len(text) || text[at] != '"' && text[at] != '\'' do return -1
	for i := at + 1; i < len(text); i += 1 {
		if text[i] == '\\' {
			i += 1
		} else if text[i] == text[at] {
			return i + 1
		}
	}
	return -1
}

@(private = "file")
char_literal :: proc(text: string) -> string {
	switch text {
	case "'": return `'\''`
	case "\\": return `'\\'`
	case "\n": return `'\n'`
	case "\t": return `'\t'`
	}
	return fmt.aprintf("'%s'", text)
}

// "an `int`" or "a `Color`", for a message.
@(private = "file")
a_type :: proc(t: ^Type) -> string {
	name := type_name(t)
	return fmt.tprintf("%s `%s`", len(name) > 0 && strings.index_byte("aeiouAEIOU", name[0]) >= 0 ? "an" : "a", name)
}

// `${...}` in a hole or a cell is Sloppy, checked against what it goes into.
@(private = "file")
is_expression_text :: proc(text: string) -> bool {
	return len(text) >= 3 && strings.has_prefix(text, "${") && strings.has_suffix(text, "}")
}

// What the fixture of this name provides, if there's one: what's in the `Ok` of what it gives, for one of a test's or the whole run's.
@(private = "file")
fixture_provides :: proc(name: string) -> (provided: ^Type, is_fixture: bool) {
	f, ok := c.pkg.fns[name]
	if !ok || !f.decl.is_fixture do f, ok = c.pkg.fns[fmt.tprintf("$fixture_use_%s", name)]
	if !ok || !f.decl.is_fixture do return nil, false
	ret := prune(f.ret)
	if ret != nil && ret.kind == .Named && ret.info == result_info && len(ret.args) > 0 do return prune(ret.args[0]), true
	return nil, true
}

// What a step takes and gives, checked against its sentence. A mistake here is said at the declaration, and the step matches no line.
@(private = "file")
read_step :: proc(s: ^Step_Decl) -> ^Step {
	step := new(Step)
	step.decl, step.names, step.takes = s, -1, .Hole
	step.sentence = strings.trim_space(s.sentence)
	step.fn = c.pkg.fns[s.fn.name]
	if step.fn == nil || step.fn.decl != s.fn do return step
	pieces, ok := step_pieces(s)
	step.pieces = pieces
	f := step.fn
	// One with no return type ends with `return Ok()`, and what it can fail with isn't known until its body is checked.
	if s.fn.ret == nil {
		step.result = true
	} else if ret := prune(f.ret); ret != nil {
		if ret.kind == .Named && ret.info == result_info && len(ret.args) > 0 {
			step.result = true
			ret = prune(ret.args[0])
		}
		if ret != nil && ret.kind != .Void && ret.kind != .Poison do step.gives = ret
	}
	step.params = make([]Step_Param, len(f.params))
	for p, i in f.params {
		decl := s.fn.args[i]
		param := Step_Param{input = .Hole, piece = -1, type = p.type, name = p.name}
		for piece, k in pieces do if piece.hole == p.name do param.piece = k
		t := prune(p.type)
		if t == nil || t.kind == .Poison {
			ok = false
		} else if param.piece >= 0 {
			// What can't be read from text is a value an earlier line of the scenario named.
			if !readable(t) do param.input = .Named
		} else if provided, is_fixture := fixture_provides(p.name); is_fixture {
			param.input = .Fixture
			if provided != nil && provided.kind != .Poison && !types_equal(provided, t) {
				at, end := decl.pos, decl.end
				if decl.type != nil do at, end = decl.type.pos, decl.type.end
				report(c.file, at, end, fmt.tprintf("`%s` is a fixture that provides %s, and this step takes it as %s", p.name, a_type(provided), a_type(t)), fmt.tprintf("Write `%s: %s`, or give the parameter another name.", p.name, type_name(provided)))
				ok = false
			}
		} else if i == len(f.params) - 1 && prune(t).kind == .Prim && prune(t).prim == .String {
			param.input, step.takes = .Doc, .Doc
		} else if element, is_list := is_list_type(t); i == len(f.params) - 1 && (is_record_type(t) || is_list && is_record_type(element)) {
			param.input, step.takes = .Table, .Table
		} else {
			report(c.file, decl.pos, decl.end, fmt.tprintf("`%s` is neither a hole in this step's sentence nor a fixture", p.name), fmt.tprintf("Write `{{%s}}` in the sentence, or name it after a fixture. A table or a doc string goes to the last parameter, as a record, a `List` of records or a `string`.", p.name))
			ok = false
		}
		step.params[i] = param
	}
	for piece, k in pieces {
		if piece.hole == "" do continue
		taken := false
		for p in step.params do taken = taken || p.piece == k
		if taken do continue
		if step.gives != nil && step.names < 0 {
			step.names = k
			continue
		}
		at := sentence_pos(s, piece.at)
		help := fmt.tprintf("Add a parameter `%s: string`, or take `{{%s}}` out of the sentence.", piece.hole, piece.hole)
		if step.gives != nil do help = fmt.tprintf("Add a parameter `%s: string`. One hole of a step that gives a value can name it, and `{{%s}}` is the second.", piece.hole, piece.hole)
		report(c.file, at, at.offset + len(piece.hole) + 2, fmt.tprintf("`{{%s}}` is no parameter of this step", piece.hole), help)
		ok = false
	}
	step.ok = ok
	return step
}

// Binds the `.feature` files of the package being tested to its steps, and adds a test for each scenario. Called once its declarations
// have types, before any body is checked.
bind_features :: proc(pkg: ^Package) {
	ast := pkg.ast
	imports_it := make(map[int]bool, context.temp_allocator)
	for d in ast.imports do if d.path == "std/gherkin" do imports_it[part_index(pkg.file, d.pos.offset)] = true
	for s in ast.steps {
		if imports_it[part_index(pkg.file, s.pos.offset)] do continue
		report(pkg.file, s.pos, s.end, "a `step` comes with `import std/gherkin`", "Add `import std/gherkin` to the top of this file.")
	}
	if len(imports_it) == 0 || pkg != c.root || !features_bound do return

	steps := make([dynamic]^Step)
	for s in ast.steps do append(&steps, read_step(s))

	// Every file is one of the package's, and the `.feature` files beside a single file are the ones with its name.
	dir, single := pkg.file.path, ""
	if !path_is_dir(dir) {
		single = strings.trim_suffix(filepath.base(dir), ".slop")
		// `cart.slop` is in the directory that's here, which `filepath.dir` calls "".
		dir = filepath.dir(dir)
		if dir == "" do dir = "."
	}
	paths := feature_files_in(dir, single)
	features_read = true
	if len(paths) == 0 {
		if features_required && len(steps) > 0 {
			beside := single != "" ? fmt.tprintf("`%s.feature` beside `%s.slop`", single, single) : fmt.tprintf("a `.feature` file in `%s`", dir)
			warn_of_idle_steps(pkg.file, steps[0].decl.pos, "no `.feature` file is beside these steps, so there's no scenario to run", fmt.tprintf("Put the scenarios in %s.", beside))
		}
		return
	}

	file := pkg.file
	real_parts := len(parts_of(file))
	merged := File_Imports{}
	for imports in pkg.imports {
		append(&merged.qualified, ..imports.qualified[:])
		append(&merged.listed, ..imports.listed[:])
		append(&merged.stars, ..imports.stars[:])
	}
	sources := make([dynamic]^Feature_Source)
	for path in paths {
		text := read_source(path)
		src := new(Feature_Source)
		src.path, src.text = path, text
		src.base = add_part(file, path, text)
		lines := make([dynamic]int)
		append(&lines, 0)
		for ch, i in transmute([]u8)text do if ch == '\n' do append(&lines, i + 1)
		src.lines = lines[:]
		append(&sources, src)
	}
	pkg.imports = slice.concatenate([][]File_Imports{pkg.imports[:real_parts], make([]File_Imports, len(sources))})
	for i in 0 ..< len(sources) do pkg.imports[real_parts + i] = merged

	b := Binder{steps = steps[:]}
	for q in merged.qualified do if q.pkg != nil && q.pkg.lib != nil && q.pkg.lib.name == "gherkin" do b.gherkin = q.name
	used := make(map[string]int)
	for src in sources {
		feature, mistakes := parse_feature(src.text)
		src.feature = feature
		for m in mistakes do report(file, place(src, m.at), src.base + m.end, m.message, m.help)
		b.src = src
		for run in scenario_runs(src, &used) do bind_scenario(&b, run)
	}
	scenarios_read = len(b.runs)
	pkg.step_lines = b.lines
	if len(b.runs) == 0 {
		if features_required && len(steps) > 0 {
			names := make([dynamic]string, context.temp_allocator)
			for src in sources do append(&names, fmt.tprintf("`%s`", filepath.base(src.path)))
			warn_of_idle_steps(pkg.file, steps[0].decl.pos, "no scenario runs these steps", fmt.tprintf("Write a `Scenario:` in %s.", strings.join(names[:], ", ", context.temp_allocator)))
		}
		return
	}
	made := parse_placed(file, place_tokens(&b))
	// The names are put on after, as written in Sloppy they'd be read as a string's escapes and `${...}`.
	for d, i in made.tests {
		if i < len(b.runs) do d.name, d.tags, d.skipped = b.runs[i].name, b.runs[i].tags, b.runs[i].skipped
		d.from_feature = true
		append(&ast.tests, d)
	}
}

// A test a `.feature` file makes: a scenario, or an outline with one row of its examples.
Scenario_Run :: struct {
	scenario: ^G_Scenario,
	values:   map[string]^G_Cell, // an outline's row, by its column's name
	name:     string,
	tags:     []string, // its feature's, its rule's, its own and its examples', each once, without `@`
	skipped:  string, // why it's skipped, when `@skip` is one of those: the nearest says where
}

// The tests a `.feature` file makes, in order, each with the name it runs as: `Feature: Scenario`, an outline's values after that, and
// ` (2)` after a name that's been had. `used` counts names across a package's files, which `plan_test_layers` reads in the same order.
scenario_runs :: proc(src: ^Feature_Source, used: ^map[string]int) -> []Scenario_Run {
	out := make([dynamic]Scenario_Run)
	f := src.feature
	// Each tag once, in the order they're further in, so the last `@skip` is the nearest.
	tagged :: proc(src: ^Feature_Source, groups: ..[]G_Tag) -> (names: []string, skipped: string) {
		out := make([dynamic]string)
		for group in groups {
			for tag in group {
				if tag.name == "skip" do skipped = fmt.aprintf("skipped by `@skip` at %s:%d", src.path, line_of(src.text, tag.at))
				if !slice.contains(out[:], tag.name) do append(&out, tag.name)
			}
		}
		return out[:], skipped
	}
	for s in f.scenarios {
		title := s.name != "" ? s.name : fmt.tprintf("line %d", line_of(src.text, s.at))
		if f.name != "" do title = fmt.tprintf("%s: %s", f.name, title)
		if !s.outline {
			tags, skipped := tagged(src, f.tags, s.rule_tags, s.tags)
			append(&out, Scenario_Run{s, nil, test_name(title, used), tags, skipped})
			continue
		}
		for e in s.examples {
			tags, skipped := tagged(src, f.tags, s.rule_tags, s.tags, e.tags)
			if e.table == nil || len(e.table.rows) == 0 do continue
			header := e.table.rows[0]
			for row in e.table.rows[1:] {
				values := make(map[string]^G_Cell)
				shown := make([dynamic]string, context.temp_allocator)
				for &cell, i in row {
					values[header[i].text] = &cell
					append(&shown, fmt.tprintf("%s: %s", header[i].text, cell.text))
				}
				append(&out, Scenario_Run{s, values, test_name(fmt.tprintf("%s (%s)", title, strings.join(shown[:], ", ", context.temp_allocator)), used), tags, skipped})
			}
		}
	}
	return out[:]
}

// A test's name, with ` (2)` after one that's been had. It's said on a line of its own, so a tab or another control character in it is a space.
@(private = "file")
test_name :: proc(name: string, used: ^map[string]int) -> string {
	b := strings.builder_make()
	for r in name {
		if r < ' ' || r == 0x7F {
			strings.write_byte(&b, ' ')
		} else {
			strings.write_rune(&b, r)
		}
	}
	clean := strings.to_string(b)
	count := used[clean]
	used[clean] = count + 1
	return count == 0 ? clean : fmt.aprintf("%s (%d)", clean, count + 1)
}

// The scenarios' test names in a `.feature` file, as `bind_features` names them, for choosing a project's packages before any is checked.
// `used` is shared by a package's files, read in the order `feature_files_in` gives them.
scenario_test_names :: proc(path, text: string, used: ^map[string]int) -> []Scenario_Run {
	feature, _ := parse_feature(text)
	src := &Feature_Source{path = path, text = text, feature = feature}
	return scenario_runs(src, used)
}

// Whether `--tag` and `--except-tag` choose a test with these tags: one of `--tag`'s, if any are given, and none of `--except-tag`'s. A test
// written by hand has no tags, so it's left out by `--tag`.
tags_choose :: proc(tags: []string) -> bool {
	for name in test_except_tags do if slice.contains(tags, name) do return false
	if len(test_tags) == 0 do return true
	for name in test_tags do if slice.contains(tags, name) do return true
	return false
}

// What's said when `--only`, `--tag` and `--except-tag` together choose no test, naming each that was given. It's an error, as a run asked for
// something that runs nothing mustn't pass. A tag no scenario has is most likely a typo, so the help offers the nearest that's there.
nothing_chosen :: proc(known: map[string]bool) -> (message, help: string) {
	listed :: proc(words: []string) -> string {
		if len(words) <= 1 do return strings.join(words, "")
		return fmt.tprintf("%s and %s", strings.join(words[:len(words) - 1], ", ", context.temp_allocator), words[len(words) - 1])
	}
	tagged :: proc(names: []string) -> string {
		shown := make([dynamic]string, context.temp_allocator)
		for name in names do append(&shown, fmt.tprintf("`@%s`", name))
		return len(names) == 1 ? fmt.tprintf("the tag %s", shown[0]) : fmt.tprintf("one of the tags %s", strings.join(shown[:], ", ", context.temp_allocator))
	}
	has := make([dynamic]string, context.temp_allocator)
	if test_filter != "" do append(&has, fmt.tprintf("`%s` in its name", test_filter))
	if len(test_tags) > 0 do append(&has, tagged(test_tags[:]))
	switch {
	case len(has) > 0 && len(test_except_tags) > 0: message = fmt.tprintf("no test has %s without %s", listed(has[:]), tagged(test_except_tags[:]))
	case len(has) > 0: message = fmt.tprintf("no test has %s", listed(has[:]))
	case: message = fmt.tprintf("every test has %s, which `--except-tag` leaves out", tagged(test_except_tags[:]))
	}
	names := make([dynamic]string, context.temp_allocator)
	for name in known do append(&names, name)
	slice.sort(names[:])
	for asked in slice.concatenate([][]string{test_tags[:], test_except_tags[:]}, context.temp_allocator) {
		if asked in known do continue
		close := closest_name(asked, names[:])
		help = fmt.tprintf("No scenario has the tag `@%s`.%s", asked, close != "" ? fmt.tprintf(" Did you mean `@%s`?", close) : "")
		return
	}
	if (test_filter != "" ? 1 : 0) + len(test_tags) + len(test_except_tags) > 1 do help = "Together these leave out every test. Leave one out to see what's there."
	return
}

// The `.feature` files of a directory, sorted, or with a single file's name, as `cart.feature` and `cart.checkout.feature` are `cart.slop`'s.
feature_files_in :: proc(dir, single: string) -> []string {
	// So a watched run notices a `.feature` file that's new.
	note_input(.Dir, dir)
	entries, err := read_directory(dir, context.allocator)
	if err != nil do return nil
	out := make([dynamic]string)
	for e in entries {
		if e.type == .Directory || strings.has_prefix(e.name, ".") || !strings.has_suffix(e.name, ".feature") do continue
		if single != "" && e.name != fmt.tprintf("%s.feature", single) && !strings.has_prefix(e.name, fmt.tprintf("%s.", single)) do continue
		joined, _ := filepath.join({dir, e.name})
		append(&out, joined)
	}
	slice.sort(out[:])
	return out[:]
}

// Adds a file that isn't Sloppy to a package's text, after a line break, as another of its parts, and gives where it starts.
@(private = "file")
add_part :: proc(file: ^Source_File, path, text: string) -> int {
	parts := parts_of(file)
	base := len(file.text) + 1
	file.text = strings.concatenate({file.text, "\n", text, "\n"})
	file.parts = slice.concatenate([][]Source_Part{parts, {{path, base, base + len(text), true}}})
	return base
}

// What a scenario's test is written into, and where each piece of it is placed.
Binder :: struct {
	src:        ^Feature_Source,
	steps:      []^Step,
	out:        strings.Builder,
	spans:      [dynamic]Placed_Span,
	exprs:      [dynamic][]Token,
	failed:     bool, // something in the line being written is wrong, so it's left out of its test
	naming:     string, // what that line names, which is still a name when the line is left out
	names:      map[string]Scenario_Name,
	runs:       [dynamic]Scenario_Run, // each test's, in the order they're written
	// What the step being called is written in a table as: each path its cells set, and where that cell is, as `line:column`, with ""
	// for the table itself. See `gherkin.__placed`.
	places:     [dynamic][2]string,
	gherkin:    string, // what this package calls `std/gherkin`, which is `gherkin` unless an import says another name
	lines:      [dynamic]Step_Line, // see `Step_Line`
	// Where a table that leaves out a field is said to: its row of headers, or the first row of one for a single record, which is `tall`.
	missing_at, missing_end: int,
	tall:       bool,
}

Placed_Span :: struct {
	from, to: int,
	at:       Pos,
	end:      int,
}

Scenario_Name :: struct {
	type:    ^Type,
	at, end: int, // where it's named
	used:    bool,
	broken:  bool, // its line was wrong, so what uses it is left out too, without saying so again
}

// Writes `text` as Sloppy placed from `at` to `end` in the `.feature` file.
@(private = "file")
put :: proc(b: ^Binder, text: string, at, end: int) {
	from := strings.builder_len(b.out)
	strings.write_string(&b.out, text)
	append(&b.spans, Placed_Span{from, strings.builder_len(b.out), place(b.src, at), b.src.base + end})
}

@(private = "file")
say :: proc(b: ^Binder, at, end: int, message: string, help := "") -> ^Diagnostic {
	b.failed = true
	return report(c.file, place(b.src, at), b.src.base + end, message, help)
}

// The text of a line as it runs, with `<name>` replaced by its example, and where each of its bytes is written.
Line_Text :: struct {
	text: string,
	at:   []int,
}

@(private = "file")
substituted :: proc(text: string, text_at: int, values: map[string]^G_Cell) -> Line_Text {
	b := strings.builder_make()
	at := make([dynamic]int)
	for i := 0; i < len(text); {
		if text[i] == '<' && values != nil {
			if close := strings.index_byte(text[i:], '>'); close > 1 {
				if cell, ok := values[text[i + 1:i + close]]; ok {
					strings.write_string(&b, cell.text)
					for k in 0 ..< len(cell.text) do append(&at, cell.at + min(k, max(cell.end - cell.at - 1, 0)))
					i += close + 1
					continue
				}
			}
		}
		strings.write_byte(&b, text[i])
		append(&at, text_at + i)
		i += 1
	}
	return {strings.to_string(b), at[:]}
}

// A cell of a step's table, with `<name>` replaced: placed at the example's cell when it's all one `<name>`.
@(private = "file")
cell_with :: proc(cell: G_Cell, values: map[string]^G_Cell) -> G_Cell {
	if values == nil || !strings.contains(cell.text, "<") do return cell
	if len(cell.text) > 2 && cell.text[0] == '<' && cell.text[len(cell.text) - 1] == '>' {
		if whole, ok := values[cell.text[1:len(cell.text) - 1]]; ok do return whole^
	}
	out := cell
	out.text = substituted(cell.text, cell.at, values).text
	out.escaped = true
	return out
}

// Whether a line is a step's sentence, with the span of each hole. With `typed`, a hole only takes text its parameter can be read from, so
// `I add {n} of {sku}` and `I add {color} {sku}` can both be steps. A hole ends only where the sentence's next words are, or at the end of
// the line for the last, and a place where the rest has failed isn't tried again, so a long line costs a few passes over it.
@(private = "file")
match_pieces :: proc(step: ^Step, text: string, spans: ^[dynamic][2]int, typed: bool) -> bool {
	failed := make(map[[2]int]bool, context.temp_allocator)
	return match_from(step, 0, text, 0, spans, typed, &failed)
}

@(private = "file")
match_from :: proc(step: ^Step, piece: int, text: string, at: int, spans: ^[dynamic][2]int, typed: bool, failed: ^map[[2]int]bool) -> bool {
	if piece == len(step.pieces) do return at == len(text)
	if ([2]int{piece, at}) in failed do return false
	p := step.pieces[piece]
	if p.hole == "" {
		if strings.has_prefix(text[at:], p.text) && match_from(step, piece + 1, text, at + len(p.text), spans, typed, failed) do return true
		failed[{piece, at}] = true
		return false
	}
	// The hole up to `to`, and the rest after it.
	takes :: proc(step: ^Step, piece: int, text: string, at, to: int, spans: ^[dynamic][2]int, typed: bool, failed: ^map[[2]int]bool) -> bool {
		if to <= at || typed && !hole_fits(step, piece, strings.trim_space(text[at:to])) do return false
		append(spans, [2]int{at, to})
		if match_from(step, piece + 1, text, to, spans, typed, failed) do return true
		pop(spans)
		return false
	}
	if quoted_to := quote_end(text, at); quoted_to > 0 {
		// A quoted value runs to its closing quote, whatever's inside, so `"pack of six"` is one value where the sentence has ` of `.
		if takes(step, piece, text, at, quoted_to, spans, typed, failed) do return true
	} else if piece + 1 == len(step.pieces) {
		if takes(step, piece, text, at, len(text), spans, typed, failed) do return true
	} else if next := step.pieces[piece + 1]; next.hole == "" {
		// As little as lets the rest match, and at least one character: each place the next words are, from the nearest.
		for from := at + 1; from < len(text); {
			found := strings.index(text[from:], next.text)
			if found < 0 do break
			if takes(step, piece, text, at, from + found, spans, typed, failed) do return true
			from += found + 1
		}
	}
	failed[{piece, at}] = true
	return false
}

@(private = "file")
hole_fits :: proc(step: ^Step, piece: int, text: string) -> bool {
	if is_expression_text(text) do return true
	if step.names == piece do return is_name_word(unquoted(text))
	for p in step.params {
		if p.piece != piece do continue
		if p.input == .Named do return is_name_word(unquoted(text))
		return text_fits(p.type, text)
	}
	return true
}

@(private = "file")
bind_scenario :: proc(b: ^Binder, run: Scenario_Run) {
	s, values := run.scenario, run.values
	b.names = make(map[string]Scenario_Name, context.temp_allocator)
	put(b, "test \"scenario\" {\n", s.at, s.end)
	append(&b.runs, run)
	if bg := b.src.feature.background; bg != nil do for step in bg.steps do bind_line(b, step, nil)
	if s.background != nil do for step in s.background.steps do bind_line(b, step, nil)
	for step in s.steps do bind_line(b, step, values)
	// A value a line named and no later one used is still a name, which has to be used.
	for named, n in b.names do if !n.used && !n.broken do put(b, fmt.tprintf("let _ = $named_%s\n", named), n.at, n.end)
	put(b, "}\n", s.at, s.end)
}

// One line: the step it matches, called with what the line says. A line with a mistake is left out of its test, so the checker still
// says what's wrong with the others, and nothing about this one twice.
@(private = "file")
bind_line :: proc(b: ^Binder, line: ^G_Step, values: map[string]^G_Cell) {
	mark_out, mark_spans, mark_exprs := strings.builder_len(b.out), len(b.spans), len(b.exprs)
	b.failed, b.naming = false, ""
	call_step(b, line, values)
	if !b.failed do return
	resize(&b.out.buf, mark_out)
	resize(&b.spans, mark_spans)
	resize(&b.exprs, mark_exprs)
	if b.naming != "" && b.naming not_in b.names do b.names[b.naming] = Scenario_Name{broken = true}
}

@(private = "file")
call_step :: proc(b: ^Binder, line: ^G_Step, values: map[string]^G_Cell) {
	if line.lost {
		b.failed = true
		return
	}
	text := substituted(line.text, line.text_at, values)
	found: ^Step
	found_spans: [dynamic][2]int
	// Steps whose holes all fit what the line says, and if none do, the ones whose words alone match with the fewest holes that don't fit,
	// and then the most words, so a value that doesn't fit is said as that rather than as a line no step matches.
	Candidate :: struct {
		step:     ^Step,
		spans:    [dynamic][2]int,
		misfits:  int,
		words:    int,
	}
	candidates := make([dynamic]Candidate, context.temp_allocator)
	typed := false
	for step in b.steps {
		if !step.ok do continue
		spans := make([dynamic][2]int, context.temp_allocator)
		if match_pieces(step, text.text, &spans, true) {
			if !typed do clear(&candidates)
			typed = true
			append(&candidates, Candidate{step, spans, 0, 0})
			continue
		}
		if typed || !match_pieces(step, text.text, &spans, false) do continue
		one := Candidate{step = step, spans = spans}
		k := 0
		for piece, i in step.pieces {
			if piece.hole == "" {
				one.words += len(piece.text)
				continue
			}
			if !hole_fits(step, i, strings.trim_space(text.text[spans[k][0]:spans[k][1]])) do one.misfits += 1
			k += 1
		}
		append(&candidates, one)
	}
	best_misfits, best_words := max(int), 0
	for one in candidates do if one.misfits < best_misfits || one.misfits == best_misfits && one.words > best_words do best_misfits, best_words = one.misfits, one.words
	for one in candidates {
		if one.misfits != best_misfits || one.words != best_words do continue
		step, spans := one.step, one.spans
		if found != nil {
			d := say(b, line.at, line.end, "two steps match this line", "Change one of the sentences so that only one matches.")
			relate(d, found.decl.pos, found.decl.end, "this one")
			relate(d, step.decl.pos, step.decl.end, "and this one")
			return
		}
		found, found_spans = step, spans
	}
	if found == nil {
		no_step(b, line, text.text)
		return
	}
	steps_bound[found.decl] = true
	append(&b.lines, Step_Line{b.src.base + line.text_at, len(strings.trim_right_space(line.text)), found.decl})
	span_of :: proc(text: Line_Text, span: [2]int) -> (at, end: int) {
		return text.at[span[0]], text.at[span[1] - 1] + 1
	}
	// A value that starts with a quote and runs to the end of the hole without one to close it.
	for span in found_spans {
		value := strings.trim_space(text.text[span[0]:span[1]])
		if len(value) == 0 || value[0] != '"' && value[0] != '\'' || quote_end(value, 0) == len(value) do continue
		at, _ := span_of(text, span)
		say(b, at, line.end, fmt.tprintf("this `%c` isn't closed", value[0]), fmt.tprintf("End the value with `%c`, and write `\\%c` for one inside it.", value[0], value[0]))
		return
	}
	// The table or doc string it takes.
	switch {
	case found.takes == .Table && line.table == nil:
		say(b, line.at, line.end, "this step takes a table, and the line has none", "Put the table on the lines under it, each row between `|`s.")
		return
	case found.takes == .Doc && line.doc == nil:
		say(b, line.at, line.end, "this step takes a doc string, and the line has none", "Put the text on the lines under it, between `\"\"\"` and `\"\"\"`.")
		return
	case found.takes != .Table && line.table != nil:
		first := line.table.rows[0]
		say(b, first[0].at, first[len(first) - 1].end, "this line's step takes no table", "Take the table out, or give the step a last parameter for it, as a record or a `List` of records.")
		return
	case found.takes != .Doc && line.doc != nil:
		say(b, line.doc.at, line.doc.end, "this line's step takes no doc string", "Take it out, or give the step a last parameter `text: string` for it.")
		return
	}

	named := ""
	if found.names >= 0 {
		at, end := span_of(text, found_spans[hole_index(found, found.names)])
		named = unquoted(strings.trim_space(text.text[found_spans[hole_index(found, found.names)][0]:found_spans[hole_index(found, found.names)][1]]))
		if !is_name_word(named) {
			say(b, at, end, fmt.tprintf("`%s` names what this step gives, and a name is one word", named), "Write a name such as `Alice`, which later lines of the scenario can use.")
			return
		}
		b.naming = named
		if earlier, taken := b.names[named]; taken {
			d := say(b, at, end, fmt.tprintf("`%s` is named already in this scenario", named), "Give this one another name.")
			relate(d, place(b.src, earlier.at), b.src.base + earlier.end, "named here")
			return
		}
	}

	// Each argument is placed where the line says it: a hole's value in the hole, and the rest on the line.
	if found.gives != nil do put(b, named != "" ? fmt.tprintf("let $named_%s = ", named) : "let _ = ", line.at, line.end)
	// A step that takes a table is called through `gherkin.__placed`, which says at the table's cells where a failure's fields are.
	placed := found.result && found.takes == .Table && b.gherkin != ""
	clear(&b.places)
	put(b, fmt.tprintf("%s%s%s(", found.result ? "try " : "", placed ? fmt.tprintf("%s.$placed(", b.gherkin) : "", found.fn.name), line.at, line.end)
	for p, i in found.params {
		if i > 0 do put(b, ", ", line.at, line.end)
		switch p.input {
		case .Fixture:
			put(b, fmt.tprintf("try use(%s)", p.name), line.at, line.end)
		case .Doc:
			put(b, quoted(substituted(line.doc.text, 0, values).text), line.doc.at, line.doc.end)
		case .Table:
			put_table(b, line, p.type, values)
		case .Hole:
			span := found_spans[hole_index(found, p.piece)]
			at, end := span_of(text, span)
			put_value(b, p.type, strings.trim_space(text.text[span[0]:span[1]]), at, end, fmt.tprintf("`{{%s}}`", p.name))
		case .Named:
			span := found_spans[hole_index(found, p.piece)]
			at, end := span_of(text, span)
			word := unquoted(strings.trim_space(text.text[span[0]:span[1]]))
			earlier, known := b.names[word]
			if known && earlier.broken {
				b.failed = true
				continue
			}
			if !known {
				help := "Name it first, with a step that gives one, as `Given a customer Alice`."
				if len(b.names) > 0 {
					shown := make([dynamic]string, context.temp_allocator)
					for n in b.names do append(&shown, fmt.tprintf("`%s`", n))
					slice.sort(shown[:])
					help = fmt.tprintf("The names so far are %s.", strings.join(shown[:], ", ", context.temp_allocator))
				}
				say(b, at, end, fmt.tprintf("no earlier line of this scenario names `%s`, and `{{%s}}` takes %s, which can't be read from text", word, p.name, a_type(p.type)), help)
				continue
			}
			if !types_equal(prune(earlier.type), prune(p.type)) {
				d := say(b, at, end, fmt.tprintf("`%s` is %s, and `{{%s}}` takes %s", word, a_type(earlier.type), p.name, a_type(p.type)), "Name a value of that type in an earlier line, and use that name here.")
				relate(d, place(b.src, earlier.at), b.src.base + earlier.end, "named here")
				continue
			}
			earlier.used = true
			b.names[word] = earlier
			put(b, fmt.tprintf("$named_%s", word), at, end)
		}
	}
	// One string, written out, so a call that passes costs a pointer more: see `gherkin.__placed`.
	if placed {
		whole := strings.builder_make(context.temp_allocator)
		strings.write_string(&whole, path_at(c.file, b.src.base))
		for each in b.places do fmt.sbprintf(&whole, "\n%s\t%s", each[0], each[1])
		put(b, fmt.tprintf("), %s", quoted(strings.to_string(whole))), line.at, line.end)
	}
	put(b, ")\n", line.at, line.end)
	if named != "" {
		at, end := span_of(text, found_spans[hole_index(found, found.names)])
		b.names[named] = Scenario_Name{type = found.gives, at = at, end = end}
	}
}

// Which of a match's spans is a piece's: one for each hole, in order.
@(private = "file")
hole_index :: proc(step: ^Step, piece: int) -> int {
	n := 0
	for p in step.pieces[:piece] do if p.hole != "" do n += 1
	return n
}

// What's said of a line no step matches: the nearest sentence if one is near, and what to declare.
@(private = "file")
no_step :: proc(b: ^Binder, line: ^G_Step, text: string) {
	best: ^Step
	best_distance := max(int)
	for step in b.steps {
		if !step.ok do continue
		d := strings.levenshtein_distance(text, step.sentence, context.temp_allocator)
		if d < best_distance || d == best_distance && best != nil && step.sentence < best.sentence {
			best, best_distance = step, d
		}
	}
	// A long line is shown in part, as the line itself is shown under the message.
	shown, declare := text, fmt.tprintf("as `step %s {{ ... }}`", quoted(text))
	if strings.rune_count(text) > 80 {
		cut := 0
		for _, i in text {
			if cut == 60 {
				shown = fmt.tprintf("%s…", text[:i])
				break
			}
			cut += 1
		}
		declare = "with a sentence that's this line"
	}
	help := fmt.tprintf("Declare it, %s.", declare)
	if best != nil && best_distance <= max(len(text), len(best.sentence)) / 2 {
		help = fmt.tprintf("The closest step is `%s`. If it isn't that, declare it, %s.", best.sentence, declare)
		d := say(b, line.at, line.end, fmt.tprintf("no step matches `%s`", shown), help)
		relate(d, best.decl.pos, best.decl.end, "the closest step")
		return
	}
	say(b, line.at, line.end, fmt.tprintf("no step matches `%s`", shown), help)
}

// A value from a hole or a cell: `${...}` is Sloppy, read where it's written, and anything else is text read as `t`.
@(private = "file")
put_value :: proc(b: ^Binder, t: ^Type, text: string, at, end: int, what: string, escaped := false) {
	if nested, is_nested := nested_change_of(t); is_nested {
		if is_expression_text(text) && strings.trim_space(text[2:len(text) - 1]) == "None" {
			put(b, ".Clear", at, end)
			return
		}
		fields := make([dynamic]string, context.temp_allocator)
		settable_paths(nested, fmt.tprintf("%s.", strings.trim(what, "`")), &fields)
		say(b, at, end, fmt.tprintf("%s is a record that can be missing, which a cell can only clear", what), fmt.tprintf("Write `${{None}}` to clear it, or set what's in it with its fields' paths, as %s.", strings.join(fields[:], ", ", context.temp_allocator)))
		return
	}
	if is_expression_text(text) {
		_, is_change := field_change_of(t)
		if is_change do put(b, ".Set(", at, end)
		inner := text[2:len(text) - 1]
		start := escaped ? place(b.src, at) : place(b.src, at + 2)
		tokens := tokenize(c.file, inner, start)
		// A name a line of the scenario gave is what that line called it.
		for &token, k in tokens {
			if token.kind != .Ident do continue
			if k > 0 && (tokens[k - 1].kind == .Dot || tokens[k - 1].kind == .Question_Dot) do continue
			if n, named := b.names[token.text]; named {
				if n.broken do b.failed = true
				n.used = true
				b.names[token.text] = n
				token.text = fmt.aprintf("$named_%s", token.text)
			}
		}
		put(b, fmt.tprintf("$gherkinExpr%d", len(b.exprs)), at, end)
		append(&b.exprs, tokens)
		if is_change do put(b, ")", at, end)
		return
	}
	code, why, help := text_as(t, text)
	if why != "" {
		say(b, at, end, fmt.tprintf("`%s` %s, and %s takes %s", text, why, what, a_type(t)), help)
		return
	}
	put(b, code, at, end)
}

// A table's place in a record, read from its header: `address.city` or `lines[0].quantity`.
Header_Step :: struct {
	field: string, // or empty for an index
	index: int,
	type:  ^Type, // what's there
}

// One value a table makes, as it's filled in: a record's fields, a list's items, or a cell.
Table_Node :: struct {
	type:   ^Type,
	fields: [dynamic]Table_Field,
	items:  [dynamic]Table_Item,
	cell:   G_Cell,
	leaf:   bool,
	given:  bool, // a cell is its own, which can be empty
	filled: bool, // a cell under it has something in it
	header: G_Cell, // where its path is written
	path:   string, // from the table's record to here, as `items[0]`
}

Table_Field :: struct {
	name: string,
	node: ^Table_Node,
}

Table_Item :: struct {
	index: int,
	node:  ^Table_Node,
}

// Reads a header's path against the type it goes into, or says what's wrong with it.
@(private = "file")
read_path :: proc(b: ^Binder, cell: G_Cell, root: ^Type) -> (path: []Header_Step, ok: bool) {
	text := cell.text
	out := make([dynamic]Header_Step)
	help := "A header is a path into the record, as `address.city` or `lines[0].quantity`."
	bad := false
	i := 0
	t := prune(root)
	for i < len(text) && !bad {
		if text[i] == '[' {
			close := strings.index_byte(text[i:], ']')
			n, is_number := strconv.parse_int(text[i + 1:i + close] if close > 0 else "", 10)
			if close < 0 || !is_number || n < 0 {
				bad = true
				break
			}
			element, is_list := is_list_type(inside(t))
			if !is_list {
				say(b, cell.at, cell.end, fmt.tprintf("`%s` goes into a `%s`, which isn't a list, so it has no `[%d]`", text[:i], type_name(t), n), help)
				return nil, false
			}
			t = element
			append(&out, Header_Step{index = n, type = t})
			i += close + 1
			continue
		}
		if text[i] == '.' {
			if len(out) == 0 || i + 1 >= len(text) {
				bad = true
				break
			}
			i += 1
		} else if len(out) > 0 {
			bad = true
			break
		}
		from := i
		for i < len(text) && is_word_char(text[i]) do i += 1
		if from == i || !is_word_start(text[from]) {
			bad = true
			break
		}
		name := text[from:i]
		inner := inside(t)
		if !is_record_type(inner) {
			say(b, cell.at, cell.end, fmt.tprintf("`%s` goes into a `%s`, which has no fields", text[:from], type_name(t)), help)
			return nil, false
		}
		fields := record_fields(inner)
		found: ^Field
		for &f in fields do if f.name == name do found = &f
		if found == nil && is_change_type(root) {
			// What a change doesn't list, it can't set, and a client couldn't either.
			can := make([dynamic]string, context.temp_allocator)
			settable_paths(root, "", &can)
			say(b, cell.at, cell.end, fmt.tprintf("`%s` can't set `%s`", type_name(root), text[:i]), fmt.tprintf("It sets %s. A field it doesn't list is one it can't change.", strings.join(can[:], ", ", context.temp_allocator)))
			return nil, false
		}
		if found == nil {
			names := make([dynamic]string, context.temp_allocator)
			for f in fields do append(&names, f.name)
			close := closest_name(name, names[:])
			shown := make([dynamic]string, context.temp_allocator)
			for f in fields do append(&shown, fmt.tprintf("`%s`", f.name))
			say(b, cell.at, cell.end, fmt.tprintf("`%s` has no field `%s`", type_name(inner), name), close != "" ? fmt.tprintf("Did you mean `%s`?", close) : fmt.tprintf("Its fields are %s.", strings.join(shown[:], ", ", context.temp_allocator)))
			return nil, false
		}
		t = prune(found.type)
		append(&out, Header_Step{field = name, type = t})
	}
	if bad || len(out) == 0 {
		say(b, cell.at, cell.end, fmt.tprintf("`%s` isn't a path to a field", text), help)
		return nil, false
	}
	return out[:], true
}

// Puts a cell where its path says, making what's on the way. An empty cell leaves its field out, but what's on the way is still made, so
// an optional record whose cells are all empty is `None`.
@(private = "file")
fill :: proc(b: ^Binder, root: ^Table_Node, path: []Header_Step, header, cell: G_Cell) -> bool {
	node := root
	empty := cell.text == ""
	for p, i in path {
		child: ^Table_Node
		if p.field != "" {
			for f in node.fields do if f.name == p.field do child = f.node
			if child == nil {
				child = new(Table_Node)
				child.type = p.type
				child.path = node.path == "" ? p.field : fmt.aprintf("%s.%s", node.path, p.field)
				append(&node.fields, Table_Field{p.field, child})
			}
		} else {
			for item in node.items do if item.index == p.index do child = item.node
			if child == nil {
				child = new(Table_Node)
				child.type = p.type
				child.path = fmt.aprintf("%s[%d]", node.path, p.index)
				append(&node.items, Table_Item{p.index, child})
			}
		}
		if child.header.end == 0 do child.header = header
		last := i == len(path) - 1
		if !empty && (child.leaf && !last || last && child.filled) {
			at, end := cell.end > cell.at ? cell.at : header.at, cell.end > cell.at ? cell.end : header.end
			say(b, at, end, fmt.tprintf("`%s` and `%s` are both set, and one is inside the other", child.header.text, header.text), "Set the whole value or its parts, not both.")
			return false
		}
		if last {
			child.cell, child.given = cell, true
			child.leaf = !empty
		}
		if !empty do node.filled = true
		node = child
	}
	if !empty do node.filled = true
	return true
}

// The Sloppy for what a table node makes, or a mistake said at `row`, the cells that make it.
@(private = "file")
put_node :: proc(b: ^Binder, node: ^Table_Node, row_at, row_end: int) {
	if node.leaf {
		put_value(b, node.type, node.cell.text, node.cell.at, node.cell.end, fmt.tprintf("`%s`", node.header.text), node.cell.escaped)
		return
	}
	// In a change, a list is set whole, and a record that can be missing is merged into, which makes it if it isn't there.
	wrapped, wrapper := node.type, ""
	if inner, is_set := field_change_of(node.type); is_set do wrapped, wrapper = inner, ".Set("
	if inner, is_merge := nested_change_of(node.type); is_merge do wrapped, wrapper = inner, ".Merge("
	if wrapper != "" {
		put(b, wrapper, row_at, row_end)
		saved := node.type
		node.type = wrapped
		put_node(b, node, row_at, row_end)
		node.type = saved
		put(b, ")", row_at, row_end)
		return
	}
	inner, optional := unwrap_option(node.type)
	if optional && !node.filled {
		put(b, "None", row_at, row_end)
		return
	}
	if _, is_list := is_list_type(inner); is_list {
		items := slice.clone(node.items[:], context.temp_allocator)
		slice.sort_by(items, proc(a, b: Table_Item) -> bool {return a.index < b.index})
		put(b, "[", row_at, row_end)
		next := 0
		for item in items {
			if !item.node.filled do continue
			if item.index != next {
				say(b, item.node.header.at, item.node.header.end, fmt.tprintf("this row fills `[%d]` of a list, and not `[%d]`", item.index, next), "A list's items run from `[0]`, with none left out.")
				return
			}
			if next > 0 do put(b, ", ", row_at, row_end)
			put_node(b, item.node, row_at, row_end)
			next += 1
		}
		put(b, "]", row_at, row_end)
		return
	}
	if !is_record_type(inner) {
		say(b, row_at, row_end, fmt.tprintf("a `%s` can't be made from a table", type_name(inner)))
		return
	}
	put(b, ".{ ", row_at, row_end)
	first := true
	for f in record_fields(inner) {
		child: ^Table_Node
		for given in node.fields do if given.name == f.name do child = given.node
		if child == nil || !child.filled {
			if f.default != nil do continue
			_, may_be_none := unwrap_option(f.type)
			if child == nil || !may_be_none {
				at, end := b.missing_at, b.missing_end
				if child != nil do at, end = child.header.at, child.header.end
				if child != nil && child.given do at, end = child.cell.at, child.cell.end
				help := fmt.tprintf("Add a %s `%s%s`.", b.tall ? "row" : "column", node.path == "" ? "" : fmt.tprintf("%s.", node.path), f.name)
				if child != nil do help = "Fill in this cell."
				if may_be_none do help = fmt.tprintf("%s Write `${{None}}` in it for none.", help)
				say(b, at, end, fmt.tprintf("`%s` needs `%s`, which has no default", type_name(inner), f.name), help)
				return
			}
		}
		if !first do put(b, ", ", row_at, row_end)
		first = false
		put(b, fmt.tprintf("%s: ", f.name), row_at, row_end)
		if child == nil || !child.filled {
			put(b, "None", row_at, row_end)
		} else {
			put_node(b, child, row_at, row_end)
		}
	}
	put(b, " }", row_at, row_end)
}

// A step's table, as the record or list its parameter takes: a list's first row is its headers and each row under it one item, and a
// record's first column is its paths and the second their values.
@(private = "file")
put_table :: proc(b: ^Binder, line: ^G_Step, t: ^Type, values: map[string]^G_Cell) {
	table := line.table
	rows := make([][]G_Cell, len(table.rows), context.temp_allocator)
	for row, i in table.rows {
		rows[i] = make([]G_Cell, len(row), context.temp_allocator)
		for cell, k in row do rows[i][k] = cell_with(cell, values)
	}
	span :: proc(row: []G_Cell) -> (int, int) {return row[0].at, row[len(row) - 1].end}
	at_cell :: proc(b: ^Binder, path: string, at: int) {
		pos := place(b.src, at)
		append(&b.places, [2]string{path, fmt.aprintf("%d:%d", pos.line, pos.col)})
	}
	at_cell(b, "", rows[0][0].at)
	if element, is_list := is_list_type(t); is_list {
		header := rows[0]
		paths := make([][]Header_Step, len(header), context.temp_allocator)
		for cell, i in header {
			path, ok := read_path(b, cell, element)
			if !ok do return
			for earlier in header[:i] {
				if earlier.text == cell.text {
					say(b, cell.at, cell.end, fmt.tprintf("`%s` is a column twice", cell.text), "Take one out.")
					return
				}
			}
			paths[i] = path
			// A field of an item, as a check of one item says it, is its column.
			at_cell(b, cell.text, cell.at)
		}
		at, end := span(header)
		b.missing_at, b.missing_end, b.tall = at, end, false
		put(b, "[", at, end)
		for row, r in rows[1:] {
			root := new(Table_Node)
			root.type = element
			for cell, i in row do if !fill(b, root, paths[i], header[i], cell) do return
			for cell, i in row do if cell.text != "" do at_cell(b, fmt.tprintf("[%d].%s", r, header[i].text), cell.at)
			if r > 0 do put(b, ", ", at, end)
			row_at, row_end := span(row)
			put_node(b, root, row_at, row_end)
		}
		put(b, "]", at, end)
		return
	}
	root := new(Table_Node)
	root.type = t
	for row in rows {
		if len(row) != 2 {
			at, end := span(row)
			say(b, at, end, fmt.tprintf("a table for one `%s` has two columns: a path and its value", type_name(t)), "Put each field's path in the first cell of a row, as `address.city`, and its value in the second. A step that takes a `List` reads a table with a row for each item.")
			return
		}
		path, ok := read_path(b, row[0], t)
		if !ok do return
		if !fill(b, root, path, row[0], row[1]) do return
		if row[1].text != "" do at_cell(b, row[0].text, row[1].at)
	}
	root.filled = true
	at, end := span(rows[0])
	b.missing_at, b.missing_end, b.tall = at, end, true
	put_node(b, root, at, end)
}

// The tests' tokens, each placed where what it's made of is written: a `${...}` from a cell as it was read there, and everything else at
// the piece of the `.feature` file it was written for.
@(private = "file")
place_tokens :: proc(b: ^Binder) -> []Token {
	raw := tokenize(c.file, strings.to_string(b.out), made = true)
	out := make([dynamic]Token, 0, len(raw))
	span := 0
	for t in raw {
		for span + 1 < len(b.spans) && b.spans[span].to <= t.pos.offset do span += 1
		s := b.spans[span]
		if t.kind == .Ident && strings.has_prefix(t.text, "$gherkinExpr") {
			at, _ := strconv.parse_int(t.text[len("$gherkinExpr"):], 10)
			inner := b.exprs[at]
			open := t
			open.kind, open.text, open.pos, open.end = .LParen, "(", s.at, s.end
			append(&out, open)
			for it in inner do if it.kind != .EOF do append(&out, it)
			close := open
			close.kind, close.text, close.newline_before = .RParen, ")", false
			append(&out, close)
			continue
		}
		placed := t
		placed.pos, placed.end = s.at, s.end
		append(&out, placed)
	}
	return out[:]
}

// A `.feature` file's text in the one style, or false with its mistakes in `file.diagnostics`: `Feature:` at the margin, what's under
// something two spaces in from it, a table's columns as wide as their widest cell, one space after a keyword, one blank line above a
// scenario and none inside a table or between tags and what they're on. A doc string's lines move with its `"""` and are otherwise as
// written, and so are a step's words, a cell's and a comment's. What it wrote is read back, as `sloppy fmt` does for Sloppy.
format_feature :: proc(file: ^Source_File) -> (out: string, ok: bool) {
	check_source_is_text(file)
	if len(file.diagnostics) > 0 do return "", false
	text := file.text
	before, mistakes := parse_feature(text)
	if len(mistakes) > 0 {
		src := Feature_Source{path = file.path, text = text}
		starts := make([dynamic]int, context.temp_allocator)
		append(&starts, 0)
		for ch, i in transmute([]u8)text do if ch == '\n' do append(&starts, i + 1)
		src.lines = starts[:]
		for m in mistakes do report(file, place(&src, m.at), m.end, m.message, m.help)
		return "", false
	}

	Kind :: enum {
		Blank,
		Comment,
		Tags,
		Header,
		Words, // what describes a header
		Step,
		Row,
		Doc_Mark,
		Doc_Line,
	}
	Line :: struct {
		kind:  Kind,
		depth: int,
		text:  string,
		cells: []string,
		table: int, // which table a row is of
		opens: bool, // a doc string's first `"""`
	}
	lines := make([dynamic]Line, context.temp_allocator)
	widths := make([dynamic][dynamic]int, context.temp_allocator) // each table's columns
	in_rule, in_table := false, false
	header_depth, scenario_depth, owner_depth := 0, 1, 1 // of the last keyword's line, the last scenario, and what a table or doc string is under
	doc_mark, doc_indent, doc_depth := "", 0, 0
	start := 0
	if strings.has_prefix(text, BYTE_ORDER_MARK) do start = len(BYTE_ORDER_MARK)
	for start < len(text) {
		newline := strings.index_byte(text[start:], '\n')
		line_end := newline < 0 ? len(text) : start + newline
		line := text[start:line_end]
		line_start := start
		start = newline < 0 ? len(text) : line_end + 1
		if strings.has_suffix(line, "\r") do line = line[:len(line) - 1]
		indent := 0
		for indent < len(line) && (line[indent] == ' ' || line[indent] == '\t') do indent += 1
		content := strings.trim_right(line[indent:], " \t")

		if doc_mark != "" {
			if content == doc_mark {
				append(&lines, Line{kind = .Doc_Mark, depth = doc_depth, text = content})
				doc_mark = ""
				continue
			}
			append(&lines, Line{kind = .Doc_Line, depth = doc_depth, text = line[min(indent, doc_indent):]})
			continue
		}
		if content == "" {
			append(&lines, Line{kind = .Blank})
			continue
		}
		if content[0] == '#' {
			append(&lines, Line{kind = .Comment, text = content})
			continue
		}
		if content[0] != '|' do in_table = false
		if content[0] == '@' {
			tags := strings.builder_make(context.temp_allocator)
			rest := content
			for {
				rest = strings.trim_left(rest, " \t")
				if len(rest) == 0 do break
				if strings.builder_len(tags) > 0 do strings.write_byte(&tags, ' ')
				if rest[0] == '#' {
					strings.write_string(&tags, rest)
					break
				}
				word_end := strings.index_any(rest, " \t")
				if word_end < 0 do word_end = len(rest)
				strings.write_string(&tags, rest[:word_end])
				rest = rest[word_end:]
			}
			append(&lines, Line{kind = .Tags, text = strings.to_string(tags)})
			continue
		}
		if word, rest, is_header := feature_header(content); is_header {
			switch word {
			case "Feature":
				header_depth = 0
			case "Rule":
				in_rule, header_depth = true, 1
			case "Examples", "Scenarios":
				header_depth = scenario_depth + 1
			case:
				scenario_depth = in_rule ? 2 : 1
				header_depth = scenario_depth
			}
			owner_depth = header_depth
			append(&lines, Line{kind = .Header, depth = header_depth, text = rest == "" ? fmt.tprintf("%s:", word) : fmt.tprintf("%s: %s", word, rest)})
			continue
		}
		if keyword, rest, is_step := step_keyword(content); is_step {
			owner_depth = scenario_depth + 1
			// Words under a step are no part of the file, as it has no mistakes, so `header_depth` is done with until the next keyword.
			append(&lines, Line{kind = .Step, depth = owner_depth, text = fmt.tprintf("%s %s", keyword, rest)})
			continue
		}
		if content[0] == '|' {
			at := line_start + indent
			unused := make([dynamic]G_Mistake, context.temp_allocator)
			row := table_row(text, at, at + len(content), &unused)
			cells := make([]string, len(row), context.temp_allocator)
			if !in_table {
				in_table = true
				append(&widths, make([dynamic]int, len(row), context.temp_allocator))
			}
			columns := &widths[len(widths) - 1]
			for cell, i in row {
				cells[i] = strings.trim_space(text[cell.at:cell.end])
				if i < len(columns) do columns[i] = max(columns[i], strings.rune_count(cells[i]))
			}
			append(&lines, Line{kind = .Row, depth = owner_depth + 1, cells = cells, table = len(widths) - 1})
			continue
		}
		if strings.has_prefix(content, `"""`) || strings.has_prefix(content, "```") {
			doc_mark, doc_indent, doc_depth = content[:3], indent, owner_depth + 1
			append(&lines, Line{kind = .Doc_Mark, depth = doc_depth, text = content, opens = true})
			continue
		}
		append(&lines, Line{kind = .Words, depth = header_depth + 1, text = content})
	}

	// Tags are as far in as what they're on. So is a comment, unless a blank line or the file's end is under it and something is right
	// above it, when it's the last of that: a step that's commented out at the end of a scenario stays with the scenario.
	for i := len(lines) - 1; i >= 0; i -= 1 {
		if lines[i].kind != .Comment && lines[i].kind != .Tags do continue
		below := i + 1
		for below < len(lines) && lines[below].kind == .Blank && lines[i].kind == .Tags do below += 1
		under_nothing := below == len(lines) || lines[below].kind == .Blank
		if !under_nothing {
			lines[i].depth = lines[below].depth
			continue
		}
		above := i - 1
		for above >= 0 && lines[above].kind == .Comment do above -= 1
		if above >= 0 && lines[above].kind != .Blank {
			lines[i].depth = lines[above].depth
			continue
		}
		for below < len(lines) && (lines[below].kind == .Blank || lines[below].kind == .Comment) do below += 1
		if below < len(lines) do lines[i].depth = lines[below].depth
	}

	written := make([dynamic]string, context.temp_allocator)
	kinds := make([dynamic]Kind, context.temp_allocator)
	for l in lines {
		last := len(kinds) > 0 ? kinds[len(kinds) - 1] : Kind.Blank
		b := strings.builder_make(context.temp_allocator)
		#partial switch l.kind {
		case .Blank:
			// One at most, and none under tags.
			if last == .Blank || last == .Tags do continue
		case .Doc_Line:
			if l.text != "" {
				for _ in 0 ..< l.depth do strings.write_string(&b, INDENT)
				strings.write_string(&b, l.text)
			}
		case .Row:
			for _ in 0 ..< l.depth do strings.write_string(&b, INDENT)
			strings.write_byte(&b, '|')
			for cell, k in l.cells {
				strings.write_byte(&b, ' ')
				strings.write_string(&b, cell)
				for _ in strings.rune_count(cell) ..< widths[l.table][k] do strings.write_byte(&b, ' ')
				strings.write_string(&b, " |")
			}
		case:
			for _ in 0 ..< l.depth do strings.write_string(&b, INDENT)
			strings.write_string(&b, l.text)
		}
		// Nothing is between a step and its table or doc string, or between a table's rows. A blank line is above a scenario, with its
		// tags and comments, unless it's the first thing under `Feature:` or `Rule:`, where it's as written.
		if (l.kind == .Row || l.opens) && last == .Blank && len(kinds) > 1 && (kinds[len(kinds) - 2] == .Step || kinds[len(kinds) - 2] == .Header || kinds[len(kinds) - 2] == .Row) {
			pop(&written)
			pop(&kinds)
		}
		if l.kind == .Header && l.depth > 0 {
			top := len(kinds)
			for top > 0 && (kinds[top - 1] == .Tags || kinds[top - 1] == .Comment) do top -= 1
			if top > 0 && kinds[top - 1] != .Blank && kinds[top - 1] != .Header {
				inject_at(&written, top, "")
				inject_at(&kinds, top, Kind.Blank)
			}
		}
		append(&written, strings.to_string(b))
		append(&kinds, l.kind)
	}
	for len(kinds) > 0 && kinds[len(kinds) - 1] == .Blank {
		pop(&written)
		pop(&kinds)
	}
	from := 0
	for from < len(kinds) && kinds[from] == .Blank do from += 1
	whole := strings.builder_make()
	if strings.has_prefix(text, BYTE_ORDER_MARK) do strings.write_string(&whole, BYTE_ORDER_MARK)
	for s in written[from:] {
		strings.write_string(&whole, s)
		strings.write_byte(&whole, '\n')
	}
	out = strings.to_string(whole)

	after, wrong := parse_feature(out)
	if len(wrong) > 0 || !same_feature(before, after) {
		report(file, Pos{0, 1, 1}, 1, "`sloppy fmt` would change what this file means, so it's left as it is", "That's a bug in `sloppy fmt`.")
		return "", false
	}
	return out, true
}

// Whether two readings of a `.feature` file say the same, wherever their lines are.
@(private = "file")
same_feature :: proc(a, b: G_Feature) -> bool {
	same_tags :: proc(a, b: []G_Tag) -> bool {
		if len(a) != len(b) do return false
		for tag, i in a do if tag.name != b[i].name do return false
		return true
	}
	same_table :: proc(a, b: ^G_Table) -> bool {
		if a == nil || b == nil do return a == b
		if len(a.rows) != len(b.rows) do return false
		for row, i in a.rows {
			if len(row) != len(b.rows[i]) do return false
			for cell, k in row do if cell.text != b.rows[i][k].text do return false
		}
		return true
	}
	same_scenario :: proc(a, b: ^G_Scenario) -> bool {
		if a == nil || b == nil do return a == b
		if a.name != b.name || a.outline != b.outline || len(a.steps) != len(b.steps) || len(a.examples) != len(b.examples) do return false
		if !same_tags(a.tags, b.tags) || !same_tags(a.rule_tags, b.rule_tags) || !same_scenario(a.background, b.background) do return false
		for step, i in a.steps {
			other := b.steps[i]
			if step.keyword != other.keyword || step.text != other.text || !same_table(step.table, other.table) do return false
			if (step.doc == nil) != (other.doc == nil) || step.doc != nil && step.doc.text != other.doc.text do return false
		}
		for e, i in a.examples {
			if e.name != b.examples[i].name || !same_tags(e.tags, b.examples[i].tags) || !same_table(e.table, b.examples[i].table) do return false
		}
		return true
	}
	if a.name != b.name || a.found != b.found || len(a.scenarios) != len(b.scenarios) do return false
	if !same_tags(a.tags, b.tags) || !same_scenario(a.background, b.background) do return false
	for s, i in a.scenarios do if !same_scenario(s, b.scenarios[i]) do return false
	return true
}

// The `.feature` files in each of some directories, which `sloppy fmt` formats with the Sloppy beside them.
feature_files_of :: proc(dirs: []string) -> []string {
	out := make([dynamic]string)
	for dir in dirs do append(&out, ..feature_files_in(dir, ""))
	return out[:]
}
