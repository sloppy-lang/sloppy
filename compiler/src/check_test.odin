#+build !wasi
package sloppy

import "core:fmt"
import "core:hash"
import "core:log"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

TESTS_DIR :: "tests"
PROJECTS :: TESTS_DIR + "/projects"

list_slop :: proc(dir: string) -> []string {
	entries, err := os.read_all_directory_by_path(dir, context.allocator)
	assert(err == nil, "can't read the tests directory; run `odin test src` from compiler/")
	paths := make([dynamic]string)
	for e in entries {
		if strings.has_suffix(e.name, ".slop") {
			append(&paths, e.fullpath)
		} else if e.type == .Directory {
			// A directory is one program, if there's any Sloppy in it. `run/support` has none.
			inside, _ := os.read_all_directory_by_path(e.fullpath, context.allocator)
			for f in inside {
				if strings.has_suffix(f.name, ".slop") {
					append(&paths, e.fullpath)
					break
				}
			}
		}
	}
	slice.sort(paths[:])
	return paths[:]
}

// The same program with one of its files replaced, as if that one were being edited.
with_text :: proc(original: ^Source_File, part: Source_Part, text: string) -> ^Source_File {
	if len(original.parts) == 0 {
		file := new(Source_File)
		file.path = original.path
		file.text = text
		return file
	}
	paths := make([]string, len(original.parts))
	texts := make([]string, len(original.parts))
	for p, i in original.parts {
		paths[i] = p.path
		texts[i] = p.path == part.path ? text : original.text[p.start:p.end]
	}
	return join_files(original.path, paths, texts)
}

// The parser tells a keyword by its kind and this text, and the lexer by `keyword_kind`, so the two must agree.
@(test)
each_keyword_kind_has_its_text :: proc(t: ^testing.T) {
	for kind in Token_Kind.Fn ..= Token_Kind.False {
		found, is_keyword := keyword_kind(KEYWORD_TEXT[kind])
		testing.expectf(t, is_keyword && found == kind, "KEYWORD_TEXT[.%v] is %q, which the lexer reads as .%v", kind, KEYWORD_TEXT[kind], found)
	}
}

@(test)
samples_are_accepted :: proc(t: ^testing.T) {
	paths := list_slop(TESTS_DIR + "/ok")
	testing.expect(t, len(paths) >= 4, "the samples should be there")
	for path in paths {
		file := load_file(path)
		check_program(file)
		if len(file.diagnostics) > 0 {
			testing.expectf(t, false, "%s should have no errors, but:\n%s", path, format_diagnostics(file))
		}
	}
}

// What a fixture line asks for: an error, or another place an error points at, whose text contains `text`, and when `underlined` is given,
// whose span covers exactly that.
@(private = "file")
Expected :: struct {
	text:           string,
	underlined:     string,
	has_underlined: bool,
}

// What a line asks for of one kind, `error` or `related`. `// error: text` asks for one error, and a line with two says it twice:
// `// error: one // error: two`. ``// error `x`: text`` also says the error underlines exactly `x`. `// related: text` is the same for
// another place an error points at, as where a name was first declared.
@(private = "file")
expected_on :: proc(line, kind: string) -> []Expected {
	out := make([dynamic]Expected, context.temp_allocator)
	mark := fmt.tprintf("// %s", kind)
	rest := line
	for {
		at := strings.index(rest, mark)
		if at < 0 do break
		rest = rest[at + len(mark):]
		e: Expected
		if strings.has_prefix(rest, " `") {
			close := strings.index(rest[2:], "`: ")
			if close < 0 do continue
			e.underlined, e.has_underlined = rest[2:2 + close], true
			rest = rest[2 + close + 1:]
		}
		if !strings.has_prefix(rest, ": ") do continue
		rest = rest[2:]
		next := len(rest)
		for other in ([]string{"// error", "// related"}) do if k := strings.index(rest, other); k >= 0 do next = min(next, k)
		e.text = strings.trim_space(rest[:next])
		append(&out, e)
	}
	return out[:]
}

// The errors whose span may cover more than one line, by how their message starts. They're about what a whole closure gives, which its
// whole body decides.
@(private = "file")
SPANS_LINES := []string{
	"this closure's result",
	"`parallel` can't use",
	"`parallelMap` can't use",
}

@(private = "file")
spans_lines :: proc(message: string) -> bool {
	for start in SPANS_LINES do if strings.has_prefix(message, start) do return true
	return false
}

// An error, or another place one points at, as a fixture line is held to it.
@(private = "file")
Found :: struct {
	text, help: string,
	pos:        Pos,
	end:        int,
}

// Each line with `// error: text` must get an error containing that text, and no other line may get one. A line with two errors says
// `// error: one // error: two`, and every error on a line has to be one it asks for, each asked for once. ``// error `x`: text`` also asks
// that the error underline exactly `x`. `// related: text` is the same for the other places errors point at. Whatever the line says, every
// error's line and column have to be where its offset is, and its span has to end in the same file, after it starts, on the same line.
// A migration or a settings file with a mistake in it is held to the same, from its own comments: `-- // error: text` in SQL.
@(test)
mistakes_get_the_right_errors :: proc(t: ^testing.T) {
	total := held_to_their_errors(t, false)
	testing.expect(t, total > 80, "there should be plenty of checked mistakes")
	fmt.printfln("checked %d deliberate mistakes", total)
}

// The same with no C written: the checker and its walk of what `main` and the tests reach (`walk_concrete`), and what `main` reaches lowered by
// the strict lowering and thrown away, as `check` is with no C generator. A mistake the checker leaves to code generation has to be said by
// that walk, not by C written for it, or it's said only where there's C.
//
// What a rule says of a value written out is asked by the strict evaluator, as a strict build asks it, where there's a writer and a runtime for it
// (`strict_kit`). Without them it's left out: see `NOT_WITHOUT_C`.
@(test)
mistakes_get_the_right_errors_without_c :: proc(t: ^testing.T) {
	total := held_to_their_errors(t, true)
	testing.expect(t, total > 80, "there should be plenty of checked mistakes")
	fmt.printfln("checked %d deliberate mistakes with no C", total)
}

// What `mistakes_get_the_right_errors_without_c` doesn't hold to its errors with no writer and runtime to make a program of the rules, by name,
// and why. With them, it's every program.
@(private = "file")
NOT_WITHOUT_C := [][2]string{
	// Its value breaks its rule only as a build asks it, which takes a program of the rules.
	{"build_in_a_build.slop", "a rule asked in a build"},
}

// Holds each program in `tests/err` to the errors its lines ask for, after the checker and code generation, or with `without_c`, the strict
// lowering instead. Gives how many were asked for.
@(private = "file")
held_to_their_errors :: proc(t: ^testing.T, without_c: bool) -> int {
	paths := list_slop(TESTS_DIR + "/err")
	testing.expect(t, len(paths) >= 8, "the mistakes should be there")
	total := 0
	// An arena for each, emptied after it: the test runner's own allocator gets slower with everything it's asked for.
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	_, _, kit := strict_kit()
	next: for path in paths {
		if without_c && !kit {
			for left in NOT_WITHOUT_C do if filepath.base(path) == left[0] do continue next
		}
		context.allocator = virtual.arena_allocator(&arena)
		defer free_all(context.allocator)
		file := load_file(path)
		check_program(file)
		// Mistakes that only show once a generic function or a template is made for a type, as `sloppy check` reports them.
		if !program_has_errors(file) {
			if without_c {
				// The rules of what's written out, then what the walk comes to, and then the rules of what's in the instances it made, as `check`
				// asks them. With nothing to make a program of the rules, they wait for when the program runs, as they do where nothing can be built.
				ask_strictly(t, file, kit)
				if !program_has_errors(file) do lower_to_check(file)
				ask_strictly(t, file, kit)
			} else {
				check_generated_code(file)
			}
		}
		// Errors in code made from a query are shown at the query, as they are to a person.
		move_to_queries(file)
		// A mistake in a file that isn't Sloppy, as a migration, is said in that file, which says what it expects in a comment as well.
		sources := make([dynamic]^Source_File, context.temp_allocator)
		append(&sources, file)
		for other in c.root_files do append(&sources, other)
		for file in sources do for part in parts_of(file) {
			text := file.text[part.start:part.end]
			lines := strings.split_lines(text)
			errors_on := make([][dynamic]Found, len(lines), context.temp_allocator)
			related_on := make([][dynamic]Found, len(lines), context.temp_allocator)
			// Where a place is, and whether it's sound: where its offset says, with its span in its file and on its line.
			place :: proc(t: ^testing.T, file: ^Source_File, part: Source_Part, f: Found, what: string) -> (line: int, ok: bool) {
				if f.pos.offset < part.start || f.pos.offset > part.end {
					testing.expectf(t, false, "%s: %s at offset %d, outside its file: %s", part.path, what, f.pos.offset, f.text)
					return 0, false
				}
				before := file.text[part.start:f.pos.offset]
				line_start := strings.last_index_byte(before, '\n') + 1
				if strings.has_prefix(before[line_start:], BYTE_ORDER_MARK) do line_start += len(BYTE_ORDER_MARK)
				line = strings.count(before, "\n") + 1
				col := strings.rune_count(before[line_start:]) + 1
				testing.expectf(t, int(f.pos.line) == line && int(f.pos.col) == col, "%s:%d:%d: %s whose offset is at %d:%d: %s", part.path, f.pos.line, f.pos.col, what, line, col, f.text)
				if f.end < f.pos.offset || f.end > part.end {
					testing.expectf(t, false, "%s:%d:%d: %s ending at offset %d, before it starts or outside its file: %s", part.path, line, col, what, f.end, f.text)
				} else if strings.contains(file.text[f.pos.offset:f.end], "\n") && !spans_lines(f.text) {
					testing.expectf(t, false, "%s:%d:%d: %s underlining more than its line: %s", part.path, line, col, what, f.text)
				}
				return line, true
			}
			for d in file.diagnostics {
				// A mistake in a message's format string shows up as `%!(...)`.
				testing.expectf(t, !strings.contains(d.message, "%!") && !strings.contains(d.help, "%!"), "%s:%d: a garbled message: %s (%s)", part.path, d.pos.line, d.message, d.help)
				if path_at(file, d.pos.offset) == part.path {
					if line, ok := place(t, file, part, {d.message, d.help, d.pos, d.end}, "an error"); ok do append(&errors_on[line - 1], Found{d.message, d.help, d.pos, d.end})
				}
			}
			for source in sources do for d in source.diagnostics do for r in d.related {
				if related_file(source, r) != file || path_at(file, r.pos.offset) != part.path do continue
				if line, ok := place(t, file, part, {r.label, "", r.pos, r.end}, "a related place"); ok do append(&related_on[line - 1], Found{r.label, "", r.pos, r.end})
			}
			for line, i in lines {
				total += held_to(t, file, part.path, i + 1, expected_on(line, "error"), errors_on[i][:], "error")
				held_to(t, file, part.path, i + 1, expected_on(line, "related"), related_on[i][:], "related place")
			}
		}
	}
	return total
}

// Pairs what a line asks for with what's on it, as many as can be, so one asking for less can't take what only a longer one fits. What's
// left over on either side is a failure. Says how many were asked for.
@(private = "file")
held_to :: proc(t: ^testing.T, file: ^Source_File, path: string, line: int, wants: []Expected, found: []Found, what: string) -> int {
	fits :: proc(want: Expected, f: Found) -> bool {
		return strings.contains(f.text, want.text) || strings.contains(f.help, want.text)
	}
	pair :: proc(w: int, wants: []Expected, found: []Found, owner: []int, tried: []bool) -> bool {
		for f, j in found {
			if tried[j] || !fits(wants[w], f) do continue
			tried[j] = true
			if owner[j] < 0 || pair(owner[j], wants, found, owner, tried) {
				owner[j] = w
				return true
			}
		}
		return false
	}
	owner := make([]int, len(found), context.temp_allocator)
	slice.fill(owner, -1)
	for want, w in wants {
		if pair(w, wants, found, owner, make([]bool, len(found), context.temp_allocator)) do continue
		texts := make([dynamic]string, context.temp_allocator)
		for f in found do append(&texts, f.text)
		testing.expectf(t, false, "%s:%d: expected %s %s containing %q, but got %v", path, line, what == "error" ? "an" : "a", what, want.text, texts[:])
	}
	for f, j in found {
		if owner[j] < 0 {
			testing.expectf(t, false, "%s:%d:%d: unexpected %s, underlining `%s`: %s", path, f.pos.line, f.pos.col, what, file.text[f.pos.offset:max(f.end, f.pos.offset)], f.text)
		} else if want := wants[owner[j]]; want.has_underlined {
			under := file.text[f.pos.offset:max(f.end, f.pos.offset)]
			testing.expectf(t, under == want.underlined, "%s:%d:%d: expected `%s` underlined, but it's `%s`: %s", path, line, f.pos.col, want.underlined, under, f.text)
		}
	}
	return len(wants)
}


// Whether this process takes a sweep's `i`th file. `test.sh` splits a sweep by running it several times with SLOPPY_SWEEP_SHARD set, "2/6" for the
// third of six: the checker's state is global, so it can't use threads. Without it, every file is taken.
sweep_takes :: proc(i: int) -> bool {
	which, _, count := strings.partition(os.get_env("SLOPPY_SWEEP_SHARD", context.temp_allocator), "/")
	shard, shard_ok := strconv.parse_int(which)
	shards, shards_ok := strconv.parse_int(count)
	return !shard_ok || !shards_ok || shards < 1 || i % shards == shard
}

// A compiler spends most of its life looking at half-typed code, so it has to survive any of it.
@(test)
broken_code_does_not_crash :: proc(t: ^testing.T) {
	if TEST_TIER != "all" do return
	paths := slice.concatenate([][]string{list_slop(TESTS_DIR + "/ok"), list_slop(TESTS_DIR + "/err")})
	// The compiler never frees anything: right for one program, but tens of gigabytes for all of these.
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	check_alone :: proc(arena: ^virtual.Arena, program: ^Source_File, part: Source_Part, pieces: ..string) {
		context.allocator = virtual.arena_allocator(arena)
		check_program(with_text(program, part, strings.concatenate(pieces)))
		free_all(context.allocator)
		free_all(context.temp_allocator)
	}
	runs := 0
	for path, i in paths {
		if !sweep_takes(i) do continue
		program := load_file(path)
		for part in parts_of(program) {
			original := program.text[part.start:part.end]
			step := max(len(original) / 150, 1)
			for cut := 0; cut < len(original); cut += step {
				// Cut short, as if still typing.
				check_alone(&arena, program, part, original[:cut])
				// With a piece missing from the middle.
				check_alone(&arena, program, part, original[:cut], original[min(cut + 7, len(original)):])
				runs += 2
			}
		}
	}
	fmt.printfln("survived %d broken programs", runs)
}

// What a sweep through `.feature` files puts in place of a line or a piece of one: what means something to Gherkin, quotes and holes, and what
// a scanner can trip on, as a NUL, bytes that aren't UTF-8, a line break in the middle, and words long enough that something slow takes ages.
@(private = "file")
AWKWARD := []string{"|", "\"", "'", "${", "@", "<x>", "\"\"\"", "{", "}", "\\", "#", ":", "\x00", "\xff\xfe", "\r\n", "Given", "Examples:"}

// A long line, in one word, in many, and as what was there again and again, which has a step's own words all through it: a match tried at
// every place in such a line took 42 s on 1,200 characters.
@(private = "file")
LONG_LINES :: 3

@(private = "file")
Breakage :: struct {
	kind: enum {
		Cut, // ends at `at`
		Without_Line, // line `at` taken out
		Line_Twice,
		Lines_Swapped, // line `at` and the next
		Line_Is, // line `at`'s text, after its indentation, is the `with`th awkward piece
		Piece_Is, // the piece from `at` to `end` is
	},
	at, end, with: int,
}

// Each way a file is broken, in a fixed order, so each case has a number to share out by and to name if it fails. A `.feature` file gets every third
// line and about a third of its pieces replaced, which in a measure kept 195 of 196 different errors and all of Gherkin's own, for a third of the time.
@(private = "file")
breakages :: proc(text: string, is_feature: bool) -> []Breakage {
	out := make([dynamic]Breakage)
	starts := make([dynamic]int)
	append(&starts, 0)
	for ch, i in transmute([]u8)text do if ch == '\n' && i + 1 < len(text) do append(&starts, i + 1)
	ways := len(AWKWARD) + LONG_LINES
	for start in starts[1:] do append(&out, Breakage{kind = .Cut, at = start - 1})
	step := max(len(text) / 150, 1)
	for at := 0; at < len(text); at += step do append(&out, Breakage{kind = .Cut, at = at})
	for _, line in starts {
		append(&out, Breakage{kind = .Without_Line, at = line}, Breakage{kind = .Line_Twice, at = line})
		if line + 1 < len(starts) do append(&out, Breakage{kind = .Lines_Swapped, at = line})
		if !is_feature || line % 3 == 0 do for with in 0 ..< ways do append(&out, Breakage{kind = .Line_Is, at = line, with = with})
	}
	// Pieces between spaces, as many as a line has; in a long file, every so many of them.
	pieces := make([dynamic][2]int)
	for i := 0; i < len(text); {
		if text[i] == ' ' || text[i] == '\t' || text[i] == '\n' || text[i] == '\r' {
			i += 1
			continue
		}
		start := i
		for i < len(text) && text[i] != ' ' && text[i] != '\t' && text[i] != '\n' && text[i] != '\r' do i += 1
		append(&pieces, [2]int{start, i})
	}
	stride := max(len(pieces) / (is_feature ? 27 : 80), 1)
	for k := 0; k < len(pieces); k += stride {
		for with in 0 ..< ways do append(&out, Breakage{kind = .Piece_Is, at = pieces[k][0], end = pieces[k][1], with = with})
	}
	return out[:]
}

@(private = "file")
awkward_piece :: proc(with: int, own: string) -> string {
	if with < len(AWKWARD) do return AWKWARD[with]
	if with == len(AWKWARD) do return strings.repeat("a", 1200)
	if with == len(AWKWARD) + 1 || strings.trim_space(own) == "" do return strings.repeat("word ", 240)
	again := strings.concatenate({strings.trim_space(own), " "})
	return strings.repeat(again, 1200 / len(again) + 1)
}

@(private = "file")
broken_text :: proc(text: string, b: Breakage) -> string {
	line_end :: proc(text: string, at: int) -> int {
		end := strings.index_byte(text[at:], '\n')
		return end < 0 ? len(text) : at + end + 1
	}
	starts := make([dynamic]int)
	append(&starts, 0)
	for ch, i in transmute([]u8)text do if ch == '\n' && i + 1 < len(text) do append(&starts, i + 1)
	switch b.kind {
	case .Cut:
		return text[:b.at]
	case .Without_Line:
		start := starts[b.at]
		return strings.concatenate({text[:start], text[line_end(text, start):]})
	case .Line_Twice:
		start := starts[b.at]
		end := line_end(text, start)
		line := text[start:end]
		if !strings.has_suffix(line, "\n") do line = strings.concatenate({line, "\n"})
		return strings.concatenate({text[:start], line, text[start:]})
	case .Lines_Swapped:
		start, middle := starts[b.at], starts[b.at + 1]
		end := line_end(text, middle)
		second := text[middle:end]
		if !strings.has_suffix(second, "\n") do second = strings.concatenate({second, "\n"})
		return strings.concatenate({text[:start], second, text[start:middle], text[end:]})
	case .Line_Is:
		start := starts[b.at]
		end := line_end(text, start)
		indent := start
		for indent < end && (text[indent] == ' ' || text[indent] == '\t') do indent += 1
		return strings.concatenate({text[:indent], awkward_piece(b.with, text[indent:end]), "\n", text[end:]})
	case .Piece_Is:
		return strings.concatenate({text[:b.at], awkward_piece(b.with, text[b.at:b.end]), text[b.end:]})
	}
	return text
}

@(private = "file")
awkward_said :: proc(with: int) -> string {
	if with < len(AWKWARD) do return fmt.aprintf("%q", AWKWARD[with])
	long := []string{"1,200 `a`s", "240 words", "itself again to 1,200 characters"}
	return long[with - len(AWKWARD)]
}

@(private = "file")
breakage_said :: proc(b: Breakage) -> string {
	switch b.kind {
	case .Cut: return fmt.aprintf("cut at byte %d", b.at)
	case .Without_Line: return fmt.aprintf("without line %d", b.at + 1)
	case .Line_Twice: return fmt.aprintf("line %d twice", b.at + 1)
	case .Lines_Swapped: return fmt.aprintf("lines %d and %d swapped", b.at + 1, b.at + 2)
	case .Line_Is: return fmt.aprintf("line %d's text as %s", b.at + 1, awkward_said(b.with))
	case .Piece_Is: return fmt.aprintf("bytes %d to %d as %s", b.at, b.end, awkward_said(b.with))
	}
	return ""
}

// How long checking one broken file can take before it counts as a blow-up: a few milliseconds is usual, so this is room for a machine running
// everything else at once. Past `SWEEP_HANG_SECONDS` it isn't going to end, and the process says which case it was and stops.
@(private = "file")
SWEEP_SLOW_SECONDS :: 3
@(private = "file")
SWEEP_HANG_SECONDS :: 30

// What the case being checked is, said by a signal handler if it doesn't end or it crashes, as the crash itself only says where in the compiler.
@(private = "file")
sweep_case: [1024]u8
@(private = "file")
sweep_case_len: int
@(private = "file")
SWEEP_CRASHES :: [?]posix.Signal{.SIGILL, .SIGSEGV, .SIGBUS, .SIGTRAP, .SIGFPE, .SIGABRT}
@(private = "file")
sweep_runners: [len(SWEEP_CRASHES)]posix.sigaction_t

@(private = "file")
sweep_hung :: proc "c" (sig: posix.Signal) {
	said := " didn't end in time\n"
	posix.write(2, &sweep_case[0], uint(sweep_case_len))
	posix.write(2, raw_data(said), len(said))
	_exit(1)
}

// Says which case it was, then gives the signal back to the test runner's handler, which it meets again as the crash happens again.
@(private = "file")
sweep_crashed :: proc "c" (sig: posix.Signal) {
	said := " crashed\n"
	posix.write(2, &sweep_case[0], uint(sweep_case_len))
	posix.write(2, raw_data(said), len(said))
	for crash, i in SWEEP_CRASHES do if crash == sig do posix.sigaction(sig, &sweep_runners[i], nil)
}

// A `.feature` file is text someone types too, so checking one never crashes or takes ages, however it's broken, and nor does checking its steps
// while it's whole. A table row that was a lone `|` crashed the compiler, and a long line took 42 s, both found by reading the code.
@(test)
broken_features_do_not_crash :: proc(t: ^testing.T) {
	if TEST_TIER != "all" do return
	programs := make([dynamic]string)
	for dir in ([]string{TESTS_DIR + "/ok", TESTS_DIR + "/gherkin"}) {
		entries, _ := os.read_all_directory_by_path(dir, context.allocator)
		for e in entries {
			if e.type != .Directory do continue
			inside, _ := os.read_all_directory_by_path(e.fullpath, context.allocator)
			for f in inside do if strings.has_suffix(f.name, ".feature") {
				append(&programs, e.fullpath)
				break
			}
		}
	}
	slice.sort(programs[:])
	testing.expect(t, len(programs) >= 2, "the programs with `.feature` files should be there")
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	posix.signal(.SIGALRM, sweep_hung)
	// On a stack of its own, as running out of stack is one way to crash, and the handler couldn't run on the one that ran out.
	handler_stack := make([]byte, 256 * 1024)
	alternate := posix.stack_t{ss_sp = raw_data(handler_stack), ss_size = len(handler_stack)}
	previous_stack: posix.stack_t
	posix.sigaltstack(&alternate, &previous_stack)
	defer posix.sigaltstack(&previous_stack, nil)
	crashed := posix.sigaction_t{sa_handler = sweep_crashed, sa_flags = {.ONSTACK}}
	for crash, i in SWEEP_CRASHES do posix.sigaction(crash, &crashed, &sweep_runners[i])
	defer for crash, i in SWEEP_CRASHES do posix.sigaction(crash, &sweep_runners[i], nil)
	if source_overrides == nil do source_overrides = make(map[string]string)
	runs, number := 0, 0
	for dir in programs {
		program := load_file(dir)
		files := make([dynamic]string)
		for part in parts_of(program) do append(&files, part.path)
		entries, _ := os.read_all_directory_by_path(dir, context.allocator)
		for e in entries do if strings.has_suffix(e.name, ".feature") do append(&files, e.fullpath)
		slice.sort(files[:])
		for path in files {
			data, err := os.read_entire_file(path, context.allocator)
			if err != nil do continue
			original := string(data)
			whole, _ := absolute_path(path, context.allocator)
			is_feature := strings.has_suffix(path, ".feature")
			// A `.feature` file is read as the program is checked, so the program is as it is, and a `.slop` file is a part of it.
			part := parts_of(program)[0]
			for p in parts_of(program) do if p.path == path do part = p
			for b in breakages(original, is_feature) {
				number += 1
				if !sweep_takes(number) do continue
				{
					context.allocator = virtual.arena_allocator(&arena)
					text := broken_text(original, b)
					sweep_case_len = copy(sweep_case[:], fmt.tprintf("checking %s with %s", path, breakage_said(b)))
					if is_feature do source_overrides[whole] = text
					started := time.tick_now()
					posix.alarm(SWEEP_HANG_SECONDS)
					check_program(with_text(program, part, is_feature ? original_part(program, part) : text))
					posix.alarm(0)
					took := time.duration_seconds(time.tick_since(started))
					testing.expectf(t, took < SWEEP_SLOW_SECONDS, "checking %s with %s took %.1f s", path, breakage_said(b), took)
					if is_feature do delete_key(&source_overrides, whole)
				}
				free_all(virtual.arena_allocator(&arena))
				free_all(context.temp_allocator)
				runs += 1
			}
		}
	}
	fmt.printfln("survived %d broken feature and step files", runs)
}

@(private = "file")
original_part :: proc(program: ^Source_File, part: Source_Part) -> string {
	return program.text[part.start:part.end]
}

@(test)
parsed_parts_keep_their_own_names_and_errors :: proc(t: ^testing.T) {
	first :: "fn original(value: int): int { return value }\n"
	bad :: "fn broken() { let n = }\n"
	last :: "fn later(a: int, b: int, c: int, d: int): int { return a + b + c + d }\n"
	text :: first + bad + last
	parts := []Source_Part{
		{"first.slop", 0, len(first), false},
		{"bad.slop", len(first), len(first + bad), false},
		{"last.slop", len(first + bad), len(text), false},
	}
	file := Source_File{text = text, parts = parts}
	ast := parse_file(&file)
	testing.expect_value(t, ast.fns[0].name, "original")
	testing.expect_value(t, ast.fns[0].args[0].name, "value")
	testing.expect_value(t, ast.fns[len(ast.fns)-1].name, "later")
	testing.expect(t, strings.contains(format_diagnostics(&file), "bad.slop:1:"))
}

@(test)
errors_are_formatted_with_the_source :: proc(t: ^testing.T) {
	file := new(Source_File)
	file.path = "x.slop"
	file.text = "fn f(a: int?): int {\n  return a\n}\n"
	check_program(file)
	text := format_diagnostics(file)
	testing.expect(t, strings.contains(text, "x.slop:2:10: error: this return: expected `int`, but this is `int?`"), text)
	testing.expect(t, strings.contains(text, "  return a\n"), text)
	testing.expect(t, strings.contains(text, "         ^\n"), text)
	testing.expect(t, strings.contains(text, "help: This might be empty."), text)
}

@(private = "file")
string_of :: proc(t: ^testing.T, source: string) -> (String_Lit, ^Source_File) {
	file := new(Source_File)
	file.path = "x.slop"
	file.text = source
	ast := parse_file(file)
	if len(ast.consts) != 1 do return {}, file
	lit, _ := ast.consts[0].value.v.(String_Lit)
	return lit, file
}

@(test)
multiline_strings_lose_their_indentation :: proc(t: ^testing.T) {
	lit, file := string_of(t, "let A = \"\"\"\n    one\n\n      two\n    three \"quoted\"\n    \"\"\"\n")
	testing.expect_value(t, len(file.diagnostics), 0)
	testing.expect_value(t, lit.segments[0], "one\n\n  two\nthree \"quoted\"")

	// A closing delimiter at the left edge removes nothing, and the text can be empty.
	lit, file = string_of(t, "let A = \"\"\"\n  kept\n\"\"\"\n")
	testing.expect_value(t, lit.segments[0], "  kept")
	lit, file = string_of(t, "let A = \"\"\"\n  \"\"\"\n")
	testing.expect_value(t, len(file.diagnostics), 0)
	testing.expect_value(t, lit.segments[0], "")

	// Interpolation keeps its place, and an expression can span lines without being dedented.
	lit, file = string_of(t, "let A = \"\"\"\n  a ${x}\n  b ${y} c\n  \"\"\"\n")
	testing.expect_value(t, len(lit.parts), 2)
	testing.expect_value(t, lit.segments[0], "a ")
	testing.expect_value(t, lit.segments[1], "\nb ")
	testing.expect_value(t, lit.segments[2], " c")

	// Escapes work the same, and a backslash keeps `\"\"\"` from closing it.
	lit, file = string_of(t, "let A = \"\"\"\n  tab\\tend \\\"\"\" \\$5\n  \"\"\"\n")
	testing.expect_value(t, len(file.diagnostics), 0)
	testing.expect_value(t, lit.segments[0], "tab\tend \"\"\" $5")

	lit, file = string_of(t, "let A = \"a\\n\\\"b\\\\ ${x} c\"\n")
	testing.expect_value(t, lit.segments[0], "a\n\"b\\ ")
	testing.expect_value(t, lit.segments[1], " c")

	// A file's line endings aren't part of what it says, so CRLF gives the same text. A `\\r` that's written out still means one.
	lit, file = string_of(t, "let A = \"\"\"\r\n    one\r\n\r\n      two\\r\r\n    ${x}\r\n    \"\"\"\r\n")
	testing.expect_value(t, len(file.diagnostics), 0)
	testing.expect_value(t, lit.segments[0], "one\n\n  two\r\n")
	lit, file = string_of(t, "let A = \"\"\"\r\n  \"\"\"\r\n")
	testing.expect_value(t, len(file.diagnostics), 0)
	testing.expect_value(t, lit.segments[0], "")
	lit, file = string_of(t, "let A = ```\r\n    a\\n\r\n    b\r\n    ```\r\n")
	testing.expect_value(t, len(file.diagnostics), 0)
	testing.expect_value(t, lit.segments[0], "a\\n\nb")

	// A raw string has no parts, whatever it looks like.
	lit, file = string_of(t, "let A = `a${x}\\n`\n")
	testing.expect_value(t, len(lit.parts), 0)
	testing.expect_value(t, lit.segments[0], "a${x}\\n")
	lit, file = string_of(t, "let A = ```\n  `a` ${x}\n  ```\n")
	testing.expect_value(t, len(lit.parts), 0)
	testing.expect_value(t, lit.segments[0], "`a` ${x}")
}

@(test)
multiline_string_mistakes_are_explained :: proc(t: ^testing.T) {
	expect_error :: proc(t: ^testing.T, source, want: string, line: int) {
		file := new(Source_File)
		file.path = "x.slop"
		file.text = source
		parse_file(file)
		found := false
		for d in file.diagnostics {
			found = found || (strings.contains(d.message, want) && int(d.pos.line) == line)
		}
		testing.expectf(t, found, "expected %q on line %d of:\n%s\ngot:\n%s", want, line, source, format_diagnostics(file))
	}
	expect_error(t, "let A = \"\"\"text\n  \"\"\"\n", "starts on the line after", 1)
	expect_error(t, "let A = \"\"\"\n  text\"\"\"\n", "goes on its own line", 1)
	expect_error(t, "let A = \"\"\"\n      fine\n    less\n      \"\"\"\n", "indented less", 3)
	expect_error(t, "let A = \"\"\"\n  never closed\n", "never closed", 1)
	expect_error(t, "let A = \"\"\"\n  a\n  b\\q\n  \"\"\"\n", "isn't an escape", 3)
	expect_error(t, "let A = \"\"\"\n  a\n  b ${1 +}\n  \"\"\"\n", "expected an expression", 3)
	expect_error(t, "let A = ```text\n  ```\n", "starts on the line after", 1)
	expect_error(t, "let A = ```\n  text```\n", "goes on its own line", 1)
	expect_error(t, "let A = ```\n  never closed\n", "never closed", 1)
	expect_error(t, "let A = `one\n  two`\n", "never closed", 1)
	expect_error(t, "let A = \"\"\"\r\n      fine\r\n    less\r\n      \"\"\"\r\n", "indented less", 3)
	expect_error(t, "let A = \"${'}\n", "never closed", 1)
	expect_error(t, "let a = client.query {\n  # }\nnot indented\n}\n", "indent this line", 3)
	expect_error(t, "let a = client.query { q(a }", "unclosed `(`", 1)
	expect_error(t, "let a = client.query { q(\"} }", "unclosed `\"`", 1)
	expect_error(t, "let a = client.query {\n  query { }\n", "never closed", 1)
	expect_error(t, "fn f() { client.query { # } more }", "after the literal block starting at", 1)
	expect_error(t, "let A = '\\\nlet B = 1\n", "never closed", 1)
	// A character goes no further than its line, even after a backslash, so what's on the next line is still read.
	expect_error(t, "let A = '\\\nlet B = \"\n", "this string is never closed", 2)
}

// `tests/err` can't say that help is missing. A line that has no value isn't told to write `return` in front of it.
@(test)
only_a_value_on_the_last_line_is_told_to_return :: proc(t: ^testing.T) {
	cases := []struct {
		source: string,
		help:   string,
	}{
		{"fn f(): int {\n  1\n}\n", "Its last line is a value. Write `return` in front of it."},
		{"fn f(): int {\n  print(\"x\")\n}\n", "Add a `return` before this `}`, or leave out the return type if it returns nothing."},
		{"fn f(): int {\n  let x = 1\n}\n", "Add a `return` before this `}`, or leave out the return type if it returns nothing."},
		{"fn f(a: bool) {\n  if a { return 1 }\n  print(\"x\")\n}\n", ""},
	}
	for each in cases {
		file := new(Source_File)
		file.path = "x.slop"
		file.text = each.source
		check_program(file)
		testing.expectf(t, len(file.diagnostics) == 1 && file.diagnostics[0].help == each.help, "expected one error with the help %q in:\n%s\ngot:\n%s", each.help, each.source, format_diagnostics(file))
	}
}

// `main` gets nothing or the command line, and gives back nothing or a `Result<void, E>`. Anything else was C that didn't compile, or a value thrown away.
@(test)
main_is_told_what_it_can_take_and_give :: proc(t: ^testing.T) {
	cases := []struct {
		source, message, help: string,
	}{
		{"fn main(x: int) {\n  print(\"${x}\")\n}\n", "`main` takes nothing, or the command line as `List<string>`", "Write `fn main(x: List<string>)` for the command line, or `fn main()`."},
		{"fn main(args: List<int>) {\n  print(\"${args.length}\")\n}\n", "`main` takes nothing, or the command line as `List<string>`", "Write `fn main(args: List<string>)`"},
		{"fn main(args: List<string>, n: int) {\n  print(\"${args.length} ${n}\")\n}\n", "`main` takes nothing, or the command line as `List<string>`", "or `fn main()`."},
		{"fn main(): int {\n  return 3\n}\n", "`main` returns nothing or a `Result<void>`, not `int`", "Leave out what it returns, and call `exit(code)`"},
		{"fn main() {\n  return \"x\"\n}\n", "`main` returns nothing or a `Result<void>`, not `string`", "Take the value out of its `return`, and call `exit(code)`"},
		{"fn main(): Result<int> {\n  return Ok(3)\n}\n", "`main` would throw away the `int` in its `Ok`, as nothing reads it", "Return `Result<void>`, with `Ok()` at the end."},
		{"fn main<T>() {\n}\n", "`main` can't have type parameters", "Leave out `<T>`."},
		// A `try` with no `return Ok()` after it is said once, where the `try` is.
		{"fn num(): Result<int> {\n  return Ok(4)\n}\nfn main() {\n  let n = try num()\n  print(\"${n}\")\n}\n", "`try` makes `main` return a `Result`, so it has to end with `return Ok(...)`", "Add `return Ok()` at the end"},
	}
	for each in cases {
		file := new(Source_File)
		file.path = "x.slop"
		file.text = each.source
		check_program(file)
		testing.expectf(t, len(file.diagnostics) == 1 && strings.has_prefix(file.diagnostics[0].message, each.message) && strings.contains(file.diagnostics[0].help, each.help), "expected one error, %q with help %q, in:\n%s\ngot:\n%s", each.message, each.help, each.source, format_diagnostics(file))
	}
	for source in ([]string{"fn main() {\n}\n", "fn main(args: List<string>) {\n  print(\"${args.length}\")\n}\n", "fn main(): Result<void> {\n  return Ok()\n}\n", "fn main(): Result<void, Error> {\n  return Err(Error(\"no\"))\n}\n", "fn main(): never {\n  exit(2)\n}\n"}) {
		file := new(Source_File)
		file.path = "x.slop"
		file.text = source
		check_program(file)
		testing.expectf(t, len(file.diagnostics) == 0, "expected no errors in:\n%s\ngot:\n%s", source, format_diagnostics(file))
	}
}

// What comes of a mistake has its type in it, as `List<<error>>`, and an error about that would only say the first one again in words nobody wrote.
@(test)
the_type_of_a_mistake_isnt_shown :: proc(t: ^testing.T) {
	file := new(Source_File)
	file.path = "x.slop"
	file.text = "fn square(n: int): int {\n  return n * n\n}\n\nfn main() {\n  let results = Task.all([1, 2].map(n => () => square(n)))\n  print(\"${results}\")\n}\n"
	check_program(file)
	shown := format_diagnostics(file)
	testing.expectf(t, len(file.diagnostics) == 1 && !strings.contains(shown, "<error>"), "expected one error, about the closure, got:\n%s", shown)
}

// What a type that says an interface is told to write is for the error that it lacks a method. Another reason, as a method that takes something
// else, comes first by the method's name, and has no help about the methods that are missing as well: those are the next error's.
@(test)
what_to_write_for_an_interface_is_only_for_a_missing_method :: proc(t: ^testing.T) {
	file := new(Source_File)
	file.path = "x.slop"
	file.text = "interface Kept {\n  fn amount(self): int\n  fn clear(self)\n}\ntype Bag: Kept = { n: int }\nfn Bag.amount(self, more: int): int { return self.n + more }\nfn main() {}\n"
	check_program(file)
	ok := len(file.diagnostics) == 1 && strings.contains(file.diagnostics[0].message, "its `amount` takes different parameters") && file.diagnostics[0].help == ""
	testing.expectf(t, ok, "expected one error, about what `amount` takes, with no help, got:\n%s", format_diagnostics(file))
}

// A default's type parameters are its `self`'s type, the interface's own and then the method's, and only the method's are written on it.
// So the fix for a bound that's missing goes where the parameter is written: on the method, or on the interface. This used to index the
// method's with the default's, and crash.
@(test)
a_missing_bound_in_a_default_is_fixed_where_its_parameter_is_written :: proc(t: ^testing.T) {
	cases := [][2]string {
		{"interface Src<T> {\n  fn next(self): T\n  fn lt(self): bool { return self.next() < self.next() }\n}\nfn main() {}\n", "interface Src<T: Ord> {"},
		{"interface Src<A, T: Shown> {\n  fn next(self): T\n  fn lt(self): bool { return self.next() < self.next() }\n}\ninterface Shown { fn shown(self): string }\nfn main() {}\n", "interface Src<A, T: Shown + Ord> {"},
		{"interface Col<X> {\n  fn note<A, U>(self, a: A, u: U): bool { return u < u }\n}\nfn main() {}\n", "fn note<A, U: Ord>(self"},
		{"import std/json\ninterface Col {\n  fn note<U>(self, u: U): string { return json.encode(u) }\n}\nfn main() {}\n", "fn note<U: Marshal>(self"},
		{"interface Col<T: Ord> {\n  fn next(self): T\n  fn sum(self): T { return self.next() + self.next() }\n}\nfn main() {}\n", "interface Col<T: Arithmetic> {"},
	}
	for each in cases {
		file := new(Source_File)
		file.path = "x.slop"
		file.text = each[0]
		check_program(file)
		ok := len(file.diagnostics) == 1 && file.diagnostics[0].fix.has
		testing.expectf(t, ok, "expected one error with a fix, got:\n%s", format_diagnostics(file))
		if !ok do continue
		fix := file.diagnostics[0].fix
		again := new(Source_File)
		again.path = "x.slop"
		again.text = strings.concatenate({each[0][:fix.from], fix.text, each[0][fix.to:]})
		testing.expectf(t, strings.contains(again.text, each[1]), "the fix should write %q, and wrote:\n%s", each[1], again.text)
		check_program(again)
		testing.expectf(t, len(again.diagnostics) == 0, "what the fix wrote should check, got:\n%s", format_diagnostics(again))
	}
}

// A record written without its type is told about `.{ }`, which is what it wanted where the type is known, and what the fix writes checks.
@(test)
a_record_without_its_type_is_told_about_the_dot :: proc(t: ^testing.T) {
	source := "type P = { x: int }\nfn f(): P {\n  let p: P = { x: 1 }\n  return p\n}\n"
	file := new(Source_File)
	file.path = "x.slop"
	file.text = source
	check_program(file)
	ok := len(file.diagnostics) == 1 && strings.contains(file.diagnostics[0].help, "write `.{ x: ... }`") && file.diagnostics[0].fix.has
	testing.expectf(t, ok, "expected one error that says a dot in front is what's missing, with a fix, got:\n%s", format_diagnostics(file))
	if !ok do return
	fix := file.diagnostics[0].fix
	again := new(Source_File)
	again.path = "x.slop"
	again.text = strings.concatenate({source[:fix.from], fix.text, source[fix.to:]})
	check_program(again)
	testing.expectf(t, len(again.diagnostics) == 0, "what the fix wrote should check, got:\n%s", format_diagnostics(again))
}

// An undeclared `T` in a function's signature is told where to declare it, and the fix puts it there beside any already declared.
@(test)
an_undeclared_type_parameter_says_where_it_goes :: proc(t: ^testing.T) {
	cases := []struct {
		source, help, fix: string,
		errors:            int,
	}{
		{"fn f(x: T): T {\n  return x\n}\n", "Declare the type parameter: `fn f<T>(...)`.", "<T>", 1},
		{"type B = { n: int }\nfn B.pick<A>(self, a: A, b: U): U {\n  return b\n}\n", "Declare the type parameter: `fn B.pick<A, U>(...)`.", ", U", 1},
		// Only the first gets a fix, as both would go in the same place. Another round of `sloppy fix` does the next.
		{"fn pair(a: K, b: V): (K, V) {\n  return (a, b)\n}\n", "Declare the type parameter: `fn pair<K>(...)`.", "<K>", 2},
		// A longer name is more likely a type that's misspelt or wasn't imported.
		{"fn f(x: Quux) {\n}\n", NOTHING_BY_THAT_NAME, "", 1},
	}
	for each in cases {
		file := new(Source_File)
		file.path = "x.slop"
		file.text = each.source
		check_program(file)
		ok := len(file.diagnostics) == each.errors && file.diagnostics[0].help == each.help && file.diagnostics[0].fix.text == each.fix
		if ok && each.errors > 1 do ok = !file.diagnostics[1].fix.has
		testing.expectf(t, ok, "expected %d errors, the first with the help %q and the fix %q, in:\n%s\ngot:\n%s", each.errors, each.help, each.fix, each.source, format_diagnostics(file))
	}
}

// A bound a `T` needs is added to the ones it has, and `Arithmetic` takes the place of an `Ord`. A bound that another gives, or that's written twice, is left out, and the old name `Num` becomes `Arithmetic`.
@(test)
a_bound_fix_adds_to_what_is_there :: proc(t: ^testing.T) {
	cases := []struct {
		source, fixed: string,
	}{
		{"interface Shown { fn label(self): string }\nfn top<T: Shown>(xs: List<T>): T? { return xs.max() }\n", "fn top<T: Shown + Ord>("},
		{"interface Shown { fn label(self): string }\nfn neg<T: Shown + Ord>(x: T): T { return -x }\n", "fn neg<T: Shown + Arithmetic>("},
		{"fn one<T: Ord + Arithmetic>(x: T): T { return x }\n", "fn one<T: Arithmetic>("},
		{"fn one<T: Arithmetic + Ord>(x: T): T { return x }\n", "fn one<T: Arithmetic>("},
		// The bound's old name.
		{"fn one<T: Num>(x: T): T { return x }\n", "fn one<T: Arithmetic>("},
		{"interface Shown { fn label(self): string }\nfn one<T: Shown + Ord + Shown>(x: T): T { return x }\n", "fn one<T: Shown + Ord>("},
	}
	for each in cases {
		file := new(Source_File)
		file.path = "x.slop"
		file.text = each.source
		check_program(file)
		ok := len(file.diagnostics) == 1 && file.diagnostics[0].fix.has
		if ok {
			fix := file.diagnostics[0].fix
			ok = strings.contains(strings.concatenate({file.text[:fix.from], fix.text, file.text[fix.to:]}, context.temp_allocator), each.fixed)
		}
		testing.expectf(t, ok, "expected one error whose fix makes %q, in:\n%s\ngot:\n%s", each.fixed, each.source, format_diagnostics(file))
	}
}

// A type written into a signature by a fix is whatever the type is, and `Order_Line` has a `_` in its name as much as `List<_>` has one where
// nothing says what's in it: only the second is left without a fix, as `_` can't be written for a type.
@(test)
a_type_with_an_underscore_in_its_name_is_written_by_a_fix :: proc(t: ^testing.T) {
	cases := []struct {
		source, fixed: string,
	}{
		{"pub type Order_Line = { id: int }\npub fn first() {\n  return Order_Line { id: 1 }\n}\nfn main() { print(\"${first().id}\") }\n", "pub fn first(): Order_Line {"},
		{"pub type Order_Line = { id: int }\nfn line(): Order_Line { return Order_Line { id: 2 } }\npub let LINE = line()\nfn main() { print(\"${LINE.id}\") }\n", "pub let LINE: Order_Line = line()"},
		{"type Shape_Kind = | Round | Square\nfn main() {\n  var kind = Shape_Kind.Round\n  match kind {\n    Shape_Kind.Square => print(\"square\"),\n    _ => print(\"other\"),\n  }\n  kind = Shape_Kind.Round\n}\n", "var kind: Shape_Kind = Shape_Kind.Round"},
		// What's in the list is still unknown, so there's nothing to write.
		{"pub fn none() {\n  return []\n}\nfn main() { print(\"${none().length}\") }\n", ""},
	}
	for each in cases {
		file := new(Source_File)
		file.path = "x.slop"
		file.text = each.source
		check_program(file)
		ok := len(file.diagnostics) >= 1 && file.diagnostics[0].fix.has == (each.fixed != "")
		if ok && each.fixed != "" {
			fix := file.diagnostics[0].fix
			ok = strings.contains(strings.concatenate({file.text[:fix.from], fix.text, file.text[fix.to:]}, context.temp_allocator), each.fixed)
		}
		testing.expectf(t, ok, "expected a first error whose fix makes %q, in:\n%s\ngot:\n%s", each.fixed, each.source, format_diagnostics(file))
	}
}

// What a standard library called something before is told to a program that uses the library's type, and not to one whose own type has the
// library's name: `fs.delete` on a program's `type fs` isn't `fs.remove`, nor is `.file` on its `type fetch` `.formFile`.
@(test)
a_programs_own_type_gets_no_old_name_hint :: proc(t: ^testing.T) {
	sources := []string {
		"type fs = | remove | keep\nfn fs.label(self): string { return \"x\" }\nfn main() {\n  let a = fs.delete\n  print(a.label())\n}\n",
		"type fetch = | one | two\nfn fetch.formFile(self): int { return 1 }\nfn main() {\n  let a = fetch.one\n  print(\"${a.file()}\")\n}\n",
		"type fetch = | one | two\nfn fetch.formFile(self): int { return 1 }\nfn main() {\n  let a = fetch.one\n  print(\"${a.file}\")\n}\n",
	}
	for source in sources {
		file := new(Source_File)
		file.path = "x.slop"
		file.text = source
		check_program(file)
		ok := len(file.diagnostics) >= 1
		for d in file.diagnostics do if strings.contains(d.help, "now") || d.fix.has do ok = false
		testing.expectf(t, ok, "expected an error with no old name's hint, in:\n%s\ngot:\n%s", source, format_diagnostics(file))
	}
}

// A top-level `let` of something that can change is told the function to write instead, named after it.
@(test)
a_top_level_call_is_told_what_function_to_write :: proc(t: ^testing.T) {
	file := new(Source_File)
	file.path = "x.slop"
	file.text = "import std/tasks { Atom }\n\nfn make(): int { return 1 }\nlet FIXTURE_TABLES = [Atom.new(make())]\n"
	check_program(file)
	testing.expectf(t, len(file.diagnostics) == 1 && strings.contains(file.diagnostics[0].help, "write `fn fixtureTables(): List<Atom<int>> { return ... }` to make a new one each time"), "got:\n%s", format_diagnostics(file))
}

// `tests/err` only checks that the right line gets the right error; each of these checks that there are no others.
@(test)
one_mistake_gets_one_error :: proc(t: ^testing.T) {
	sources := []string {
		"fn f(a: int?, b: int?): int {\n  if let a, let b { return a }\n  return 0\n}\n",
		"fn f(a: int?, b: int?): int {\n  if let x a { return x }\n  return 0\n}\n",
		"fn f(a: int?) {\n  while let x a { print(\"${x}\") }\n}\n",
		"fn f( {\n}\n",
		"fn f(a: int, {\n  print(\"${a}\")\n}\n",
		"fn f(1) {\n}\n",
		"fn f(a: int, 2, b: int): int {\n  return a\n}\n",
		"fn f(type: int, b: int): int {\n  return b\n}\n",
		"fn f(): int {\n  1\n}\n",
		"fn f(a: bool) {\n  if a { return 1 }\n  2\n}\n",
		"fn f(x: int) {\n  x + 1\n}\n",
		"fn f(pairs: List<(int, int)>) {\n  for (a, b), c in pairs { print(\"${a} ${b} ${c}\") }\n}\n",
		// A function inside another is read as the closure it should be, and one at the start of a line ends the one before, which is missing a `}`.
		"fn f(): int {\n  fn g(a: int): int {\n    return a\n  }\n  return g(1)\n}\n",
		"fn f(): int {\n  if true {\n    return g()\n\nfn g(): int {\n  return 2\n}\n",
		"fn f(x: u8): u8 {\n  var y = x\n  y +%= 1\n  return y\n}\n",
		// A `cases` table with something wrong in it still gives the test its columns' names, or leaves the test alone if it can't.
		"test \"t\" {\n  cases {\n    a | b\n    1 | 2 | 3\n    4 | 5\n  }\n  assert a == b\n}\n",
		"test \"t\" {\n  cases {\n    a | b\n    1 | 2 |\n  }\n  assert a == b\n}\n",
		"test \"t\" {\n  cases {\n    a | b\n    | 1 | 2\n  }\n  assert a == b\n}\n",
		"test \"t\" {\n  cases {\n    a | b\n    || true | 2\n  }\n  assert a == b\n}\n",
		"test \"t\" {\n  cases {\n    a | b\n    1 | \"x\"\n    2 | 3\n  }\n  assert \"${a}\" == b\n}\n",
		"test \"t\" {\n  cases {\n    a | b\n  }\n  assert a == b\n}\n",
		"test \"t\" {\n  cases {\n    1 | 2\n  }\n  assert a == b\n}\n",
		"test \"t\" {\n  cases {\n    a, b\n    1, 2\n  }\n  assert a == b\n}\n",
		"test \"t\" {\n  cases {\n    a = 1\n  }\n  assert a == 1\n}\n",
		"test \"t\" {\n  let x = 1\n  cases {\n    a\n    1\n  }\n  assert a == x\n}\n",
		"test \"t\" {\n  cases {\n    a | b\n    1 | (x: int) => {\n      return x\n    }\n  }\n  assert b(a) == 1\n}\n",
		"test \"t\" {\n  cases {\n    a | unused\n    1 | 2\n  }\n  assert a == 1\n}\n",
		"test \"t\" {\n  cases {\n    a | b\n    1 | None\n  }\n  assert a == 1 && b == None\n}\n",
		"fn f() {\n  cases {\n    a\n    1\n  }\n}\n",
		// A loop where a value goes is read whole, so its `}` doesn't end the function.
		"fn f(): int {\n  var i = 0\n  let r = while i < 10 { i += 1 }\n  print(\"${i}\")\n  return i\n}\n",
		"fn f() {\n  var x = 1\n  defer x = 50\n  print(\"${x}\")\n}\n",
		"type L(rank: int, tags: List<string> = []) =\n  | A(1, [])\n  | B(2, [])\n",
		"fn f(p: { x: int }): int {\n  return p.x\n}\nfn g(): int {\n  return f(.{ x: 1 })\n}\n",
		"type Deep = { a: { x: int } }\n",
		// One character that doesn't belong inside a name: the rest of the name is read as if it weren't there.
		"fn ma​in() {}\n",
		"fn ma\xFFin() {}\n",
		// A mistake in `into`'s braces is that mistake alone: what the braces would have read isn't said to be unread as well.
		"type U = { id: int, name: string }\ntype B = { id: string, name: string }\nfn f(b: B): U {\n  return b into U { id: b.idd.length }\n}\n",
		"type U = { id: int, name: string }\ntype B = { id: string, name: string }\nfn f(b: B): U {\n  return b into U { id: b.id.length, nam: \"x\" }\n}\n",
		"type U = { id: int, name: string }\ntype B = { id: string, name: string }\nfn f(b: B): U {\n  return b into U { id: b.id }\n}\n",
		// A field of the wrong type isn't also a `..` that does nothing: the `..` may have been meant for it.
		"type U = { id: int, locale: string = \"en\" }\ntype B = { locale: string? }\nfn f(b: B): U {\n  return b into U { id: 1, .. }\n}\n",
		// What leaves the function from the braces is said once, and not again as the `let`'s `else` that doesn't leave.
		"type U = { id: int }\ntype B = { n: int? }\nfn f(b: B): U? {\n  return b into U { id: { let n = b.n else { return None }\n n } }\n}\n",
	}
	for source in sources {
		file := new(Source_File)
		file.path = "x.slop"
		file.text = source
		check_program(file)
		testing.expectf(t, len(file.diagnostics) == 1, "expected one error in:\n%s\ngot:\n%s", source, format_diagnostics(file))
	}
}

// Whatever it's made of, too much of it is one error saying so, and what comes after isn't reported as missing. Up to the limit it's an ordinary program.
@(test)
too_deep_is_one_error :: proc(t: ^testing.T) {
	if TEST_TIER != "all" do return
	Shape :: struct {
		start, repeat, middle, close, end: string,
		fine:                              int,
	}
	shapes := []Shape {
		{"fn f(): int { return ", "(", "1", ")", " }\n", 250},
		{"fn f(): int { return ", "- ", "1", "", " }\n", 250},
		{"fn f(): bool { return ", "!", "true", "", " }\n", 250},
		{"fn g(x: int): int { return x }\nfn f(): int { return ", "g(", "1", ")", " }\n", 250},
		{"fn f(): string { return ", "\"${", "1", "}\"", " }\n", 80},
		{"fn f() {\n", "while true {\n", "print(\"x\")\n", "}\n", "}\n", 20},
		{"fn f() {\n", "if true {\n", "print(\"x\")\n", "}\n", "}\n", 120},
		// Nothing else in here is an expression, or anything else that counts.
		{"fn f() {\n", "scope s {\n", "", "}\n", "}\n", 0},
		{"type T = { x: ", "List<", "int", ">", " }\n", 250},
		{"fn g<T>(): int { return 1 }\nfn f(): int { return g<", "List<", "int", ">", ">() }\n", 100},
		{"type T = { x: ", "(", "int", ")", " }\n", 250},
		{"type T = { x: ", "fn(): ", "int", "", " }\n", 250},
		{"fn f(): int { return 1", " + 1", "", "", " }\n", 900},
		{"fn f(): string { return \"a\"", ".trim()", "", "", " }\n", 450},
		{"fn f(x: int) { if x == 0 { print(\"a\") }", " else if x == 0 { print(\"a\") }", "", "", " }\n", 900},
		// Chains inside chains are as deep as they add up to, though neither alone is near a limit.
		{"fn f(): int { return ", "(", "1", " + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1)", " }\n", 80},
		// `is` and `..` are only ever links of a chain, and neither of these means anything.
		{"fn f(x: bool) { let _ = x", " is .A", "", "", " }\n", 0},
		{"fn f() { let _ = 1", "..2", "", "", " }\n", 0},
	}
	build :: proc(s: Shape, n: int) -> string {
		return strings.concatenate({s.start, strings.repeat(s.repeat, n), s.middle, strings.repeat(s.close, n), s.end, "fn after(): Missing { return nothing }\n"})
	}
	for s in shapes {
		for n in ([]int{2000, 100000}) {
			file := new(Source_File)
			file.path = "x.slop"
			file.text = build(s, n)
			check_program(file)
			testing.expectf(t, len(file.diagnostics) == 1 && (strings.contains(file.diagnostics[0].message, "nested too deeply") || strings.contains(file.diagnostics[0].message, "too long")), "%q x %d gave:\n%v", s.repeat, n, file.diagnostics)
		}
		if s.fine == 0 do continue
		file := new(Source_File)
		file.path = "x.slop"
		file.text = build(s, s.fine)
		check_program(file)
		// Its only errors are about what's written after it.
		testing.expectf(t, len(file.diagnostics) == 2 && strings.contains(file.diagnostics[0].message, "Missing"), "%q x %d gave:\n%v", s.repeat, s.fine, file.diagnostics)
	}
	// Exactly where the limits are, since a limit nobody can see could quietly stop leaving room for a stack.
	Exactly :: struct {
		shape:     Shape,
		ok:        int,
		mentioned: string,
	}
	for e in ([]Exactly{{shapes[0], 254, "256 levels"}, {shapes[12], 999, "1000 links"}}) {
		file := new(Source_File)
		file.path = "x.slop"
		file.text = build(e.shape, e.ok)
		check_program(file)
		testing.expectf(t, len(file.diagnostics) == 2, "%q x %d gave:\n%v", e.shape.repeat, e.ok, file.diagnostics)
		over := new(Source_File)
		over.path = "x.slop"
		over.text = build(e.shape, e.ok + 1)
		check_program(over)
		testing.expectf(t, len(over.diagnostics) == 1 && strings.contains(over.diagnostics[0].message, e.mentioned), "%q x %d gave:\n%v", e.shape.repeat, e.ok + 1, over.diagnostics)
	}
	// Just past the limit in a reading that's only being tried, whose other reading would be hundreds of errors about comparing things.
	{
		tried := new(Source_File)
		tried.path = "x.slop"
		tried.text = build(shapes[9], 300)
		check_program(tried)
		testing.expectf(t, len(tried.diagnostics) == 1 && strings.contains(tried.diagnostics[0].message, "nested too deeply"), "type arguments gave:\n%v", tried.diagnostics)
	}
	// A `${...}` is as deep as what it's in, and its contents count toward that, though it has a parser of its own.
	{
		strings_of_chains := new(Source_File)
		strings_of_chains.path = "x.slop"
		strings_of_chains.text = strings.concatenate({"fn f(): string { return ", strings.repeat("\"${", 100), "1", strings.repeat(" + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1 + 1}\"", 100), " }\n"})
		check_program(strings_of_chains)
		testing.expectf(t, len(strings_of_chains.diagnostics) == 1 && strings.contains(strings_of_chains.diagnostics[0].message, "too long"), "chains in strings gave:\n%v", strings_of_chains.diagnostics)
		in_strings := new(Source_File)
		in_strings.path = "x.slop"
		in_strings.text = strings.concatenate({"fn f(): string { return ", strings.repeat("\"${", 100), strings.repeat("(", 200), "1", strings.repeat(")", 200), strings.repeat("}\"", 100), " }\n"})
		check_program(in_strings)
		testing.expectf(t, len(in_strings.diagnostics) == 1 && strings.contains(in_strings.diagnostics[0].message, "nested too deeply"), "nesting in strings gave:\n%v", in_strings.diagnostics)
	}
	// What a pattern holds can be too deep without being reached by anything else.
	file := new(Source_File)
	file.path = "x.slop"
	file.text = strings.concatenate({"fn f(t: int?) { match t {\n", strings.repeat("Some(", 100000), "1", strings.repeat(")", 100000), " => print(\"x\")\n_ => print(\"y\")\n} }\n"})
	check_program(file)
	testing.expectf(t, len(file.diagnostics) == 1 && strings.contains(file.diagnostics[0].message, "nested too deeply"), "a pattern gave:\n%v", file.diagnostics)
}

// Each declaration is as tall as it is, so a file of many small ones is nowhere near a limit, whatever they add up to.
@(test)
many_declarations_are_each_their_own_height :: proc(t: ^testing.T) {
	b := strings.builder_make()
	for i in 0 ..< 1200 do fmt.sbprintf(&b, "type T%d = {{ x: int? }}\n", i)
	strings.write_string(&b, "type Query = {")
	for i in 0 ..< 1200 do fmt.sbprintf(&b, " item%d: T%d?,", i, i)
	strings.write_string(&b, " }\n")
	file := new(Source_File)
	file.path = "x.slop"
	file.text = strings.to_string(b)
	check_program(file)
	testing.expectf(t, len(file.diagnostics) == 0, "gave:\n%v", file.diagnostics)
}

// A package too deep to read is reported once, in that package, and nothing is said about what its importer wanted from it. The same goes for one file of a directory.
@(test)
too_deep_stops_at_the_package :: proc(t: ^testing.T) {
	deep := strings.concatenate({"pub fn f(): int { return ", strings.repeat("(", 300), "1", strings.repeat(")", 300), " }\n"})
	dir := "build/too_deep"
	write_program(t, dir, {{"sloppy.scoop", "source: \".\"\n"}, {"main.slop", "import lib\nfn main() { print(\"${lib.f()} ${lib.g()}\") }\n"}})
	testing.expect(t, os.make_directory_all(fmt.aprintf("%s/lib", dir)) == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/lib/lib.slop", dir), deep) == nil)
	code, output := sloppy_in(".", "check", dir)
	testing.expectf(t, code == 1 && strings.count(output, ": error:") == 1 && strings.contains(output, "nested too deeply"), "exit %d:\n%s", code, output)

	files := "build/too_deep_files"
	write_program(t, files, {{"a.slop", deep}, {"b.slop", "fn main() { let x: Missing = 1 }\n\"never closed\n"}})
	code, output = sloppy_in(".", "check", files)
	testing.expectf(t, code == 1 && strings.count(output, ": error:") == 1 && strings.contains(output, "nested too deeply"), "a directory. exit %d:\n%s", code, output)

	// `fmt` reads it the same way, and leaves it alone.
	code, output = sloppy_in(".", "fmt", "build/too_deep/lib/lib.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "nested too deeply"), "fmt. exit %d:\n%s", code, output)
	kept, _ := os.read_entire_file("build/too_deep/lib/lib.slop", context.allocator)
	testing.expect(t, string(kept) == deep, "fmt changed what it couldn't read")
}

// A nested loop is looked at again only if the first look found something, so this takes moments; each level used to double the time.
@(test)
deep_loops_finish :: proc(t: ^testing.T) {
	file := new(Source_File)
	file.path = "x.slop"
	file.text = strings.concatenate({"fn main() {\n", strings.repeat("while true {\n", 200), "print(\"x\")\n", strings.repeat("}\n", 200), "}\n"})
	started := time.tick_now()
	check_program(file)
	testing.expectf(t, len(file.diagnostics) == 0, "%v", file.diagnostics)
	testing.expect(t, len(generate_c(file, .Program)) > 0)
	testing.expectf(t, time.tick_since(started) < 20 * time.Second, "took %v", time.tick_since(started))
}

// With no `--backend`, a build is strict where the kit is there, as `test.sh` makes it. A test of what only the C path does, or of what a strict
// build can't do yet, says so with this as its first line: what it starts is built with `--backend c`, through SLOPPY_BACKEND, until it ends.
// `why` says which, so a gap that's closed can be found and the test let go to the default. A test that gives what it starts an environment of
// its own passes `--backend c` itself. Each process runs one test at a time (ODIN_TEST_THREADS=1), so the variable is the test's alone.
C_PATH_ITSELF :: "what's tested is the C path's own"

@(deferred_out = c_path_done)
on_the_c_path :: proc(why: string) -> bool {
	posix.setenv("SLOPPY_BACKEND", "c", true)
	return true
}

c_path_done :: proc(_: bool) {
	posix.unsetenv("SLOPPY_BACKEND")
}

// What tests/run has that only the C path builds, by design or for now, by name: each says why a strict build refuses it.
C_PATH_PROGRAMS :: []string{"extern_symbols", "extern_out"}

// A program to build and run, what it should do, and what it did. The expectations are read before it runs and compared after, both on the test's
// own thread, so only building and running happen elsewhere.
@(private = "file")
Program_Run :: struct {
	path, binary:    string,
	sanitize:        bool,
	release:         bool,
	backend:         string, // `--backend` given, if any
	env:             []string,
	expected_lines:  [dynamic]string,
	expected_exit:   int,
	expected_stderr: [dynamic]string, // each must be there
	built:           bool,
	build_err:       string,
	run_err:         os.Error,
	exit_code:       int,
	stdout, stderr:  string,
}

@(private = "file")
program_run :: proc(path: string, sanitize := true, release := false, named := "", backend := "") -> Program_Run {
	r := Program_Run{path = path, sanitize = sanitize, release = release, backend = backend, expected_lines = make([dynamic]string)}
	for line in strings.split_lines(load_file(path).text) { // a directory's expectations are in the order its files are
		if at := strings.index(line, "// expect: "); at >= 0 {
			append(&r.expected_lines, line[at + len("// expect: "):])
		} else if strings.has_suffix(strings.trim_space(line), "// expect:") {
			append(&r.expected_lines, "")
		} else if at := strings.index(line, "// expect-exit: "); at >= 0 {
			r.expected_exit, _ = strconv.parse_int(strings.trim_space(line[at + len("// expect-exit: "):]))
		} else if at := strings.index(line, "// expect-stderr: "); at >= 0 {
			append(&r.expected_stderr, strings.trim_space(line[at + len("// expect-stderr: "):]))
		}
	}
	// Each way of building has its own binary, so the same program built two ways can run at once.
	r.binary = fmt.aprintf("build/run_%s%s%s", strings.trim_suffix(filepath.base(path), ".slop"), named != "" ? fmt.tprintf("_%s", named) : sanitize ? "" : release ? "_release" : "_plain", backend != "" ? fmt.tprintf("_%s", backend) : "")
	env := make([dynamic]string)
	environ, _ := os.environ(context.allocator)
	append(&env, ..environ)
	append(&env, "SLOPPY_CHECK_LEAKS=1")
	// For a program that writes a file of its own, so each way it's built gets its own file.
	append(&env, fmt.aprintf("SLOPPY_TEST_BINARY=%s", r.binary))
	r.env = env[:]
	return r
}

// What `os.process_exec` does, for every test that runs something: its exit, and what it wrote to stdout and stderr. `os.process_exec` checks its pipes
// without waiting, over and over, which keeps a core busy for as long as the child runs, and a signal during a check is an `EINTR` it gives up on, ending
// the child. Once anything in this process has used `run_child`, SIGCHLD has a handler, and a child's own SIGCHLD can come before its pipes are seen to
// close: on a loaded machine that was a few tests a week failing with `EINTR`. This waits in `poll`, and goes on after a signal.
exec_through_signals :: proc(desc: os.Process_Desc) -> (state: os.Process_State, stdout, stderr: []byte, err: os.Error) {
	desc := desc
	out_read, out_write := os.pipe() or_return
	defer os.close(out_read)
	err_read, err_write := os.pipe() or_return
	defer os.close(err_read)
	desc.stdout, desc.stderr = out_write, err_write
	process, started := os.process_start(desc)
	os.close(out_write)
	os.close(err_write)
	if started != nil do return state, nil, nil, started
	written: [2][dynamic]byte
	polls := [2]posix.pollfd{{fd = posix.FD(os.fd(out_read)), events = {.IN}}, {fd = posix.FD(os.fd(err_read)), events = {.IN}}}
	buffer: [4096]byte
	for polls[0].fd >= 0 || polls[1].fd >= 0 {
		if posix.poll(raw_data(polls[:]), len(polls), -1) < 0 {
			if posix.errno() == .EINTR do continue
			err = os.Platform_Error(posix.errno())
			_ = os.process_kill(process)
			break
		}
		for &p, i in polls {
			if p.fd < 0 || p.revents == {} do continue
			got := posix.read(p.fd, raw_data(buffer[:]), len(buffer))
			if got > 0 do append(&written[i], ..buffer[:got])
			else if got == 0 || posix.errno() != .EINTR do p.fd = -1 // its end, and `poll` passes over a negative one
		}
	}
	waited: os.Error
	state, waited = os.process_wait(process)
	if err == nil do err = waited
	return state, written[0][:], written[1][:], err
}

// Only this part is safe on another thread: it touches nothing of the compiler's, and allocates with the thread's own allocator.
@(private = "file")
build_and_run :: proc(r: ^Program_Run) {
	command := make([dynamic]string)
	append(&command, "build/sloppy", "build")
	if r.sanitize do append(&command, "--sanitize")
	else if r.release do append(&command, "--release")
	if r.backend != "" do append(&command, "--backend", r.backend)
	else if slice.contains(C_PATH_PROGRAMS, strings.trim_suffix(filepath.base(r.path), ".slop")) do append(&command, "--backend", "c")
	append(&command, "-o", r.binary, r.path)
	build_command := command[:]
	build_state, _, build_err, _ := exec_through_signals(os.Process_Desc{command = build_command})
	r.built = build_state.exit_code == 0
	r.build_err = string(build_err)
	if !r.built do return
	// A mistake in the scheduler can hang a program, which should fail its test rather than hold up everything else.
	state, stdout, stderr, err := exec_through_signals(os.Process_Desc{command = {"timeout", "-s", "KILL", "120", r.binary}, env = r.env})
	r.run_err = err
	r.exit_code = state.exit_code
	r.stdout = string(stdout)
	r.stderr = string(stderr)
}

@(private = "file")
report_run :: proc(t: ^testing.T, r: ^Program_Run) {
	path := r.path
	if !testing.expectf(t, r.built, "%s didn't build:\n%s", path, r.build_err) do return
	testing.expectf(t, r.run_err == nil, "%s couldn't run: %v", path, r.run_err)
	testing.expectf(t, r.exit_code == r.expected_exit, "%s exited with %d, wanted %d. stderr:\n%s", path, r.exit_code, r.expected_exit, r.stderr)
	for want in r.expected_stderr do testing.expectf(t, strings.contains(r.stderr, want), "%s: stderr should contain %q, but was:\n%s", path, want, r.stderr)
	got := strings.split_lines(strings.trim_right(r.stdout, "\n"))
	if len(r.expected_lines) == 0 do return
	for want, i in r.expected_lines {
		if i >= len(got) {
			testing.expectf(t, false, "%s: output ended before line %d, %q. stderr:\n%s", path, i + 1, want, r.stderr)
			return
		}
		if got[i] != want {
			// Stderr often says why, and a failure that only shows under load may not show again.
			testing.expectf(t, false, "%s: output line %d is %q, wanted %q. stderr:\n%s", path, i + 1, got[i], want, r.stderr)
			return
		}
	}
	testing.expectf(t, len(got) == len(r.expected_lines), "%s: %d lines of output, wanted %d", path, len(got), len(r.expected_lines))
}

run_with_expectations :: proc(t: ^testing.T, path: string, sanitize := true, release := false) {
	r := program_run(path, sanitize, release)
	build_and_run(&r)
	report_run(t, &r)
}

// How many programs build and run at once. Each is a C compiler and then the program, so this is roughly how many cores they get; most are left for
// whatever runs alongside, such as the sweeps. `SLOPPY_TEST_JOBS` overrides it, and 1 runs one at a time, as before.
@(private = "file")
program_jobs :: proc() -> int {
	if jobs, ok := strconv.parse_int(os.get_env("SLOPPY_TEST_JOBS", context.temp_allocator)); ok && jobs >= 1 do return jobs
	return clamp(cores_allowed() / 3, 1, 8)
}

// The core count is the machine's and ignores a container's limit, so `docker run --cpus 4` on 24 cores would run 8 programs on 4. cgroup v2 gives the
// limit as "QUOTA PERIOD", or "max" for none.
@(private = "file")
cores_allowed :: proc() -> int {
	cores := os.get_processor_core_count()
	text, err := os.read_entire_file("/sys/fs/cgroup/cpu.max", context.temp_allocator)
	if err != nil do return cores
	fields := strings.fields(string(text), context.temp_allocator)
	if len(fields) != 2 do return cores
	quota, quota_ok := strconv.parse_int(fields[0])
	period, period_ok := strconv.parse_int(fields[1])
	if !quota_ok || !period_ok || period <= 0 do return cores
	return clamp((quota + period - 1) / period, 1, cores)
}

@(private = "file")
Run_Queue :: struct {
	runs: []Program_Run,
	next: int,
}

// Runs them all, a few at a time, in the order given, so the longest should come first. What each did is reported in that order too.
@(private = "file")
run_all :: proc(t: ^testing.T, runs: []Program_Run) {
	queue := Run_Queue{runs = runs}
	work :: proc(queue: ^Run_Queue) {
		for {
			i := sync.atomic_add(&queue.next, 1)
			if i >= len(queue.runs) do return
			build_and_run(&queue.runs[i])
		}
	}
	threads := make([dynamic]^thread.Thread)
	for _ in 0 ..< min(program_jobs(), len(runs)) do append(&threads, thread.create_and_start_with_poly_data(&queue, work))
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
	for &r in runs do report_run(t, &r)
}

// How `test.sh` splits the work: "swept" when the sweeps run beside this, "quick" without them. Run on its own, this runs everything.
TEST_TIER :: #config(SLOPPY_TEST_TIER, "all")

// Programs that spend their time waiting on purpose, to find out what happens under real timing.
is_slow_on_purpose :: proc(path: string) -> bool {
	return strings.contains(path, "queue_") || strings.contains(path, "http_workers")
}

// By default every program runs under ASan and UBSan. The backend lab
// compares plain builds under the same expectations and runtime leak checks.
@(test)
programs_produce_the_right_output :: proc(t: ^testing.T) {
	paths := list_slop(TESTS_DIR + "/run")
	testing.expect(t, len(paths) >= 8, "the programs should be there")
	// What waits on purpose goes first, so it isn't what's left running at the end.
	runs := make([dynamic]Program_Run)
	sanitize := !#config(SLOPPY_RUN_PLAIN, false)
	for path in paths do if is_slow_on_purpose(path) && TEST_TIER != "quick" do append(&runs, program_run(path, sanitize))
	for path in paths do if !is_slow_on_purpose(path) do append(&runs, program_run(path, sanitize))
	run_all(t, runs[:])
	fmt.printfln("ran %d programs, %d at a time", len(runs), program_jobs())
}

// `debug` with no limit given shows a value as `debug` without limits does. Each program here that calls `debug` is built from a copy of it
// whose every `debug(` goes through `debugBothWays`, which also writes the value with limits too large to cut anything and says on standard
// error where the two differ, and two built to differ show that it does: one of a record, and one of a record holding a value of an
// interface, which each shows as what it holds would be. Its own output has to be what it says too. It's Sloppy, so it checks whichever way
// the copies are built: the default's, as a user's are.
@(test)
debug_with_limits_shows_what_debug_does :: proc(t: ^testing.T) {
	dir :: "build/debug_both"
	_ = os.remove_all(dir)
	testing.expect(t, os.make_directory_all(dir + "/run") == nil, dir)
	runs := make([dynamic]Program_Run)
	// The copies are in a directory like tests/run, with the rest of it, and what's beside it, linked, so what a program finds there is there.
	beside, _ := os.read_all_directory_by_path(TESTS_DIR, context.allocator)
	for e in beside do if e.name != "run" {
		whole, _ := filepath.abs(e.fullpath, context.allocator)
		testing.expect(t, os.symlink(whole, fmt.tprintf("%s/%s", dir, e.name)) == nil, e.fullpath)
	}
	entries, err := os.read_all_directory_by_path(TESTS_DIR + "/run", context.allocator)
	testing.expect(t, err == nil, "tests/run should be there")
	for e in entries {
		whole, _ := filepath.abs(e.fullpath, context.allocator)
		copied := fmt.aprintf("%s/run/%s", dir, e.name)
		main := e.type == .Directory ? fmt.aprintf("%s/main.slop", e.fullpath) : e.fullpath
		text, read := os.read_entire_file(main, context.allocator)
		name := strings.trim_suffix(e.name, ".slop")
		if !strings.has_suffix(main, ".slop") || read != nil || !calls_debug(string(text)) || slice.contains(DEBUG_BOTH_LEFT_OUT, name) {
			testing.expect(t, os.symlink(whole, copied) == nil, copied)
			continue
		}
		if e.type == .Directory {
			testing.expect(t, os.make_directory_all(copied) == nil, copied)
			inside, _ := os.read_all_directory_by_path(e.fullpath, context.allocator)
			for f in inside do if f.name != "main.slop" {
				linked, _ := filepath.abs(f.fullpath, context.allocator)
				testing.expect(t, os.symlink(linked, fmt.tprintf("%s/%s", copied, f.name)) == nil, f.fullpath)
			}
			testing.expect(t, os.write_entire_file(fmt.tprintf("%s/main.slop", copied), debug_both_ways(string(text))) == nil, copied)
		} else {
			testing.expect(t, os.write_entire_file(copied, debug_both_ways(string(text))) == nil, copied)
		}
		by_c := false
		for pinned in DEBUG_BOTH_ON_THE_C_PATH do by_c ||= pinned[0] == name
		append(&runs, program_run(copied, sanitize = false, named = "debug_both", backend = by_c ? "c" : ""))
	}
	testing.expect(t, len(runs) >= 100, "the programs that call `debug` should be there")
	// And two where they're different, as the check writes the value with `total: 1` for `short`: what's compared is said, for a record,
	// and for one holding a value of an interface, which is compared as well.
	write_program(t, dir + "/differs", {
		{"a.slop", debug_both_ways("type R = { a: int, s: string }\nfn main() {\n  print(debug(R { a: 1, s: \"x\" })) // expect: R { a: 1, s: \"x\" }\n}\n", short = true)},
		{"held.slop", debug_both_ways("type H = { s: Shown }\nfn main() {\n  print(debug(H { s: \"x\" })) // expect: H { s: \"x\" }\n}\n", short = true)},
	})
	append(&runs, program_run(dir + "/differs/a.slop", sanitize = false, named = "debug_both"))
	append(&runs, program_run(dir + "/differs/held.slop", sanitize = false, named = "debug_both"))
	run_all(t, runs[:])
	for r in runs[:len(runs) - 2] do testing.expectf(t, !strings.contains(r.stderr, "debug with limits wrote"), "%s: %s", r.path, r.stderr)
	control, held := runs[len(runs) - 2], runs[len(runs) - 1]
	testing.expectf(t, strings.contains(control.stderr, "debug with limits wrote R… where debug wrote R { a: 1, s: \"x\" }"), "a value written two ways that differ is said: %s", control.stderr)
	testing.expectf(t, strings.contains(held.stderr, "debug with limits wrote H… where debug wrote H { s: \"x\" }"), "a value holding an interface's is compared: %s", held.stderr)
	_ = os.remove_all(dir)
}

// What's compared built by `--backend c`, as a strict build can't build its copy, and why: the two whose C is prepared for where they are in
// tests/run. The gaps in strict builds' `debug` with limits that this test found are closed, and tests/run/debug_limits_strict.slop has them.
DEBUG_BOTH_ON_THE_C_PATH :: [][2]string{
	{"c_names", "its header is prepared for tests/run/support, where a strict build looks for it"},
	{"extern_struct_rest", "its header is prepared for tests/run/support, where a strict build looks for it"},
}

// What isn't compared, as a copy can't be built anywhere but in tests/run: only the compiler's own tests there may use names that start with `$`.
DEBUG_BOTH_LEFT_OUT :: []string{"marshal_union", "template"}

// Whether a program's code calls `debug` itself, and not a method of that name.
@(private = "file")
calls_debug :: proc(text: string) -> bool {
	return debug_both_ways(text, helper = false) != text
}

// A program with each call of `debug` in its code, outside comments, made a call of `debugBothWays`, added at its end so no line moves.
// `short` cuts what's written with limits at a byte, so a difference is said.
@(private = "file")
debug_both_ways :: proc(text: string, short := false, helper := true) -> string {
	b := strings.builder_make()
	rest := text
	for line in strings.split_lines_after_iterator(&rest) {
		code := line
		if at := strings.index(line, "//"); at >= 0 do code = line[:at]
		for i := 0; i < len(code); i += 1 {
			before := i > 0 ? code[i - 1] : ' '
			if strings.has_prefix(code[i:], "debug(") && !(before == '.' || before == '_' || before >= 'a' && before <= 'z' || before >= 'A' && before <= 'Z' || before >= '0' && before <= '9') {
				strings.write_string(&b, "debugBothWays(")
				i += len("debug(") - 1
				continue
			}
			strings.write_byte(&b, code[i])
		}
		strings.write_string(&b, line[len(code):])
	}
	if !helper do return strings.to_string(b)
	fmt.sbprintf(&b, `
import std/io as debugBothIo

// For debug_with_limits_shows_what_debug_does in the compiler's tests: what %s shows, said on standard error if limits that cut nothing show otherwise.
fn debugBothWays<T>(value: T, depth: int? = None, items: int? = None, chars: int? = None, total: int? = None): string {{
  if depth != None || items != None || chars != None || total != None {{
    return debug(value, depth: depth, items: items, chars: chars, total: total)
  }}
  let plain = debug(value)
  let most = 9223372036854775807
  let cut = debug(value, depth: most, items: most, chars: most, total: %s)
  if cut != plain {{
    debugBothIo.stderr.print("debug with limits wrote ${{cut}} where debug wrote ${{plain}}")
  }}
  return plain
}}
`, "`debug`", short ? "1" : "most")
	return strings.to_string(b)
}

// `debug` without limits is the printer it always was, as a value too, so a program that gives none has nothing of runtime/cut.c; one that
// gives one has it.
@(test)
debug_without_limits_has_nothing_of_cuts :: proc(t: ^testing.T) {
	dir := "build/debug_without_limits"
	for limited in ([]bool{false, true}) {
		call := limited ? "debug(r, total: 5)" : "debug(r)"
		write_program(t, dir, {{"a.slop", fmt.tprintf("type R = {{ a: int, s: string }}\nfn main() {{\n  let r = R {{ a: 1, s: \"x\" }}\n  print(%s)\n  print([r].map(debug).join(\"\"))\n}}\n", call)}})
		code, c := sloppy_in(".", "emit-c", dir)
		if !testing.expectf(t, code == 0, "didn't compile:\n%s", c) do continue
		testing.expectf(t, strings.contains(c, "sl_cut_debug(") == limited && strings.contains(c, "SlCut") == limited, "%s: runtime/cut.c is in the C only with a limit", call)
	}
	_ = os.remove_all(dir)
}

// Under ASan every object goes to malloc, so these also run without it, to give the free lists the same work. A mistake there shows as wrong output or a crash.
// The debug build is the default's, a strict one, and the release build the C path's, so each path has a run without a sanitizer here.
@(test)
programs_run_on_the_free_lists :: proc(t: ^testing.T) {
	runs := make([dynamic]Program_Run)
	for name in ([]string{"lending", "ownership", "collections", "collections_mut", "deep", "unions", "tasks_panic", "tasks_cancel", "tasks_cancel_handle", "tasks_pipeline", "tasks_within", "tasks_timers", "tasks_fs", "parallel_task", "parallel_map", "pool_cancelled", "update_in_place", "atom", "cycles", "drops", "sqlite_drops", "sqlite_pool", "fs_tree", "mut_bytes", "decimal_function_values", "fn_value_conversions", "fn_value_conversions_cycles", "fn_value_conversions_parallel", "interface_generic_methods", "interface_generic_collector", "interface_generic_unconverted", "match_type_in_methods", "http_collector", "http_collector_unused"}) {
		append(&runs, program_run(fmt.tprintf("%s/run/%s.slop", TESTS_DIR, name), sanitize = false))
		append(&runs, program_run(fmt.tprintf("%s/run/%s.slop", TESTS_DIR, name), sanitize = false, release = true, backend = "c"))
	}
	// A program in a directory, which is a package of its own.
	for name in ([]string{"http_collector_package", "http_answer_package", "http_error_package", "json_problem_package"}) {
		append(&runs, program_run(fmt.tprintf("%s/run/%s", TESTS_DIR, name), sanitize = false))
		append(&runs, program_run(fmt.tprintf("%s/run/%s", TESTS_DIR, name), sanitize = false, release = true, backend = "c"))
	}
	run_all(t, runs[:])
}

// `--release` compiles the runtime in with the program, along with whatever headers the program includes, so their names mustn't clash.
@(test)
a_release_build_keeps_the_runtime_out_of_a_programs_way :: proc(t: ^testing.T) {
	dir := "build/release_names"
	write_program(t, dir, {{"a.slop", `
extern "h.h" {
  fn find_bytes(): int
  fn open_file(): int
}
fn main() {
  print("${find_bytes() + open_file()}")
}
`}, {"h.h", "#include <stdint.h>\nstatic int64_t find_bytes(void) { return 1; }\nstatic int64_t open_file(void) { return 2; }\ntypedef int FreeBlock;\nenum { CHUNK_BYTES = 1 };\n"}})
	binary := fmt.tprintf("%s/bin", dir)
	code, built := sloppy_in(".", "build", "--release", "-o", binary, dir)
	testing.expectf(t, code == 0, "didn't build:\n%s", built)
	state, stdout, _, _ := exec_through_signals(os.Process_Desc{command = {binary}})
	testing.expectf(t, state.exit_code == 0 && string(stdout) == "3\n", "exit %d: %s", state.exit_code, string(stdout))
	_ = os.remove_all(dir)
}

// A library named before the C file that calls it links as well as one named after it. With `--as-needed` in a release build, or a static build's
// archives, the linker keeps only what's wanted by the point it reaches the library, so the C goes first whatever order the lines are in.
@(test)
the_order_of_link_lines_doesnt_matter :: proc(t: ^testing.T) {
	dir := "build/link_order"
	modes: [dynamic]string
	append(&modes, "", "--release")
	// Alpine's image has the static libraries, and this machine may not.
	if path_exists("/etc/alpine-release") do append(&modes, "--static")
	for library_first in ([]bool{true, false}) {
		lines := library_first ? "link \"pkg:sqlite3\"\nlink \"h.c\"\n" : "link \"h.c\"\nlink \"pkg:sqlite3\"\n"
		write_program(t, dir, {{"a.slop", strings.concatenate({lines, `extern "h.h" {
  fn has_sqlite(): bool
}
fn main() {
  print("${has_sqlite()}")
}
`})}, {"h.h", "#include <stdbool.h>\nbool has_sqlite(void);\n"}, {"h.c", "#include \"h.h\"\n#include <sqlite3.h>\nbool has_sqlite(void) { return sqlite3_libversion_number() >= 3000000; }\n"}})
		for mode in modes {
			binary := fmt.tprintf("%s/bin", dir)
			args := make([dynamic]string)
			append(&args, "build", "-o", binary)
			if mode != "" do append(&args, mode)
			append(&args, dir)
			code, built := sloppy_in(".", ..args[:])
			testing.expectf(t, code == 0, "library first %v, %s: didn't build:\n%s", library_first, mode, built)
			state, stdout, _, _ := exec_through_signals(os.Process_Desc{command = {binary}})
			testing.expectf(t, state.exit_code == 0 && string(stdout) == "true\n", "library first %v, %s: exit %d: %s", library_first, mode, state.exit_code, string(stdout))
		}
	}
	_ = os.remove_all(dir)
}

// Two archives that each need the other link, whichever is named first. GNU ld looks through an archive once, so the program is linked with its
// libraries in a group, and a library nothing calls is still left out of a release build.
@(test)
libraries_that_need_each_other_link :: proc(t: ^testing.T) {
	dir := "build/link_group"
	cwd, _ := os.get_working_directory(context.allocator)
	lib := fmt.aprintf("%s/%s/lib", cwd, dir)
	// `cyc_a` needs `cyc_b`, from the other archive, which needs `cyc_a2`, from another object in the first.
	write_program(t, dir, {
		{"a.slop", "link \"cyca\"\nlink \"cycb\"\nlink \"cycunused\"\nextern \"h.h\" {\n  fn cyc_a(n: i32): i32\n}\nfn main() {\n  print(\"${cyc_a(3)}\")\n}\n"},
		{"h.h", "int cyc_a(int n);\n"},
		{"lib/a1.c", "int cyc_b(int n);\nint cyc_a(int n) { return 1 + cyc_b(n); }\n"},
		{"lib/a2.c", "int cyc_a2(int n) { return n * 10; }\n"},
		{"lib/b.c", "int cyc_a2(int n);\nint cyc_b(int n) { return cyc_a2(n); }\n"},
		{"lib/unused.c", "int cyc_unused(void) { return 0; }\n"},
	})
	cc := os.get_env("SLOPPY_CC", context.allocator)
	if cc == "" do cc = "clang"
	made :: proc(t: ^testing.T, dir: string, command: ..string) {
		state, stdout, stderr, err := exec_through_signals(os.Process_Desc{command = command, working_dir = dir})
		testing.expectf(t, err == nil && state.exit_code == 0, "%s: %s%s", strings.join(command, " "), string(stdout), string(stderr))
	}
	cc_words := strings.fields(cc)
	for name in ([]string{"a1", "a2", "b", "unused"}) do made(t, lib, ..slice.concatenate([][]string{cc_words, {"-fPIC", "-c", fmt.tprintf("%s.c", name)}}))
	made(t, lib, "ar", "rcs", "libcyca.a", "a1.o", "a2.o")
	made(t, lib, "ar", "rcs", "libcycb.a", "b.o")
	made(t, lib, "ar", "rcs", "libcycunused.a", "unused.o")
	made(t, lib, ..slice.concatenate([][]string{cc_words, {"-shared", "-o", "libcycunused.so", "unused.o"}}))
	// A debug build is linked by lld where it's there, and a release build by the system's linker.
	modes := make([dynamic]string)
	append(&modes, "", "--release")
	// A static build needs the C library's archive, which this machine may not have.
	if path_exists("/etc/alpine-release") || path_exists("/usr/lib/libc.a") do append(&modes, "--static", "--static --release")
	for mode in modes {
		binary := fmt.tprintf("%s/bin", dir)
		args := make([dynamic]string)
		append(&args, "build", "-o", binary)
		append(&args, ..strings.fields(mode))
		append(&args, dir)
		code, built := sloppy_with_env(".", {fmt.tprintf("LIBRARY_PATH=%s", lib)}, ..args[:])
		testing.expectf(t, code == 0, "%s: didn't build:\n%s", mode, built)
		if code != 0 do continue
		// Not told where the unused library is: a debug build needs it, and a release build doesn't.
		env := make([dynamic]string)
		environ, _ := os.environ(context.allocator)
		append(&env, ..environ)
		if mode == "" do append(&env, fmt.tprintf("LD_LIBRARY_PATH=%s", lib))
		state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {binary}, env = env[:]})
		testing.expectf(t, state.exit_code == 0 && string(stdout) == "31\n", "%s: exit %d: %s%s", mode, state.exit_code, string(stdout), string(stderr))
	}
	_ = os.remove_all(dir)
}

// Closures, drops, `share_`s and `trace_`s whose C is the same are merged by a name made from a hash of that C, as types and functions are named
// by one of what they are. Two with the same hash and different text have to stay apart: with a hash of four bits, nearly everything has the same
// hash as something else, and the C still has each definition the whole hash gives it, numbered differently.
@(test)
what_has_the_same_hash_is_told_apart_by_its_text :: proc(t: ^testing.T) {
	definitions :: proc(c: string) -> []string {
		out := make([dynamic]string)
		for line in strings.split_lines(c) {
			if !(strings.has_prefix(line, "static ") && strings.has_suffix(line, "{") || strings.has_prefix(line, "} ") || strings.has_prefix(line, "typedef ")) do continue
			b := strings.builder_make()
			for ch in line do if ch < '0' || ch > '9' do strings.write_rune(&b, ch)
			append(&out, strings.to_string(b))
		}
		slice.sort(out[:])
		return out[:]
	}
	saved := merge_closures
	defer merge_closures, stable_id_hash_bits = saved, 64
	merge_closures = true
	for name in ([]string{"closures", "kinds"}) {
		whole, few: []string
		for bits in ([]uint{64, 4}) {
			stable_id_hash_bits = bits
			text, _ := os.read_entire_file(fmt.tprintf("%s/drops/%s.slop", TESTS_DIR, name), context.allocator)
			file := in_memory(string(text))
			check_program(file)
			testing.expectf(t, len(file.diagnostics) == 0, "%s should check:\n%s", name, format_diagnostics(file))
			c := generate_c(file, .Program)
			testing.expectf(t, len(file.diagnostics) == 0, "%s, %d bits:\n%s", name, bits, format_diagnostics(file))
			if bits == 64 do whole = definitions(c)
			else do few = definitions(c)
		}
		testing.expectf(t, len(whole) > 50 && slice.equal(whole, few), "%s: %d definitions with the whole hash, and %d with four bits of it", name, len(whole), len(few))
	}
}

// Every string is valid UTF-8, so each way in has to make it so, or say that it can't.
@(test)
text_from_outside_is_checked_on_the_way_in :: proc(t: ^testing.T) {
	dir := "build/text_boundaries"
	write_program(t, dir, {{"a.slop", `import std/fs
import std/env
import std/io { stdin }

link "h.c"
extern "h.h" {
  fn not_text(): string
  fn maybe_not_text(): string?
}
fn main(args: List<string>): Result<void, Error> {
  print(args[0])
  print(env.get("SL_NOT_TEXT") ?? "unset")
  print(not_text())
  print(maybe_not_text() ?? "unset")
  print(stdin.readLine() ?? "ended")
  print((try fs.list(args[1])).join(","))
  match args[2] {
    "text" => print(try stdin.readAll())
    _ => print("${(try stdin.readBytes()).length}")
  }
  print(try fs.readText(args[1]))
  return Ok()
}
`}, {"h.h", "const char *not_text(void);\nconst char *maybe_not_text(void);\n"}, {"h.c", "#include \"h.h\"\nconst char *not_text(void) { return \"p\\xFF\"; }\nconst char *maybe_not_text(void) { return \"q\\xFF\"; }\n"}})
	source := new(Source_File)
	source.path = "x.slop"
	source.text = "// fine\nfn main() { print(\"a\xFFb\") }\n"
	check_program(source)
	testing.expectf(t, len(source.diagnostics) >= 1 && strings.contains(source.diagnostics[0].message, "isn't valid UTF-8") && source.diagnostics[0].pos.line == 2, "a source file that isn't text: %s", format_diagnostics(source))

	code, built := sloppy_in(".", "build", "--sanitize", "-o", fmt.tprintf("%s/bin", dir), dir)
	testing.expectf(t, code == 0, "didn't build:\n%s", built)
	run := fmt.tprintf("cd %s && mkdir -p d && : > \"d/n$(printf '\\377')m\" && printf 'a\\377b\\nc\\376' | SL_NOT_TEXT=\"$(printf 'x\\375')\" ./bin \"$(printf 'y\\374')\" d \"$1\"", dir)

	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"bash", "-c", run, "bash", "bytes"}})
	testing.expectf(t, state.exit_code == 1, "exit %d: %s", state.exit_code, string(stderr))
	testing.expectf(t, string(stdout) == "y\uFFFD\nx\uFFFD\np\uFFFD\nq\uFFFD\na\uFFFDb\nn\uFFFDm\n2\n", "the lossy ways in, and bytes staying bytes: %q", string(stdout))
	testing.expectf(t, strings.contains(string(stderr), "can't read d:"), "reading a directory should fail on its own: %s", string(stderr))

	state, stdout, stderr, _ = exec_through_signals(os.Process_Desc{command = {"bash", "-c", run, "bash", "text"}})
	testing.expectf(t, state.exit_code == 1, "exit %d: %s", state.exit_code, string(stderr))
	testing.expectf(t, strings.contains(string(stderr), "stdin isn't valid UTF-8 text, so read it with `stdin.readBytes`"), "readAll should refuse it: %s", string(stderr))
	_ = os.remove_all(dir)
}

// A package whose C reads stdin a byte at a time, as `term`'s does, calls `stdin.readFromC()` first, and in a program with tasks its wait then parks only its
// task: the other one here runs while it waits for what comes late. What waits so is only in a program that calls it and has tasks.
@(test)
c_that_reads_stdin_waits_as_a_task :: proc(t: ^testing.T) {
	dir := "build/stdin_from_c"
	write_program(t, dir, {{"a.slop", `import std/io { stdin }

extern "bytes.h" {
  fn count_bytes(): int
}

fn main() {
  scope s {
    s.spawn(() => {
      stdin.readFromC()
      print("read ${count_bytes()}")
    })
    s.spawn(() => print("the other ran"))
  }
  stdin.readFromC()
  print(debug(stdin.readLine()))
}
`}, {"bytes.h", "#include \"sloppy.h\"\nstatic inline int64_t count_bytes(void) {\n  int64_t n = 0;\n  while (sl_stdin_byte(-1) >= 0) n++;\n  return n;\n}\n"}})
	code, built := sloppy_in(".", "build", "--sanitize", "-o", fmt.tprintf("%s/bin", dir), dir)
	testing.expectf(t, code == 0, "didn't build:\n%s", built)
	run := fmt.tprintf("cd %s && (sleep 0.3; printf 'abc') | ./bin", dir)
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"bash", "-c", run}})
	testing.expectf(t, state.exit_code == 0 && string(stdout) == "the other ran\nread 3\nNone\n", "exit %d: %q %s", state.exit_code, string(stdout), string(stderr))

	c: string
	code, c = sloppy_in(".", "emit-c", dir)
	testing.expectf(t, code == 0 && strings.contains(c, "sl_stdin_wait_hook = sl_stdin_wait"), "with tasks it's set: exit %d", code)
	write_program(t, dir, {{"a.slop", "import std/io { stdin }\nfn main() {\n  stdin.readFromC()\n  print(debug(stdin.readLine()))\n}\n"}})
	code, c = sloppy_in(".", "emit-c", dir)
	testing.expectf(t, code == 0 && !strings.contains(c, "sl_stdin_wait"), "without tasks there's nothing to set: exit %d", code)
	write_program(t, dir, {{"a.slop", "fn main() {\n  scope s { s.spawn(() => print(\"x\")) }\n}\n"}})
	code, c = sloppy_in(".", "emit-c", dir)
	testing.expectf(t, code == 0 && !strings.contains(c, "sl_stdin_wait"), "and a program that never calls it has none of it: exit %d", code)
	_ = os.remove_all(dir)
}

// ASan needs far more address space than this limits it to, so this one runs without it.
@(test)
the_server_survives_running_out_of_address_space :: proc(t: ^testing.T) {
	run_with_expectations(t, TESTS_DIR + "/run/support/low_memory.slop_", sanitize = false)
}

// `json.Value.of` with a format reads back what it wrote with no call for each level, so a value as deep as the writer goes fits a task's stack in a
// debug build, where the recursive reader overflowed it.
@(test)
a_deep_value_reads_back_in_a_task :: proc(t: ^testing.T) {
	run_with_expectations(t, TESTS_DIR + "/run/support/deep_in_a_task.slop_", sanitize = false)
}

// Mutable collections of what can't lead back to them, and records that can't reach anything mutable, get none of the cycle collector. Where something can close a cycle,
// only what's on one is traced: here not `Leaf`, a large acyclic tree, nor `Keeper`, the mutable record that holds it.
@(test)
only_what_can_be_on_a_cycle_is_traced :: proc(t: ^testing.T) {
	for name in ([]string{"collections_mut", "update_in_place", "deep"}) {
		code, c := sloppy_in(".", "emit-c", fmt.tprintf("%s/run/%s.slop", TESTS_DIR, name))
		testing.expectf(t, code == 0 && !strings.contains(c, "sl_cycle"), "%s has some of the collector", name)
	}
	code, c := sloppy_in(".", "emit-c", TESTS_DIR + "/run/cycles.slop")
	testing.expect(t, code == 0 && strings.contains(c, `"Node", true}`) && strings.contains(c, `"Tree", false}`), "the types on cycles should be traced")
	testing.expect(t, !strings.contains(c, `"Leaf"`) && !strings.contains(c, `"Keeper"`) && !strings.contains(c, "drop_Leaf"), "what can't be on a cycle shouldn't be")
}

// On PostgreSQL, a value of a list of rows that's the same in every row is sent once, and only what differs is an array. SQLite's rows are
// bound in its own memory, so nothing there changes.
@(test)
a_value_the_same_in_every_row_is_sent_once :: proc(t: ^testing.T) {
	code, c := sloppy_in(".", "emit-c", TESTS_DIR + "/sql/batch_rows.slop")
	testing.expectf(t, code == 0, "batch_rows.slop didn't compile:\n%s", c)
	same := `select column1, $2::text, $3::float8, $4::bool, $5::text, $6::brows_positive, $7::brows_mood, column8 from unnest($1::int8[], $8::int2[])`
	testing.expect(t, strings.contains(c, same), "the values that are the same in every row should be parameters of their own")
	testing.expect(t, strings.contains(c, `"i------2"`), "and left out of the arrays")
	testing.expect(t, strings.contains(c, `with r(sku, qty) as (select column1, column2 from unnest($1::text[], $2::int8[])`), "a list of rows in a `with` should be typed by where it's used")
	code, c = sloppy_in(".", "emit-c", TESTS_DIR + "/run/sqlite_batch_rows.slop")
	testing.expect(t, code == 0 && !strings.contains(c, `-"`), "SQLite should send every value of every row")
}

// What's wrong in code made from a query is shown at the query, as its own positions are in a text nobody sees, and it has no fix, whose
// offsets would be into that text.
@(test)
a_mistake_in_code_made_from_a_query_is_shown_at_the_query :: proc(t: ^testing.T) {
	file := new(Source_File)
	file.path, file.text = "a.slop", "fn main() {\n  let x = db.sql { select 1 }\n}\n"
	query := Pos{offset = strings.index(file.text, "db.sql"), line = 2, col = 11}
	d := report(file, Pos{offset = 900, line = 40, col = 3}, 905, "the argument `value`: expected `int`")
	d.moved_to = query
	fixed(d, 900, 905, "int(value)")
	shown := format_diagnostics(file)
	testing.expectf(t, strings.contains(shown, "a.slop:2:11: error: in the code made for this query: the argument `value`: expected `int`"), "%s", shown)
	testing.expect(t, !file.diagnostics[0].fix.has, "a fix's offsets would be into the generated text")
}

// A method of a `T`'s bound is the type's own method in each instance, called directly, with no method table made for it.
@(test)
a_bounded_call_is_a_direct_call :: proc(t: ^testing.T) {
	code, c := sloppy_in(".", "emit-c", TESTS_DIR + "/run/bounds.slop")
	testing.expectf(t, code == 0, "bounds.slop didn't compile:\n%s", c)
	lambdas := 0
	// What a lambda does, after the line that names its closure, and with its parameter's type in place of its name.
	body :: proc(chunk: string) -> (string, string) {
		header, _, rest := strings.partition(chunk, "\n")
		_, _, after_env := strings.partition(rest, "\n")
		_, _, param := strings.partition(header, "SlClosure *self, ")
		return after_env, param
	}
	by_param := make(map[string]string, context.temp_allocator)
	direct, direct_param := "", ""
	for chunk in strings.split(c, "\n\n") {
		header, _, _ := strings.partition(chunk, "\n")
		if !strings.has_prefix(header, "static SlString * lambda_") do continue
		if strings.contains(header, "_f_pointLabels_") do direct, direct_param = body(chunk)
		if !strings.contains(header, "_f_labels_") do continue
		lambdas += 1
		testing.expectf(t, (strings.contains(chunk, "_f_label_lent(") || strings.contains(chunk, "_f_label(")) && !strings.contains(chunk, ".vt["), "each instance of `labels` should call its type's `label`, and not through a table of methods:\n%s", chunk)
		text, param := body(chunk)
		by_param[param] = text
	}
	testing.expectf(t, lambdas == 3, "`labels` should have an instance for each of 3 types, and has %d", lambdas)
	// And it costs what a direct call does: the same C, with no extra references taken or released.
	testing.expectf(t, direct != "" && by_param[direct_param] == direct, "`labels<Point>` should be what `pointLabels` is:\n%s\nand:\n%s", by_param[direct_param], direct)

	// With two bounds, a method from either is called directly too, and `described<Point>` is what `pointDescribed` is.
	described := make(map[string]string, context.temp_allocator)
	point_described, point_param := "", ""
	for chunk in strings.split(c, "\n\n") {
		header, _, rest := strings.partition(chunk, "\n")
		if !strings.has_prefix(header, "static SlString * fn_") || !strings.contains(header, "_lent(") do continue
		_, _, param := strings.partition(header, "_lent(")
		if strings.contains(header, "_f_pointDescribed_lent(") do point_described, point_param = rest, param
		if !strings.contains(header, "_f_described_lent(") || strings.contains(chunk, ".vt[") do continue // `Measured`, an interface, goes through its own table
		testing.expectf(t, strings.contains(chunk, "_f_label_lent(") && strings.contains(chunk, "_f_size_lent("), "each instance of `described` should call its type's `label` and `size` straight:\n%s", chunk)
		described[param] = rest
	}
	testing.expectf(t, len(described) == 2, "`described` should have a direct instance for each of 2 types, and has %d", len(described))
	testing.expectf(t, point_described != "" && described[point_param] == point_described, "`described<Point>` should be what `pointDescribed` is:\n%s\nand:\n%s", described[point_param], point_described)
}

// A method of a bound with type parameters of its own is the type's own method made for them, called directly, as any bounded call is. Through a
// value of the interface it's a `dyn_` function for those types, which has a case for each type made a value of the interface, and none when no type
// ever is: then no type's method is made for it at all, and the call is one an optimised build knows can't be reached.
@(test)
nothing_made_a_value_of_an_interface_makes_none_of_its_generic_methods :: proc(t: ^testing.T) {
	code, c := sloppy_in(".", "emit-c", TESTS_DIR + "/run/interface_generic_unconverted.slop")
	testing.expectf(t, code == 0, "interface_generic_unconverted.slop didn't compile:\n%s", c)
	for name in ([]string{"_f_route", "_f_note(", "_f_note_", "thunk_", "vt_", "unconverted_", "if (vt =="}) {
		testing.expectf(t, !strings.contains(c, name), "nothing is made a `Collector`, so nothing should be made for one, and `%s` is there", name)
	}
	testing.expectf(t, strings.count(c, "dyn_") == 6 * 4, "each of the 4 calls through a `Collector` should be one `dyn_` and its `_made`, each declared, defined and called once")
	// And an optimised build is told the call can't be reached, so the branch it's in goes.
	testing.expectf(t, strings.count(c, "_made(void) {\n#ifdef __OPTIMIZE__\n  __builtin_unreachable();") == 4, "each `_made` should say its call can't be reached:\n%s", c)

	code, c = sloppy_in(".", "emit-c", TESTS_DIR + "/run/interface_generic_collector.slop")
	testing.expectf(t, code == 0, "interface_generic_collector.slop didn't compile:\n%s", c)
	dispatches := 0
	for chunk in strings.split(c, "\n\n") {
		header, _, _ := strings.partition(chunk, "\n")
		if !strings.contains(header, " dyn_") || !strings.has_suffix(header, "{") do continue
		dispatches += 1
		testing.expectf(t, strings.count(chunk, "if (vt ==") == 2, "a `dyn_` should have a case for `Doc` and one for `Counter`:\n%s", chunk)
	}
	testing.expectf(t, !strings.contains(c, "__builtin_unreachable"), "a `Collector` is made, so every call through one can be reached")
	testing.expectf(t, dispatches == 5, "there should be a `dyn_` for each of the 5 sets of types, and there are %d", dispatches)

	code, c = sloppy_in(".", "emit-c", TESTS_DIR + "/run/interface_generic_methods.slop")
	testing.expectf(t, code == 0, "interface_generic_methods.slop didn't compile:\n%s", c)
	direct, through := 0, 0
	for chunk in strings.split(c, "\n\n") {
		header, _, _ := strings.partition(chunk, "\n")
		if !strings.has_prefix(header, "static SlString * fn_") || !strings.contains(header, "_f_route_lent(") || !strings.has_suffix(header, "{") do continue
		if strings.contains(chunk, "dyn_") {
			through += 1
		} else {
			testing.expectf(t, strings.contains(chunk, "_f_added") && !strings.contains(chunk, ".vt["), "`route` for a type of its own should call its `added` directly:\n%s", chunk)
			direct += 1
		}
	}
	// `Printer` with two sets of types, `Boxed<bool>`, and `Printer` twice more from `twice`, and the interface itself.
	testing.expectf(t, direct == 4 && through == 1, "`route` should call 4 types' `added` directly and go through the table for `Hook`, and it's %d and %d", direct, through)
}

// An `Api` given no collector tells it nothing, and that costs only a look at the `Api`'s empty one where each route, guard, group and note is added. Nothing
// is made a `Collector`, so no type's methods are made for one, and every call through it is one an optimised build knows can't be reached.
@(test)
an_api_with_no_collector_has_none_of_its_calls :: proc(t: ^testing.T) {
	code, c := sloppy_in(".", "emit-c", TESTS_DIR + "/run/http_collector_unused.slop")
	testing.expectf(t, code == 0, "http_collector_unused.slop didn't compile:\n%s", c)
	for name in ([]string{"unconverted_", "if (vt =="}) {
		testing.expectf(t, !strings.contains(c, name), "nothing is made a `Collector`, so nothing should be made for one, and `%s` is there", name)
	}
	made := strings.count(c, "_made(void) {")
	testing.expectf(t, made > 0 && strings.count(c, "_made(void) {\n#ifdef __OPTIMIZE__\n  __builtin_unreachable();") == made, "each call through the empty `Collector` should be one an optimised build can't reach")
}

// Boxing a value that isn't an object into an interface costs only where it's done. A program that never does gets no box, and one that does gets the C it had
// before plus more: every line of the first is in the second, as many times, so nothing changed for records through an interface.
@(test)
boxing_costs_only_where_it_happens :: proc(t: ^testing.T) {
	PROGRAM :: `
interface Shown for int { fn toString(self): string }
type Cat: Shown = { name: string }
fn Cat.toString(self) { return "cat ${self.name}" }
fn show(x: Shown): string { return x.toString() }
fn ask<T>(x: T): string {
  return match x {
    s: Shown => s.toString()
    _ => "no"
  }
}
fn main() {
  let cats: List<Shown> = [Cat { name: "a" }, Cat { name: "b" }]
  print("${cats} ${cats[0] == cats[1]} ${show(cats[0])} ${ask(Cat { name: "c" })} ${ask(Dog { n: 1 })}")CALL
}
type Dog = { n: int }
LATER`
	filled :: proc(program, call, later: string) -> string {
		with_call, _ := strings.replace_all(program, "CALL", call, context.temp_allocator)
		text, _ := strings.replace_all(with_call, "LATER", later, context.temp_allocator)
		return text
	}
	dir := "build/boxing_costs"
	write_program(t, dir, {{"a.slop", filled(PROGRAM, "", "")}})
	code, without := sloppy_in(".", "emit-c", dir)
	testing.expectf(t, code == 0, "the program without a box didn't compile:\n%s", without)
	write_program(t, dir, {{"a.slop", filled(PROGRAM, "\n  boxed()", "fn boxed() {\n  let n: Shown = 5\n  print(show(n))\n}\n")}})
	code2, with := sloppy_in(".", "emit-c", dir)
	testing.expectf(t, code2 == 0, "the program with a box didn't compile:\n%s", with)
	testing.expect(t, !strings.contains(without, "Held") && strings.contains(with, "Held"), "only the program that boxes should have a box")
	count := make(map[string]int, context.temp_allocator)
	for line in strings.split_lines(with) do count[line] += 1
	for line in strings.split_lines(without) {
		count[line] -= 1
		testing.expectf(t, count[line] >= 0, "boxing changed C that was there without it:\n%s", line)
	}
	_ = os.remove_all(dir)
}

// A method taken from an interface's default is the C that the same method written on the type is: one function for each type that takes
// it, called directly where the type is known and through the interface's table where it's held, and nothing more. Only the number in each
// function's name differs, as that's made from where it was written.
@(test)
a_taken_default_costs_what_the_written_method_does :: proc(t: ^testing.T) {
	PROGRAM :: `interface Shape {
  fn area(self): float
  fn describe(self): stringDEFAULT
}
type Square: Shape = { side: float }
fn Square.area(self) { return self.side * self.side }SQUARE
type Circle: Shape = { r: float }
fn Circle.area(self) { return 3.0 * self.r * self.r }CIRCLE
fn show<T: Shape>(x: T): string { return x.describe() }
fn main() {
  print(Square { side: 2.0 }.describe())
  print(show(Circle { r: 2.0 }))
  let held: List<Shape> = [Square { side: 1.0 }, Circle { r: 1.0 }]
  for h in held { print(h.describe()) }
}
`
	BODY :: " { return \"a shape of ${self.area()}\" }"
	filled :: proc(program, default, square, circle: string) -> string {
		text, _ := strings.replace_all(program, "DEFAULT", default, context.temp_allocator)
		text, _ = strings.replace_all(text, "SQUARE", square, context.temp_allocator)
		text, _ = strings.replace_all(text, "CIRCLE", circle, context.temp_allocator)
		return text
	}
	// The C with each function's number taken out of its name.
	unnumbered :: proc(c: string) -> string {
		b := strings.builder_make(context.temp_allocator)
		rest := c
		for {
			at := strings.index(rest, "fn_")
			if at < 0 do break
			strings.write_string(&b, rest[:at + 3])
			rest = rest[at + 3:]
			digits := 0
			for digits < len(rest) && rest[digits] >= '0' && rest[digits] <= '9' do digits += 1
			rest = rest[digits:]
		}
		strings.write_string(&b, rest)
		return strings.to_string(b)
	}
	dir := "build/default_costs"
	write_program(t, dir, {{"a.slop", filled(PROGRAM, BODY, "", "")}})
	code, taken := sloppy_in(".", "emit-c", dir)
	testing.expectf(t, code == 0, "the program that takes the default didn't compile:\n%s", taken)
	write_program(t, dir, {{"a.slop", filled(PROGRAM, "", "\nfn Square.describe(self): string" + BODY, "\nfn Circle.describe(self): string" + BODY)}})
	code2, written := sloppy_in(".", "emit-c", dir)
	testing.expectf(t, code2 == 0, "the program that writes the method didn't compile:\n%s", written)
	testing.expect(t, strings.contains(taken, "_f_describe_lent(") && strings.count(taken, "_f_describe_lent(") == strings.count(written, "_f_describe_lent("), "each has a `describe` for each type")
	a, b := strings.split_lines(unnumbered(taken)), strings.split_lines(unnumbered(written))
	testing.expectf(t, len(a) == len(b), "a taken default is %d lines of C, and the method written out is %d", len(a), len(b))
	for line, i in a {
		if i >= len(b) do break
		if line != b[i] {
			testing.expectf(t, false, "line %d of the C differs:\n  taken:   %s\n  written: %s", i + 1, line, b[i])
			break
		}
	}
	_ = os.remove_all(dir)
}

// `pair[0]` is the tuple's field and `id.value` is `id`, as `.0` was for each: no bounds check, and nothing beyond what the same function
// on what it holds has.
@(test)
reading_a_part_costs_what_a_field_does :: proc(t: ^testing.T) {
	PROGRAM :: `type UserId(int)
type Shape =
  | Dot
  | Box(int, int)

fn first(p: (int, string)): int { return p[0] + p[1].length }
fn maybe(p: (int, string)?): int { return p?.[0] ?? 0 }
fn held(id: UserId): int { return id.value + 1 }
fn plain(n: int): int { return n + 1 }
fn area(s: Shape): int { return if let b: Shape.Box = s { b[0] * b[1] } else { 0 } }

fn main() {
  print("${first((1, "a"))} ${maybe(None)} ${held(UserId(2))} ${plain(2)} ${area(Shape.Box(2, 3))}")
}
`
	dir := "build/reading_a_part"
	write_program(t, dir, {{"a.slop", PROGRAM}})
	code, c := sloppy_in(".", "emit-c", dir)
	testing.expectf(t, code == 0, "the program didn't compile:\n%s", c)
	// A function's body, the lent one if it has one, with where each line was written left out.
	body :: proc(c, name: string) -> string {
		found := ""
		for chunk in strings.split(c, "\n\n") {
			header, _, rest := strings.partition(chunk, "\n")
			if !strings.has_suffix(header, "{") do continue
			if strings.contains(header, fmt.tprintf("_f_%s_lent(", name)) || found == "" && strings.contains(header, fmt.tprintf("_f_%s(", name)) do found = rest
		}
		b := strings.builder_make(context.temp_allocator)
		for line in strings.split_lines(found, context.temp_allocator) {
			open := strings.index(line, "\"")
			shut := strings.last_index(line, "\"")
			strings.write_string(&b, open >= 0 && shut > open ? strings.concatenate({line[:open], line[shut + 1:]}, context.temp_allocator) : line)
			strings.write_byte(&b, '\n')
		}
		return strings.to_string(b)
	}
	first := body(c, "first")
	testing.expectf(t, strings.contains(first, "->f_0;") && strings.contains(first, "->f_1->len") && !strings.contains(first, "sl_index_unfit"), "a tuple's part is read as its field:\n%s", first)
	testing.expectf(t, strings.contains(body(c, "area"), "v_f_Box.sl_p0") && !strings.contains(body(c, "area"), "sl_index_unfit"), "and so is what a variant holds by position:\n%s", body(c, "area"))
	testing.expectf(t, strings.contains(body(c, "held"), "return") && body(c, "held") == body(c, "plain"), "`id.value` should be the `int` itself:\n%s\nand:\n%s", body(c, "held"), body(c, "plain"))
	ran, out := sloppy_in(".", "run", dir)
	testing.expectf(t, ran == 0 && out == "2 0 3 3 6\n", "exit %d:\n%s", ran, out)
	_ = os.remove_all(dir)
}

// A template's instance is the code you'd write by hand for that type: a block for each field, a field read for `f.get(x)`, and nothing
// made at run time to loop over.
@(test)
an_inline_for_is_its_fields_written_out :: proc(t: ^testing.T) {
	code, c := sloppy_in(".", "emit-c", TESTS_DIR + "/run/inline_for.slop")
	testing.expectf(t, code == 0, "inline_for.slop didn't compile:\n%s", c)
	// A function's lent body, from its first statement, with where each line was written left out.
	body :: proc(c, name: string) -> string {
		lines := make([dynamic]string, context.temp_allocator)
		inside := false
		for line in strings.split_lines(c) {
			if !inside {
				inside = strings.contains(line, fmt.tprintf("_f_%s_lent(", name)) && strings.has_suffix(line, ") {")
				continue
			}
			if line == "}" do break
			cut, _, _ := strings.partition(line, "\"")
			append(&lines, cut)
		}
		return strings.join(lines[:], "\n", context.temp_allocator)
	}
	made, written := body(c, "sumOf"), body(c, "pointSum")
	testing.expectf(t, made != "" && made == written, "`sumOf<Point>` should be what `pointSum` is:\n%s\nand:\n%s", made, written)
	testing.expectf(t, strings.contains(made, "->f_x;") && !strings.contains(made, "sl_alloc") && !strings.contains(made, "List"), "each field should be read where it is, with nothing made to loop over:\n%s", made)
}

// A `Marshal` record's JSON writer is the prelude's `$writeJsonRecord`. What it makes for a record is what the compiler used to write for
// it, as `lineJson` does by hand: a `$jsonRaw` and a `$writeJson` for each field, read where it is, with the `if i == 0` that picks each
// key's text decided before it runs, and nothing made to loop over. A record with no fields gets one too, which writes `{}` at once.
@(test)
a_records_json_writer_is_its_fields_written_out :: proc(t: ^testing.T) {
	code, c := sloppy_in(".", "emit-c", TESTS_DIR + "/run/json_record_writer.slop")
	testing.expectf(t, code == 0, "json_record_writer.slop didn't compile:\n%s", c)
	// A function's body, by what's in its header, without the braces of the blocks a pass is in.
	body :: proc(c, header_has: string) -> (header, body: string) {
		for chunk in strings.split(c, "\n\n") {
			first, _, rest := strings.partition(chunk, "\n")
			if !strings.has_suffix(first, "{") || !strings.contains(first, header_has) do continue
			lines := make([dynamic]string, context.temp_allocator)
			for line in strings.split_lines(rest) do if line != "{" && line != "}" do append(&lines, line)
			return first, strings.join(lines[:], "\n", context.temp_allocator)
		}
		return "", ""
	}
	header, written := body(c, "_f_lineJson_lent(")
	_, _, params := strings.partition(header, "_lent(")
	_, made := body(c, fmt.tprintf("_f___writeJsonRecord_lent(%s", params))
	testing.expectf(t, written != "" && made == written, "`__writeJsonRecord<Line>` should be what `lineJson` is:\n%s\nand:\n%s", made, written)
	testing.expectf(t, strings.count(made, "___jsonRaw_lent(") == 5 && strings.count(made, "___writeJson(") == 4 && strings.count(made, "->f_") == 4, "a `__jsonRaw` and a `__writeJson` for each of 4 fields, and the `}`:\n%s", made)
	testing.expectf(t, !strings.contains(made, "if (") && !strings.contains(made, "sl_alloc") && !strings.contains(made, "List"), "nothing should be asked or made when it runs:\n%s", made)
	// `Nothing`'s, which has no passes, and the `{}` decided before it runs.
	empty := ""
	for chunk in strings.split(c, "\n\n") {
		first, _, rest := strings.partition(chunk, "\n")
		if strings.contains(first, "_f___writeJsonRecord_lent(") && !strings.contains(rest, "___writeJson(") do empty = rest
	}
	testing.expectf(t, strings.count(empty, "___jsonRaw_lent(") == 1 && !strings.contains(empty, "if ("), "a record with no fields should write `{}` at once:\n%s", empty)
}

// A `[]` or `""` that no call gives anything else is, to the C compiler, an immortal `static const` object as the function's first line, under a
// constant that says no call gives it, so what the function asks of it is a constant too, whatever's inlined. One that every call passes on from such a
// parameter is the same, and so is one a closure captures. One that a call gives, or that's only passed on, or that a function's value is, has none of it.
@(test)
an_empty_default_no_call_gives_is_a_constant_object_in_the_c :: proc(t: ^testing.T) {
	code, c := sloppy_in(".", "emit-c", TESTS_DIR + "/run/empty_defaults.slop")
	testing.expectf(t, code == 0, "empty_defaults.slop didn't compile:\n%s", c)
	// The C of the function of this name that has its body, which is its `_lent` one if it has one.
	function :: proc(c, name: string) -> string {
		plain := ""
		for chunk in strings.split(c, "\n\n") {
			first, _, _ := strings.partition(chunk, "\n")
			if !strings.has_prefix(first, "static ") || !strings.has_suffix(first, "{") do continue
			if strings.contains(first, fmt.tprintf("_f_%s_lent(", name)) do return chunk
			if strings.contains(first, fmt.tprintf("_f_%s(", name)) do plain = chunk
		}
		return plain
	}
	// What the empty list or text is set to, laid out once, which nothing counts or frees.
	object :: proc(c, line: string) -> string {
		_, _, rest := strings.partition(line, "&unasked_")
		number, _, _ := strings.partition(rest, ")")
		for l in strings.split_lines(c) do if strings.has_prefix(l, "static const ") && strings.contains(l, fmt.tprintf(" unasked_%s = ", number)) do return l
		return ""
	}
	// Never given; never given and text; passed on, as it is, from one never given; and passed back and forth with another, from one never given.
	for case_ in ([][2]string{{"neverGiven", "sl_a0"}, {"neverGiven", "sl_a1"}, {"counted", "sl_a0"}, {"tick", "sl_a1"}}) {
		text := function(c, case_[0])
		first := ""
		for line in strings.split_lines(text) do if strings.has_prefix(line, "if (!") && strings.contains(line, fmt.tprintf("%s = ((", case_[1])) do first = line
		testing.expectf(t, first != "" && strings.contains(first, "&unasked_"), "`%s`'s %s should be set to the constant when nothing gives it:\n%s", case_[0], case_[1], text)
		given, _, _ := strings.partition(strings.trim_prefix(first, "if (!"), ")")
		testing.expectf(t, strings.contains(c, fmt.tprintf("enum {{ %s = 0 }};", given)), "`%s` should say no call gives it", given)
		immortal := object(c, first)
		testing.expectf(t, strings.contains(immortal, "SL_IMMORTAL") || strings.contains(immortal, "SL_LITERAL(\"\")"), "what `%s` is set to should be an immortal constant: %q", case_[0], immortal)
	}
	// A closure that asks of what it captured is told too, though the function that made it only captures it.
	alone := function(c, "laterAlone")
	testing.expectf(t, alone != "" && !strings.contains(alone, "_given"), "`laterAlone` only captures its list, so it isn't set there:\n%s", alone)
	closure := ""
	for chunk in strings.split(c, "\n\n") do if strings.has_prefix(chunk, "static ") && strings.contains(chunk, "_f_laterAlone_given0) sl_v") && strings.contains(chunk, "= env->sl_c0;") do closure = chunk
	testing.expectf(t, closure != "", "the closure `laterAlone` makes should be told that what it captured is the constant")
	// Given by a call, passed on from one that is, only passed on, reached through a function's value, or given by itself: nothing.
	for name in ([]string{"sum", "alsoCounted", "passesOn", "viaValue", "grown", "ping"}) {
		text := function(c, name)
		testing.expectf(t, text != "" && !strings.contains(text, "_given"), "`%s` has a call that gives it, or only passes it on, so it shouldn't be set:\n%s", name, text)
	}
}

// A `Marshal` union's JSON writer is the prelude's `$writeJsonUnion`, which asks which variant the value is and hands it to
// `$writeJsonVariant`, made for that variant. What that makes for `Kind.Box` is what the compiler used to write in that arm of its
// `match`, as `boxJson` does by hand. The union's own writer is a tag test for each variant, with nothing made to hold the answer and no
// reference taken to it. `$writeJsonNames` is a test and a `$jsonRaw` for each.
@(test)
a_unions_json_writer_is_its_variants_written_out :: proc(t: ^testing.T) {
	code, c := sloppy_in(".", "emit-c", TESTS_DIR + "/run/json_union_writer.slop")
	testing.expectf(t, code == 0, "json_union_writer.slop didn't compile:\n%s", c)
	// Each function's body whose header has this in it, without the braces of the blocks a pass is in.
	bodies :: proc(c, header_has: string) -> []string {
		out := make([dynamic]string, context.temp_allocator)
		for chunk in strings.split(c, "\n\n") {
			first, _, rest := strings.partition(chunk, "\n")
			if !strings.has_suffix(first, "{") || !strings.contains(first, header_has) do continue
			lines := make([dynamic]string, context.temp_allocator)
			for line in strings.split_lines(rest) do if line != "{" && line != "}" do append(&lines, line)
			append(&out, strings.join(lines[:], "\n", context.temp_allocator))
		}
		return out[:]
	}
	written := bodies(c, "_f_boxJson_lent(")
	testing.expectf(t, len(written) == 1, "there should be one `boxJson`:\n%v", written)
	found := false
	for made in bodies(c, "_f___writeJsonVariant_lent(") do found = found || len(written) == 1 && made == written[0]
	testing.expectf(t, found, "one `__writeJsonVariant` should be what `boxJson` is:\n%s", len(written) == 1 ? written[0] : "")
	unions := bodies(c, "_f___writeJsonUnion_lent(")
	testing.expectf(t, len(unions) == 3, "there should be a writer for `Kind`, `Page<Kind>` and `Page<int>`, and there are %d", len(unions))
	for made in unions {
		for k in 0 ..< 3 do testing.expectf(t, strings.count(made, fmt.tprintf("->tag == %d)", k)) == 1, "each variant should be asked about once:\n%s", made)
		testing.expectf(t, strings.count(made, "___writeJsonVariant_lent(") == 3, "each variant should be handed to its own writer, which only reads it:\n%s", made)
		testing.expectf(t, !strings.contains(made, "v_f_Some") && !strings.contains(made, "sl_alloc") && !strings.contains(made, "sl_retain(sl_v1)") && !strings.contains(made, "sl_panic"), "nothing should be made to hold the answer, and the value isn't held again:\n%s", made)
	}
	names := bodies(c, "_f___writeJsonNames_lent(")
	testing.expectf(t, len(names) == 1 && strings.count(names[0], "->tag == ") == 2 && strings.count(names[0], "___jsonRaw_lent(") == 2 && !strings.contains(names[0], "sl_retain"), "a union of names should be a test and a `__jsonRaw` for each:\n%v", names)
}

// A record's readers are the prelude's `$readJsonRecord` and `$unmarshalRecord`, made for it only where it's read, so a program that only
// writes it has neither. Straight from text, each key is asked about once for each field, the record is the one thing made, and its rule is
// asked by a call that only reads it.
@(test)
a_records_readers_are_made_where_its_read :: proc(t: ^testing.T) {
	dir := "build/record_readers"
	program :: proc(reads: bool) -> string {
		return fmt.tprintf("import std/json\ntype Span: Marshal = {{ from: int, to: int }} where self.to >= self.from\nfn main(args: List<string>) {{\n  print(json.encode(Span {{ from: 1, to: 2 }}))\n%s}}\n", reads ? "  if let text = args.first() { print(debug(json.decode<Span>(text))) }\n" : "")
	}
	bodies :: proc(c, header_has: string) -> []string {
		out := make([dynamic]string, context.temp_allocator)
		for chunk in strings.split(c, "\n\n") {
			first, _, rest := strings.partition(chunk, "\n")
			if strings.has_suffix(first, "{") && strings.contains(first, header_has) do append(&out, rest)
		}
		return out[:]
	}
	for reads in ([]bool{false, true}) {
		write_program(t, dir, {{"a.slop", program(reads)}})
		code, c := sloppy_in(".", "emit-c", dir)
		testing.expectf(t, code == 0, "didn't compile:\n%s", c)
		direct, tree := bodies(c, "_f___readJsonFields_lent("), bodies(c, "_f___unmarshalFields_lent(")
		testing.expectf(t, len(direct) == (reads ? 1 : 0) && len(tree) == (reads ? 1 : 0), "reads %v: there are %d readers from text and %d from the tree", reads, len(direct), len(tree))
		if len(direct) == 1 {
			made := direct[0]
			testing.expectf(t, strings.count(made, "sl_json_in_key_is(") == 2 && strings.count(made, "sl_alloc(") == 1 && strings.contains(made, "___where_uSpan_lent("), "a key test for each field, the record and its rule:\n%s", made)
		}
	}
	_ = os.remove_all(dir)
}

// `into` is the literal written out, with the copied fields first: its C is the literal's, but for the function's name, the rule asked and all.
@(test)
an_into_is_the_literals_c :: proc(t: ^testing.T) {
	dir := "build/into_c"
	write_program(t, dir, {{"a.slop", `type Locale =
  | En
  | Nb
type User = { id: int, givenName: string, familyName: string, email: string, locale: Locale = .En } where self.givenName != self.familyName
type NewUser = view User { givenName, familyName, email, .. }

fn newId(): int { return 7 }

fn withInto(body: NewUser): Result<User, Refusal> {
  return body into User { id: newId(), email: body.email.lower(), .. }
}

fn byHand(body: NewUser): Result<User, Refusal> {
  return User { givenName: body.givenName, familyName: body.familyName, id: newId(), email: body.email.lower() }
}

fn main() {
  let body = NewUser.from(User { id: 1, givenName: "a", familyName: "b", email: "E" })
  print(debug(withInto(body)))
  print(debug(byHand(body)))
}
`}})
	defer os.remove_all(dir)
	code, c := sloppy_in(".", "emit-c", dir)
	testing.expectf(t, code == 0, "didn't compile:\n%s", c)
	// Each function's two entries, the one that's lent its argument and the one that's given it, with its own name taken out.
	body :: proc(c, name: string) -> string {
		out := strings.builder_make(context.temp_allocator)
		inside := false
		for line in strings.split_lines(c) {
			if !inside {
				inside = strings.has_prefix(line, "static ") && strings.contains(line, fmt.tprintf("_f_%s", name)) && strings.has_suffix(line, "{")
				if !inside do continue
			}
			if line == "}" do inside = false
			cut, _ := strings.replace_all(line, fmt.tprintf("_f_%s", name), "_f_F", context.temp_allocator)
			if at := strings.index(cut, "fn_"); at >= 0 && strings.contains(cut, "_f_F") {
				// The function's own number is made from its name, so it differs too.
				end := strings.index(cut[at:], "_f_F")
				cut = fmt.tprintf("%sfn_N%s", cut[:at], cut[at + end:])
			}
			strings.write_string(&out, cut)
			strings.write_byte(&out, '\n')
		}
		return strings.to_string(out)
	}
	made, written := body(c, "withInto"), body(c, "byHand")
	testing.expectf(t, strings.count(made, "{\n") >= 2 && strings.contains(made, "___where_uUser_lent(") && made == written, "`into` should be the literal:\n%s\nand:\n%s", made, written)
}

// A `match type`'s instance is its one arm: the generated code is that arm written out by hand for the type, with nothing of the other
// arms and nothing asked when it runs.
@(test)
a_match_type_is_its_arm :: proc(t: ^testing.T) {
	code, c := sloppy_in(".", "emit-c", TESTS_DIR + "/run/match_type.slop")
	testing.expectf(t, code == 0, "match_type.slop didn't compile:\n%s", c)
	body :: proc(c, name: string) -> string {
		lines := make([dynamic]string, context.temp_allocator)
		inside := false
		for line in strings.split_lines(c) {
			if !inside {
				inside = strings.contains(line, fmt.tprintf("_f_%s(int64_t sl_a0) {{", name))
				continue
			}
			if line == "}" do break
			cut, _, _ := strings.partition(line, "\"")
			append(&lines, cut)
		}
		return strings.join(lines[:], "\n", context.temp_allocator)
	}
	made, written := body(c, "twice"), body(c, "twiceInt")
	testing.expectf(t, made != "" && made == written, "`twice<int>` should be what `twiceInt` is:\n%s\nand:\n%s", made, written)
}

// Another project's template is that project's to answer for, so a mistake in one instance of it is reported at the program's own call,
// with where in the template it was. `tests/err/inline_for_instances.slop` covers a program's own.
@(test)
a_librarys_template_is_wrong_at_the_call :: proc(t: ^testing.T) {
	app :: TESTS_DIR + "/projects/deps_template/app"
	code, output := sloppy_in(".", "check", app)
	sums :: TESTS_DIR + "/projects/deps_template/lib/sums/sums.slop"
	testing.expectf(t, code == 1 && strings.has_prefix(output, app + "/main.slop:10:"), "exit %d:\n%s", code, output)
	testing.expectf(t, strings.contains(output, "This is in `sums.total<User>`, field `name`, made for this call.") && strings.contains(output, "  " + sums + ":5:12: here, in `sums.total<User>`\n"), "it should say which instance and field, and where in the template:\n%s", output)
	// Through one of that project's generic functions that isn't a template: it's followed back to the program's call, and named.
	testing.expectf(t, strings.contains(output, app + "/main.slop:12:") && strings.contains(output, "This is in `sums.total<Label>`, field `text`, made for this call through `sums.totalOf<Label>`.") && strings.contains(output, "  " + sums + ":5:12: here, in `sums.total<Label>`\n"), "a generic function on the way should be followed to the call:\n%s", output)
	// A type its `match type` doesn't take is the caller's to change.
	testing.expectf(t, strings.contains(output, app + "/main.slop:14:9: error: `sums.unit` doesn't take `string`, as no arm of its `match type` does"), "a type no arm takes should be said at the call:\n%s", output)
	testing.expectf(t, strings.count(output, "error:") == 3, "`total<Point>` and `unit<int>` are fine, and the rest should be said once:\n%s", output)
}

// A view and a change of another package's record, whose fields are of types this program's file never imports, and whose rule is that
// package's to ask. Then the same of a generic one, given its parameters, with its bound carried.
@(test)
a_view_and_a_change_of_another_packages_record :: proc(t: ^testing.T) {
	code, output := sloppy_in(".", "run", TESTS_DIR + "/projects/derived")
	want := `{"product":"pen","quantity":2,"amount":{"cents":300,"currency":"NOK"},"label":"2 × pen"}
quantity, to.city
{"product":"pen","quantity":5,"price":{"cents":150,"currency":"NOK"},"to":{"street":"Main","city":"Bergen"}}
quantity: there has to be at least one
to.city: this value isn't valid
{"product":"pen","count":2,"price":{"cents":150,"currency":"NOK"},"to":{"street":"Main","city":"Oslo"},"label":"2 × pen"}
{"problems":[{"fields":["count"],"code":"none","message":"there has to be at least one"}]}
{"item":3,"tags":[5,1],"price":{"cents":150,"currency":"NOK"},"to":null,"top":5}
{"item":"a","top":"b"}
{"item":3,"tags":[5,1],"price":{"cents":150,"currency":"NOK"},"to":null,"top":5}
item, price.cents, to.city, to.street
{"item":4,"tags":[5,1],"price":{"cents":99,"currency":"NOK"},"to":{"street":"Side","city":"Bergen"}}
tags: at most three tags
inner.value, maybe.value, maybe.note
{"inner":{"value":5,"note":"a"},"maybe":{"value":7,"note":"m"},"n":2}
`
	testing.expectf(t, code == 0 && output == want, "exit %d:\n%s", code, output)
}

// A package of the program's own answers what `std/format` found wrong in its own wire's shape, as `http` does, through `format.SaysWhere` and
// nothing else: with its own path form, casing and union tag, for a `FoundIn`, a `ProblemIn` and the program's own type that says it's one, and
// with nothing of any other error. A typed route answers that type as a 400 with its problems, in the server's form.
@(test)
a_users_package_answers_what_format_says_is_wrong :: proc(t: ^testing.T) {
	code, output := sloppy_in(".", "run", TESTS_DIR + "/projects/says_where")
	want := `OK
INVALID_ARGUMENT [/product_ids/1 unknown_product: there's no such product] [/delivery/address/city_name unknown_city: there's no such city]
INVALID_ARGUMENT [/gift_note note_on_pickup: a pickup has no note] [/delivery/kind note_on_pickup: a pickup has no note]
INTERNAL
INVALID_ARGUMENT [/product_ids/0 unknown_product: there's no such product] [/delivery/kind no_point: a pickup needs a point]
INVALID_ARGUMENT [ closed: we're closed today]
INTERNAL
400 {"type":"about:blank","title":"Bad Request","status":400,"code":"invalid_request","problems":[{"fields":["productIds[0]"],"code":"unknown_product","message":"there's no such product"},{"fields":["delivery.type"],"code":"no_point","message":"a pickup needs a point"}]}
400 {"type":"about:blank","title":"Bad Request","status":400,"code":"invalid_request","problems":[{"fields":["giftNote","delivery.type"],"code":"note_on_pickup","message":"a pickup has no note"}]}
`
	testing.expectf(t, code == 0 && output == want, "exit %d:\n%s", code, output)
}

// What `into` refuses says what to do next. `tests/err/into.slop` and `into_rest.slop` hold each message to its line, and this holds the help
// beside it, as a line's comment can only ask for one of the two of each mistake.
@(test)
into_says_what_to_do :: proc(t: ^testing.T) {
	Help :: struct {
		file:  string,
		says:  []string,
	}
	helps := []Help {
		{"into.slop", {
			"Give it in the braces, as `body into User { email: ... }`.",
			"The braces give `id`, so `body.id` isn't copied into it, and nothing in them reads it. Read it there, as `id: f(body.id)`, or take `id` out of `WithId`.",
			"`into` copies or reads every field of `Extra`, so nothing is dropped. Read it in the braces, as `x: f(body.nickname)`, or take it out of `Extra`.",
			"`into` copies a field only as the type it is. Give `email: ...` in the braces, made from `body.email`, or make the two the same type.",
			"Give it a name first: `let body = body()`, then `body into ...`.",
			"Write `User { ... }` out by hand.",
			"`Shape` could be any of its variants. Find out which with `match`, as `match s { v: Shape.Variant => v into Round { ... } }`, where `v` is known to be that variant.",
			"`into` copies fields that only `time` can read. Use its methods or the fields it marks `pub`, and write `Stamp { ... }` out by hand.",
			"Break the line inside the braces instead: `body into User {`, then a field on each line. Inside `( )` a line can break anywhere.",
		}},
		{"into_exits.slop", {
			// The client's field gets the type that checks it, and a field moved into a `let` before the `into` would be neither copied nor read.
			"If it's a field the client sent, give it the type that checks it, as `email: Email` in the body's type or its view, and decoding it says which field is wrong. If the failure is the server's own, make the value first, as `let id = try newId()`, and write `id` in the braces.",
			"If it's for a field the client sent, give that field the type that checks it, as `email: Email` in the body's type or its view, and decoding it says which field is wrong. If it's the server's own, decide before the `into`, as `let id = newId() else { return ... }`, and write `id` in the braces. A closure in the braces can `return`, as that leaves only the closure.",
			"If it's for a field the client sent, give that field the type that checks it, as `email: Email` in the body's type or its view, and decoding it says which field is wrong. If it's the server's own, write the `let ... else` before the `into`, and the name it gives in the braces.",
			"Decide before the `into`, and `break` from there. A loop written in the braces can be left with `break`.",
			"Decide before the `into`, and `continue` from there. A loop written in the braces can be left with `continue`.",
		}},
		{"into_rest.slop", {
			// A PUT that means to keep what's stored isn't told that `..` is what it wants.
			"Give `locale: ...` in the braces, or end them with `..`, which gives each field nothing gives its default, as a new `User` wants. Changing a stored `User` isn't this: `..` would put them back to their defaults, where a `changes` type's `applyTo` keeps what the client didn't send.",
			"Give `locale: ...` in the braces, or end them with `..`, which gives each field nothing gives its default, as a new `User` wants. Changing a stored `User` isn't this: `..` would put `locale` back to its default, where a `changes` type's `applyTo` keeps what the client didn't send.",
			"Every field of `User` is given in the braces or copied from `body`. Take the `..` out.",
			"Move it to the end of the braces, after the fields they give.",
			"A literal leaves out a field that has a default without saying so. Take the `..` out.",
			"A `with` keeps every field it doesn't give, so it has no rest to say. Take the `..` out.",
		}},
	}
	for h in helps {
		_, output := sloppy_in(".", "check", fmt.tprintf("%s/err/%s", TESTS_DIR, h.file))
		for help in h.says do testing.expectf(t, strings.contains(output, fmt.tprintf("help: %s", help)), "%s should say:\n%s\nIt said:\n%s", h.file, help, output)
	}
}

// Another package's opaque record keeps its fields to itself, so `into` can't copy them from it, where that package's own `into` can.
@(test)
into_doesnt_copy_another_packages_opaque_record :: proc(t: ^testing.T) {
	project :: TESTS_DIR + "/projects/into_opaque"
	code, output := sloppy_in(".", "check", project)
	testing.expectf(t, code == 1 && strings.has_prefix(output, project + "/src/main.slop:8:15: error: `vault.Secret` is `opaque`, so its fields are `vault`'s own") && strings.count(output, "error:") == 1, "only the program's own `into` is refused. exit %d:\n%s", code, output)
	testing.expectf(t, strings.contains(output, "help: `into` copies fields that only `vault` can read. Use its methods or the fields it marks `pub`, and write `Named { ... }` out by hand."), "it says what to do. exit %d:\n%s", code, output)
}

// ASan keeps what's freed for a while, so this one runs without it too.
@(test)
memory_goes_back_after_a_large_result :: proc(t: ^testing.T) {
	run_with_expectations(t, TESTS_DIR + "/run/support/memory_back.slop_", sanitize = false)
	run_with_expectations(t, TESTS_DIR + "/run/support/memory_back.slop_", sanitize = false, release = true)
}

// A simulated test makes a `blocking` call where its task is, so C is told what was so when the call started, the same way every run. The rest of what
// `sl_cancelled` says is in the program's own `main`, which `programs_produce_the_right_output` runs.
@(test)
a_blocking_call_is_told_in_a_simulated_test :: proc(t: ^testing.T) {
	environ, _ := os.environ(context.allocator)
	env := make([dynamic]string)
	append(&env, ..environ)
	append(&env, "SLOPPY_CHECK_LEAKS=1")
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "test", "--sanitize", TESTS_DIR + "/run/blocking_extern.slop"}, env = env[:]})
	testing.expectf(t, state.exit_code == 0 && strings.contains(string(stdout), "1 passed, 0 failed"), "exit %d:\n%s\n%s", state.exit_code, string(stdout), string(stderr))
}

@(test)
samples_tests_pass :: proc(t: ^testing.T) {
	environ, _ := os.environ(context.allocator)
	env := make([dynamic]string)
	append(&env, ..environ)
	append(&env, "SLOPPY_CHECK_LEAKS=1")
	for path in ([]string{TESTS_DIR + "/ok/orders.slop", TESTS_DIR + "/ok/errors.slop", TESTS_DIR + "/ok/calendar.slop", TESTS_DIR + "/ok/tasks.slop", TESTS_DIR + "/ok/program_stop_each_test.slop", TESTS_DIR + "/ok/top_level_tests.slop", TESTS_DIR + "/ok/tables.slop", TESTS_DIR + "/ok/cases.slop", TESTS_DIR + "/ok/resilience.slop", TESTS_DIR + "/ok/generated_inputs.slop", TESTS_DIR + "/ok/split_shop", TESTS_DIR + "/ok/calc.slop", TESTS_DIR + "/ok/time_steady.slop", TESTS_DIR + "/ok/resilience_package"}) {
		state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "test", "--sanitize", path}, env = env[:]})
		testing.expectf(t, state.exit_code == 0, "%s's tests failed:\n%s\n%s", path, string(stdout), string(stderr))
	}
}

// A `try` that fails in a `test` block says why, the same way `${error}` would.
@(test)
a_failed_test_shows_its_error_with_to_string :: proc(t: ^testing.T) {
	dir := "build/test_failure_test"
	write_program(t, dir, {{"a.slop", "type Problem = { why: string }\nfn Problem.toString(self): string { return \"problem: ${self.why}\" }\nfn bad(): Result<int, Problem> { return Err(Problem { why: \"x\".upper() }) }\ntest \"fails\" {\n  let n = try bad()\n  assert n == 1\n}\n"}})
	code, output := sloppy_in(".", "test", "--sanitize", dir)
	testing.expectf(t, code == 1 && strings.contains(output, "test failed with an error: problem: X"), "exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
}

@(private = "file")
in_memory :: proc(texts: ..string) -> ^Source_File {
	paths := make([]string, len(texts))
	for _, i in texts do paths[i] = fmt.aprintf("dir/%c.slop", 'a' + i)
	return join_files("dir", paths, texts)
}

// Exactly what's printed, down to the source line and the marker under the mistake, for a file that isn't the first.
@(test)
a_second_files_errors_show_its_own_source :: proc(t: ^testing.T) {
	file := in_memory("// one\n// two\n// three\nfn f(): int { return 1 }\n", "fn g(): int {\n  return \"x\"\n}\nfn f() {}")
	check_program(file)
	text := format_diagnostics(file)
	want := "dir/b.slop:2:10: error: this return: expected `int`, but this is `string`\n    return \"x\"\n           ^^^\n"
	testing.expectf(t, strings.contains(text, want), "got:\n%s", text)
	want = "dir/b.slop:4:4: error: `f` is declared here and in a.slop\n  fn f() {}\n     ^\n  dir/a.slop:4:4: first declared here, and what every use means\n    fn f(): int { return 1 }\n       ^\n  help: Only b.slop writes this one, so renaming it changes nothing else: `sloppy rename dir/b.slop:4:4 bF`.\n"
	testing.expectf(t, strings.contains(text, want), "got:\n%s", text)
	testing.expect_value(t, len(file.diagnostics), 2)
}

// A missing name is wrong at each use, in any file, and is reported once with the other places listed under it. A different mistake between them keeps its own.
@(test)
the_same_mistake_again_is_listed_under_the_first :: proc(t: ^testing.T) {
	file := in_memory("fn f(): int {\n  return nope\n}\nfn g(): int { return \"x\" }\nfn h(): int { return nope }\n", "fn i(): int { return nope }\n")
	check_program(file)
	text := format_diagnostics(file)
	help := "  help: `sloppy doc` lists what's always there and in the standard libraries, and `sloppy doc NAME` shows one.\n"
	want := strings.concatenate({"dir/a.slop:2:10: error: there's nothing called `nope` here\n    return nope\n           ^^^^\n", help, "  also at dir/a.slop:5:22\n    fn h(): int { return nope }\n                         ^^^^\n  also at dir/b.slop:1:22\n    fn i(): int { return nope }\n                         ^^^^\n\ndir/a.slop:4:22: error: this return: expected `int`, but this is `string`\n  fn g(): int { return \"x\" }\n                       ^^^\n\n"})
	testing.expectf(t, text == want, "got:\n%s", text)
	testing.expect_value(t, len(file.diagnostics), 4)
}

// Given by its full path, a file under the current directory is still shown relative to it, and one elsewhere is shown as given.
@(test)
errors_say_a_path_from_where_you_are :: proc(t: ^testing.T) {
	here, _ := os.get_working_directory(context.temp_allocator)
	under := in_memory("fn f(): int { return nope }\n")
	under.parts[0].path = strings.concatenate({here, "/dir/a.slop"})
	check_program(under)
	text := format_diagnostics(under)
	testing.expectf(t, strings.has_prefix(text, "dir/a.slop:1:22: error: "), "got:\n%s", text)
	elsewhere := in_memory("fn f(): int { return nope }\n")
	elsewhere.parts[0].path = strings.concatenate({here, "-other/a.slop"})
	check_program(elsewhere)
	text = format_diagnostics(elsewhere)
	testing.expectf(t, strings.has_prefix(text, strings.concatenate({here, "-other/a.slop:1:22: error: "})), "got:\n%s", text)
}

// A line too long for a terminal is shown as the stretch around the mistake, so the marker stays under it. Colour is only there when asked for.
@(test)
a_long_line_is_shown_around_the_mistake :: proc(t: ^testing.T) {
	numbers := strings.repeat("1, ", 60)
	file := in_memory(strings.concatenate({"fn f(): List<int> { return [", numbers, "nope, ", numbers, "1] }\n"}))
	check_program(file)
	text := format_diagnostics(file)
	lines := strings.split_lines(text)
	testing.expectf(t, len(lines) > 2 && strings.has_prefix(lines[1], "  …") && strings.has_suffix(lines[1], "…") && len(lines[1]) == 2 + SHOWN_WIDTH + 2 * len("…"), "got:\n%s", text)
	testing.expectf(t, len(lines) > 2 && strings.has_suffix(lines[2], " ^^^^") && strings.index(lines[1], "nope") - len("…") + 1 == strings.index(lines[2], "^"), "the marker under the name:\n%s", text)
	testing.expectf(t, !strings.contains(text, "\x1b"), "no colour unless it's a terminal:\n%s", text)
	colour_errors = true
	defer colour_errors = false
	text = format_diagnostics(file)
	testing.expectf(t, strings.contains(text, "\x1b[1;31merror:\x1b[0m") && strings.contains(text, "\x1b[1;31m^^^^\x1b[0m"), "got:\n%s", text)
}

// Errors through a pipe are plain, unless FORCE_COLOR says otherwise, as a dev stack that shows them on a terminal does. `0` and `false` keep them plain.
@(test)
force_color_colours_errors_through_a_pipe :: proc(t: ^testing.T) {
	dir := "build/force_color"
	write_program(t, dir, {{"main.slop", "fn main() { nope() }\n"}})
	cwd, _ := os.get_working_directory(context.allocator)
	environ, _ := os.environ(context.allocator)
	for force in ([]string{"", "1", "0", "false"}) {
		env := make([dynamic]string)
		for each in environ {
			if !strings.has_prefix(each, "FORCE_COLOR=") && !strings.has_prefix(each, "NO_COLOR=") do append(&env, each)
		}
		if force != "" do append(&env, fmt.aprintf("FORCE_COLOR=%s", force))
		state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {fmt.aprintf("%s/build/sloppy", cwd), "check", "main.slop"}, working_dir = dir, env = env[:]})
		output := strings.concatenate({string(stdout), string(stderr)})
		testing.expectf(t, state.exit_code == 1 && strings.contains(output, "error:") && strings.contains(output, "\x1b[1;31merror:") == (force == "1"), "FORCE_COLOR=%s:\n%s", force, output)
	}
	_ = os.remove_all(dir)
}

// A package of many files that each declare `main` is an error for each but the first, and what each file writes is read once for them all: once
// for each error, with every token kept, `sloppy check tests/err` ran out of memory and crashed.
@(test)
many_files_with_one_name_are_each_read_once :: proc(t: ^testing.T) {
	N :: 150
	paths := make([]string, N, context.temp_allocator)
	texts := make([]string, N, context.temp_allocator)
	for i in 0 ..< N {
		paths[i] = fmt.tprintf("dir/f%03d.slop", i)
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, "fn main() {}\n")
		for k in 0 ..< 40 do fmt.sbprintf(&b, "fn f%d_%d(): int { return %d + %d * 2 }\n", i, k, i, k)
		texts[i] = strings.to_string(b)
	}
	file := join_files("dir", paths, texts)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	{
		context.allocator = mem.tracking_allocator(&track)
		check_program(file)
	}
	testing.expect_value(t, len(c.name_clashes), N - 1)
	testing.expectf(t, track.total_memory_allocated < 400 * mem.Megabyte, "%d MB for %d files", track.total_memory_allocated / mem.Megabyte, N)
}

// A name declared in two files is one error, on the second, which says what else writes the name and offers a new name made from its file's.
@(test)
a_name_in_two_files_says_how_to_rename_one :: proc(t: ^testing.T) {
	paths := []string{"dir/grid.slop", "dir/main.slop", "dir/tool_bar.slop"}
	texts := []string{
		"type Slot = { a: int }\nfn shortName(): string { return \"g\" }\nlet PITCH = 1\n",
		"fn main() {\n  // Slot, in a comment\n  print(\"${Slot { a: PITCH }.a}\")\n}\n",
		"// Slot\ntype Slot = { a: int }\nfn shortName(): string { return \"t\" }\nlet PITCH = 2\n",
	}
	file := join_files("dir", paths, texts)
	check_program(file)
	text := format_diagnostics(file)
	want := "dir/tool_bar.slop:2:6: error: `Slot` is declared here and in grid.slop\n  type Slot = { a: int }\n       ^^^^\n  dir/grid.slop:1:6: first declared here, and what every use means\n    type Slot = { a: int }\n         ^^^^\n  help: Only tool_bar.slop writes this one, so renaming it changes nothing else: `sloppy rename dir/tool_bar.slop:2:6 ToolBarSlot`. main.slop also writes `Slot`, and means grid.slop's.\n"
	testing.expectf(t, strings.contains(text, want), "got:\n%s", text)
	testing.expectf(t, strings.contains(text, "`sloppy rename dir/tool_bar.slop:3:4 toolBarShortName`.\n"), "nobody else writes `shortName`, got:\n%s", text)
	testing.expectf(t, strings.contains(text, "`sloppy rename dir/tool_bar.slop:4:5 TOOL_BAR_PITCH`. main.slop also writes `PITCH`"), "got:\n%s", text)
	testing.expect_value(t, len(file.diagnostics), 3)
	for d in file.diagnostics {
		testing.expect_value(t, error_code(d.message), "name-clash")
		testing.expect(t, d.rename.has && !d.fix.has, "a rename is offered, and `sloppy fix` has nothing to do")
	}
	testing.expect_value(t, len(c.name_clashes), 3)
}

// An error at the very end of a file with no final newline, and of a first file, whose neighbour mustn't be shown instead.
@(test)
errors_at_the_end_of_a_file_stay_in_it :: proc(t: ^testing.T) {
	file := in_memory("fn f(", "fn g() {}\n")
	check_program(file)
	text := format_diagnostics(file)
	testing.expectf(t, strings.contains(text, "dir/a.slop:1:6: error: ") && strings.contains(text, "  fn f(\n") && !strings.contains(text, "fn g"), "got:\n%s", text)
}

// Declaring a function twice is one mistake. The second message used to blame the prelude, too.
@(test)
a_duplicate_function_gets_one_error :: proc(t: ^testing.T) {
	file := new(Source_File)
	file.path = "x.slop"
	file.text = "fn f() {}\nfn f() {}\n"
	check_program(file)
	testing.expectf(t, len(file.diagnostics) == 1, "got:\n%s", format_diagnostics(file))
	testing.expect(t, strings.contains(format_diagnostics(file), "`f` is already declared in this file"))
}

// The language server and these tests check one program after another in one process, each in memory that's gone after it. Nothing the next
// one does may write to the last one's. A `for` in a test's body used to: the list of loops around an assert kept the first program's memory.
@(test)
a_program_leaves_the_last_ones_memory_alone :: proc(t: ^testing.T) {
	text := "fn main() {}\n\ntest \"each\" {\n  for i in 0..3 { assert i < 3 }\n}\n"
	first: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&first) == nil)
	defer virtual.arena_destroy(&first)
	{
		context.allocator = virtual.arena_allocator(&first)
		file := new(Source_File)
		file.path, file.text = "first.slop", text
		check_program(file)
		testing.expectf(t, !program_has_errors(file), "should check:\n%s", format_diagnostics(file))
		check_as_built(file)
	}
	// Marked, so any write to it shows.
	for b := first.curr_block; b != nil; b = b.prev do slice.fill(b.base[:b.used], 0xAA)
	second: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&second) == nil)
	defer virtual.arena_destroy(&second)
	{
		context.allocator = virtual.arena_allocator(&second)
		file := new(Source_File)
		file.path, file.text = "second.slop", text
		check_program(file)
		testing.expectf(t, !program_has_errors(file), "should check:\n%s", format_diagnostics(file))
		check_as_built(file)
	}
	for b := first.curr_block; b != nil; b = b.prev {
		for x, i in b.base[:b.used] {
			if x == 0xAA do continue
			testing.expectf(t, false, "checking the second program wrote to the first one's memory, %d bytes into a block of %d", i, b.used)
			break
		}
	}
}

// Which file a constant is in doesn't matter, but a cycle still can't be worked out.
@(test)
constants_can_use_ones_declared_later :: proc(t: ^testing.T) {
	file := in_memory("let A = B + 1\nlet C = D\nlet D = C\n", "let B = 2\n")
	check_program(file)
	text := format_diagnostics(file)
	testing.expectf(t, !strings.contains(text, "`A`") && strings.contains(text, "dir/a.slop:3:9: error: the type of `C` depends on itself"), "got:\n%s", text)
}

// `schema` is a declaration outside any braces, however far it's indented, and a name like any other inside a function.
@(test)
a_schema_is_wherever_a_declaration_goes :: proc(t: ^testing.T) {
	file := in_memory("  schema sqlite {\n    create table users (id integer primary key, name text not null);\n  }\n\nfn main() {\n  let schema = 1\n  print(\"${schema}\")\n}\n")
	check_program(file)
	testing.expectf(t, len(file.diagnostics) == 0, "should check:\n%s", format_diagnostics(file))
}

// `tests/err` can't hold help. What a query gives that isn't a list says why when it's used as one, a parameter SQLite took as text says how to
// type it, and a row of `values` names the columns it has nothing for.
@(test)
query_mistakes_say_what_the_query_gives :: proc(t: ^testing.T) {
	schema :: "import std/sql { Db, DbError }\nschema sqlite {\n  create table users (id integer primary key, name text not null, age integer);\n}\n"
	cases := []struct {
		body, message, help: string,
	}{
		{"let n = try db.sql { select count(*) from users }\n  for x in n { print(\"${x}\") }", "`int` can't be looped over", "Use it as one value."},
		{"let one = try db.sql { select name from users where id = 1 }\n  print(one[0])", "might be empty, so it can't be indexed directly", "This query finds at most one row"},
		{"let row = try db.sql { insert into users (name) values ('a') returning id, name }\n  print(\"${row[0]}\")", "can't be indexed", "Use it as one row."},
		{"let r = try db.sql { select ${7} as n }\n  print(\"${r}\")", "this query parameter: expected `string`, but this is `int`", "`cast(${7} as integer)`"},
		{"try db.sql { insert into users (name, age) values (${\"a\"}) }", "1 value for 2 columns", "Nothing here is for `age`."},
		{"let r = try db.sql { select name from users order by ${\"name\"} }\n  print(\"${r}\")", "is a value, the same for every row", "`match` on a union of the choices"},
	}
	for each in cases {
		file := in_memory(fmt.tprintf("%sfn f(db: Db): Result<void, DbError> {{\n  %s\n  return Ok()\n}}\nfn main() {{}}\n", schema, each.body))
		check_program(file)
		testing.expectf(t, len(file.diagnostics) == 1 && strings.contains(file.diagnostics[0].message, each.message) && strings.contains(file.diagnostics[0].help, each.help), "expected one error, %q with help %q, in:\n%s\ngot:\n%s", each.message, each.help, file.text, format_diagnostics(file))
	}
}

// These errors come after checking, from the code generator.
@(test)
code_generator_errors_name_the_right_file :: proc(t: ^testing.T) {
	file := in_memory("fn main() { go() }\n", "// a line\nfn go() { spawned(MutList.empty<int>()) }\nfn spawned<T>(x: T) { scope s { s.spawn(() => { let _ = x }) } }\n")
	check_program(file)
	testing.expectf(t, len(file.diagnostics) == 0, "should check:\n%s", format_diagnostics(file))
	generate_c(file, .Program)
	text := format_diagnostics(file)
	testing.expectf(t, strings.contains(text, "dir/b.slop:3:") && strings.contains(text, "which here is `MutList<int>`") && strings.contains(text, "\n  fn spawned<T>(x: T)"), "got:\n%s", text)
}

// A generic function looks fine to the checker whatever `T` is, so sharing a `T` is only caught when it's generated for one.
@(test)
generics_cant_get_around_the_sharing_rule :: proc(t: ^testing.T) {
	file := in_memory("fn main() {\n  let list = MutList.empty()\n  list.push(1)\n  through(list)\n  viaChannel(list)\n  stored(list)\n  fine(list)\n  through(1)\n  viaChannel(\"text\")\n  viaAtom(list)\n  viaAtom(1)\n}\n", `import std/tasks { Atom }

fn spawned<T>(x: T) {
  scope s {
    s.spawn(() => { let _ = x })
  }
}
fn through<U>(y: U) { spawned(y) }
fn viaChannel<T>(x: T) {
  let c: Channel<T> = Channel.bounded(1)
  c.send(x)
}
fn stored<T>(x: T) {
  let f = () => { let _ = x }
  scope s {
    s.spawn(f)
  }
}
fn fine<T>(x: T) {
  let f = () => x
  let _ = f()
  let _ = [1].map(i => x)
}
fn viaAtom<T>(x: T) {
  let a = Atom.new(x)
  let _ = a.get()
}
`)
	check_program(file)
	testing.expectf(t, len(file.diagnostics) == 0, "should check, since nothing's known about T yet:\n%s", format_diagnostics(file))
	generate_c(file, .Program)
	text := format_diagnostics(file)
	// Each capture is said where it's used, with the closure beside it.
	testing.expectf(t, strings.contains(text, "dir/b.slop:5:29: error: this closure captures `x`, which here is `MutList<int>`") && strings.contains(text, "  dir/b.slop:5:13: the closure\n"), "got:\n%s", text)
	testing.expectf(t, strings.contains(text, "dir/b.slop:10:23: error: a `Channel` can't carry `MutList<int>`"), "got:\n%s", text)
	testing.expectf(t, strings.contains(text, "dir/b.slop:14:27: error: this closure captures `x`") && strings.contains(text, "  dir/b.slop:14:11: the closure\n"), "the same said of the stored one:\n%s", text)
	testing.expectf(t, strings.contains(text, "dir/b.slop:25:11: error: an `Atom` can't hold `MutList<int>`"), "got:\n%s", text)
	testing.expectf(t, len(file.diagnostics) == 4, "only those four, so not `fine`, or `through(1)`:\n%s", text)
}

sloppy_in :: proc(dir: string, args: ..string) -> (exit_code: int, output: string) {
	cwd, _ := os.get_working_directory(context.allocator)
	command := make([dynamic]string)
	append(&command, fmt.aprintf("%s/build/sloppy", cwd))
	append(&command, ..args)
	state, stdout, stderr, err := exec_through_signals(os.Process_Desc{command = command[:], working_dir = dir})
	// Said, as a compiler that couldn't be started looks otherwise like one that said nothing, which is how a few tests fail once in a while in a busy suite.
	if err != nil do return state.exit_code, fmt.aprintf("%s%s\n(the test couldn't run `%s`: %v)", string(stdout), string(stderr), strings.join(command[:], " "), err)
	return state.exit_code, strings.concatenate({string(stdout), string(stderr)})
}

// The same, with this on its stdin.
sloppy_with_input :: proc(dir, input: string, args: ..string) -> (exit_code: int, output: string) {
	cwd, _ := os.get_working_directory(context.allocator)
	command := make([dynamic]string)
	append(&command, fmt.aprintf("%s/build/sloppy", cwd))
	append(&command, ..args)
	path := fmt.aprintf("%s/.input-%d", dir, os.get_pid()) // its own, as the suite runs tests in several processes at once, and two of them can be asking in one directory
	_ = os.write_entire_file(path, input)
	file, _ := os.open(path)
	defer os.close(file)
	defer os.remove(path)
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = command[:], working_dir = dir, stdin = file})
	return state.exit_code, strings.concatenate({string(stdout), string(stderr)})
}

write_program :: proc(t: ^testing.T, dir: string, files: [][2]string) {
	_ = os.remove_all(dir)
	testing.expect(t, os.make_directory_all(dir) == nil, dir)
	for f in files {
		path := fmt.aprintf("%s/%s", dir, f[0])
		_ = os.make_directory_all(filepath.dir(path))
		testing.expect(t, os.write_entire_file(path, f[1]) == nil, f[0])
	}
}

@(test)
single_debug_keeps_math_for_remainder_and_local_headers :: proc(t: ^testing.T) {
	dir :: "build/single_debug_math"
	emit :: proc(t: ^testing.T, source: string) -> string {
		write_program(t, dir, {{"main.slop", source}})
		file := load_file(dir + "/main.slop")
		check_program(file)
		testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
		return generate_c(file, .Program)
	}
	rem := emit(t, "fn main() { print(debug(5.5 % 3.0)) }\n")
	testing.expect(t, strings.contains(rem, "fmod("))
	testing.expect(t, single_debug_source(rem, dir) == rem)
	plain := emit(t, "fn main() { print(\"hello\") }\n")
	if os.get_env("CPATH", context.temp_allocator) == "" && os.get_env("C_INCLUDE_PATH", context.temp_allocator) == "" {
		testing.expect(t, single_debug_source(plain, dir) == plain[len("#include <math.h>"):])
	}
	testing.expect(t, os.write_entire_file(dir + "/strings.h", "#include_next <strings.h>\n") == nil)
	testing.expect(t, single_debug_source(plain, dir) == plain)
}

// What's in a directory, whichever order the system lists it in, and however the directory is written on the command line.
@(test)
a_directory_is_its_sorted_slop_files :: proc(t: ^testing.T) {
	dir := "build/dir_program"
	write_program(t, dir, {
		{"z.slop", "fn z(): string { return \"z\" }\n"},
		{"m.slop", "test \"m\" { assert false }\n"},
		{"a.slop", "fn main() { print(z()) }\n"},
		{".#editor.slop", "this isn't Sloppy\n"},
		{"notes.txt", "this isn't either\n"},
	})
	testing.expect(t, os.make_directory_all(fmt.aprintf("%s/sub", dir)) == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/sub/nested.slop", dir), "neither is this\n") == nil)
	testing.expect(t, os.make_directory_all(fmt.aprintf("%s/dir.slop", dir)) == nil)

	file := load_file(dir)
	paths := make([dynamic]string)
	for part in file.parts do append(&paths, part.path)
	want := []string{"build/dir_program/a.slop", "build/dir_program/m.slop", "build/dir_program/z.slop"}
	testing.expectf(t, slice.equal(paths[:], want), "got %v", paths[:])

	for run_args in ([][]string{{"run", dir}, {"run", fmt.aprintf("%s/", dir)}}) {
		code, output := sloppy_in(".", ..run_args)
		testing.expectf(t, code == 0 && output == "z\n", "%v: exit %d:\n%s", run_args, code, output)
	}
	code, output := sloppy_in(dir, "run", ".")
	testing.expectf(t, code == 0 && output == "z\n", "`.`: exit %d:\n%s", code, output)
	code, output = sloppy_in("build", "run", "dir_program/")
	testing.expectf(t, code == 0 && output == "z\n", "another directory: exit %d:\n%s", code, output)

	// A failed assert in a test has its place too. Run from inside, the paths are as short as they can be.
	code, output = sloppy_in(dir, "test", ".")
	testing.expectf(t, code == 1 && strings.contains(output, "m.slop:1: assertion failed") && !strings.contains(output, "./m.slop"), "exit %d:\n%s", code, output)
	code, output = sloppy_in(".", "test", dir)
	testing.expectf(t, code == 1 && strings.contains(output, "build/dir_program/m.slop:1: assertion failed"), "exit %d:\n%s", code, output)

	// The same text every time: the C it generates doesn't depend on anything but the files.
	_, first := sloppy_in(".", "emit-c", dir)
	_, second := sloppy_in(".", "emit-c", dir)
	testing.expect(t, first == second && len(first) > 0, "emit-c should be deterministic")

	empty := "build/dir_program_empty"
	write_program(t, empty, {{"readme.txt", "no Sloppy\n"}})
	code, output = sloppy_in(".", "check", empty)
	testing.expectf(t, code == 1 && strings.contains(output, "has no .slop files") && !strings.contains(output, "below"), "exit %d:\n%s", code, output)
	// A library with its packages below, as `examples/events` has, says where they are.
	write_program(t, empty, {{"readme.txt", "no Sloppy\n"}, {"lib/m.slop", "fn main() {}\n"}})
	code, output = sloppy_in(".", "check", empty)
	testing.expectf(t, code == 1 && strings.contains(output, "name one, as `build/dir_program_empty/lib`"), "exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
	_ = os.remove_all(empty)
}

// Each file's `test` blocks run, in file order.
@(test)
tests_run_from_every_file :: proc(t: ^testing.T) {
	code, output := sloppy_in(".", "test", TESTS_DIR + "/ok/split_shop")
	testing.expectf(t, code == 0, "exit %d:\n%s", code, output)
	first := strings.index(output, "an item from this file")
	second := strings.index(output, "the second file's tests run too")
	testing.expectf(t, first >= 0 && second > first && strings.contains(output, "2 passed, 0 failed"), "got:\n%s", output)
}

// The spa example's own files are one program, as a project's `src` is.
@(test)
a_projects_directory_is_one_program :: proc(t: ^testing.T) {
	code, output := sloppy_in(".", "check", "../examples/spa")
	testing.expectf(t, code == 0, "exit %d:\n%s", code, output)
	testing.expect(t, len(load_file("../examples/spa/src").parts) >= 2, "it should have the server and what it's made of")
}

// A calculator in a launcher gets its text from outside, which can hold stray bytes. What reaches the calculator has each one replaced.
@(test)
the_calculator_survives_stray_bytes :: proc(t: ^testing.T) {
	dir := "build/calc_bytes_test"
	calculator, _ := os.read_entire_file(TESTS_DIR + "/ok/calc.slop", context.allocator)
	write_program(t, dir, {
		{"sloppy.scoop", "source: \".\"\n"},
		{"main.slop", "import calc\nimport std/fs\nfn main(args: List<string>): Result<void, Error> {\n  for line in (try fs.readBytes(args.get(0) ?? \"\")).toTextLossy().split(\"\\n\") { print(calc.shown(line)) }\n  return Ok({})\n}\n"},
		{"junk.txt", "12\x80\n\x80\n1+\xC3\nabc\xFF\nsin\x97\n1.5\xE2\x88\n2\xC3\n\x973\n2\x97 3\n1 \x93 2\n"},
	})
	testing.expect(t, os.make_directory_all(fmt.tprintf("%s/calc", dir)) == nil)
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/calc/calc.slop", dir), string(calculator)) == nil)
	binary := fmt.aprintf("%s/run", dir)
	code, output := sloppy_in(".", "build", "--sanitize", "-o", binary, dir)
	testing.expectf(t, code == 0, "didn't build:\n%s", output)
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {binary, fmt.aprintf("%s/junk.txt", dir)}})
	testing.expectf(t, state.exit_code == 0, "exit %d:\n%s", state.exit_code, string(stderr))
	for line in strings.split_lines(strings.trim_space(string(stdout))) {
		testing.expectf(t, line == "not maths", "got %q in:\n%s", line, string(stdout))
	}
	testing.expect_value(t, len(strings.split_lines(strings.trim_space(string(stdout)))), 11) // and the empty line after the last
	_ = os.remove_all(dir)
}

// A package's own `Map`, `Uuid` or `Atom` can be listed in an import, as those are the prelude's only where `std/collections`, `std/uuid` or `std/tasks` is.
@(test)
a_packages_type_can_have_a_name_only_an_import_gives :: proc(t: ^testing.T) {
	dir := "build/import_names_test"
	write_program(t, dir, {
		{"sloppy.scoop", "source: \".\"\n"},
		{"mylib/mylib.slop", "pub type Map = { k: string }\npub type Uuid = { k: string }\npub type Atom = { k: string }\n"},
		{"main.slop", "import mylib { Map, Uuid, Atom }\nfn main() {\n  print(\"${Map { k: \"a\" }.k}${Uuid { k: \"b\" }.k}${Atom { k: \"c\" }.k}\")\n}\n"},
	})
	code, output := sloppy_in(".", "run", dir)
	testing.expectf(t, code == 0 && strings.trim_space(output) == "abc", "exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
}

// A library with SQL uses whichever engine its program does, even with no `schema` of its own saying so, and brings only that engine's header.
@(test)
a_library_follows_its_programs_engine :: proc(t: ^testing.T) {
	dir := "build/library_engine_test"
	write_program(t, dir, {{"a.slop", "import std/queue\nimport std/sql { Db, DbError }\nschema sqlite {}\nfn main(): Result<void, DbError> {\n  let db = try Db.open(\":memory:\")\n  defer db.close()\n  try queue.install(db)\n  print(\"${(try queue.dead(db)).length}\")\n  return Ok()\n}\n"}})
	code, output := sloppy_in(".", "run", dir)
	testing.expectf(t, code == 0 && strings.trim_space(output) == "0", "exit %d:\n%s", code, output)
	code, output = sloppy_in(".", "emit-c", dir)
	testing.expectf(t, code == 0 && strings.contains(output, "sloppy_sqlite.h") && !strings.contains(output, "sloppy_pg.h"), "only SQLite. exit %d", code)
	_ = os.remove_all(dir)

	write_program(t, dir, {{"a.slop", "import std/queue\nimport std/sql { Db, DbError }\nfn main(): Result<void, DbError> {\n  let db = try Db.connect(\"\")\n  defer db.close()\n  try queue.install(db)\n  return Ok()\n}\n"}})
	code, output = sloppy_in(".", "emit-c", dir)
	testing.expectf(t, code == 0 && strings.contains(output, "sloppy_pg.h") && !strings.contains(output, "sloppy_sqlite.h"), "PostgreSQL, with nothing else saying so. exit %d", code)
	_ = os.remove_all(dir)

	// `dynamicsql` has a file for each engine too, so a SQLite program gets SQLite's alone, and takes SQLite's `Db`.
	write_program(t, dir, {{"a.slop", "import std/dynamicsql\nimport std/sql { Db }\nschema sqlite {}\nfn main() {\n  let db = Db.open(\":memory:\").expect(\"opens\")\n  let q = dynamicsql.unchecked(db, \"select 1\")\n  q.close()\n}\n"}})
	code, output = sloppy_in(".", "emit-c", dir)
	testing.expectf(t, code == 0 && strings.contains(output, "sloppy_sqlite.h") && !strings.contains(output, "sloppy_pg.h"), "dynamicsql in a SQLite program. exit %d", code)
	code, output = sloppy_in(".", "check", dir)
	testing.expectf(t, code == 0, "SQLite's `Db`. exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
}

// A standard library is `std/NAME`, so a project can have a package of any other name, one of a library's included, and `std` is the one it can't have.
@(test)
standard_libraries_are_under_std :: proc(t: ^testing.T) {
	dir :: "build/std_names"
	defer os.remove_all(dir)
	// A package called `http`, its own `Server` and `get`, beside the library, with the C names of both in one program.
	write_program(t, dir, {
		{"sloppy.scoop", "source: \".\"\n"},
		{"http/http.slop", "pub type Server = { name: string }\npub fn get(): Server { return Server { name: \"mine\" } }\n"},
		{"main.slop", "import http\nimport std/http as web\n\nfn main() {\n  let _ = web.app().get(\"/\", req => \"hi\")\n  print(\"${http.get().name} ${web.Status.NotFound.code}\")\n}\n"},
	})
	code, output := sloppy_in(dir, "run", ".")
	testing.expectf(t, code == 0 && strings.trim_space(output) == "mine 404", "a package of its own called `http`. exit %d:\n%s", code, output)
	// `sloppy doc http` is the one `import http` means, and `std/http` is the library's.
	code, output = sloppy_in(dir, "doc", "http")
	testing.expectf(t, code == 0 && strings.has_prefix(output, "import http\n") && strings.contains(output, "Server"), "its own in `doc`. exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "doc", "std/http")
	testing.expectf(t, code == 0 && strings.has_prefix(output, "import std/http\n") && strings.contains(output, "App"), "the library's in `doc`. exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "doc", "std/http.text")
	testing.expectf(t, code == 0 && strings.has_prefix(output, "fn http.text("), "one thing in the library. exit %d:\n%s", code, output)
	// Two by one name need one renamed.
	testing.expect(t, os.write_entire_file(dir + "/main.slop", "import http\nimport std/http\n\nfn main() {\n  print(\"${http.get().name}\")\n}\n") == nil)
	code, output = sloppy_in(dir, "check", ".")
	testing.expectf(t, code == 1 && strings.contains(output, "main.slop:2:8: error: this file has two imports called `http`: `http` and `std/http`") && strings.contains(output, "Give one of them a name of its own with `as`, as in `import std/http as ...`.") && strings.count(output, "error:") == 1, "two called `http`. exit %d:\n%s", code, output)

	// What isn't imported says where it is.
	testing.expect(t, os.write_entire_file(dir + "/main.slop", "fn main() {\n  let logger = Logger(\"a\")\n  print(json.encode(1))\n}\n") == nil)
	code, output = sloppy_in(dir, "check", ".")
	testing.expectf(t, code == 1 && strings.contains(output, "Write `import std/log { Logger }`, or `import std/log.*`.") && strings.contains(output, "Write `import std/json` at the top."), "hints. exit %d:\n%s", code, output)
	// A package of the project's own, a library imported under another name, and a package that isn't there, which names no library unless one is close.
	write_program(t, dir, {
		{"sloppy.scoop", "source: \".\"\n"},
		{"store/store.slop", "pub fn one(): int { return 1 }\n"},
		{"deep/inner/inner.slop", "pub fn two(): int { return 2 }\n"},
		{"main.slop", "import std/time as t\nimport nothing\nimport deep\nimport jsn\n\nfn main() {\n  print(\"${store.one()} ${time.Now.instant()}\")\n}\n"},
	})
	code, output = sloppy_in(dir, "check", ".")
	testing.expectf(t, code == 1 && strings.contains(output, "`store` is a package of this project's, which this file doesn't import. Write `import store` at the top.") && strings.contains(output, "This file imports `std/time` as `t`, so write `t` here.") && strings.contains(output, "That would be `.slop` files in `nothing`.\n") && strings.contains(output, "`deep` has no `.slop` files of its own, but the packages under it can be imported: `deep/inner`.") && strings.contains(output, "Or did you mean the standard library, `import std/json`?") && !strings.contains(output, "`gooey`"), "packages. exit %d:\n%s", code, output)

	// `std` is the standard libraries'.
	write_program(t, dir, {{"sloppy.scoop", "source: \".\"\n"}, {"std/mine/mine.slop", "pub fn one(): int { return 1 }\n"}, {"main.slop", "import std/mine\nimport std/time\n\nfn main() {\n  print(\"${mine.one()} ${time.Now.instant()}\")\n}\n"}})
	code, output = sloppy_in(dir, "check", ".")
	testing.expectf(t, code == 1 && strings.contains(output, "error: `std` can't be a package of this project's, as `std/...` is always a standard library") && strings.contains(output, "help: Rename the directory."), "a directory called `std`. exit %d:\n%s", code, output)
	write_program(t, dir, {{"sloppy.scoop", "name: \"std\"\nexports: [\".\"]\nsource: \".\"\n"}, {"main.slop", "fn main() {}\n"}})
	code, output = sloppy_in(dir, "check", ".")
	testing.expectf(t, code == 1 && strings.contains(output, "sloppy.scoop:1:7: error: a project can't be called `std`, as `std/...` is where the standard libraries are"), "a project called `std`. exit %d:\n%s", code, output)
	write_program(t, dir, {{"main.slop", "import std/jsn\nimport std\n\nfn main() {}\n"}})
	code, output = sloppy_in(dir, "check", "main.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "error: there's no standard library called `jsn`") && strings.contains(output, "help: Did you mean `std/json`?") && strings.contains(output, "error: there's no package called `std`") && strings.contains(output, "2 errors"), "what isn't a library. exit %d:\n%s", code, output)
}

// A name one file lists in an import, declared in another file of the package, would be hidden in the first, so it's an error there too.
@(test)
a_listed_name_declared_in_another_file_is_taken :: proc(t: ^testing.T) {
	dir :: "build/listed_elsewhere"
	defer os.remove_all(dir)
	write_program(t, dir, {
		{"a.slop", "import std/math { sqrt }\n\nfn main() { print(\"${sqrt(4.0)}\") }\n"},
		{"b.slop", "fn sqrt(x: float): float { return x }\n"},
	})
	code, output := sloppy_in(".", "check", dir)
	testing.expectf(t, code == 1 && strings.contains(output, "b.slop:1:4: error: `sqrt` is imported from `math` in `a.slop`, so that name is taken") && strings.contains(output, "a.slop:1:19: imported here") && strings.contains(output, "1 error"), "exit %d:\n%s", code, output)
}

// A library's own `__` names aren't offered from another library, and `json.format` says once why it gave up.
@(test)
a_librarys_own_names_arent_suggested :: proc(t: ^testing.T) {
	dir :: "build/own_names"
	defer os.remove_all(dir)
	write_program(t, dir, {{"main.slop", "import std/json\n\nfn main() {\n  let _ = json.__read(\"1\")\n}\n"}})
	code, output := sloppy_in(dir, "check", "main.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "`json` has nothing public called `__read`") && !strings.contains(output, "has one"), "a library's own name. exit %d:\n%s", code, output)
	write_program(t, dir, {{"main.slop", "import std/json\n\nfn main() {\n  let _ = json.format(unionTag: \"\")\n}\n"}})
	code, output = sloppy_in(dir, "run", "main.slop")
	testing.expectf(t, code == 101 && strings.count(output, "a union's tag needs a name") == 1 && strings.contains(output, "json.format: a union's tag needs a name"), "an empty tag. exit %d:\n%s", code, output)
}

// What's wrong in a project, where the mistake is in a package that isn't the one being built, and so isn't in that file's list.
@(test)
packages_report_where_the_mistake_is :: proc(t: ^testing.T) {
	code, output := sloppy_in(".", "check", PROJECTS + "/cycle")
	testing.expectf(t, code == 1 && strings.contains(output, "these packages import each other: a -> b -> c -> a") && strings.contains(output, "cycle/c/c.slop:1:8"), "a circle, shown whole, at the import that closes it. exit %d:\n%s", code, output)
	code, output = sloppy_in(".", "check", PROJECTS + "/self")
	testing.expectf(t, code == 1 && strings.contains(output, "these packages import each other: me -> me"), "importing itself. exit %d:\n%s", code, output)
	code, output = sloppy_in(".", "run", PROJECTS + "/std_name")
	testing.expectf(t, code == 0 && strings.trim_space(output) == "1 true", "a package of its own named like a library, beside the library. exit %d:\n%s", code, output)
	code, output = sloppy_in(".", "check", PROJECTS + "/two_engines")
	testing.expectf(t, code == 0, "two engines, in packages of their own. exit %d:\n%s", code, output)
	code, output = sloppy_in(".", "check", PROJECTS + "/two_engines_unsaid")
	testing.expectf(t, code == 1 && strings.contains(output, "Write `schema {}` in this package for PostgreSQL's, or `schema sqlite {}` for SQLite's.") && strings.contains(output, "1 error"), "`Db` where no `schema` says which. exit %d:\n%s", code, output)
	code, output = sloppy_in(".", "check", PROJECTS + "/no_root_marker.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "there's no package called `mine`") && strings.contains(output, "Add a `sloppy.scoop`"), "with no root. exit %d:\n%s", code, output)

	code, output = sloppy_in(".", "check", PROJECTS + "/clash")
	testing.expectf(t, code == 1 && strings.contains(output, "`Both` could be from `one` or from `two`") && strings.contains(output, "1 error"), "one clash, one error. exit %d:\n%s", code, output)

	// In the package's own file, on the right line, and not in tests that nothing here is running.
	code, output = sloppy_in(".", "check", PROJECTS + "/dep_error")
	testing.expectf(t, code == 1 && strings.contains(output, "dep_error/broken/two.slop:3:") && strings.contains(output, "1 error"), "exit %d:\n%s", code, output)
	testing.expectf(t, !strings.contains(output, "bad_test"), "a package's tests aren't what's being checked:\n%s", output)
	code, output = sloppy_in(".", "check", "--machine", PROJECTS + "/dep_error")
	testing.expectf(t, code == 1 && strings.contains(output, "dep_error/broken/two.slop\t3\t"), "for an editor too. exit %d:\n%s", code, output)
	code, output = sloppy_in(".", "check", "--machine", TESTS_DIR + "/run/packages")
	testing.expectf(t, code == 0 && strings.trim_space(output) == "", "a good project. exit %d:\n%s", code, output)
}

// By default imports start in `src`, whether or not it's there, and `source` changes that. The project's own directory means that one.
@(test)
imports_start_in_src_unless_the_manifest_says :: proc(t: ^testing.T) {
	dir := "build/source_directory"
	main_text := "import store\nfn main() { print(\"${store.answer()}\") }\n"
	store_text := "pub fn answer(): int { return 42 }\n"
	write_program(t, dir, {{"sloppy.scoop", ""}, {"src/main.slop", main_text}, {"src/store/store.slop", store_text}, {"tests/outer.slop", main_text}})
	code, output := sloppy_in(dir, "run", ".")
	testing.expectf(t, code == 0 && strings.trim_space(output) == "42", "the project's own directory is `src`. exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "run", "tests/outer.slop")
	testing.expectf(t, code == 0 && strings.trim_space(output) == "42", "a program elsewhere imports from `src`. exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "build", "-o", "named", ".")
	testing.expectf(t, code == 0, "building it. exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "build", ".")
	testing.expectf(t, code == 0 && path_exists(fmt.tprintf("%s/source_directory", dir)), "named after the project, not `src`. exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "doc", "store.answer")
	testing.expectf(t, code == 0 && strings.contains(output, "fn store.answer(): int"), "sloppy doc says the name an import uses. exit %d:\n%s", code, output)

	write_program(t, dir, {{"sloppy.scoop", ""}, {"main.slop", "import src\nfn main() {}\n"}, {"src/a.slop", store_text}})
	code, output = sloppy_in(dir, "check", "main.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "there's no package called `src`") && !strings.contains(output, "imports start at"), "`src` isn't a package. exit %d:\n%s", code, output)

	write_program(t, dir, {{"sloppy.scoop", ""}, {"main.slop", main_text}, {"store/store.slop", store_text}})
	code, output = sloppy_in(dir, "check", "main.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "`store` has one, but imports start at `src`.") && strings.contains(output, "`source: \".\"`"), "with nothing said, `src` it is. exit %d:\n%s", code, output)
	write_program(t, dir, {{"sloppy.scoop", "source: \".\"\n"}, {"main.slop", main_text}, {"store/store.slop", store_text}})
	code, output = sloppy_in(dir, "run", ".")
	testing.expectf(t, code == 0 && strings.trim_space(output) == "42", "`source: \".\"`. exit %d:\n%s", code, output)
	write_program(t, dir, {{"sloppy.scoop", "// where it is\nexports: []\nsource: \"lib\" // beside this\n"}, {"lib/main.slop", main_text}, {"lib/store/store.slop", store_text}})
	code, output = sloppy_in(dir, "run", ".")
	testing.expectf(t, code == 0 && strings.trim_space(output) == "42", "`source` naming a directory, after `exports`. exit %d:\n%s", code, output)

	write_program(t, dir, {{"sloppy.scoop", "source: \"nope\"\n"}, {"main.slop", "fn main() {}\n"}})
	code, output = sloppy_in(dir, "check", "main.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "sloppy.scoop:1:9: error: `source` names `nope`, which isn't a directory"), "a directory that isn't there. exit %d:\n%s", code, output)
	write_program(t, dir, {{"sloppy.scoop", "source: lib\n"}, {"main.slop", "fn main() {}\n"}})
	code, output = sloppy_in(dir, "check", "main.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "this has to be a plain value"), "not a string. exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
}

// What `build` can't make yet is a warning from `check`, where the program asks for it, and not an error, as there's nothing wrong with the
// program: `check` exits as it would without it, `--machine` gives it as a `warning` line, which a page and an editor show as one, `lint` says
// it too, and `build` refuses the same place. A function with more words of arguments than the strict lowering takes is one, for now.
@(test)
what_cant_be_built_yet_is_a_warning :: proc(t: ^testing.T) {
	dir := "build/not_built_yet"
	params := make([dynamic]string)
	args := make([dynamic]string)
	for i in 0 ..< LAB_MAX_PARAMS + 1 {
		append(&params, fmt.aprintf("a%d: int", i))
		append(&args, fmt.aprintf("%d", i))
	}
	text := fmt.aprintf("fn sum(%s): int {{\n  return a0 + a%d\n}}\n\nfn main() {{\n  print(\"${{sum(%s)}}\")\n}}\n", strings.join(params[:], ", "), LAB_MAX_PARAMS, strings.join(args[:], ", "))
	write_program(t, dir, {{"many.slop", text}})
	sum_said := fmt.aprintf("many.slop:1:4: warning: `build` can't make `sum` yet: it takes more than %d words of arguments\n  help: %s\n", LAB_MAX_PARAMS, NOT_BUILT_HELP)
	main_said := fmt.aprintf("many.slop:6:12: warning: `build` can't make `main` yet: it stops at this call to `sum`\n  help: %s\n", NOT_BUILT_HELP)
	code, output := sloppy_in(dir, "check", "many.slop")
	testing.expectf(t, code == 0 && output == strings.concatenate({sum_said, main_said}), "check warns of each, and exits 0. exit %d:\n%s", code, output)
	testing.expectf(t, !strings.contains(output, "--backend"), "and names no backend:\n%s", output)
	code, output = sloppy_in(dir, "check", "--machine", "many.slop")
	lines := strings.split_lines(strings.trim_right(output, "\n"))
	testing.expectf(t, code == 0 && len(lines) == 2, "two lines. exit %d:\n%s", code, output)
	if len(lines) == 2 {
		fields := strings.split(lines[1], "\t")
		testing.expectf(t, len(fields) == 10 && fields[0] == "warning" && strings.has_suffix(fields[1], "/many.slop") && fields[2] == "6" && fields[3] == "12" &&
			fields[5] == "`build` can't make `main` yet: it stops at this call to `sum`" && fields[7] == NOT_BUILT_CODE, "as an error's fields:\n%s", lines[1])
	}
	code, output = sloppy_in(dir, "lint", "many.slop")
	testing.expectf(t, strings.contains(output, main_said), "lint says it too. exit %d:\n%s", code, output)
	// `build` stops at the first, and says it there in the same words, with what can be done until the compiler can.
	code, output = sloppy_in(dir, "build", "-o", "many", "many.slop")
	built_said := fmt.aprintf("many.slop:6:12: error: `build` can't make `main` yet: it stops at this call to `sum`\n")
	testing.expectf(t, code == 1 && strings.has_prefix(output, built_said) && strings.contains(output, fmt.aprintf("  help: %s\n", NOT_BUILT_BUILD_HELP)),
	                "and build refuses it there. exit %d:\n%s", code, output)
	testing.expectf(t, !strings.contains(output, "--backend") && !strings.contains(output, "can't lower"), "in the program's words:\n%s", output)
	// A test's body is named as the test, and `test` says it.
	write_program(t, dir, {{"many_test.slop", strings.concatenate({text[:strings.index(text, "fn main")], fmt.aprintf("test \"adds\" {{\n  assert sum(%s) == %d\n}}\n", strings.join(args[:], ", "), LAB_MAX_PARAMS)})}})
	code, output = sloppy_in(dir, "test", "many_test.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "error: `test` can't make the test \"adds\" yet: it stops at this call to `sum`") &&
	                strings.contains(output, fmt.aprintf("  help: %s\n", NOT_BUILT_TEST_HELP)), "and test refuses a test that calls it. exit %d:\n%s", code, output)
	// With a mistake in it, the mistake is what's said, as a build stops at it.
	write_program(t, dir, {{"many.slop", strings.concatenate({text, "fn wrong(): int { return \"no\" }\n"})}})
	code, output = sloppy_in(dir, "check", "many.slop")
	testing.expectf(t, code == 1 && !strings.contains(output, "warning") && strings.contains(output, "1 error"), "a mistake alone. exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
}

// `sloppy run NAME` for an entry in the `run` table of the nearest `sloppy.scoop`, from anywhere in the project, run in its root.
@(test)
named_entries_run_from_anywhere_in_the_project :: proc(t: ^testing.T) {
	dir := "build/run_entries"
	shows := "import std/env\nimport std/paths\nimport std/system\n\nfn main(args: List<string>) {\n  print(\"${args} in ${paths.base(system.cwd() ?? \"\")} from ${paths.base(env.get(\"SLOPPY_FROM\") ?? \"-\")}\")\n}\n"
	scoop := "name: \"shelf\"\nrun: {\n  dev: \"dev.slop\",\n  seed: { path: \"tools/seed\", args: [\"--small\"] },\n}\n"
	write_program(t, dir, {{"sloppy.scoop", scoop}, {"dev.slop", shows}, {"tools/seed/main.slop", shows}, {"src/main.slop", "fn main() { print(\"app\") }\n"}, {"src/deep/notes.txt", "not Sloppy\n"}})
	code, output := sloppy_in(fmt.tprintf("%s/src/deep", dir), "run", "dev", "api", "web")
	testing.expectf(t, code == 0 && output == "[\"api\", \"web\"] in run_entries from deep\n", "an entry, from below. exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "run", "seed", "x")
	testing.expectf(t, code == 0 && output == "[\"--small\", \"x\"] in run_entries from run_entries\n", "its args first. exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "run", "dev.slop")
	testing.expectf(t, code == 0 && output == "[] in run_entries from -\n", "a path is still a path. exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "run", ".")
	testing.expectf(t, code == 0 && output == "app\n", "and `.` the source directory. exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "run")
	testing.expectf(t, code == 0 && strings.contains(output, "  dev   dev.slop\n  seed  tools/seed --small\n"), "with no path, the entries. exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "run", "deb")
	testing.expectf(t, code == 1 && strings.contains(output, "there's no `deb` here, or in the `run` table of") && strings.contains(output, "which has `dev`, `seed`."), "not an entry. exit %d:\n%s", code, output)

	// A path set from further up isn't this run's.
	cwd, _ := os.get_working_directory(context.allocator)
	stale := []string{"env", "SLOPPY_FROM=/somewhere/stale", fmt.tprintf("%s/build/sloppy", cwd), "run", "dev.slop"}
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = stale, working_dir = dir})
	testing.expectf(t, state.exit_code == 0 && string(stdout) == "[] in run_entries from -\n", "an old SLOPPY_FROM is gone. exit %d:\n%s%s", state.exit_code, string(stdout), string(stderr))

	write_program(t, dir, {{"sloppy.scoop", "run: { dev: \"nope.slop\", \"two-words\": \"dev.slop\", seed: { args: [\"a\"] }, other: 3 }\n"}, {"dev.slop", "fn main() {}\n"}})
	code, output = sloppy_in(dir, "check", "dev.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "sloppy.scoop:1:13: warning: `dev` names `nope.slop`, which isn't there") && strings.contains(output, "an entry can't be called `two-words`") &&
		strings.contains(output, "`seed` doesn't say its `path`") && strings.contains(output, "`other` is a path in double quotes, or `{ path, args }`") && strings.contains(output, "3 errors"), "what's wrong with entries. exit %d:\n%s", code, output)
	testing.expectf(t, strings.contains(output, "\n                           ^^^^^^^^^^^\n"), "the quotes around a name are under the caret too:\n%s", output)
	code, output = sloppy_in(dir, "run", "dev")
	testing.expectf(t, code == 1 && strings.contains(output, "an entry can't be called `two-words`") && strings.has_suffix(output, "\n3 errors\n"), "and `run` says what's wrong, with how many. exit %d:\n%s", code, output)

	// An entry that isn't there is for `check` and for running it, and nothing else stops for it.
	write_program(t, dir, {{"sloppy.scoop", "run: { dev: \"dev.slop\", gone: \"gone.slop\" }\n"}, {"dev.slop", "fn main() { print(\"dev ran\") }\n"}})
	code, output = sloppy_in(dir, "run", "dev")
	testing.expectf(t, code == 0 && output == "dev ran\n", "another entry runs. exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "build", "-o", "dev_built", "dev.slop")
	testing.expectf(t, code == 0, "the project builds. exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "run", "gone")
	testing.expectf(t, code == 1 && strings.contains(output, "`gone` names `gone.slop`, which isn't there") && strings.has_suffix(output, "\n1 error\n"), "running it says so. exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "check", "dev.slop")
	testing.expectf(t, code == 0 && strings.contains(output, "sloppy.scoop:1:31: warning: `gone` names `gone.slop`, which isn't there"), "and check warns, but another entry is fine. exit %d:\n%s", code, output)
	// Checking the missing entry's own path never gets as far as the project, as the program is read first.
	code, output = sloppy_in(dir, "check", "gone.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "can't read gone.slop") && !strings.contains(output, "which isn't there"), "checking what isn't there says only that. exit %d:\n%s", code, output)

	// A dependency's `run` is its own, however wrong, and doesn't touch a project that uses it.
	write_program(t, dir, {{"app/sloppy.scoop", "deps: { lib: \"../lib\" }\nsource: \".\"\n"}, {"app/main.slop", "import lib/words\nfn main() { print(words.word()) }\n"},
		{"lib/sloppy.scoop", "name: \"lib\"\nexports: [\"words\"]\nsource: \".\"\nrun: { gone: \"gone.slop\", \"two words\": 3 }\n"}, {"lib/words/words.slop", "pub fn word(): string { return \"from lib\" }\n"}})
	code, output = sloppy_in(fmt.tprintf("%s/app", dir), "check", ".")
	testing.expectf(t, code == 0, "a dependency's entries aren't checked. exit %d:\n%s", code, output)
	code, output = sloppy_in(fmt.tprintf("%s/app", dir), "run", ".")
	testing.expectf(t, code == 0 && output == "from lib\n", "or read. exit %d:\n%s", code, output)

	// A `sloppy.scoop` that can't be read says how many things are wrong, as `check` does.
	write_program(t, dir, {{"sloppy.scoop", "run: 3\n"}, {"dev.slop", "fn main() {}\n"}})
	code, output = sloppy_in(dir, "run", "dev")
	testing.expectf(t, code == 1 && strings.contains(output, "`run` is fields in braces") && strings.has_suffix(output, "\n1 error\n"), "through an entry. exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "run")
	testing.expectf(t, code == 1 && strings.has_suffix(output, "\n1 error\n"), "through the list. exit %d:\n%s", code, output)
	_ = os.remove_all(dir)

	outside := "build/run_entries_outside"
	write_program(t, outside, {{"readme.txt", "no project\n"}})
	code, output = sloppy_in(outside, "run", "dev")
	// build/ is inside the compiler's directory, which has no `sloppy.scoop` above it.
	testing.expectf(t, code == 1 && strings.contains(output, "there's no `dev` here, and no `sloppy.scoop` above with a `run` table to name it."), "outside a project. exit %d:\n%s", code, output)
	_ = os.remove_all(outside)
}

// `deps` in `sloppy.scoop` names other projects; an import starting with one of those names means what that project exports. Two can name each other.
@(test)
deps_are_what_else_imports_can_start_with :: proc(t: ^testing.T) {
	code, output := sloppy_in(".", "run", PROJECTS + "/deps/app")
	testing.expectf(t, code == 0 && strings.trim_space(output) == "hello", "through a dependency that has its own. exit %d:\n%s", code, output)
	code, output = sloppy_in(PROJECTS + "/deps/app", "doc", "lib/words.greeting")
	testing.expectf(t, code == 0 && strings.contains(output, "fn words.greeting(): string"), "sloppy doc. exit %d:\n%s", code, output)
	code, output = sloppy_in(".", "check", PROJECTS + "/deps/lib/words")
	testing.expectf(t, code == 0, "a package of a project that names the first one back. exit %d:\n%s", code, output)

	code, output = sloppy_in(".", "run", PROJECTS + "/deps_same_names/app")
	testing.expectf(t, code == 0 && strings.trim_space(output) == "mine theirs theirs", "two projects with a `util`, each meaning its own. exit %d:\n%s", code, output)

	code, output = sloppy_in(".", "check", PROJECTS + "/deps_missing")
	testing.expectf(t, code == 1 && strings.contains(output, "deps_missing/sloppy.scoop:1:15: error: `deps` names `../nowhere`, which isn't a directory") && strings.contains(output, "1 error"), "one that isn't there. exit %d:\n%s", code, output)
	code, output = sloppy_in(".", "check", PROJECTS + "/deps_self")
	testing.expectf(t, code == 1 && strings.contains(output, "`deps` names this project's own root, `.`") && strings.contains(output, "1 error"), "naming itself. exit %d:\n%s", code, output)

	// `{ }` is fields with none in them, as `[]` is a list with none.
	empty :: "build/deps_empty"
	defer os.remove_all(empty)
	write_program(t, empty, {{"sloppy.scoop", "deps: { },\nexports: []\nsource: \".\"\n"}, {"main.slop", "fn main() {}\n"}})
	code, output = sloppy_in(".", "check", empty)
	testing.expectf(t, code == 0, "no dependencies. exit %d:\n%s", code, output)
}

// Nothing is offered until it's listed, and only to the project that names it.
@(test)
a_project_only_offers_what_it_exports :: proc(t: ^testing.T) {
	code, output := sloppy_in(".", "run", PROJECTS + "/deps_offers/app")
	testing.expectf(t, code == 0 && strings.trim_space(output) == "made deep", "through `pub alias`, and a dependency's own dependency. exit %d:\n%s", code, output)

	project :: "build/deps_offers"
	defer os.remove_all(project)
	library := [][2]string{{"lib/sloppy.scoop", "name: \"lib\"\nexports: [\"open\"]\ndeps: { deep: \"../deep\" }\nsource: \".\"\n"}, {"lib/open/open.slop", "import hidden\npub fn word(): string { return hidden.word() }\n"}, {"lib/hidden/hidden.slop", "pub type Secret = { n: int }\npub fn word(): string { return \"w\" }\n"}, {"deep/sloppy.scoop", "name: \"deep\"\nexports: [\"inner\"]\nsource: \".\"\n"}, {"deep/inner/inner.slop", "pub fn word(): string { return \"d\" }\n"}}
	write_library :: proc(t: ^testing.T, project: string, library: [][2]string, app: string, manifest := "deps: { lib: \"../lib\" }\nsource: \".\"\n") {
		_ = os.remove_all(project)
		files := make([dynamic][2]string, context.temp_allocator)
		append(&files, ..library)
		append(&files, [2]string{"app/sloppy.scoop", manifest}, [2]string{"app/main.slop", app})
		write_program(t, project, files[:])
	}
	app :: project + "/app"

	write_library(t, project, library, "import lib/hidden\nfn main() { print(hidden.word()) }\n")
	code, output = sloppy_in(".", "check", app)
	testing.expectf(t, code == 1 && strings.contains(output, "`lib` doesn't export `hidden`") && strings.contains(output, "It offers `lib/open`. To offer this too, add it to `exports`") && strings.contains(output, "1 error"), "a package it keeps. exit %d:\n%s", code, output)

	write_library(t, project, library, "import lib\nfn main() {}\n")
	code, output = sloppy_in(".", "check", app)
	testing.expectf(t, code == 1 && strings.contains(output, "`lib` is a dependency, and it doesn't export its top directory") && strings.contains(output, "1 error"), "the top. exit %d:\n%s", code, output)

	write_library(t, project, library, "import inner\nfn main() {}\n")
	code, output = sloppy_in(".", "check", app)
	testing.expectf(t, code == 1 && strings.contains(output, "there's no package called `inner`") && strings.contains(output, "`lib/...`") && strings.contains(output, "1 error"), "what a dependency depends on. exit %d:\n%s", code, output)
	write_library(t, project, library, "import lib/inner\nfn main() {}\n")
	code, output = sloppy_in(".", "check", app)
	// `lib` has no `inner` at all, so exporting it wouldn't help.
	testing.expectf(t, code == 1 && strings.contains(output, "`lib` has no package called `inner`") && strings.contains(output, "It offers `lib/open`.") && !strings.contains(output, "exports"), "or through it. exit %d:\n%s", code, output)

	// The mistake is reported once, in the `sloppy.scoop` that's wrong; the imports that follow from it aren't errors too.
	nothing := [][2]string{{"lib/sloppy.scoop", "name: \"lib\"\nsource: \".\"\n"}, {"lib/a/a.slop", "pub fn a(): int { return 1 }\n"}}
	write_library(t, project, nothing, "import lib/a\nfn main() { a.a() }\n")
	code, output = sloppy_in(".", "check", app)
	testing.expectf(t, code == 1 && strings.contains(output, "`../lib` doesn't export anything") && strings.contains(output, "1 error"), "no exports. exit %d:\n%s", code, output)

	unnamed := [][2]string{{"lib/sloppy.scoop", "exports: [\"a\"]\nsource: \".\"\n"}, {"lib/a/a.slop", "pub fn a(): int { return 1 }\n"}}
	write_library(t, project, unnamed, "import lib/a\nfn main() { a.a() }\n")
	code, output = sloppy_in(".", "check", app)
	testing.expectf(t, code == 1 && strings.contains(output, "a project with `exports` has to say its `name`") && strings.contains(output, "1 error"), "no name. exit %d:\n%s", code, output)

	wrong_export := [][2]string{{"lib/sloppy.scoop", "name: \"lib\"\nexports: [\"nope\"]\nsource: \".\"\n"}, {"lib/a/a.slop", "pub fn a(): int { return 1 }\n"}}
	write_library(t, project, wrong_export, "fn main() {}\n")
	code, output = sloppy_in(".", "check", app)
	testing.expectf(t, code == 1 && strings.contains(output, "`exports` names `nope`, which isn't a package here"), "an export that isn't there. exit %d:\n%s", code, output)

	no_manifest := [][2]string{{"lib/a/a.slop", "pub fn a(): int { return 1 }\n"}}
	write_library(t, project, no_manifest, "fn main() {}\n")
	code, output = sloppy_in(".", "check", app)
	testing.expectf(t, code == 1 && strings.contains(output, "`../lib` has no `sloppy.scoop`, so it doesn't offer anything") && strings.contains(output, "1 error"), "a directory that isn't a project. exit %d:\n%s", code, output)

	files := make([dynamic][2]string, context.temp_allocator)
	append(&files, ..library)
	append(&files, [2]string{"app/lib/mine.slop", "pub fn mine(): int { return 1 }\n"})
	_ = os.remove_all(project)
	append(&files, [2]string{"app/sloppy.scoop", "deps: { lib: \"../lib\" }\nsource: \".\"\n"}, [2]string{"app/main.slop", "fn main() {}\n"})
	write_program(t, project, files[:])
	code, output = sloppy_in(".", "check", app)
	testing.expectf(t, code == 1 && strings.contains(output, "is a package of this project's, so a dependency can't be called `lib`"), "a name the project's using. exit %d:\n%s", code, output)

	// A library's name is free for a dependency, as `std/http` is the library's.
	write_library(t, project, library, "import http/open\nimport std/http as web\nfn main() { print(\"${open.word()} ${web.Status.NotFound.code}\") }\n", "deps: { http: \"../lib\" }\nsource: \".\"\n")
	code, output = sloppy_in(".", "run", app)
	testing.expectf(t, code == 0 && strings.trim_space(output) == "w 404", "a dependency with a library's name. exit %d:\n%s", code, output)
	write_library(t, project, library, "fn main() {}\n", "deps: { std: \"../lib\" }\nsource: \".\"\n")
	code, output = sloppy_in(".", "check", app)
	testing.expectf(t, code == 1 && strings.contains(output, "a dependency can't be called `std`, as `import std/...` is always a standard library") && strings.contains(output, "1 error"), "`std` for a dependency. exit %d:\n%s", code, output)

	// Two projects with the same name can't both be in a program if their paths meet.
	twins := [][2]string{{"lib/sloppy.scoop", "name: \"same\"\nexports: [\"a\"]\nsource: \".\"\n"}, {"lib/a/a.slop", "pub fn a(): int { return 1 }\n"}, {"lib2/sloppy.scoop", "name: \"same\"\nexports: [\"a\"]\nsource: \".\"\n"}, {"lib2/a/a.slop", "pub fn a(): int { return 2 }\n"}}
	write_library(t, project, twins, "import one/a\nimport two/a as b\nfn main() { print(\"${a.a()} ${b.a()}\") }\n", "deps: { one: \"../lib\", two: \"../lib2\" }\nsource: \".\"\n")
	code, output = sloppy_in(".", "check", app)
	testing.expectf(t, code == 1 && strings.contains(output, "would both be `same/a` in this program"), "two called the same. exit %d:\n%s", code, output)
}

// What an exported package shows can't use a package other projects can't import, unless it gives what it uses a name of its own.
@(test)
what_a_project_exports_cant_show_what_it_doesnt :: proc(t: ^testing.T) {
	project := "build/deps_leaks"
	defer os.remove_all(project)
	check_lib :: proc(t: ^testing.T, project, code_text: string) -> (int, string) {
		_ = os.remove_all(project)
		write_program(t, project, {{"sloppy.scoop", "name: \"lib\"\nexports: [\"api\"]\nsource: \".\"\n"}, {"impl/impl.slop", "pub type Thing = { n: int }\npub fn make(): Thing { return Thing { n: 1 } }\n"}, {"api/api.slop", code_text}})
		return sloppy_in(".", "check", fmt.tprintf("%s/api", project))
	}
	code, output := check_lib(t, project, "import impl\npub fn get(): impl.Thing { return impl.make() }\n")
	testing.expectf(t, code == 1 && strings.contains(output, "`pub fn get` uses `impl.Thing`, from `impl`, which this project doesn't export") && strings.contains(output, "`pub alias Thing = impl.Thing`"), "qualified. exit %d:\n%s", code, output)
	code, output = check_lib(t, project, "import impl { Thing, make }\npub fn get(): Thing { return make() }\n")
	testing.expectf(t, code == 1 && strings.contains(output, "`pub fn get` uses `Thing`, from `impl`"), "listed. exit %d:\n%s", code, output)
	code, output = check_lib(t, project, "import impl.*\npub type Holder = { thing: Thing? }\n")
	testing.expectf(t, code == 1 && strings.contains(output, "`pub type Holder` uses `Thing`, from `impl`"), "by star, in a field. exit %d:\n%s", code, output)
	// Reported the same way when a program using the library finds it; `exports` is still the library's.
	_ = os.remove_all(project)
	write_program(t, project, {{"lib/sloppy.scoop", "name: \"lib\"\nexports: [\"api\"]\nsource: \".\"\n"}, {"lib/impl/impl.slop", "pub type Thing = { n: int }\npub fn make(): Thing { return Thing { n: 1 } }\n"}, {"lib/api/api.slop", "import impl\npub fn get(): impl.Thing { return impl.make() }\n"}, {"app/sloppy.scoop", "deps: { lib: \"../lib\" }\nsource: \".\"\n"}, {"app/main.slop", "import lib/api\nfn main() { print(api.get().n) }\n"}})
	code, output = sloppy_in(".", "check", fmt.tprintf("%s/app", project))
	testing.expectf(t, code == 1 && strings.contains(output, "Add `impl` to `exports`"), "from a program. exit %d:\n%s", code, output)
	code, output = check_lib(t, project, "import impl\npub alias Thing = impl.Thing\npub fn get(): Thing { return impl.make() }\n")
	testing.expectf(t, code == 0, "given a name. exit %d:\n%s", code, output)
	code, output = check_lib(t, project, "import impl\nfn get(): impl.Thing { return impl.make() }\npub fn n(): int { return get().n }\n")
	testing.expectf(t, code == 0, "kept private. exit %d:\n%s", code, output)
}

// What a project calls a dependency is its own business, so it can't change what a database has been told.
@(test)
a_dependencys_migrations_keep_its_own_name :: proc(t: ^testing.T) {
	code, output := sloppy_in(".", "run", PROJECTS + "/deps_migrate/app")
	testing.expectf(t, code == 0 && strings.contains(output, "shelf/store\n") && strings.contains(output, "done") && !strings.contains(output, "what_i_call_it"), "exit %d:\n%s", code, output)
	// The same package is store locally, shelf/store when used as a dependency.
	status, facts := sloppy_in(".", "facts", "sql", PROJECTS + "/deps_migrate/lib/store")
	testing.expectf(t, status == 0 && strings.has_prefix(facts, "facts\tsql\t4\tstore\tDb\tsqlite\t\tstore\tshelf/store\n"), "%s", facts)
}

@(test)
a_manifest_says_what_it_can_say :: proc(t: ^testing.T) {
	dir := "build/manifest_said_wrong"
	defer os.remove_all(dir)
	write_program(t, dir, {{"sloppy.scoop", "root: [\"../x\"]\n"}, {"main.slop", "fn main() {}\n"}})
	code, output := sloppy_in(".", "check", dir)
	testing.expectf(t, code == 1 && strings.contains(output, "sloppy.scoop:1:1: error: a `sloppy.scoop` can't say `root`"), "another word. exit %d:\n%s", code, output)
}

// A package's tests are its own, and they see what it keeps to itself. Its importers don't run them.
@(test)
a_package_runs_its_own_tests :: proc(t: ^testing.T) {
	code, output := sloppy_in(".", "test", PROJECTS + "/tests_alone")
	testing.expectf(t, code == 0 && strings.contains(output, "ok      the program's") && strings.contains(output, "1 passed, 0 failed"), "exit %d:\n%s", code, output)
	code, output = sloppy_in(".", "test", PROJECTS + "/tests_alone/lib")
	testing.expectf(t, code == 0 && strings.contains(output, "with its private names") && strings.contains(output, "2 passed, 0 failed"), "exit %d:\n%s", code, output)
}

// What a package declares `test` is for another package's tests; a program built from both doesn't have it. `tests/err/test_only` covers what can't use it.
@(test)
test_declarations_are_only_in_tests :: proc(t: ^testing.T) {
	code, output := sloppy_in(".", "test", PROJECTS + "/test_fixtures")
	testing.expectf(t, code == 0 && strings.contains(output, "1 passed, 0 failed"), "the tests use them. exit %d:\n%s", code, output)
	program := "build/test_fixtures_program"
	defer os.remove(program)
	code, output = sloppy_in(".", "build", "-o", program, PROJECTS + "/test_fixtures")
	testing.expectf(t, code == 0, "the program builds. exit %d:\n%s", code, output)
	binary, _ := os.read_entire_file(program, context.allocator)
	testing.expectf(t, strings.contains(string(binary), "added"), "the control: what the program says is in it")
	testing.expectf(t, !strings.contains(string(binary), "only-in-tests-0e1f"), "what only a `test fn` says isn't")
}

@(test)
what_another_file_imports_is_named_as_the_import_this_one_needs :: proc(t: ^testing.T) {
	dir := "build/hint_project"
	_ = os.remove_all(dir)
	_ = os.make_directory_all(fmt.tprintf("%s/thing", dir))
	defer os.remove_all(dir)
	_ = os.write_entire_file(fmt.tprintf("%s/sloppy.scoop", dir), transmute([]u8)string("source: \".\"\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/thing/thing.slop", dir), transmute([]u8)string("pub type Part = { n: int }\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/a.slop", dir), transmute([]u8)string("import thing\nfn main() { print(\"${thing.Part { n: 1 }.n}\") }\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/b.slop", dir), transmute([]u8)string("fn first(p: Part): int { return p.n }\nfn second(p: Part): int { return p.n }\n"))
	code, output := sloppy_in(dir, "check", ".")
	testing.expectf(t, code == 1 && strings.contains(output, "It's in `thing`, which this file doesn't import") && strings.count(output, "error:") == 1, "one mistake, one error, naming the package. exit %d:\n%s", code, output)

	// And what an opaque type hides isn't suggested as what was meant.
	_ = os.write_entire_file(fmt.tprintf("%s/thing/thing.slop", dir), transmute([]u8)string("pub opaque type Part = { secret: int, pub shown: int }\npub fn Part.of(): Part { return Part { secret: 1, shown: 2 } }\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/a.slop", dir), transmute([]u8)string("import thing\nfn main() { print(\"${thing.Part.of().secre} ${thing.Part.of().show}\") }\n"))
	_ = os.remove(fmt.tprintf("%s/b.slop", dir))
	code, output = sloppy_in(dir, "check", ".")
	testing.expectf(t, code == 1 && strings.contains(output, "Did you mean `shown`?") && !strings.contains(output, "Did you mean `secret`?"), "only what it shows. exit %d:\n%s", code, output)
}

@(test)
building_without_saying_where_writes_it_here :: proc(t: ^testing.T) {
	dir := "build/build_here"
	_ = os.remove_all(dir)
	_ = os.make_directory_all(fmt.tprintf("%s/program", dir))
	defer os.remove_all(dir)
	_ = os.write_entire_file(fmt.tprintf("%s/hello.slop", dir), transmute([]u8)string("fn main() { print(\"hi\") }\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/program/main.slop", dir), transmute([]u8)string("fn main() { print(\"hi\") }\n"))
	code, output := sloppy_in(dir, "build", "hello.slop")
	testing.expectf(t, code == 0 && strings.trim_space(output) == "./hello" && os.is_file(fmt.tprintf("%s/hello", dir)), "it writes it here and says so. exit %d:\n%s", code, output)
	// A directory of that name isn't something to write over.
	code, output = sloppy_in(dir, "build", "program")
	testing.expectf(t, code == 1 && strings.contains(output, "there's a directory with that name"), "a directory is in the way. exit %d:\n%s", code, output)
	// With `-o`, it stays as quiet as before.
	code, output = sloppy_in(dir, "build", "-o", "out", "program")
	testing.expectf(t, code == 0 && output == "" && os.is_file(fmt.tprintf("%s/out", dir)), "with -o. exit %d:\n%s", code, output)
}

// Generated code goes in the package of the type it's for, where a qualified name means what the file that wrote it says it does.
@(test)
marshalling_crosses_packages :: proc(t: ^testing.T) {
	code, output := sloppy_in(".", "run", PROJECTS + "/marshal")
	want := "{\"type\":\"Full\",\"item\":3}\nSome(Boxed(2))\n[\"id invalid\", \"when.on not_a_date\", \"when.count invalid\"]\ntrue\n"
	testing.expectf(t, code == 0 && output == want, "exit %d:\n%s", code, output)
}

// Two paths to one directory are one package, whichever is used, and a project's root is found however the path was written.
@(test)
packages_are_their_real_paths :: proc(t: ^testing.T) {
	code, output := sloppy_in(".", "run", PROJECTS + "/symlinked")
	testing.expectf(t, code == 0 && strings.trim_space(output) == "1", "exit %d:\n%s", code, output)
	code, output = sloppy_in(PROJECTS + "/symlinked", "run", ".")
	testing.expectf(t, code == 0 && strings.trim_space(output) == "1", "from inside it. exit %d:\n%s", code, output)
	code, output = sloppy_in(".", "run", PROJECTS + "/symlinked/tools/deep/tool.slop")
	testing.expectf(t, code == 0 && strings.trim_space(output) == "1", "from far below the root. exit %d:\n%s", code, output)
	// A file in a directory of the project is a one-file package, and it can import from the root too.
	code, output = sloppy_in(PROJECTS, "check", "tests_alone/main.slop")
	testing.expectf(t, code == 0, "a single file. exit %d:\n%s", code, output)
}

@(private = "file")
env_with :: proc(extra: ..string) -> []string {
	env := make([dynamic]string)
	environ, _ := os.environ(context.allocator)
	for entry in environ {
		if !strings.has_prefix(entry, "TZ=") && !strings.has_prefix(entry, "XDG_CACHE_HOME=") do append(&env, entry)
	}
	append(&env, ..extra)
	return env[:]
}

// An unused cache, so these tests see every object get built. It's the only XDG_CACHE_HOME they get, or the first one would win.
@(private = "file")
fresh_cache :: proc(name: string) -> (env: []string, cache: string) {
	cache = fmt.aprintf("build/cache-%s", name)
	_ = os.remove_all(cache)
	_ = os.make_directory_all(cache)
	cwd, _ := os.get_working_directory(context.allocator)
	return env_with(fmt.aprintf("XDG_CACHE_HOME=%s/%s", cwd, cache)), cache
}

// Every file in the cache's compilers' directories, and in their programs'.
@(private = "file")
cache_entries :: proc(cache: string) -> []os.File_Info {
	found := make([dynamic]os.File_Info)
	dirs, _ := os.read_all_directory_by_path(fmt.aprintf("%s/sloppy", cache), context.allocator)
	for dir in dirs {
		files, _ := os.read_all_directory_by_path(dir.fullpath, context.allocator)
		append(&found, ..files)
		programs, _ := os.read_all_directory_by_path(fmt.aprintf("%s/programs", dir.fullpath), context.allocator)
		for program in programs {
			made, _ := os.read_all_directory_by_path(program.fullpath, context.allocator)
			append(&found, ..made)
		}
	}
	return found[:]
}

@(private = "file")
cache_files :: proc(cache: string) -> []string {
	found := make([dynamic]string)
	for file in cache_entries(cache) do append(&found, file.name)
	return found[:]
}

@(test)
only_imported_libraries_are_built :: proc(t: ^testing.T) {
	on_the_c_path(C_PATH_ITSELF)
	build :: proc(t: ^testing.T, env: []string, cache, source_name: string) -> []string {
		state, _, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "build", "-o", fmt.aprintf("%s/out", cache), source_name}, env = env})
		testing.expectf(t, state.exit_code == 0, "%s didn't build:\n%s", source_name, string(stderr))
		return cache_files(cache)
	}
	env, cache := fresh_cache("imports")
	files := build(t, env, cache, TESTS_DIR + "/run/basics.slop")
	testing.expectf(t, slice.contains(files, "sloppy.o"), "the runtime should be built: %v", files)
	testing.expectf(t, !slice.contains(files, "sl_time.o") && !slice.contains(files, "gooey.o"), "nothing was imported: %v", files)

	// `math` has no C of its own.
	files = build(t, env, cache, TESTS_DIR + "/run/math.slop")
	testing.expectf(t, !slice.contains(files, "sl_time.o") && !slice.contains(files, "gooey.o"), "only math was imported: %v", files)
	data, _ := os.read_entire_file(fmt.aprintf("%s/out", cache), context.allocator)
	testing.expect(t, len(data) > 0 && !strings.contains(string(data), "sl_tz_offset_seconds"), "time's C shouldn't be linked into a program that doesn't import it")

	files = build(t, env, cache, TESTS_DIR + "/run/time_clock.slop")
	testing.expectf(t, slice.contains(files, "sl_time.o") && !slice.contains(files, "gooey.o"), "only time was imported: %v", files)
	data, _ = os.read_entire_file(fmt.aprintf("%s/out", cache), context.allocator)
	testing.expect(t, strings.contains(string(data), "sl_tz_offset_seconds"), "the search above has to be able to find it")
	_ = os.remove_all(cache)
}

@(private = "file")
no_bigger_binary :: proc(path: string) -> string {
	return fmt.aprintf("build/no_bigger-%016x", hash.fnv64a(transmute([]u8)path))
}

// The same C as an older compiler's, apart from how names are numbered, or else a binary that's no bigger. A program the older compiler can't read, or
// can't build, as one whose C calls what the runtime has had since, uses what's new since.
@(private = "file")
no_bigger_than_older :: proc(t: ^testing.T, base, path: string) {
	state, older, _, _ := exec_through_signals(os.Process_Desc{command = {base, "emit-c", path}})
	if state.exit_code != 0 do return
	state2, newer, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "emit-c", path}})
	testing.expectf(t, state2.exit_code == 0, "%s: %s can read it and this can't:\n%s", path, base, string(stderr))
	if c_without_positions(string(older)) == c_without_positions(string(newer)) do return
	size_with :: proc(t: ^testing.T, compiler, path: string, must := true) -> int {
		// One of its own, as the two tests that call this run at once.
		binary := no_bigger_binary(path)
		state, _, stderr, _ := exec_through_signals(os.Process_Desc{command = {compiler, "build", "--release", "-o", binary, path}})
		if !must && state.exit_code != 0 do return -1
		testing.expectf(t, state.exit_code == 0, "%s didn't build with %s:\n%s", path, compiler, string(stderr))
		data, _ := os.read_entire_file(binary, context.allocator)
		return len(data)
	}
	was := size_with(t, base, path, must = false)
	if was < 0 do return
	is := size_with(t, "build/sloppy", path)
	testing.expectf(t, is <= was, "%s: it's %d bytes, and it was %d with %s", path, is, was, base)
	_ = os.remove(no_bigger_binary(path))
}

// A program that uses none of `StringTemplate`, `Redacted`, `TaskLocal` or `import std/log` gets the C it would if they didn't exist (apart from how its names are
// numbered, which costs nothing), and nothing of `log` in its binary. That's all of `tests/run`, with those cut back out of the prelude, shared out over the
// two tests below, as one of it would hold a shard of the suite to itself. To compare with an older compiler too, and not only with this one and less
// prelude, set SLOPPY_BASE_COMPILER to it.
@(private = "file")
programs_without_log :: proc() -> []string {
	out := make([dynamic]string)
	for path in list_slop(TESTS_DIR + "/run") {
		// A program in a directory is every file in it, any of which can use what's cut.
		source := program_text(path)
		// What's written for the document it asks for has other functions in it, wherever the prelude's numbers have got to.
		if strings.contains(source, "import std/openapi") do continue
		// `fetch` needs `Redacted`, which is part of what's cut.
		if strings.contains(source, "import std/fetch") do continue
		// So does PostgreSQL's `connect`, for its `oauthToken`: `Db.connect`, or a named schema's, as `Shop.connect`.
		if connects(source) do continue
		// And `mail`, for a server's password.
		if strings.contains(source, "import std/mail") do continue
		// These reach what comes after the cut part, whose names are numbered after it: an unnamed union on the wire, and the prelude's newest conveniences.
		if strings.has_suffix(path, "marshal_union.slop") || strings.has_suffix(path, "conveniences_more.slop") || strings.has_suffix(path, "http_page.slop") || strings.has_suffix(path, "http_cookies.slop") do continue
		if strings.contains(source, "import std/log") || strings.contains(source, "StringTemplate") || strings.contains(source, "Redacted") || strings.contains(source, "TaskLocal") do continue
		append(&out, path)
	}
	return out[:]
}

// Whether a program calls a schema's `connect`: `.connect(` after a type's name, which starts with a capital.
@(private = "file")
connects :: proc(source: string) -> bool {
	rest := source
	for {
		at := strings.index(rest, ".connect(")
		if at < 0 do return false
		start := at
		for start > 0 && (rest[start - 1] == '_' || (rest[start - 1] >= 'a' && rest[start - 1] <= 'z') || (rest[start - 1] >= 'A' && rest[start - 1] <= 'Z') || (rest[start - 1] >= '0' && rest[start - 1] <= '9')) do start -= 1
		if start < at && rest[start] >= 'A' && rest[start] <= 'Z' do return true
		rest = rest[at + len(".connect("):]
	}
}

// The text of a program: its file, or every file under its directory.
@(private = "file")
program_text :: proc(path: string) -> string {
	if strings.has_suffix(path, ".slop") do return load_file(path).text
	parts := make([dynamic]string)
	entries, _ := os.read_all_directory_by_path(path, context.allocator)
	for e in entries {
		if e.type == .Directory {
			append(&parts, program_text(e.fullpath))
		} else if strings.has_suffix(e.name, ".slop") {
			text, _ := os.read_entire_file(e.fullpath, context.allocator)
			append(&parts, string(text))
		}
	}
	return strings.concatenate(parts[:])
}

// What those programs come to with the prelude whole and cut back. The test calling this has set `context.allocator` to its own, which `shorter` and `base`
// are made from and which outlives the arena each program is given; the allocator as it was found is put back before anything else runs.
@(private = "file")
pays_nothing_for_logging :: proc(t: ^testing.T, paths: []string) -> int {
	CUT_FROM :: "// Text that's built only if the function asks for it, with `text()` or `render()`"
	CUT_TO :: "// What only a type's declaration says, for a program that writes something about types"
	full := PRELUDE
	from, to := strings.index(full, CUT_FROM), strings.index(full, CUT_TO)
	testing.expect(t, from > 0 && to > from, "the prelude should say where to cut")
	// New things go at the end of it, and this is one more of them.
	also := to + strings.index(full[to:], "// `holding` in two halves")
	also_to := also + strings.index(full[also:], "\n}\n") + 3
	testing.expect(t, also > to && also_to > also, "the prelude should say where to cut")
	shorter := strings.concatenate({full[:from], full[to:also], full[also_to:]})
	defer PRELUDE = full

	generated :: proc(t: ^testing.T, arena: ^virtual.Arena, path, prelude: string) -> u64 {
		context.allocator = virtual.arena_allocator(arena)
		PRELUDE = prelude
		file := load_file(path)
		check_program(file)
		text := len(file.diagnostics) == 0 ? generate_c(file, .Program) : format_diagnostics(file)
		answer := hash.fnv64a(transmute([]u8)c_without_positions(text))
		free_all(context.allocator)
		free_all(context.temp_allocator)
		return answer
	}
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	had := context.allocator
	defer context.allocator = had
	base := os.get_env("SLOPPY_BASE_COMPILER", context.allocator)
	// What uses what's cut still has to come out no bigger, so the older compiler is asked about every program but the ones that bring no answer of their own.
	if base != "" {
		for path in list_slop(TESTS_DIR + "/run") {
			if strings.contains(load_file(path).text, "import std/openapi") do continue
			no_bigger_than_older(t, base, path)
		}
	}
	compared := 0
	for path in paths {
		testing.expectf(t, generated(t, &arena, path, full) == generated(t, &arena, path, shorter), "%s doesn't use any of this, and its C changed", path)
		compared += 1
	}
	PRELUDE = full
	return compared
}

@(test)
programs_that_dont_log_pay_nothing_for_it :: proc(t: ^testing.T) {
	keep: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&keep) == nil)
	defer virtual.arena_destroy(&keep)
	context.allocator = virtual.arena_allocator(&keep)
	paths := programs_without_log()
	compared := pays_nothing_for_logging(t, paths[:len(paths) / 2])
	testing.expectf(t, compared > 40, "only %d programs got compared", compared)
	fmt.printfln("compared the C of %d programs%s", compared, os.get_env("SLOPPY_BASE_COMPILER", context.allocator) != "" ? ", and with the older compiler" : "")
}

// The other half, and what that says about what's linked: nothing of `log` without it, and no scheduler for it alone.
@(test)
the_rest_of_the_programs_that_dont_log :: proc(t: ^testing.T) {
	keep: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&keep) == nil)
	defer virtual.arena_destroy(&keep)
	context.allocator = virtual.arena_allocator(&keep)
	paths := programs_without_log()
	compared := pays_nothing_for_logging(t, paths[len(paths) / 2:])
	base := os.get_env("SLOPPY_BASE_COMPILER", context.allocator)
	testing.expectf(t, compared > 40, "only %d programs got compared", compared)
	fmt.printfln("compared the C of %d programs%s", compared, base != "" ? ", and with the older compiler" : "")

	// There's nothing to cut for these, as they use all of it, but they have to come out no bigger.
	if base != "" {
		for dir in ([]string{TESTS_DIR + "/image", TESTS_DIR + "/log", TESTS_DIR + "/sse", TESTS_DIR + "/fetch", TESTS_DIR + "/workers", "../examples/chat", "../examples/oidc"}) {
			for path in list_slop(dir) do no_bigger_than_older(t, base, path)
		}
	}

	// Nothing of it in what's linked, and the other way around: logging doesn't bring the scheduler in.
	env, cache := fresh_cache("no_log")
	build := proc(t: ^testing.T, path, cache: string, env: []string) -> string {
		state, _, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "build", "-o", fmt.aprintf("%s/out", cache), path}, env = env})
		testing.expectf(t, state.exit_code == 0, "%s didn't build:\n%s", path, string(stderr))
		data, _ := os.read_entire_file(fmt.aprintf("%s/out", cache), context.allocator)
		testing.expectf(t, len(data) > 0, "%s built nothing", path)
		return string(data)
	}
	testing.expect(t, !strings.contains(build(t, TESTS_DIR + "/run/math.slop", cache, env), "sl_log_"), "a program that doesn't log shouldn't have `log` linked")
	testing.expect(t, !slice.contains(cache_files(cache), "sl_log.o"), "or built")
	dir := "build/logs_alone"
	write_program(t, dir, {{"a.slop", "import std/log\nfn main() { log.Logger(\"a\").info(\"hi\") }\n"}})
	linked := build(t, dir, cache, env)
	testing.expect(t, strings.contains(linked, "sl_log_") && !strings.contains(linked, "sl_scope_new"), "a program that logs shouldn't need the scheduler")
	_ = os.remove_all(dir)
	_ = os.remove_all(cache)
}

// A key's `T` can look fine to the checker until it's known, as a `Channel`'s can, so the code generator asks too.
@(test)
a_task_local_of_something_that_can_change_is_refused :: proc(t: ^testing.T) {
	dir := "build/task_local_changes"
	write_program(t, dir, {{"a.slop", `import std/tasks { TaskLocal }

mutable type Shared = { var n: int }
fn hold<T>(value: T) {
  let key: TaskLocal<T> = TaskLocal { name: "key" }
  key.holding(value, () => {})
}
fn main() { hold(Shared { n: 1 }) }
`}})
	code, output := sloppy_in(".", "emit-c", dir)
	testing.expectf(t, code == 1 && strings.contains(output, "a `TaskLocal` can't hold `Shared`"), "exit %d:\n%s", code, output)
	// And the same by `enter`, which holds it until `done`.
	write_program(t, dir, {{"a.slop", `import std/tasks { TaskLocal }

mutable type Shared = { var n: int }
fn hold<T>(value: T) {
  let key: TaskLocal<T> = TaskLocal { name: "key" }
  let restore = key.enter(value)
  defer restore.done()
}
fn main() { hold(Shared { n: 1 }) }
`}})
	code, output = sloppy_in(".", "emit-c", dir)
	testing.expectf(t, code == 1 && strings.contains(output, "a `TaskLocal` can't hold `Shared`"), "by enter, exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
}

// The work stack visits the calls in reverse. If `start` comes before `pick` on that walk, generation
// restarts with the int mark and never reaches the bool mark. Otherwise both marks survive the restart.
@(test)
task_restart_keeps_only_marks_reached_so_far :: proc(t: ^testing.T) {
	old, early := lab_enabled, lab_early
	defer lab_enabled, lab_early = old, early
	cases := []struct { calls: string, tasks, both: bool }{
		{"pick(); start(); $mark<int, int>()", true, false},
		// `mix` already calls `pickArg` both ways, so the retry is certain even before the first mark.
		{"pick(); start(); $mark<int, int>(); mix()", true, false},
		{"start(); pick(); $mark<int, int>(); mix()", true, true},
		{"pick(); $mark<int, int>(); mix()", false, true},
		// Restart for tasks first. The int mark then forces discovery
		// without text. Only that pass can reach the deferred bool mark.
		{"cleanup(); $mark<int, int>(); start()", true, true},
	}
	for lab in ([]bool{false, true}) {
		lab_enabled, lab_early = lab, lab
		for want in cases {
			file := new(Source_File)
			file.path, file.internal = "marks.slop", true
			file.text = strings.concatenate({`
fn pick() {
  if $marked<int, int>() { print("A") } else { $mark<bool, bool>() }
  if $marked<bool, bool>() { print("B") }
}
fn start() { yield() }
fn cleanup() {
  if $marked<int, int>() { print("A") } else { defer $mark<bool, bool>(); start() }
  if $marked<bool, bool>() { print("B") }
}
fn pickArg(n: int? = None) { let x = n else { return }; print("${x}") }
fn mix() { pickArg(); pickArg(n: 8) }
fn main() { `, want.calls, " }\n"})
			check_program(file)
			testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
			if program_has_errors(file) do return
			text := generate_c(file, .Program)
			testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
			testing.expectf(t, program_uses_tasks() == want.tasks && strings.contains(text, `SL_LITERAL("A")`) &&
				strings.contains(text, `SL_LITERAL("B")`) == want.both, "lab=%v: %s", lab, want.calls)
		}
	}
}

// Tasks cost nothing unless a program reaches them, whatever else it imports: no checks in its C, and no scheduler in its binary.
@(test)
programs_without_tasks_pay_nothing_for_them :: proc(t: ^testing.T) {
	env, cache := fresh_cache("no_tasks")
	emit := proc(t: ^testing.T, path: string) -> string {
		state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "emit-c", path}})
		testing.expectf(t, state.exit_code == 0, "%s didn't generate:\n%s", path, string(stderr))
		return string(stdout)
	}
	without := []string {
		TESTS_DIR + "/run/break_continue.slop",
		TESTS_DIR + "/run/to_string.slop",
		TESTS_DIR + "/run/math.slop",
		TESTS_DIR + "/run/time_clock.slop",
		TESTS_DIR + "/run/time_zones.slop",
		TESTS_DIR + "/run/split_program",
		TESTS_DIR + "/run/http_plain.slop",
		"../examples/gallery/gallery.slop",
	}
	for path in without {
		text := emit(t, path)
		for word in ([]string{"tasks.h", "sl_unwinding", "sl_defer_begin", "http.h"}) {
			testing.expectf(t, !strings.contains(text, word), "%s doesn't use tasks, but its C has %s", path, word)
		}
	}
	for path in ([]string{TESTS_DIR + "/run/time_clock.slop", TESTS_DIR + "/run/http_plain.slop"}) {
		state, _, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "build", "-o", fmt.aprintf("%s/out", cache), path}, env = env})
		testing.expectf(t, state.exit_code == 0, "%s didn't build:\n%s", path, string(stderr))
		files := cache_files(cache)
		testing.expectf(t, !slice.contains(files, "tasks.o") && !slice.contains(files, "http.o"), "%s doesn't use tasks: %v", path, files)
		data, _ := os.read_entire_file(fmt.aprintf("%s/out", cache), context.allocator)
		testing.expectf(t, len(data) > 0 && !strings.contains(string(data), "sl_scope_new"), "%s shouldn't have the scheduler linked", path)
	}
	// The other way around, so that the searches above can find something.
	for path in ([]string{TESTS_DIR + "/run/tasks_time.slop", TESTS_DIR + "/run/split_http"}) {
		text := emit(t, path)
		testing.expectf(t, strings.contains(text, "tasks.h") && strings.contains(text, "sl_unwinding"), "%s uses tasks", path)
		state, _, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "build", "-o", fmt.aprintf("%s/out", cache), path}, env = env})
		testing.expectf(t, state.exit_code == 0, "%s didn't build:\n%s", path, string(stderr))
		data, _ := os.read_entire_file(fmt.aprintf("%s/out", cache), context.allocator)
		testing.expectf(t, strings.contains(string(data), "sl_scope_new"), "%s should have the scheduler linked", path)
	}
	_ = os.remove_all(cache)
}

// Split across files, a function that's called lent has its owned entry left out if nothing names that, and kept if something does, as passing the function does.
@(test)
owned_entries_are_kept_only_if_something_names_them :: proc(t: ^testing.T) {
	on_the_c_path(C_PATH_ITSELF)
	env, cache := fresh_cache("owned_entries")
	split := make([dynamic]string)
	append(&split, ..env)
	append(&split, "SLOPPY_SPLIT_BYTES=1000")
	path := fmt.aprintf("%s/shape.slop", cache)
	out := fmt.aprintf("%s/out", cache)
	_ = os.write_entire_file(path, `fn shout(s: string): int { return s.length + 1 }
fn whisper(s: string): int { return s.length + 2 }
fn main() {
  print("${shout("a")}")
  print("${["bc"].map(whisper).get(0) ?? 0}")
}
`)
	state, _, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "build", "-o", out, path}, env = split[:]})
	testing.expectf(t, state.exit_code == 0, "didn't build:\n%s", string(stderr))
	_, stdout, _, _ := exec_through_signals(os.Process_Desc{command = {out}})
	testing.expect_value(t, string(stdout), "2\n4\n")
	c := strings.builder_make()
	for file in cache_entries(cache) {
		if !strings.has_prefix(file.name, "shape-") || !strings.has_suffix(file.name, ".c") do continue
		data, _ := os.read_entire_file(file.fullpath, context.allocator)
		strings.write_bytes(&c, data)
	}
	text := strings.to_string(c)
	testing.expect(t, strings.contains(text, "_f_whisper(SlString * sl_a0) {"), "passing `whisper` needs its owned entry")
	testing.expect(t, strings.contains(text, "_f_shout_lent(SlString * sl_a0) {"), "the search below has to be able to find something")
	testing.expect(t, !strings.contains(text, "_f_shout(SlString * sl_a0) {"), "nothing names `shout`'s owned entry, so it shouldn't be compiled")
	_ = os.remove_all(cache)
}

// `sloppy_in`, with exactly this environment, as `fresh_cache` makes one.
@(private = "file")
sloppy_in_env :: proc(dir: string, env: []string, args: ..string) -> (exit_code: int, output: string) {
	cwd, _ := os.get_working_directory(context.allocator)
	command := make([dynamic]string)
	append(&command, fmt.aprintf("%s/build/sloppy", cwd))
	append(&command, ..args)
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = command[:], working_dir = dir, env = env})
	return state.exit_code, strings.concatenate({string(stdout), string(stderr)})
}

// A file of a split build keeps its object while its C and what its includes reach are the same. That's every header an `extern` header includes,
// however deep, found as `c_includes` finds them: a change to one used to keep the old object. A header that appears beside the one that includes
// it, before the one that was found, counts too, and a header that includes itself is read once. A strict build's preparation of the header is
// made again for the same changes, and the new header beside the one that includes it used to leave it as it was.
@(test)
what_an_extern_header_includes_is_compiled_again_when_it_changes :: proc(t: ^testing.T) {
	env, cache := fresh_cache("nested_headers")
	for backend in ([]string{"SLOPPY_BACKEND=c", "SLOPPY_BACKEND="}) {
		both := make([dynamic]string)
		append(&both, ..env)
		append(&both, "SLOPPY_SPLIT_BYTES=100", backend)
		dir := fmt.aprintf("%s/program-%s", cache, backend == "SLOPPY_BACKEND=c" ? "c" : "default")
		write_program(t, dir, {
			{"main.slop", "extern \"api.h\" {\n  fn answer(): int\n  fn deeper(): int\n}\n\nfn main() {\n  print(\"header: ${answer()} ${deeper()}\")\n}\n"},
			{"api.h", "#pragma once\n#include <stdint.h>\n#include \"value.h\"\n#include \"defs/deep.h\"\nstatic int64_t answer(void) { return VALUE; }\nstatic int64_t deeper(void) { return DEEP; }\n"},
			{"defs/deep.h", "#include \"base.h\"\n#define DEEP (BASE + 1)\n"},
			{"base.h", "#define BASE 10\n"}, // not beside deep.h, so it's found through the program's directory, which a build names with `-I`
			{"value.h", "#define VALUE 1\n"},
		})
		steps := [][3]string {
			{"", "", "header: 1 11"},
			{"value.h", "#define VALUE 2\n", "header: 2 11"},
			{"base.h", "#define BASE 20\n", "header: 2 21"},
			{"defs/base.h", "#define BASE 30\n", "header: 2 31"},
			{"value.h", "#pragma once\n#include \"value.h\"\n#include \"api.h\"\n#define VALUE 3\n", "header: 3 31"},
		}
		for step in steps {
			if step[0] != "" do testing.expect(t, os.write_entire_file(fmt.tprintf("%s/%s", dir, step[0]), step[1]) == nil)
			code, output := sloppy_in_env(dir, both[:], "run", "main.slop")
			testing.expectf(t, code == 0 && output == fmt.tprintf("%s\n", step[2]), "%s, after %q: exit %d, wanted %q:\n%s", backend, step[0], code, step[2], output)
		}
	}
	parts := 0
	for file in cache_entries(cache) do if strings.has_prefix(file.name, "main-") && strings.has_suffix(file.name, ".o") do parts += 1
	testing.expectf(t, parts > 1, "the C path's program should be split into files, and it's %d: %v", parts, cache_files(cache))
	_ = os.remove_all(cache)
}

// The program's own `extern` header is included by its path, as a package's is, so one named as the runtime's or a library's is still the
// program's own. They're found first through `-I`, and a `tasks.h` of the program's used to be the scheduler's.
@(test)
a_header_named_as_the_runtimes_is_the_programs_own :: proc(t: ^testing.T) {
	env, cache := fresh_cache("shadowed_header")
	dir := fmt.aprintf("%s/program", cache)
	write_program(t, dir, {
		{"main.slop", "extern \"tasks.h\" {\n  fn mine(): int\n}\n\nfn main() {\n  scope s {\n    s.spawn(() => print(\"mine: ${mine()}\"))\n  }\n}\n"},
		{"tasks.h", "#include <stdint.h>\nstatic int64_t mine(void) { return 5; }\n"},
	})
	for split in ([]string{"SLOPPY_SPLIT_BYTES=", "SLOPPY_SPLIT_BYTES=100"}) {
		both := slice.concatenate([][]string{env, {split}})
		testing.expect(t, os.write_entire_file(fmt.tprintf("%s/tasks.h", dir), "#include <stdint.h>\nstatic int64_t mine(void) { return 5; }\n") == nil)
		code, output := sloppy_in_env(dir, both, "run", "main.slop")
		testing.expectf(t, code == 0 && output == "mine: 5\n", "%s: exit %d:\n%s", split, code, output)
		testing.expect(t, os.write_entire_file(fmt.tprintf("%s/tasks.h", dir), "#include <stdint.h>\nstatic int64_t mine(void) { return 7; }\n") == nil)
		code, output = sloppy_in_env(dir, both, "run", "main.slop")
		testing.expectf(t, code == 0 && output == "mine: 7\n", "%s, after a change: exit %d:\n%s", split, code, output)
	}
	// Without its whole path in the C, which would then be another C wherever the program is, as a package's is not.
	code, output := sloppy_in_env(dir, env, "emit-c", "main.slop")
	testing.expectf(t, code == 0 && strings.contains(output, "#include \"tasks.h\"\n") && !strings.contains(output, dir[len("build/"):]), "the C names the header by its path:\n%s", output[:min(len(output), 600)])
	// A linked C file's `#include "tasks.h"` is the program's too.
	write_program(t, dir, {
		{"main.slop", "link \"third_party/lib.c\"\n\nextern \"third_party/lib.h\" {\n  fn theirs(): int\n}\n\nfn main() {\n  scope s {\n    s.spawn(() => print(\"theirs: ${theirs()}\"))\n  }\n}\n"},
		{"third_party/lib.h", "#include <stdint.h>\nint64_t theirs(void);\n"},
		{"third_party/lib.c", "#include \"lib.h\"\n#include \"tasks.h\"\nint64_t theirs(void) { return mine() + 1; }\n"},
		{"tasks.h", "#include <stdint.h>\nstatic int64_t mine(void) { return 7; }\n"},
	})
	code, output = sloppy_in_env(dir, env, "run", "main.slop")
	testing.expectf(t, code == 0 && output == "theirs: 8\n", "linked: exit %d:\n%s", code, output)
	_ = os.remove_all(cache)
}

// The program's files named as the runtime's or a library's, C files and headers alike, are the program's own, and the runtime's are still the runtime's,
// in every kind of build: one file, split, release, which includes the runtime's `sloppy.c`, and sanitized. A `sloppy.c` of the program's made every
// release build define its functions twice.
@(test)
files_named_as_the_runtimes_are_the_programs_own :: proc(t: ^testing.T) {
	env, cache := fresh_cache("shadowed_runtime")
	dir := fmt.aprintf("%s/program", cache)
	refused :: "#error \"the program's own, which the compiler's C shouldn't find\"\n"
	write_program(t, dir, {
		{"main.slop", "link \"sloppy.c\"\nlink \"tasks.c\"\nimport std/crypto\n\nextern \"mine.h\" {\n  fn mine(): int\n  fn other(): int\n}\n\nfn main() {\n  scope s {\n    s.spawn(() => print(\"${mine()} ${other()} ${crypto.hashFile(crypto.Hash.Sha256, \"main.slop\").isOk()}\"))\n  }\n}\n"},
		{"mine.h", "#include <stdint.h>\nint64_t mine(void);\nint64_t other(void);\n"},
		{"sloppy.c", "#include \"mine.h\"\nint64_t mine(void) { return 9; }\n"},
		{"tasks.c", "#include \"mine.h\"\nint64_t other(void) { return 4; }\n"},
		{"sloppy.h", refused},
		{"tasks.h", refused},
		{"sl_crypto.h", refused},
		{"sl_decimal.h", refused},
		{"counters.h", refused},
	})
	for mode in ([][2]string{{"", "SLOPPY_SPLIT_BYTES="}, {"", "SLOPPY_SPLIT_BYTES=100"}, {"--release", "SLOPPY_SPLIT_BYTES="}, {"--sanitize", "SLOPPY_SPLIT_BYTES="}}) {
		args := make([dynamic]string)
		append(&args, "run")
		if mode[0] != "" do append(&args, mode[0])
		append(&args, "main.slop")
		code, output := sloppy_in_env(dir, slice.concatenate([][]string{env, {mode[1]}}), ..args[:])
		testing.expectf(t, code == 0 && output == "9 4 true\n", "%v: exit %d:\n%s", mode, code, output)
	}
	_ = os.remove_all(cache)
}

// What a package links with `defines` is its own: a program that imports it can't link the same file with others, and the error is at the program's line,
// naming the package's. Linked the same way, it's compiled once.
@(test)
a_packages_defines_are_its_own :: proc(t: ^testing.T) {
	env, cache := fresh_cache("package_defines")
	dir := fmt.aprintf("%s/program", cache)
	write_program(t, dir, {
		{"sloppy.scoop", "source: \".\"\n"},
		{"main.slop", "link \"shapes/one.c\" defines [\"LEVEL=2\"]\nimport shapes\n\nfn main() {\n  print(\"level: ${shapes.level()}\")\n}\n"},
		{"shapes/shapes.slop", "link \"one.c\" defines [\"LEVEL=1\"]\n\nextern \"one.h\" {\n  pub fn level(): int\n}\n"},
		{"shapes/one.h", "#include <stdint.h>\nint64_t level(void);\n"},
		{"shapes/one.c", "#include \"one.h\"\nint64_t level(void) { return LEVEL; }\n"},
	})
	code, output := sloppy_in_env(dir, env, "run", "main.slop")
	testing.expectf(t, code == 1 && strings.has_prefix(output, "main.slop:1:6: error: `shapes/one.c` is linked here with other defines than at shapes/shapes.slop:1\n"), "exit %d:\n%s", code, output)
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/main.slop", dir), "link \"shapes/one.c\" defines [\"LEVEL=1\"]\nimport shapes\n\nfn main() {\n  print(\"level: ${shapes.level()}\")\n}\n") == nil)
	// A strict build prepares it once, with the package's header, and links it once.
	code, output = sloppy_in_env(dir, env, "run", "main.slop")
	testing.expectf(t, code == 0 && output == "level: 1\n", "exit %d:\n%s", code, output)
	prepared := 0
	walk_prepared :: proc(dir: string, prepared: ^int) {
		entries, _ := os.read_all_directory_by_path(dir, context.allocator)
		for entry in entries {
			if entry.type != .Directory do continue
			if strings.has_suffix(dir, "/prepared-c/plain") && !strings.has_prefix(entry.name, ".") do prepared^ += 1
			else do walk_prepared(entry.fullpath, prepared)
		}
	}
	walk_prepared(cache, &prepared)
	testing.expectf(t, prepared == 1, "prepared once, and it's %d", prepared)
	code, output = sloppy_in_env(dir, slice.concatenate([][]string{env, {"SLOPPY_BACKEND=c"}}), "run", "--time", "main.slop")
	testing.expectf(t, code == 0 && strings.contains(output, "level: 1\n"), "exit %d:\n%s", code, output)
	testing.expectf(t, strings.contains(output, "1 of 1 linked C files compiled"), "linked once:\n%s", output)
	_ = os.remove_all(cache)
}

// A C file that includes a library's headers is compiled with what pkg-config says they need, `-I` and `-D`, and a strict build prepares it
// with the same. A library whose headers aren't where the C compiler looks anyway used to be refused by the strict build, for want of them.
@(test)
a_linked_c_file_gets_its_librarys_header_flags :: proc(t: ^testing.T) {
	env, cache := fresh_cache("package_cflags")
	cwd, _ := os.get_working_directory(context.allocator)
	dir := fmt.aprintf("%s/program", cache)
	write_program(t, dir, {
		{"main.slop", "link \"pkg:fakelib\"\nlink \"one.c\"\n\nextern \"one.h\" {\n  fn level(): int\n}\n\nfn main() {\n  print(\"level: ${level()}\")\n}\n"},
		{"one.h", "#include <stdint.h>\nint64_t level(void);\n"},
		{"one.c", "#include \"one.h\"\n#include <fakelib.h>\nint64_t level(void) { return FAKE_LEVEL; }\n"},
		{"inc/fakelib.h", "#define FAKE_LEVEL (FAKE_BASE + 1)\n"},
		{"pc/fakelib.pc", fmt.tprintf("Name: fakelib\nDescription: a test's\nVersion: 1\nCflags: -I%s/%s/inc -DFAKE_BASE=41\nLibs:\n", cwd, dir)},
	})
	with := slice.concatenate([][]string{env, {fmt.tprintf("PKG_CONFIG_PATH=%s/%s/pc", cwd, dir)}})
	code, output := sloppy_in_env(dir, with, "run", "main.slop")
	testing.expectf(t, code == 0 && output == "level: 42\n", "exit %d:\n%s", code, output)
	code, output = sloppy_in_env(dir, slice.concatenate([][]string{with, {"SLOPPY_BACKEND=c"}}), "run", "main.slop")
	testing.expectf(t, code == 0 && output == "level: 42\n", "C path: exit %d:\n%s", code, output)
	_ = os.remove_all(cache)
}

// A C file that `link` names is compiled on its own and kept, so a build compiles it again only when it, or a header it reaches, has changed. What's
// kept for its older text goes.
@(test)
a_linked_c_file_is_compiled_again_only_when_it_changes :: proc(t: ^testing.T) {
	on_the_c_path(C_PATH_ITSELF)
	env, cache := fresh_cache("linked_c")
	dir := fmt.aprintf("%s/program", cache)
	write_program(t, dir, {
		{"main.slop", "link \"impl.c\"\n\nextern \"impl.h\" {\n  fn level(): int\n}\n\nfn main() {\n  print(\"level: ${level()}\")\n}\n"},
		{"impl.h", "#include <stdint.h>\nint64_t level(void);\n"},
		{"impl.c", "#include \"impl.h\"\n#include \"inner/conf.h\"\nint64_t level(void) { return LEVEL; }\n"},
		{"inner/conf.h", "#include \"base.h\"\n#define LEVEL (BASE + 1)\n"},
		{"base.h", "#define BASE 10\n"}, // found through the program's directory, which the build names with `-I`
	})
	steps := [][4]string {
		{"", "", "level: 11", "1 of 1"},
		{"", "", "level: 11", "0 of 1"},
		{"main.slop", "link \"impl.c\"\n\nextern \"impl.h\" {\n  fn level(): int\n}\n\nfn main() {\n  print(\"level then: ${level()}\")\n}\n", "level then: 11", "0 of 1"},
		{"base.h", "#define BASE 20\n", "level then: 21", "1 of 1"},
		{"inner/base.h", "#define BASE 30\n", "level then: 31", "1 of 1"}, // beside the header that includes it, which comes first
		{"impl.c", "#include \"impl.h\"\n#include \"inner/conf.h\"\nint64_t level(void) { return LEVEL * 2; }\n", "level then: 62", "1 of 1"},
	}
	for step in steps {
		if step[0] != "" do testing.expect(t, os.write_entire_file(fmt.tprintf("%s/%s", dir, step[0]), step[1]) == nil)
		code, output := sloppy_in_env(dir, env, "run", "--time", "main.slop")
		said := fmt.tprintf("%s linked C files compiled", step[3])
		testing.expectf(t, code == 0 && strings.contains(output, fmt.tprintf("%s\n", step[2])) && strings.contains(output, said), "after %q: exit %d, wanted %q and %q:\n%s", step[0], code, step[2], said, output)
	}
	// Sanitized, it's compiled with the same checks as the program.
	code, output := sloppy_in_env(dir, env, "run", "--sanitize", "main.slop")
	testing.expectf(t, code == 0 && output == "level then: 62\n", "--sanitize: exit %d:\n%s", code, output)
	_ = os.remove_all(cache)
}

// What the C compiler read counts, not only what `#include "..."` names: a header found through `-I` by `#include <...>`, and one that a macro names.
// A change to either used to keep the old object.
@(test)
a_linked_c_file_follows_every_header_the_c_compiler_read :: proc(t: ^testing.T) {
	on_the_c_path(C_PATH_ITSELF)
	env, cache := fresh_cache("linked_c_deps")
	dir := fmt.aprintf("%s/program", cache)
	write_program(t, dir, {
		{"main.slop", "link \"impl.c\"\n\nextern \"impl.h\" {\n  fn level(): int\n}\n\nfn main() {\n  print(\"level: ${level()}\")\n}\n"},
		{"impl.h", "#include <stdint.h>\nint64_t level(void);\n"},
		{"impl.c", "#include \"impl.h\"\n#include <angle.h>\n#define CONF \"conf/macro.h\"\n#include CONF\nint64_t level(void) { return ANGLE + MACRO; }\n"},
		{"angle.h", "#define ANGLE 10\n"}, // through the program's directory, which the build names with `-I`
		{"conf/macro.h", "#define MACRO 1\n"},
	})
	steps := [][4]string {
		{"", "", "level: 11", "1 of 1"},
		{"", "", "level: 11", "0 of 1"},
		{"angle.h", "#define ANGLE 20\n", "level: 21", "1 of 1"},
		{"", "", "level: 21", "0 of 1"},
		{"conf/macro.h", "#define MACRO 2\n", "level: 22", "1 of 1"},
	}
	for step in steps {
		if step[0] != "" do testing.expect(t, os.write_entire_file(fmt.tprintf("%s/%s", dir, step[0]), step[1]) == nil)
		code, output := sloppy_in_env(dir, env, "run", "--time", "main.slop")
		said := fmt.tprintf("%s linked C files compiled", step[3])
		testing.expectf(t, code == 0 && strings.contains(output, fmt.tprintf("%s\n", step[2])) && strings.contains(output, said), "after %q: exit %d, wanted %q and %q:\n%s", step[0], code, step[2], said, output)
	}
	_ = os.remove_all(cache)
}

// The same for a split build's files, whose `extern` header includes with `<...>` and through a macro.
@(test)
a_split_build_follows_every_header_the_c_compiler_read :: proc(t: ^testing.T) {
	env, cache := fresh_cache("split_deps")
	split := make([dynamic]string)
	append(&split, ..env)
	append(&split, "SLOPPY_SPLIT_BYTES=100")
	dir := fmt.aprintf("%s/program", cache)
	write_program(t, dir, {
		{"main.slop", "extern \"api.h\" {\n  fn answer(): int\n}\n\nfn main() {\n  print(\"header: ${answer()}\")\n}\n"},
		{"api.h", "#pragma once\n#include <stdint.h>\n#include <angle_v.h>\n#define MACRO_H \"macro_v.h\"\n#include MACRO_H\nstatic int64_t answer(void) { return ANGLE + MACRO; }\n"},
		{"angle_v.h", "#define ANGLE 10\n"},
		{"macro_v.h", "#define MACRO 1\n"},
	})
	steps := [][3]string {
		{"", "", "header: 11"},
		{"angle_v.h", "#define ANGLE 20\n", "header: 21"},
		{"", "", "header: 21"},
		{"macro_v.h", "#define MACRO 2\n", "header: 22"},
	}
	for step in steps {
		if step[0] != "" do testing.expect(t, os.write_entire_file(fmt.tprintf("%s/%s", dir, step[0]), step[1]) == nil)
		code, output := sloppy_in_env(dir, split[:], "run", "main.slop")
		testing.expectf(t, code == 0 && output == fmt.tprintf("%s\n", step[2]), "after %q: exit %d, wanted %q:\n%s", step[0], code, step[2], output)
	}
	_ = os.remove_all(cache)
}

// A file saved while the C compiler reads it leaves no object named for what it was before: here the C compiler is a script that saves the header
// first. Set back as it was, the next build compiles it again, and doesn't take what was compiled from the other text.
@(test)
a_file_saved_while_it_compiles_leaves_no_object :: proc(t: ^testing.T) {
	on_the_c_path(C_PATH_ITSELF)
	env, cache := fresh_cache("saved_mid_compile")
	cwd, _ := os.get_working_directory(context.allocator)
	dir := fmt.aprintf("%s/%s/program", cwd, cache) // whole, as the script runs where the C compiler does
	one := "#include <stdint.h>\n#ifdef ONE_IMPL\nint64_t one_value(void) { return 1; }\n#endif\n"
	write_program(t, dir, {
		{"main.slop", "link \"one.h\" defines [\"ONE_IMPL\"]\n\nextern \"decl.h\" {\n  fn one_value(): int\n}\n\nfn main() {\n  print(\"${one_value()}\")\n}\n"},
		{"decl.h", "#include <stdint.h>\nint64_t one_value(void);\n"},
		{"one.h", one},
		{"save", ""},
		{"cc.sh", fmt.tprintf("#!/bin/sh\nif [ -f %s/save ]; then case \"$*\" in *linked-one*) printf '#include <stdint.h>\\n#ifdef ONE_IMPL\\nint64_t one_value(void) {{ return 2; }}\\n#endif\\n' > %s/one.h; rm %s/save;; esac; fi\nexec clang \"$@\"\n", dir, dir, dir)},
	})
	_ = os.chmod(fmt.tprintf("%s/cc.sh", dir), {.Read_User, .Write_User, .Execute_User})
	with_cc := overriding(env, {fmt.tprintf("SLOPPY_CC=%s/cc.sh", dir)})
	code, output := sloppy_in_env(dir, with_cc, "run", "main.slop")
	testing.expectf(t, code == 0, "exit %d:\n%s", code, output)
	testing.expect(t, !path_exists(fmt.tprintf("%s/save", dir)), "the script should have saved the header")
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/one.h", dir), one) == nil)
	code, output = sloppy_in_env(dir, with_cc, "run", "main.slop")
	testing.expectf(t, code == 0 && output == "1\n", "set back: exit %d:\n%s", code, output)
	_ = os.remove_all(cache)
}

// C that was told its task is cancelled can return anything, NULL too, and the task stops without a panic that it was empty: a `string`, `Bytes`, and an
// opaque type with `drops` and without. The same where C wasn't told is a panic, as it was. In a debug build, a release one, and under the sanitizers.
@(test)
c_told_its_task_is_cancelled_can_return_nothing :: proc(t: ^testing.T) {
	env, cache := fresh_cache("told_nulls")
	cwd, _ := os.get_working_directory(context.allocator)
	dir := fmt.aprintf("%s/%s/program", cwd, cache)
	write_program(t, dir, {
		{"k.h", "#include <stdint.h>\n#include <stdbool.h>\n#include \"sloppy.h\"\ntypedef struct Thing Thing;\ntypedef struct Raw Raw;\nchar *k_str(bool ask);\nSlBytes k_bytes(bool ask);\nThing *k_thing(bool ask);\nRaw *k_raw(bool ask);\nvoid k_free(char *p);\nvoid k_thing_free(Thing *t);\n"},
		{"k.c", "#include \"k.h\"\n#include <stdlib.h>\n#include <time.h>\n" +
			"static bool told(bool ask) { for (int i = 0; i < 3000; i++) { if (ask && sl_cancelled()) return true; struct timespec t = {0, 100000}; nanosleep(&t, NULL); } return true; }\n" +
			"char *k_str(bool ask) { told(ask); return NULL; }\n" +
			"SlBytes k_bytes(bool ask) { told(ask); return (SlBytes){NULL, 0}; }\n" +
			"Thing *k_thing(bool ask) { told(ask); return NULL; }\n" +
			"Raw *k_raw(bool ask) { told(ask); return NULL; }\n" +
			"void k_free(char *p) { free(p); }\nvoid k_thing_free(Thing *t) { free(t); }\n"},
		{"main.slop", "import std/time { Duration }\nimport std/tasks { Cancel, catchPanic }\n\nlink \"k.c\"\n\nextern \"k.h\" {\n  type Thing = \"Thing *\" drops k_thing_free\n  type Raw = \"Raw *\"\n" +
			"  blocking fn k_str(ask: bool): string frees k_free\n  blocking fn k_bytes(ask: bool): Bytes\n  blocking fn k_thing(ask: bool): Thing\n  blocking fn k_raw(ask: bool): Raw\n  fn k_free(p: string?)\n  fn k_thing_free(t: Thing)\n}\n\n" +
			"fn told(what: string, call: fn()) {\n  scope s {\n    s.spawn(() => sleep(Duration.millis(50)))\n    s.spawn(() => {\n      let r = Cancel.after(Duration.millis(10)).run(() => { call(); return Ok(0) })\n      print(\"${what}: ${debug(r.err())}\")\n    })\n  }\n}\n\n" +
			"fn main() {\n  told(\"string\", () => print(k_str(ask: true)))\n  told(\"bytes\", () => print(\"${k_bytes(ask: true).length}\"))\n  told(\"thing\", () => { let _ = k_thing(ask: true) })\n  told(\"raw\", () => { let _ = k_raw(ask: true) })\n" +
			"  scope s {\n    s.spawn(() => sleep(Duration.millis(50)))\n    s.spawn(() => print(\"${debug(catchPanic(() => k_str(ask: false)).err() != None)}\"))\n  }\n}\n"},
	})
	want := "string: Some(it ran out of time)\nbytes: Some(it ran out of time)\nthing: Some(it ran out of time)\nraw: Some(it ran out of time)\ntrue\nmain.slop:34: panic: k_str returned NULL, but its `extern` declaration doesn't say it can be empty\n"
	for mode in ([]string{"", "--release", "--sanitize"}) {
		args := make([dynamic]string)
		append(&args, "run")
		if mode != "" do append(&args, mode)
		append(&args, "main.slop")
		code, output := sloppy_in_env(dir, env, ..args[:])
		testing.expectf(t, code == 0 && output == want, "%s: exit %d:\n%s", mode == "" ? "debug" : mode, code, output)
	}
	_ = os.remove_all(cache)
}

// What answers `sl_cancelled` is only in a program whose C asks, through any header it reads, and std's C is read as any other: a `blocking fn` whose C
// never asks, and `crypto.hashFile`, have nothing of it. C that asks only through `#include <...>` gets it too, though that's only known once it's
// compiled. A program without tasks whose C asks is told false.
@(test)
sl_cancelled_is_only_in_a_program_whose_c_asks :: proc(t: ^testing.T) {
	env, cache := fresh_cache("asks_cancelled")
	cwd, _ := os.get_working_directory(context.allocator)
	dir := fmt.aprintf("%s/%s/program", cwd, cache)
	blocking :: proc(header: string) -> string {
		return strings.concatenate({"link \"k.c\"\n\nextern \"", header, "\" {\n  blocking fn k_wait(): bool\n}\n\nfn main() {\n  scope s {\n    s.spawn(() => print(\"${k_wait()}\"))\n  }\n}\n"})
	}
	cases := [][4]string {
		{"a blocking fn whose C never asks", blocking("k.h"), "#include \"k.h\"\nbool k_wait(void) { return false; }\n", "no"},
		{"a blocking fn whose C only says the name in a comment", blocking("k.h"), "#include \"k.h\"\n// It could ask sl_cancelled().\nbool k_wait(void) { return false; }\n", "no"},
		{"crypto.hashFile", "import std/crypto\n\nfn main() {\n  scope s {\n    s.spawn(() => print(\"${crypto.hashFile(crypto.Hash.Sha256, \"main.slop\").isOk()}\"))\n  }\n}\n", "", "no"},
		{"C that asks", blocking("k.h"), "#include \"k.h\"\n#include \"sloppy.h\"\nbool k_wait(void) { return sl_cancelled(); }\n", "yes"},
		{"C that asks through <...>", blocking("k.h"), "#include \"k.h\"\n#include <asks.h>\nbool k_wait(void) { return ASKS(); }\n", "yes"},
		{"C that asks without tasks", "link \"k.c\"\n\nextern \"k.h\" {\n  fn k_wait(): bool\n}\n\nfn main() {\n  print(\"${k_wait()}\")\n}\n", "#include \"k.h\"\n#include \"sloppy.h\"\nbool k_wait(void) { return sl_cancelled(); }\n", "yes"},
	}
	for one in cases {
		write_program(t, dir, {
			{"main.slop", one[1]},
			{"k.h", "#include <stdbool.h>\nbool k_wait(void);\n"},
			{"k.c", one[2] != "" ? one[2] : "\n"},
			{"asks.h", "bool sl_cancelled(void);\n#define ASKS() sl_cancelled()\n"},
		})
		code, output := sloppy_in_env(dir, env, "build", "-o", "out", "main.slop")
		testing.expectf(t, code == 0, "%s: exit %d:\n%s", one[0], code, output)
		data, _ := os.read_entire_file(fmt.tprintf("%s/out", dir), context.allocator)
		has := strings.contains(string(data), "sl_cancelled")
		testing.expectf(t, has == (one[3] == "yes"), "%s: has sl_cancelled: %v", one[0], has)
		state, stdout, _, _ := exec_through_signals(os.Process_Desc{command = {fmt.tprintf("%s/out", dir)}, working_dir = dir})
		testing.expectf(t, state.exit_code == 0 && string(stdout) == (one[0] == "crypto.hashFile" ? "true\n" : "false\n"), "%s: ran: exit %d: %q", one[0], state.exit_code, string(stdout))
	}
	// C that `link` names from outside the program's directory is the program's too.
	shared := fmt.aprintf("%s/%s/shared", cwd, cache)
	_ = os.make_directory_all(shared)
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/k.h", shared), "#include <stdbool.h>\nbool k_wait(void);\n") == nil)
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/k.c", shared), "#include \"k.h\"\n#include \"sloppy.h\"\nbool k_wait(void) { return sl_cancelled(); }\n") == nil)
	beside, _ := strings.replace_all(blocking("k.h"), "\"k.", "\"../shared/k.")
	write_program(t, dir, {{"main.slop", beside}})
	code, output := sloppy_in_env(dir, env, "run", "main.slop")
	testing.expectf(t, code == 0 && output == "false\n", "C from outside the program's directory that asks: exit %d:\n%s", code, output)
	_ = os.remove_all(cache)
}

// C that asks `sl_cancelled` by a way the compiler can't read before it compiles, through `#include <...>` or a macro from an `extern` header, or by a
// name it pastes together, is told in every kind of build, the first and the second time. Only C that's linked as it was built, an archive, gets the
// error that says nothing answers it.
@(test)
c_that_asks_where_the_compiler_cant_see_is_told :: proc(t: ^testing.T) {
	env, cache := fresh_cache("asks_unseen")
	cwd, _ := os.get_working_directory(context.allocator)
	dir := fmt.aprintf("%s/%s/program", cwd, cache)
	body :: "#include <stdint.h>\n#include <stdbool.h>\n#include <time.h>\n#define CAT(a, b) a##b\nbool CAT(sl_, cancelled)(void);\nstatic inline int64_t work(int64_t ms) { for (int64_t i = 0; i < ms; i++) { if (CAT(sl_, cancelled)()) return -1; struct timespec t = {0, 1000000}; nanosleep(&t, NULL); } return ms; }\n"
	asks, _ := strings.replace_all(body, "CAT(sl_, cancelled)", "sl_cancelled")
	linked, _ := strings.replace(body, "static inline ", "", 1)
	decl :: "#include <stdint.h>\nint64_t work(int64_t ms);\n"
	program :: proc(link: string) -> string {
		return strings.concatenate({"import std/time { Duration }\nimport std/tasks { Cancel }\n", link, "\nextern \"api.h\" {\n  blocking fn work(ms: int): int\n}\n\nfn main() {\n  scope s {\n    s.spawn(() => { for _ in 0..50 { sleep(Duration.millis(2)) } })\n    s.spawn(() => {\n      let r = Cancel.after(Duration.millis(20)).run(() => Ok(work(3000)))\n      print(\"${r.isErr()}\")\n    })\n  }\n}\n"})
	}
	routes := [][3]string {
		{"<...>", "#include <ask.h>\n", asks},
		{"a macro", "#define ASK_H \"inc/ask.h\"\n#include ASK_H\n", asks},
		{"a pasted name", decl, linked},
	}
	modes := [][2]string{{"", "SLOPPY_SPLIT_BYTES="}, {"--release", "SLOPPY_SPLIT_BYTES="}, {"--sanitize", "SLOPPY_SPLIT_BYTES="}, {"", "SLOPPY_SPLIT_BYTES=100"}}
	for route in routes {
		for mode in modes {
			files := [][2]string{{"main.slop", program(route[0] == "a pasted name" ? "link \"impl.c\"" : "")}, {"api.h", route[1]}, {"ask.h", route[2]}, {"inc/ask.h", route[2]}, {"impl.c", route[2]}}
			write_program(t, dir, files)
			for time in ([]string{"first", "second"}) {
				args := make([dynamic]string)
				append(&args, "build")
				if mode[0] != "" do append(&args, mode[0])
				append(&args, "-o", "out", "main.slop")
				code, output := sloppy_in_env(dir, slice.concatenate([][]string{env, {mode[1]}}), ..args[:])
				testing.expectf(t, code == 0, "%s, %v, the %s build: exit %d:\n%s", route[0], mode, time, code, output)
				if code != 0 do continue
				state, stdout, _, _ := exec_through_signals(os.Process_Desc{command = {fmt.tprintf("%s/out", dir)}, working_dir = dir})
				testing.expectf(t, state.exit_code == 0 && string(stdout) == "true\n", "%s, %v, the %s build: told: exit %d: %q", route[0], mode, time, state.exit_code, string(stdout))
			}
		}
	}
	// An archive isn't read, and nothing else has the name.
	write_program(t, dir, {{"main.slop", program("link \"built/libask.a\"")}, {"api.h", decl}, {"built/impl.c", linked}})
	for command in ([][]string{{"clang", "-c", "built/impl.c", "-o", "built/impl.o"}, {"ar", "rcs", "built/libask.a", "built/impl.o"}}) {
		state, _, stderr, _ := exec_through_signals(os.Process_Desc{command = command, working_dir = dir})
		testing.expectf(t, state.exit_code == 0, "%v: %s", command, string(stderr))
	}
	for mode in modes[:2] {
		args := make([dynamic]string)
		append(&args, "build")
		if mode[0] != "" do append(&args, mode[0])
		append(&args, "-o", "out", "main.slop")
		code, output := sloppy_in_env(dir, slice.concatenate([][]string{env, {mode[1]}}), ..args[:])
		testing.expectf(t, code == 1 && strings.has_prefix(output, "sloppy: C calls `sl_cancelled`, and nothing of the C this build reads has its name"), "an archive, %v: exit %d:\n%s", mode, code, output)
	}
	_ = os.remove_all(cache)
}

// The compiler's word on a C error is only said where it's true: a function an `extern` block declares that a linked file calls without its header is that
// file's error, not the block's; a header's `static` function isn't what two linked files both define; and a header that does define what's twice
// is still said, by lld in a debug build and by GNU ld in a release one.
@(test)
what_c_errors_are_explained_is_true :: proc(t: ^testing.T) {
	on_the_c_path(C_PATH_ITSELF)
	env, cache := fresh_cache("true_explanations")
	dir := fmt.aprintf("%s/program", cache)
	cases := [][5]string {
		{"a linked file without the header", "link \"lib.c\"\nlink \"other.c\"\n\nextern \"lib.h\" {\n  fn helper(): int\n}\n\nfn main() {\n  print(\"${helper()}\")\n}\n",
			"#include <stdint.h>\nint64_t helper(void);\n", "#include \"lib.h\"\nint64_t helper(void) { return 1; }\n", "#include <stdint.h>\nint64_t other(void) { return helper() + 1; }\n"},
		{"a static function and two linked ones", "link \"lib.c\"\nlink \"other.c\"\n\nextern \"lib.h\" {\n  fn helper(): int\n}\n\nfn main() {\n  print(\"${helper()}\")\n}\n",
			"#include <stdint.h>\nstatic inline int64_t twice(int64_t n) { return n * 2; }\nint64_t helper(void);\n", "#include <stdint.h>\nint64_t twice(int64_t n) { return n * 2; }\nint64_t helper(void) { return twice(1); }\n", "#include <stdint.h>\nint64_t twice(int64_t n) { return n * 3; }\n"},
		{"a header that defines", "link \"lib.c\"\n\nextern \"lib.h\" {\n  fn helper(): int\n}\n\nfn main() {\n  print(\"${helper()}\")\n}\n",
			"#include <stdint.h>\nint64_t helper(void) { return 4; }\n", "#include \"lib.h\"\nint64_t used(void) { return helper(); }\n", ""},
	}
	for one in cases {
		write_program(t, dir, {{"main.slop", one[1]}, {"lib.h", one[2]}, {"lib.c", one[3]}, {"other.c", one[4]}})
		for mode in ([]string{"debug", "--release"}) {
			args := make([dynamic]string)
			append(&args, "build", "-o", "out")
			if mode != "debug" do append(&args, mode)
			append(&args, "main.slop")
			code, output := sloppy_in_env(dir, env, ..args[:])
			said := strings.contains(output, "is in an `extern` block") || strings.contains(output, "is defined in lib.h")
			testing.expectf(t, code == 1 && said == (one[0] == "a header that defines"), "%s, %s: exit %d:\n%s", one[0], mode, code, output)
		}
	}
	_ = os.remove_all(cache)
}

// An object or an archive that `link` names is given to the linker as it is, from beside the file that names it.
@(test)
link_takes_an_object_and_an_archive :: proc(t: ^testing.T) {
	env, cache := fresh_cache("link_objects")
	cwd, _ := os.get_working_directory(context.allocator)
	dir := fmt.aprintf("%s/%s/program", cwd, cache)
	write_program(t, dir, {
		{"main.slop", "link \"built/f.o\"\nlink \"built/libg.a\"\n\nextern \"fg.h\" {\n  fn f(): int\n  fn g(): int\n}\n\nfn main() {\n  print(\"${f()} ${g()}\")\n}\n"},
		{"fg.h", "#include <stdint.h>\nint64_t f(void);\nint64_t g(void);\n"},
		{"built/f.c", "#include <stdint.h>\nint64_t f(void) { return 3; }\n"},
		{"built/g.c", "#include <stdint.h>\nint64_t g(void) { return 4; }\n"},
	})
	for command in ([][]string{{"clang", "-c", "built/f.c", "-o", "built/f.o"}, {"clang", "-c", "built/g.c", "-o", "built/g.o"}, {"ar", "rcs", "built/libg.a", "built/g.o"}}) {
		state, _, stderr, _ := exec_through_signals(os.Process_Desc{command = command, working_dir = dir})
		testing.expectf(t, state.exit_code == 0, "%v: %s", command, string(stderr))
	}
	for mode in ([]string{"debug", "--release"}) {
		args := make([dynamic]string)
		append(&args, "run")
		if mode != "debug" do append(&args, mode)
		append(&args, "main.slop")
		code, output := sloppy_in_env(dir, env, ..args[:])
		testing.expectf(t, code == 0 && output == "3 4\n", "%s: exit %d:\n%s", mode, code, output)
	}
	_ = os.remove_all(cache)
}

// The second build of a program in a fresh cache compiles nothing: what the first wrote to the cache, as a library's header, isn't a change to the C.
@(test)
a_second_build_in_a_fresh_cache_compiles_nothing :: proc(t: ^testing.T) {
	on_the_c_path(C_PATH_ITSELF)
	env, cache := fresh_cache("second_build")
	dir := fmt.aprintf("%s/program", cache)
	write_program(t, dir, {
		{"main.slop", "link \"k.c\"\nimport std/crypto\n\nextern \"k.h\" {\n  fn k(): int\n}\n\nfn main() {\n  scope s {\n    s.spawn(() => print(\"${k()} ${crypto.hashFile(crypto.Hash.Sha256, \"main.slop\").isOk()}\"))\n  }\n}\n"},
		{"k.h", "#include <stdint.h>\nint64_t k(void);\n"},
		{"k.c", "#include \"k.h\"\nint64_t k(void) { return 3; }\n"},
	})
	split := slice.concatenate([][]string{env, {"SLOPPY_SPLIT_BYTES=100"}})
	code, output := sloppy_in_env(dir, split, "build", "--time", "-o", "out", "main.slop")
	testing.expectf(t, code == 0, "the first: exit %d:\n%s", code, output)
	code, output = sloppy_in_env(dir, split, "build", "--time", "-o", "out", "main.slop")
	testing.expectf(t, code == 0 && strings.count(output, "  0 of ") == 2, "the second compiles nothing:\n%s", output)
	_ = os.remove_all(cache)
}

// What a program's builds kept of its linked C and no build has used for a day goes: an object for older text, for other defines, or of a file no longer
// linked. What a debug build uses and what a release build uses are both kept while either kind is built now and then, as they share the directory.
@(test)
linked_objects_no_build_uses_go :: proc(t: ^testing.T) {
	on_the_c_path(C_PATH_ITSELF)
	env, cache := fresh_cache("linked_cleanup")
	dir := fmt.aprintf("%s/program", cache)
	program :: proc(define: string, other: bool) -> string {
		return strings.concatenate({"link \"k.c\" defines [\"", define, "\"]\n", other ? "link \"other.c\"\n" : "", "\nextern \"k.h\" {\n  fn k(): int\n}\n\nfn main() {\n  print(\"${k()}\")\n}\n"})
	}
	write_program(t, dir, {{"main.slop", program("V=1", true)}, {"k.h", "#include <stdint.h>\nint64_t k(void);\n"}, {"k.c", "#include \"k.h\"\nint64_t k(void) { return V; }\n"}, {"other.c", "int other_one(void) { return 1; }\n"}})
	linked :: proc(cache: string) -> (objects: int, names: [dynamic]string) {
		for file in cache_entries(cache) {
			if !strings.has_prefix(file.name, "linked-") do continue
			append(&names, file.name)
			if strings.has_suffix(file.name, ".o") do objects += 1
		}
		return
	}
	run :: proc(t: ^testing.T, dir: string, env: []string, want: string, release := false) {
		args := make([dynamic]string)
		append(&args, "run")
		if release do append(&args, "--release")
		append(&args, "main.slop")
		code, output := sloppy_in_env(dir, env, ..args[:])
		testing.expectf(t, code == 0 && output == want, "exit %d:\n%s", code, output)
	}
	older :: proc(cache: string, by: time.Duration) {
		for file in cache_entries(cache) do if strings.has_prefix(file.name, "linked-") do _ = os.change_times(file.fullpath, time.time_add(time.now(), -by), time.time_add(file.modification_time, -by))
	}
	run(t, dir, env, "1\n")
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/main.slop", dir), program("V=2", false)) == nil)
	run(t, dir, env, "2\n")
	run(t, dir, env, "2\n", release = true)
	objects, names := linked(cache)
	testing.expectf(t, objects == 4, "what's new stays: %v", names)
	// An hour on, a debug build doesn't take what the release build uses.
	older(cache, time.Hour)
	run(t, dir, env, "2\n")
	objects, names = linked(cache)
	testing.expectf(t, objects == 4, "an hour on, all stay: %v", names)
	// A release build a day after the debug build took what it used too.
	older(cache, 25 * time.Hour)
	run(t, dir, env, "2\n", release = true)
	run(t, dir, env, "2\n")
	objects, names = linked(cache)
	testing.expectf(t, objects == 2, "a day on, only the objects the builds used are left: %v", names)
	_ = os.remove_all(cache)
}

// A small program cut into more files than it has things to put in them, so some are empty and so the same, builds and runs, and as ThinLTO in
// a release build, which refuses to be given one file twice.
@(test)
a_program_cut_into_empty_files_builds :: proc(t: ^testing.T) {
	env, cache := fresh_cache("empty_parts")
	split := make([dynamic]string)
	append(&split, ..env)
	append(&split, "SLOPPY_SPLIT_BYTES=100")
	path := fmt.aprintf("%s/few.slop", cache)
	out := fmt.aprintf("%s/out", cache)
	_ = os.write_entire_file(path, "fn main() {\n  print(\"${[1, 2].map(n => n + 1)}\")\n}\n")
	for mode in ([]string{"a debug build", "--release"}) {
		command := make([dynamic]string)
		append(&command, "build/sloppy", "build", "-o", out)
		if mode == "--release" do append(&command, mode)
		append(&command, path)
		state, _, stderr, _ := exec_through_signals(os.Process_Desc{command = command[:], env = split[:]})
		testing.expectf(t, state.exit_code == 0, "%s: didn't build:\n%s", mode, string(stderr))
		_, stdout, _, _ := exec_through_signals(os.Process_Desc{command = {out}})
		testing.expectf(t, string(stdout) == "[2, 3]\n", "%s: %q", mode, string(stdout))
	}
	_ = os.remove_all(cache)
}

// Whether a big release build is cut into files here, which takes clang and lld, as `links_thin` says. Where it isn't, a test of those files says so in the log
// and checks nothing, except on GitHub's runners, where the setup action installs both, so not finding them is a failure.
release_builds_split :: proc(t: ^testing.T) -> bool {
	cc := os.get_env("SLOPPY_CC", context.temp_allocator)
	if cc == "" do cc = "clang"
	words := strings.fields(cc, context.temp_allocator)
	if filepath.base(words[0]) == "clang" && finds_lld(words) do return true
	why := fmt.tprintf("a release build is only cut into files by clang with lld, and here the C compiler is `%s`, %s lld", cc, filepath.base(words[0]) == "clang" ? "which finds no" : "with or without")
	if os.get_env("GITHUB_ACTIONS", context.temp_allocator) == "true" do testing.expectf(t, false, "%s", why)
	else do log.warnf("skipped: %s", why)
	return false
}

// A release build cut into files for ThinLTO puts each function in the same file whatever it, its types, their fields, a variant, a union's
// members or an interface's methods are called, so a rename doesn't change what's inlined, and the machine code is the same size. Not the same
// bytes: ThinLTO orders some of what it makes by the files' names, which a hash of their C, names and all, gives them, so where some data goes
// can move. A line added to the source doesn't move anything either, with `-g`, whose C says each statement's line. And many functions of
// one shape, one generic function's instances for records of the same field types, aren't all in one file.
@(test)
a_rename_leaves_a_split_release_build_as_it_was :: proc(t: ^testing.T) {
	on_the_c_path(C_PATH_ITSELF)
	if !release_builds_split(t) do return
	program := `type Point = { x: int, y: int }
type Shape =
  | Dot
  | Circle { radius: int }
  | Square { side: int }
type Cat = { lives: int }
type Dog = { barks: int }
type Bird = { wings: int }
alias Pet = Cat | Dog | Bird
interface Sized {
  fn alpha(self): int
  fn beta(self): int
}
type Box: Sized = { w: int }
fn Box.alpha(self): int { return self.w }
fn Box.beta(self): int { return self.w * 2 }

fn shift<T>(items: List<T>, by: fn(T): T): List<T> {
  return items.map(by)
}

fn area(p: Point): int {
  return p.x * p.y
}

fn grow(p: Point): Point {
  return Point { x: p.x + 1, y: p.y * 2 }
}

fn total(points: List<Point>): int {
  var sum = 0
  for p in points { sum += area(p) }
  return sum
}

fn sizeOf(s: Shape): int {
  return match s {
    .Circle { radius } => radius * 3
    .Square { side } => side * side
    .Dot => 0
  }
}

fn legs(p: Pet): int {
  return match p {
    c: Cat => c.lives
    d: Dog => d.barks * 4
    b: Bird => b.wings
  }
}

fn measure(s: Sized): int {
  return s.alpha() + s.beta()
}

fn main() {
  let points = shift([Point { x: 1, y: 2 }, Point { x: 3, y: 4 }], grow)
  let shapes = [Shape.Dot, Shape.Circle { radius: 2 }, Shape.Square { side: 3 }]
  let pets: List<Pet> = [Cat { lives: 9 }, Dog { barks: 2 }, Bird { wings: 2 }]
  print("${total(points)} ${shift([1, 2, 3], n => n * 7).map(n => "${n}").join(",")} ${shapes.map(sizeOf).join(",")} ${pets.map(legs).join(",")} ${measure(Box { w: 5 })}")
  print(debug(points[0]))
}
`
	said := "40 7,14,21 0,6,9 9,8,2 15\nPoint { x: 2, y: 4 }\n"
	// What's renamed, with what the program then prints.
	Rename :: struct {
		what: string,
		from: []string,
		to:   []string,
	}
	// The type's new name is as long as the old one, as it's text the program writes, and how a constant is copied changes with its length: with clang 22,
	// "SomewhereOnAPlane { x: " is loaded from where the constants are, and "Point { x: " is written out in the instructions, which made the code
	// 16 bytes longer with four cores, though every file was the same but for names.
	renames := []Rename {
		{"functions and a type, whose name `debug` prints", {"Point", "area", "grow"}, {"Plane", "surfaceOf", "g"}},
		{"a variant", {"Circle"}, {"Ring"}},
		{"fields", {"radius", "lives", "w:", "self.w"}, {"span", "souls", "width:", "self.width"}},
		{"a union's member, which puts it last", {"Cat"}, {"Zcat"}},
		{"an interface's method, which puts it last", {"alpha"}, {"zeta"}},
	}
	renamed :: proc(text: string, from, to: []string) -> string {
		out := text
		for each, i in from do out, _ = strings.replace_all(out, each, to[i])
		return out
	}
	// The size of a 64-bit ELF file's `.text`, from its section headers.
	text_size :: proc(elf: []byte) -> int {
		if len(elf) < 64 || string(elf[:4]) != "\x7fELF" do return -1
		read :: proc(b: []byte, at, size: int) -> int {
			n := 0
			for i := size - 1; i >= 0; i -= 1 do n = n << 8 | int(b[at + i])
			return n
		}
		headers, size, count := read(elf, 0x28, 8), read(elf, 0x3A, 2), read(elf, 0x3C, 2)
		names := read(elf, headers + read(elf, 0x3E, 2) * size + 0x18, 8)
		for i in 0 ..< count {
			at := headers + i * size
			name := names + read(elf, at, 4)
			if name + 6 <= len(elf) && string(elf[name:name + 6]) == ".text\x00" do return read(elf, at + 0x20, 8)
		}
		return -1
	}
	// The functions that are defined, in the C of the forty records below, as `..._f_make12(void) {`, `..._f_show(sl_T... * sl_a0) {` and
	// `..._f_debug(sl_T... * sl_a0) {`: the forty `makeN`s, `show`'s instances and `debug`'s, forty of each, each forty of one shape.
	ALIKE :: [3]string{"_f_make", "_f_show(", "_f_debug("}
	// A build, in a cache of its own, of `text`: its `.text`'s size, what it printed, and how many lines each file it was cut into has, smallest
	// first, which no name changes. And of each of `ALIKE`, how many are defined in all, and in the file that has the most.
	Built :: struct {
		text:       int,
		said:       string,
		files:      []int,
		alike:      [len(ALIKE)]int,
		most_alike: [len(ALIKE)]int,
	}
	build :: proc(t: ^testing.T, name, text: string, flags: ..string) -> Built {
		env, cache := fresh_cache(name)
		split := make([dynamic]string)
		append(&split, ..env)
		append(&split, "SLOPPY_SPLIT_BYTES=2000")
		path, out := fmt.aprintf("%s/main.slop", cache), fmt.aprintf("%s/out", cache)
		_ = os.write_entire_file(path, text)
		command := make([dynamic]string)
		append(&command, "build/sloppy", "build", "--release")
		append(&command, ..flags)
		append(&command, "-o", out, path)
		state, _, stderr, _ := exec_through_signals(os.Process_Desc{command = command[:], env = split[:]})
		testing.expectf(t, state.exit_code == 0, "%s didn't build:\n%s", name, string(stderr))
		_, stdout, _, _ := exec_through_signals(os.Process_Desc{command = {out}})
		binary, _ := os.read_entire_file(out, context.allocator)
		built := Built{text = text_size(binary), said = string(stdout)}
		files := make([dynamic]int)
		seen := make(map[string]bool) // what's in the files, each once, as the same file can be there under two names
		for file in cache_entries(cache) do if strings.contains(file.name, "-thin-") && strings.has_suffix(file.name, ".c") {
			c, _ := os.read_entire_file(file.fullpath, context.allocator)
			if seen[string(c)] do continue
			seen[string(c)] = true
			append(&files, strings.count(string(c), "\n"))
			here: [len(ALIKE)]int
			rest := string(c)
			for line in strings.split_lines_iterator(&rest) {
				if line == "" || line[0] == ' ' || !strings.has_suffix(line, ") {") do continue
				for kind, k in ALIKE do if strings.contains(line, kind) do here[k] += 1
			}
			for k in 0 ..< len(ALIKE) {
				built.alike[k] += here[k]
				built.most_alike[k] = max(built.most_alike[k], here[k])
			}
		}
		slice.sort(files[:])
		built.files = files[:]
		_ = os.remove_all(cache)
		return built
	}

	// Files are capped at two per core, and the positions have one of their own, so with one core there's one file of functions, and nothing to move.
	if os.get_processor_core_count() < 2 {
		why := "with one core, a release build has one file of functions, so a rename can't move anything from one to another"
		if os.get_env("GITHUB_ACTIONS", context.temp_allocator) == "true" do testing.expectf(t, false, "%s", why)
		else do log.warnf("not checked: %s", why)
		return
	}
	before := build(t, "release_rename_0", program)
	testing.expectf(t, before.said == said, "%q", before.said)
	testing.expectf(t, len(before.files) > 3, "it wasn't cut into files: %v", before.files)
	testing.expect(t, before.text > 0)
	for each, i in renames {
		after := build(t, fmt.aprintf("release_rename_%d", i + 1), renamed(program, each.from, each.to))
		testing.expectf(t, after.said == renamed(said, each.from, each.to), "renamed %s, it printed %q", each.what, after.said)
		testing.expectf(t, slice.equal(after.files, before.files), "renamed %s, its files have %v lines, and %v before", each.what, after.files, before.files)
		testing.expectf(t, after.text == before.text, "renamed %s, its code is %d bytes, and %d before", each.what, after.text, before.text)
	}

	lines := build(t, "release_rename_g", program, "-g")
	shifted := build(t, "release_rename_h", strings.concatenate({"// A line more.\n", program}), "-g")
	testing.expectf(t, slice.equal(shifted.files, lines.files), "with a line more, its files have %v lines, and %v before", shifted.files, lines.files)
	testing.expectf(t, shifted.text == lines.text, "with a line more, its code is %d bytes, and %d before", shifted.text, lines.text)

	// Forty records of the same field types, each through the same generic function. The function's instances are the same but for names.
	same := strings.builder_make()
	for i in 0 ..< 40 do fmt.sbprintf(&same, "type R%d = {{ a%d: int, b%d: string, c%d: List<int>, d%d: bool, e%d: string? }}\n", i, i, i, i, i, i)
	strings.write_string(&same, "fn show<T>(x: T): string { return debug(x) }\n")
	for i in 0 ..< 40 do fmt.sbprintf(&same, "fn make%d(): int {{ return show(R%d {{ a%d: %d, b%d: \"x\", c%d: [%d], d%d: true, e%d: None }}).length }}\n", i, i, i, i, i, i, i, i, i)
	strings.write_string(&same, "fn main() {\n  print(\"${0")
	for i in 0 ..< 40 do fmt.sbprintf(&same, " + make%d()", i)
	strings.write_string(&same, "}\")\n}\n")
	shapes := build(t, "release_rename_s", strings.to_string(same))
	testing.expectf(t, shapes.said == "2240\n", "%q", shapes.said)
	for kind, k in ALIKE do testing.expectf(t, shapes.alike[k] == 40, "the forty records' C defines %d `%s` functions, not 40", shapes.alike[k], kind)
	// How many files there are is capped at two per core (`c_file_count`), so it's the machine's, and so is the share of the lines the biggest
	// has: of eight, with GitHub's four cores, the one with `main` and the runtime's helpers had a fifth of them with nothing wrong. All of
	// one shape in one file is what went wrong, and that's the same on any machine: those forty were then thirty-nine or forty in one file of
	// four or more, and are otherwise no more than eighteen, which they are with two cores. With one, there are two files, and only one has
	// functions.
	if len(shapes.files) < 4 {
		why := fmt.tprintf("with %d cores, the forty records' release build is cut into %d files, too few to see that functions of one shape are spread among them", os.get_processor_core_count(), len(shapes.files))
		if os.get_env("GITHUB_ACTIONS", context.temp_allocator) == "true" do testing.expectf(t, false, "%s", why)
		else do log.warnf("not checked: %s", why)
		return
	}
	for kind, k in ALIKE do testing.expectf(t, shapes.most_alike[k] * 2 <= shapes.alike[k], "one file has %d of the %d `%s` functions, which are of one shape, of files of %v lines", shapes.most_alike[k], shapes.alike[k], kind, shapes.files)
}

// A type's methods, as a value of an interface holds them, are made in the order the interface declares them, and not in the order of their names,
// which is the order of the table. A split release build counts what's of one shape in the order it was made (see `release_files`), so in the order of
// the names, a method renamed to come last moved its type's methods from file to file: `a_rename_leaves_a_split_release_build_as_it_was` saw it with
// two cores, as one file of 394 lines that had 395.
@(test)
an_interfaces_methods_are_made_in_the_order_it_declares_them :: proc(t: ^testing.T) {
	dir := "build/methods_in_order"
	// The line that defines `name`'s instance, for `Box`.
	defined :: proc(c, name: string) -> int {
		rest := c
		at := 0
		for line in strings.split_lines_iterator(&rest) {
			if strings.contains(line, fmt.tprintf("_f_%s_lent(", name)) && strings.has_suffix(line, ") {") do return at
			at += 1
		}
		return -1
	}
	// Whether the method declared first is made before `beta`, for each name it has. That's whichever order they're made in, but the same for both.
	before: [2]bool
	for first, i in ([]string{"alpha", "zeta"}) {
		program := fmt.tprintf("interface Sized {{\n  fn %s(self): int\n  fn beta(self): int\n}}\ntype Box: Sized = {{ w: int }}\nfn Box.%s(self): int {{ return self.w }}\nfn Box.beta(self): int {{ return self.w * 2 }}\nfn measure(s: Sized): int {{ return s.%s() + s.beta() }}\nfn main() {{\n  print(\"${{measure(Box {{ w: 5 }})}}\")\n}}\n", first, first, first)
		write_program(t, dir, {{"a.slop", program}})
		code, c := sloppy_in(".", "emit-c", dir)
		if !testing.expectf(t, code == 0, "didn't compile:\n%s", c) do continue
		declared, second := defined(c, first), defined(c, "beta")
		testing.expectf(t, declared >= 0 && second >= 0, "`%s` is made at line %d, and `beta` at line %d", first, declared, second)
		before[i] = declared < second
	}
	testing.expectf(t, before[0] == before[1], "declared first, `alpha` is made %s `beta`, and `zeta` %s it", before[0] ? "before" : "after", before[1] ? "before" : "after")
	_ = os.remove_all(dir)
}

// `env.all()` declares the C library's `environ` where it reads it. A release build cut into files says what they declare is hidden, which
// isn't so of `environ`, and it didn't link.
@(test)
a_split_release_build_reads_every_variable :: proc(t: ^testing.T) {
	on_the_c_path(C_PATH_ITSELF)
	if !release_builds_split(t) do return
	env, cache := fresh_cache("release_environ")
	split := make([dynamic]string)
	append(&split, ..env)
	append(&split, "SLOPPY_SPLIT_BYTES=2000", "SLOPPY_SEEN=yes")
	path, out := fmt.aprintf("%s/main.slop", cache), fmt.aprintf("%s/out", cache)
	_ = os.write_entire_file(path, `import std/env

fn main() {
  print("${env.all().get("SLOPPY_SEEN") == Some("yes")}")
}
`)
	state, _, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "build", "--release", "-o", out, path}, env = split[:]})
	testing.expectf(t, state.exit_code == 0, "didn't build:\n%s", string(stderr))
	parts := 0
	for file in cache_entries(cache) do if strings.contains(file.name, "-thin-") && strings.has_suffix(file.name, ".c") do parts += 1
	testing.expectf(t, parts > 2, "it wasn't cut into files: %d", parts)
	_, stdout, _, _ := exec_through_signals(os.Process_Desc{command = {out}, env = split[:]})
	testing.expectf(t, string(stdout) == "true\n", "%q", string(stdout))
	_ = os.remove_all(cache)
}

// Ubuntu's `lld-18` puts `ld.lld` beside `clang-18`, in /usr/lib/llvm-18/bin, and only `ld.lld-18` on the `PATH`, and clang finds it there. A release build there is
// still cut into files and linked as ThinLTO, and a debug build by lld. A `PATH` with nothing on it but clang stands for that here.
@(test)
lld_that_only_clang_finds_still_links :: proc(t: ^testing.T) {
	on_the_c_path(C_PATH_ITSELF)
	if !release_builds_split(t) do return
	cc := os.get_env("SLOPPY_CC", context.temp_allocator)
	if cc == "" do cc = "clang"
	_, beside, _, _ := exec_through_signals(os.Process_Desc{command = slice.concatenate([][]string{strings.fields(cc), {"-print-prog-name=ld.lld"}})})
	if !filepath.is_abs(strings.trim_space(string(beside))) {
		log.warnf("skipped: `%s` doesn't find lld where it looks for its own tools, only on the PATH", cc)
		return
	}
	env, cache := fresh_cache("lld_off_the_path")
	only_clang := fmt.aprintf("%s/bin", cache)
	_ = os.make_directory_all(only_clang)
	clang := ""
	for dir in strings.split(os.get_env("PATH", context.temp_allocator), ":", context.temp_allocator) do if clang == "" && dir != "" && path_exists(fmt.tprintf("%s/%s", dir, strings.fields(cc)[0])) do clang = fmt.aprintf("%s/%s", dir, strings.fields(cc)[0])
	testing.expectf(t, os.symlink(clang, fmt.tprintf("%s/%s", only_clang, filepath.base(clang))) == nil, "can't put %s in %s", clang, only_clang)
	cwd, _ := os.get_working_directory(context.allocator)
	off := make([dynamic]string)
	for entry in env do if !strings.has_prefix(entry, "PATH=") do append(&off, entry)
	append(&off, fmt.aprintf("PATH=%s/%s", cwd, only_clang), "SLOPPY_SPLIT_BYTES=2000")
	path, out := fmt.aprintf("%s/main.slop", cache), fmt.aprintf("%s/out", cache)
	_ = os.write_entire_file(path, "fn main() {\n  print(\"${[1, 2, 3].map(n => n * 2)}\")\n}\n")
	for flags in ([][]string{{"--release"}, {}}) {
		command := slice.concatenate([][]string{{"build/sloppy", "build"}, flags, {"-o", out, path}})
		state, _, stderr, _ := exec_through_signals(os.Process_Desc{command = command, env = off[:]})
		testing.expectf(t, state.exit_code == 0, "%v didn't build:\n%s", flags, string(stderr))
		_, stdout, _, _ := exec_through_signals(os.Process_Desc{command = {out}})
		testing.expectf(t, string(stdout) == "[2, 4, 6]\n", "%v: %q", flags, string(stdout))
		binary, _ := os.read_entire_file(out, context.allocator)
		// lld says so in what it links, in `.comment`, and GNU ld doesn't: "Linker: LLD 22.1.8", or with the vendor first where it's set, as
		// Ubuntu's lld-18 has "Linker: Ubuntu LLD 18.1.3".
		linker := ""
		if at := strings.index(string(binary), "Linker: "); at >= 0 {
			linker = string(binary[at:])
			if end := strings.index_byte(linker, 0); end >= 0 do linker = linker[:end]
		}
		testing.expectf(t, strings.contains(linker, "LLD "), "%v wasn't linked by lld: its .comment says %q", flags, linker)
	}
	thin := 0
	for file in cache_entries(cache) do if strings.contains(file.name, "-thin-") && strings.has_suffix(file.name, ".c") do thin += 1
	testing.expectf(t, thin > 2, "the release build wasn't cut into files: %d", thin)
	_ = os.remove_all(cache)
}

// A health route with no checks has none of the code that runs them, documented or not. The code that runs checks is some 45 KB, and the rest of the
// route is under 20. `checks` is `[]` in every call there is, passed on to `healthHandler`, so that function is told so as its first line, which the C
// compiler sees without inlining anything (`emit_unasked`): before, clang 20 and later found it by inlining the handler into `main`, and gcc and clang 18
// didn't, so it's built with gcc too where there's one, as one file, and cut into files and linked as ThinLTO. A strict build reads it from a word of
// constant data (backend_lab_unasked.odin), and its parts leave out at the link what only the folded branch reached; SLOPPY_ONE_FILE and SLOPPY_CC are
// the C path's, so it's the same build three times there.
@(test)
a_health_route_with_no_checks_has_none_of_what_runs_them :: proc(t: ^testing.T) {
	program :: proc(health: string) -> string {
		return strings.concatenate({"import std/http\nimport std/openapi\n\nfn main(): Result<void> {\n  let api = http.api(collect: openapi.collector()).get(\"/x\", _ => Ok(1))", health, "\n  print(openapi.document(api, title: \"T\", version: \"1\"))\n  return api.listen(\"127.0.0.1\", 0)\n}\n"})
	}
	size_of :: proc(t: ^testing.T, env: []string, cache, name, text: string) -> int {
		path, binary := fmt.aprintf("%s/%s.slop", cache, name), fmt.aprintf("%s/%s", cache, name)
		_ = os.write_entire_file(path, text)
		state, _, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "build", "--release", "-o", binary, path}, env = env})
		testing.expectf(t, state.exit_code == 0, "%s didn't build:\n%s", name, string(stderr))
		data, _ := os.read_entire_file(binary, context.allocator)
		return len(data)
	}
	Variant :: struct {
		cc, files: string,
	}
	for v in ([]Variant{{"", "SLOPPY_ONE_FILE=1"}, {"", "SLOPPY_ONE_FILE="}, {"gcc", "SLOPPY_ONE_FILE=1"}}) {
		if v.cc != "" {
			if state, _, _, err := os.process_exec(os.Process_Desc{command = {v.cc, "--version"}}, context.allocator); err != nil || state.exit_code != 0 do continue
		}
		env, cache := fresh_cache(fmt.tprintf("health_cost_%s%s", v.cc, v.files == "SLOPPY_ONE_FILE=1" ? "_one" : "_split"))
		built := make([dynamic]string)
		append(&built, ..env)
		append(&built, v.files)
		if v.cc != "" do append(&built, fmt.tprintf("SLOPPY_CC=%s", v.cc))
		without := size_of(t, built[:], cache, "without", program(""))
		with := size_of(t, built[:], cache, "with", program(".health(\"/health\")"))
		testing.expectf(t, with - without < 32 * 1024, "with %s, %s, a health route with no checks adds %d bytes to a documented server", v.cc == "" ? "the C compiler programs are built with" : v.cc, v.files == "SLOPPY_ONE_FILE=1" ? "as one file" : "cut into files", with - without)
		_ = os.remove_all(cache)
	}
}

// A server with no streams or `Atom` has none of what's behind them in its C, and `Stream` isn't there to be found if nothing's asked for one.
@(test)
programs_without_streams_pay_nothing_for_them :: proc(t: ^testing.T) {
	emit := proc(t: ^testing.T, path: string) -> string {
		state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "emit-c", path}})
		testing.expectf(t, state.exit_code == 0, "%s didn't generate:\n%s", path, string(stderr))
		return string(stdout)
	}
	words := []string{"sl_http_stream", "event-stream", "sl_hold_still", "http:Stream", "Atom"}
	for path in ([]string{TESTS_DIR + "/run/http_typed.slop", TESTS_DIR + "/run/http_plain.slop", TESTS_DIR + "/run/http_groups.slop", TESTS_DIR + "/image/plain.slop", TESTS_DIR + "/openapi/shop.slop"}) {
		text := emit(t, path)
		for word in words do testing.expectf(t, !strings.contains(text, word), "%s has no streams, but its C has %s", path, word)
	}
	// The other way around, so that the search above can find something.
	text := emit(t, TESTS_DIR + "/sse/server.slop")
	for word in words do testing.expectf(t, strings.contains(text, word), "the C of a server with streams should have %s", word)
}

// Every `Marshal` type can say what it is on the wire, and a server that doesn't ask has none of that in its C, whatever it uses of `http` and `json`.
@(test)
programs_that_describe_nothing_pay_nothing_for_it :: proc(t: ^testing.T) {
	emit := proc(t: ^testing.T, path: string) -> string {
		state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "emit-c", path}})
		testing.expectf(t, state.exit_code == 0, "%s didn't generate:\n%s", path, string(stderr))
		return string(stdout)
	}
	// `std/shape`'s types, the prelude's for a rule and a method's literal, what's made for a type to give them, which only `shape` asks for, and the
	// collector a document reads.
	words := []string{"std/shape:", "/* Rule */", "/* Literal */", "_f___literals", "std/openapi:Notes"}
	for path in ([]string{TESTS_DIR + "/run/http_typed.slop", TESTS_DIR + "/run/http_plain.slop", TESTS_DIR + "/run/marshal.slop", TESTS_DIR + "/run/http_groups.slop", TESTS_DIR + "/image/plain.slop"}) {
		text := emit(t, path)
		for word in words do testing.expectf(t, !strings.contains(text, word), "%s doesn't describe anything, but its C has %s", path, word)
	}
	// The other way around, so that the search above can find something.
	text := emit(t, TESTS_DIR + "/openapi/shop.slop")
	for word in words do testing.expectf(t, strings.contains(text, word), "the C of a program that asks should have %s", word)
}

// Every `Marshal` type with keys has a writer and a reader for a `json.Format` beside its plain ones. A program that never uses a format has none of them in
// its C, so its JSON is what it was before formats existed. A typed server can be given one, so it has them, and uses them only if it is.
@(test)
programs_without_formats_pay_nothing_for_them :: proc(t: ^testing.T) {
	emit := proc(t: ^testing.T, path: string) -> string {
		state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "emit-c", path}})
		testing.expectf(t, state.exit_code == 0, "%s didn't generate:\n%s", path, string(stderr))
		return string(stdout)
	}
	words := []string{"Spelled", "sl_json_spell", "sl_json_key", "sl_json_tag"}
	for path in ([]string{TESTS_DIR + "/run/json_direct.slop", TESTS_DIR + "/run/json_read.slop", TESTS_DIR + "/run/marshal.slop", TESTS_DIR + "/run/http_plain.slop", TESTS_DIR + "/image/plain.slop"}) {
		text := emit(t, path)
		for word in words do testing.expectf(t, !strings.contains(text, word), "%s uses no format, but its C has %s", path, word)
	}
	// The other way around, so that the search above can find something.
	text := emit(t, TESTS_DIR + "/run/json_format_data.slop")
	for word in words do testing.expectf(t, strings.contains(text, word), "the C of a program with a format should have %s", word)
}

// The C of the function whose name ends like this, as its number doesn't stay the same.
c_of_function :: proc(text, name: string) -> string {
	for chunk in strings.split(text, "\n\n") {
		header, _, _ := strings.partition(chunk, "\n")
		if strings.has_suffix(header, "{") && strings.contains(header, fmt.tprintf("%s(", name)) do return chunk
	}
	return ""
}

// Declaring something again in a `with` replaces it, and `previous` there is what it replaced: another `with`'s, an `extern`, a method or a generic. A
// program that imports neither package the `with`s are for has none of it.
@(test)
a_with_can_call_what_it_replaced :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	saved := LIBRARIES
	defer LIBRARIES = saved
	PLAIN :: `extern "stdlib.h" { fn labs(n: int): int }
pub type Box = { value: int }
pub fn twice(n: int): int { return n * 2 }
pub fn unused(n: int): int { return n * 3 }
pub fn Box.get(self): int { return self.value }
pub fn same<T>(value: T): T { return value }
pub fn size(n: int): int { return labs(n) }
`
	ONE :: `pub fn twice(n: int): int { return previous(n) + 100 }
pub fn unused(n: int): int { return n * 5 }
`
	TWO :: `pub fn twice(n: int): int { return previous(n) + 1000 }
pub fn Box.get(self): int { return previous() + 7 }
pub fn same<T>(value: T): T {
  let saved = () => previous(value)
  return saved()
}
fn labs(n: int): int { return previous(n) + 11 }
pub fn unused(n: int): int { return previous(n) + 9 }
`
	LIBRARIES = []Library{{name = "base", slop = PLAIN, with = {{"one", ONE}, {"two", TWO}}}, {name = "one", slop = "pub let ONE = 1\n"}, {name = "two", slop = "pub let TWO = 2\n"}}

	dir := "build/with_previous"
	USES :: "\nfn main() {\n  print(\"${base.twice(1)} ${base.unused(1)} ${base.Box { value: 1 }.get()} ${base.same(\"a\")} ${base.same(1)} ${base.size(1)}\")\n}\n"
	compiled :: proc(t: ^testing.T, dir, name, source: string) -> (text, errors: string) {
		write_program(t, dir, {{name, source}})
		file := load_file(fmt.aprintf("%s/%s", dir, name))
		check_program(file)
		b := strings.builder_make()
		for wrong in files_with_errors(file) do strings.write_string(&b, format_diagnostics(wrong))
		if strings.builder_len(b) == 0 do return generate_c(file, .Program), ""
		return "", strings.to_string(b)
	}

	text, errors := compiled(t, dir, "both.slop", strings.concatenate({"import std/base\nimport std/one\nimport std/two\n", USES}))
	testing.expectf(t, errors == "", "with both of them:\n%s", errors)
	last := c_of_function(text, "_f_twice")
	testing.expectf(t, strings.contains(last, "1000LL") && strings.contains(last, "__previous"), "the last says what it adds, and calls the one before it:\n%s", last)
	// Each replaced function is renamed `$previousN_twice`, which C has as `__previousN_utwice`, where N is the position of the one that replaced it among all the library's functions.
	first_with := c_of_function(text, "_f___previous8_utwice")
	testing.expectf(t, strings.contains(first_with, "100LL") && strings.contains(first_with, "__previous6_utwice") && !strings.contains(first_with, "1000LL"), "the one before it calls the one before that:\n%s", first_with)
	original := c_of_function(text, "_f___previous6_utwice")
	testing.expectf(t, strings.contains(original, "2LL") && strings.count(original, "__previous") == 1, "and the one it all comes down to is what the library says:\n%s", original)
	// One that doesn't ask for what it replaced just replaces it, and `previous` after that is that one, and not what it replaced.
	replaced := c_of_function(text, "_f___previous12_uunused")
	testing.expectf(t, strings.contains(replaced, "5LL") && strings.count(replaced, "__previous") == 1 && !strings.contains(text, "previous7_uunused"), "a function that doesn't say `previous` just replaces what it says again:\n%s", replaced)
	// An `extern` is still what C calls it.
	testing.expectf(t, strings.contains(c_of_function(text, "_f_labs"), "labs(") && !strings.contains(text, "__previous11_ulabs("), "an `extern` under another name still has to call C's:\n%s", c_of_function(text, "_f_labs"))
	testing.expectf(t, strings.contains(c_of_function(text, "_f_get_lent"), "__previous9_uget"), "a method's `previous` has the same `self`:\n%s", c_of_function(text, "_f_get_lent"))

	text, errors = compiled(t, dir, "one.slop", strings.concatenate({"import std/base\nimport std/two\n", USES}))
	testing.expectf(t, errors == "", "with the second alone:\n%s", errors)
	testing.expectf(t, !strings.contains(text, "100LL") && strings.contains(c_of_function(text, "_f_twice"), "1000LL"), "without the first, the second goes straight to what the library says")

	text, errors = compiled(t, dir, "none.slop", strings.concatenate({"import std/base\n", USES}))
	testing.expectf(t, errors == "", "with neither:\n%s", errors)
	testing.expectf(t, !strings.contains(text, "__previous"), "a program that imports neither should have none of this")

	// Just that part, since a library's errors are reported with the program's, as `a_library_with_errors_is_reported` checks.
	wrong := Source_File{text = "fn notReplacing(): int { return previous() }\n"}
	keep_last_of_each(&wrong, parse_file(&wrong))
	testing.expectf(t, len(wrong.diagnostics) == 1 && strings.contains(wrong.diagnostics[0].message, "nothing before it says that name"), "`previous` with nothing to call has to say so: %v", wrong.diagnostics)

	// What was replaced is the library's own, whatever it said about it.
	_, errors = compiled(t, dir, "reach.slop", "import std/base\nimport std/one\n\nfn main() { print(\"${base.__previous6_twice(1)}\") }\n")
	testing.expectf(t, strings.contains(errors, "`base` has nothing public called `__previous6_twice`"), "a program shouldn't be able to call what was replaced, and said:\n%s", errors)

	// To a program, it's only a name.
	_, errors = compiled(t, dir, "program.slop", "fn twice(n: int): int { return previous(n) }\n\nfn main() { print(\"${twice(1)}\") }\n")
	testing.expectf(t, strings.contains(errors, "nothing called `previous`"), "a program has no `previous`, and said:\n%s", errors)
	text, errors = compiled(t, dir, "own.slop", "fn previous(n: int): int { return n + 41 }\n\nfn main() { print(\"${previous(1)}\") }\n")
	testing.expectf(t, errors == "" && strings.contains(text, "41LL"), "a program can have its own function called that:\n%s", errors)
}

// A function of the prelude or of a library is checked when a program reaches it, so a program doesn't pay for the ones it doesn't use. That
// leaves the ones no test's program reaches to this: every body of the prelude and of every library, checked whether anything calls it or not.
@(test)
every_body_of_the_prelude_and_the_libraries_checks :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	lazy_bodies = false
	defer lazy_bodies = true
	source := strings.builder_make()
	imported := 0
	for library in LIBRARIES {
		// The ones a program imports by name: a part of another, as `http_otel` is of `http`, comes with it.
		if strings.contains(library.name, "_") || library.name == "prelude" do continue
		fmt.sbprintf(&source, "import std/%s\n", library.name)
		imported += 1
	}
	strings.write_string(&source, "\nfn main() {}\n")
	testing.expect(t, imported > 20, "the libraries should be there")
	write_program(t, "build/every_body", {{"main.slop", strings.to_string(source)}})
	file := load_file("build/every_body/main.slop")
	check_program(file)
	b := strings.builder_make()
	for wrong in files_with_errors(file) do strings.write_string(&b, format_diagnostics(wrong))
	// An import nothing uses is all this program has wrong with it.
	for line in strings.split_lines(strings.to_string(b)) {
		if strings.contains(line, "error:") && !strings.contains(line, "build/every_body/main.slop") do testing.expectf(t, false, "%s", line)
	}
	_ = os.remove_all("build/every_body")
}

// A library is the compiler's own, so its errors are the compiler's to fix, but they're reported as a program's are, from its own file. This used to panic,
// leaving a core dump for every program checked while a library was being changed.
@(test)
a_library_with_errors_is_reported :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	saved := LIBRARIES
	defer LIBRARIES = saved
	LIBRARIES = []Library {
		{name = "typed", slop = "pub fn twice(n: int): int { return n * 2 + nothingHere }\npub fn wait(): Duration { return 1 }\n"},
		{name = "unread", slop = "pub fn half(: int { return ( }\n"},
	}
	errors_of :: proc(t: ^testing.T, dir, source: string) -> string {
		write_program(t, dir, {{"main.slop", source}})
		file := load_file(fmt.aprintf("%s/main.slop", dir))
		check_program(file)
		b := strings.builder_make()
		for wrong in files_with_errors(file) do strings.write_string(&b, format_diagnostics(wrong))
		return strings.to_string(b)
	}
	errors := errors_of(t, "build/library_errors", "import std/typed\n\nfn main() { print(\"${typed.twice(1)} ${typed.wait()}\") }\n")
	testing.expectf(t, strings.contains(errors, "<typed>:1:") && strings.contains(errors, "nothing called `nothingHere`") && strings.contains(errors, "<typed>:2:") && strings.contains(errors, "expected `Duration`"), "each of a library's errors, where it is:\n%s", errors)
	errors = errors_of(t, "build/library_errors", "import std/unread\n\nfn main() { print(\"${unread.half(1)}\") }\n")
	testing.expectf(t, strings.contains(errors, "<unread>:1:") && strings.contains(errors, "expected a parameter's name"), "one that doesn't parse too:\n%s", errors)
	// A program that doesn't import it gets no errors.
	errors = errors_of(t, "build/library_errors", "fn main() { print(\"fine\") }\n")
	testing.expectf(t, errors == "", "a program that doesn't import it:\n%s", errors)
}

// What a program with nothing in it costs, which every other program starts from. Binaries grow a page at a time, so the limit is the next page. Other kinds
// of machine lay their files out differently, so they don't count, and neither does a `SLOPPY_CC` someone chose.
@(test)
hello_world_stays_small :: proc(t: ^testing.T) {
	when ODIN_OS == .Linux && ODIN_ARCH == .amd64 {
		LIMIT :: 16384
		dir := "build/small_test"
		write_program(t, dir, {
			{"hello.slop", "fn main() {\n  print(\"hello\")\n}\n"},
			{"imports.slop", "import std/json\nimport std/time\nimport std/http\nimport std/fetch\nimport std/math\nimport std/crypto\nimport std/otel\nimport std/jwt\n\nfn main() {\n  print(\"hello\")\n}\n"},
		})
		size_of :: proc(t: ^testing.T, dir, name: string) -> int {
			binary := fmt.aprintf("%s/%s", dir, name)
			code, output := sloppy_in(".", "build", "--release", "-o", binary, fmt.aprintf("%s.slop", binary))
			testing.expectf(t, code == 0, "%s didn't build:\n%s", name, output)
			state, stdout, _, _ := exec_through_signals(os.Process_Desc{command = {binary}})
			testing.expectf(t, state.exit_code == 0 && string(stdout) == "hello\n", "%s: exit %d: %s", name, state.exit_code, string(stdout))
			data, _ := os.read_entire_file(binary, context.allocator)
			testing.expectf(t, !strings.contains(string(data), "libm.so"), "%s uses nothing from libm, so it shouldn't need it", name)
			return len(data)
		}
		hello := size_of(t, dir, "hello")
		testing.expectf(t, hello > 0 && hello <= LIMIT, "hello world is %d bytes, and it should be at most %d. If that's worth it, say why and raise the limit", hello, LIMIT)
		imports := size_of(t, dir, "imports")
		// All of an unused library's code goes (it used to be 4 KiB); gcc leaves 80 bytes of unwinding information.
		testing.expectf(t, imports <= hello + 100, "importing eight libraries and using none of them should cost nothing, and it cost %d bytes", imports - hello)
		// Using some of a library leaves out the rest, worth 8 KiB here, so this limit has to stay less than that above the size.
		// musl and gcc lay a binary out differently, and files grow in whole pages: it's 84,608 there and 77,288 with glibc and clang.
		// One page more for saying so when a program dies of a signal: under 1 KB that crossed a page. Every program has it, and one nobody watches needs it.
		// Another page for `workers` being threads: about 6 KB that starts them and walks what goes to them. A server has it whether or not it uses them,
		// as how many it's asked for is only known when it runs.
		// And a page for the watchdog, which says when a task holds its thread: about 2 KB of code that every program with tasks has, as it's on unless
		// turned off when it runs. It's 89,504 bytes without it and 93,608 with, and only crossing a page shows.
		// Then about 5 KB for stopping in order: hearing a stop through the scheduler, so `program.stop()` and `stopDelay` work (about 2.5 KB), and refusals
		// going through the app's `errors` as problem JSON (about 2.5 KB). That crossed a page, and the segments after it moved too: 93,736 bytes before, 106,160 after.
		// Then about 2 KB of code for refusing a browser's request that can change something when it comes from another site's page, which is on in every
		// server, and about 1 KB for routes to carry what `cors` and `crossOrigin` say, though `cors` itself is left out. That crossed a page: 110,280 after.
		// Then about 1.7 KB of code for reading a chunked request body, which any server can be sent, with its decoder built for size. That crossed a
		// page: 114,376 after.
		// Then two pages for two things every server does: refusing a route for a method and paths that one added before it already takes, as that one
		// answers all of its requests (about 3 KB of code, a loop over the routes as each is added), and a `detail` on the 400s the parser can say the
		// reason for, a `Host` that's missing or twice, `Content-Length` with `Transfer-Encoding`, `Transfer-Encoding` in HTTP/1.0, a bare LF and a folded
		// header (about 300 bytes of code and 450 of text). The code had 311 bytes before its page ended, and the text none, so each crossed one: 122,608
		// after, and the limit is a page above that.
		SERVER_LIMIT := path_exists("/etc/alpine-release") ? 130976 : 126976
		server := fmt.aprintf("%s/server", dir)
		code, output := sloppy_in(".", "build", "--release", "-o", server, TESTS_DIR + "/image/plain.slop")
		testing.expectf(t, code == 0, "the server didn't build:\n%s", output)
		server_data, _ := os.read_entire_file(server, context.allocator)
		testing.expectf(t, len(server_data) > 0 && len(server_data) <= SERVER_LIMIT, "a plain server is %d bytes, and it should be at most %d", len(server_data), SERVER_LIMIT)
		// A literal stays when what uses it goes, so these are only here if they're kept by accident.
		for word in ([]string{"text/event-stream", "can't give way", "HTTP/1.1 200 OK", "can't be served"}) {
			testing.expectf(t, !strings.contains(string(server_data), word), "a plain server has no streams, `Atom` or files, but it has `%s`", word)
		}
		_ = os.remove_all(dir)
	}
}

// A release build's pointers in constant data are packed (`.relr.dyn`) where the libc it's linked with sets them that way, and the program then needs
// glibc's version for it, so an older glibc refuses to start it rather than run it with them unset. glibc says it can by having that version, which
// is looked for here in the libc the C compiler links with: the compiler finds out by linking a program that way and running it, and where that
// fails, the build is as it was. One-file and split
// builds are linked by different linkers. `--no-packed-relocs` leaves them as they were, in a cache that has a packed build already, and a debug
// build has them as it always did. A static build sets its own, with its own libc's code, so it's packed wherever that libc can, with nothing to need.
@(test)
a_release_build_packs_its_relocations :: proc(t: ^testing.T) {
	when ODIN_OS == .Linux {
		cc := os.get_env("SLOPPY_CC", context.allocator)
		if cc == "" do cc = "clang"
		libc_has :: proc(cc, name: string) -> bool {
			_, found, _, _ := exec_through_signals(os.Process_Desc{command = slice.concatenate([][]string{strings.fields(cc), {fmt.tprintf("-print-file-name=%s", name)}})})
			libc, _ := os.read_entire_file(strings.trim_space(string(found)), context.allocator)
			return strings.contains(string(libc), name == "libc.a" ? "_dl_relocate_static_pie" : "GLIBC_ABI_DT_RELR\x00")
		}
		packs := libc_has(cc, "libc.so.6")
		program := "type Named = { name: string, tags: List<string> }\nfn main() {\n  let all = [Named { name: \"one\", tags: [\"a\", \"b\"] }, Named { name: \"two\", tags: [\"c\"] }]\n  print(all.map(n => \"${n.name}:${n.tags.join(\"+\")}\").join(\" \"))\n}\n"
		env, cache := fresh_cache("packed_relocs")
		source := fmt.aprintf("%s/a.slop", cache)
		_ = os.write_entire_file(source, program)
		built :: proc(t: ^testing.T, env: []string, cache, source: string, flags: ..string) -> (packed, needs: bool) {
			binary := fmt.aprintf("%s/out", cache)
			_ = os.remove(binary)
			command := slice.concatenate([][]string{{"build/sloppy", "build"}, flags, {"-o", binary, source}})
			state, _, stderr, _ := exec_through_signals(os.Process_Desc{command = command, env = env})
			if !testing.expectf(t, state.exit_code == 0, "%v didn't build:\n%s", flags, string(stderr)) do return
			ran, stdout, _, _ := exec_through_signals(os.Process_Desc{command = {binary}})
			testing.expectf(t, ran.exit_code == 0 && string(stdout) == "one:a+b two:c\n", "%v: exit %d: %s", flags, ran.exit_code, string(stdout))
			file, _ := os.read_entire_file(binary, context.allocator)
			return elf_section_size(file, ".relr.dyn") > 0, strings.contains(string(file), "GLIBC_ABI_DT_RELR\x00")
		}
		packed, needs := built(t, env, cache, source, "--release")
		testing.expectf(t, packed == packs && needs == packs, "a release build is packed: %v, and needs GLIBC_ABI_DT_RELR: %v, where the libc has it: %v", packed, needs, packs)
		packed, needs = built(t, env, cache, source, "--release", "--no-packed-relocs")
		testing.expectf(t, !packed && !needs, "--no-packed-relocs is packed: %v, and needs GLIBC_ABI_DT_RELR: %v", packed, needs)
		packed, _ = built(t, env, cache, source)
		testing.expect(t, !packed, "a debug build is packed")
		packed, _ = built(t, env, cache, source, "--release", "-g")
		testing.expect(t, !packed, "a build for a debugger is packed")
		// Cut into files, which lld links: a build the C compiler links, as a strict one is never cut so.
		if release_builds_split(t) {
			split := slice.concatenate([][]string{env, {"SLOPPY_SPLIT_BYTES=2000", "SLOPPY_BACKEND=c"}})
			packed, needs = built(t, split, cache, source, "--release")
			thin := false
			for file in cache_entries(cache) do thin = thin || strings.contains(file.name, "-thin-")
			testing.expect(t, thin, "the release build wasn't cut into files")
			testing.expectf(t, packed == packs && needs == packs, "a split release build is packed: %v, and needs GLIBC_ABI_DT_RELR: %v, where the libc has it: %v", packed, needs, packs)
		}
		// A static build needs the C library's archive, which this machine may not have. glibc's sets its pointers with `_dl_relocate_static_pie`.
		if libc_has(cc, "libc.a") {
			// Its libc's loader code names the version, to look for it in a library that's opened, so the name in the file says nothing here.
			packed, _ = built(t, env, cache, source, "--release", "--static")
			testing.expectf(t, packed == packs, "a static release build is packed: %v, where the libc has it: %v", packed, packs)
			packed, _ = built(t, env, cache, source, "--release", "--static", "--no-packed-relocs")
			testing.expect(t, !packed, "a static build with --no-packed-relocs is packed")
		}
		// Where a program linked that way doesn't start, or doesn't link, as here, a release build is as it was. That's for a build the C compiler
		// links: a strict one is linked by the kit's ld.lld, which packs where the libc it links with has the version.
		cwd, _ := os.get_working_directory(context.allocator)
		refusing := fmt.aprintf("%s/%s/refusing_cc.sh", cwd, cache)
		_ = os.write_entire_file(refusing, fmt.tprintf("for a in \"$@\"; do [ \"$a\" = -Wl,-z,pack-relative-relocs ] && exit 1; done\nexec %s \"$@\"\n", cc))
		refused := make([dynamic]string)
		for entry in env do if !strings.has_prefix(entry, "SLOPPY_CC=") do append(&refused, entry)
		append(&refused, fmt.tprintf("SLOPPY_CC=sh %s", refusing), "SLOPPY_BACKEND=c")
		packed, needs = built(t, refused[:], cache, source, "--release")
		testing.expectf(t, !packed && !needs, "a release build where packing fails is packed: %v, and needs GLIBC_ABI_DT_RELR: %v", packed, needs)
		// It's for a file to copy elsewhere, and a program `run` builds runs here.
		code, output := sloppy_in(".", "run", "--release", "--no-packed-relocs", source)
		testing.expectf(t, code != 0 && strings.contains(output, "`run` has no flag `--no-packed-relocs`"), "exit %d: %s", code, output)
		_ = os.remove_all(cache)
	}
}

// Compilers racing to fill an empty cache, under a C compiler slow enough that some look while another is mid-write: each must see only
// complete files and leave nothing half-made.
@(test)
compilers_can_share_a_cache :: proc(t: ^testing.T) {
	COUNT :: 8
	env, cache := fresh_cache("race")
	full_env := overriding(env, {"SLOPPY_CC=sh tests/slow_cc.sh"})
	running: [COUNT]os.Process
	for i in 0 ..< COUNT {
		process, err := os.process_start(os.Process_Desc{command = {"build/sloppy", "build", "-o", fmt.aprintf("%s/out%d", cache, i), TESTS_DIR + "/run/time_clock.slop"}, env = full_env})
		testing.expectf(t, err == nil, "couldn't start a compiler: %v", err)
		running[i] = process
		time.sleep(50 * time.Millisecond)
	}
	for i in 0 ..< COUNT {
		state, _ := os.process_wait(running[i])
		testing.expectf(t, state.exit_code == 0, "compiler %d failed", i)
	}
	for name in cache_files(cache) {
		testing.expectf(t, !strings.has_suffix(name, ".tmp"), "left behind: %s", name)
	}
	state, stdout, _, _ := exec_through_signals(os.Process_Desc{command = {fmt.aprintf("%s/out%d", cache, COUNT - 1)}, env = env})
	testing.expectf(t, state.exit_code == 0 && len(stdout) > 0, "what they built doesn't run")
	_ = os.remove_all(cache)
}

// What the system zone is depends on `TZ`, in the ways libc reads it.
@(test)
the_system_zone_follows_tz :: proc(t: ^testing.T) {
	binary := "build/tz_probe"
	build_state, _, build_err, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "build", "--sanitize", "-o", binary, TESTS_DIR + "/run/support/tz_probe.slop_"}})
	testing.expectf(t, build_state.exit_code == 0, "the probe didn't build:\n%s", string(build_err))
	// At 2026-07-01T12:00Z, with what the environment says afterwards.
	cases := [][2]string {
		{"TZ=Asia/Tokyo", "Asia/Tokyo 32400 2026-07-01T21:00:00+09:00[Asia/Tokyo] TZ=Asia/Tokyo"},
		{"TZ=:Asia/Tokyo", "Asia/Tokyo 32400 2026-07-01T21:00:00+09:00[Asia/Tokyo] TZ=:Asia/Tokyo"},
		{"TZ=", "UTC 0 2026-07-01T12:00:00+00:00[UTC] TZ="},
		{"TZ=/usr/share/zoneinfo/America/New_York", "America/New_York -14400 2026-07-01T08:00:00-04:00[America/New_York] TZ=/usr/share/zoneinfo/America/New_York"},
		{"TZ=XYZ-3", "XYZ-3 10800 2026-07-01T15:00:00+03:00[XYZ-3] TZ=XYZ-3"},
	}
	for c in cases {
		state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {binary}, env = env_with(c[0])})
		testing.expectf(t, state.exit_code == 0, "%s: exit %d:\n%s", c[0], state.exit_code, string(stderr))
		testing.expectf(t, strings.trim_space(string(stdout)) == c[1], "%s: got %q, wanted %q", c[0], string(stdout), c[1])
	}
	// With no TZ, it's whatever /etc/localtime says, and looking at other zones mustn't leave one set.
	state, stdout, _, _ := exec_through_signals(os.Process_Desc{command = {binary}, env = env_with()})
	testing.expectf(t, state.exit_code == 0 && strings.has_suffix(strings.trim_space(string(stdout)), "TZ=unset"), "with no TZ: %q", string(stdout))
}

// C leaves these undefined, so what a missing check does depends on the optimizer: -O0 and -O2 gave different garbage.
// A `checked` block's declarations are compared with the header by the C compiler, clang or gcc. One that differs fails the build at its own
// line, with what the header has, and one that agrees adds nothing to the program.
@(test)
a_checked_extern_is_compared_with_its_header :: proc(t: ^testing.T) {
	on_the_c_path(C_PATH_ITSELF)
	dir := "build/checked_extern_test"
	header := "#define LIMIT 10\n#define MASK 0x80000000u\ntypedef void *box_t;\nstatic inline unsigned long box_size(const char *name, long *room) { *room = 4; return 2; }\nstatic inline box_t box_open(int n) { return 0; }\n"
	right := "extern \"box.h\" checked {\n  const LIMIT: cint\n  const MASK: cuint\n  type Box = \"box_t\"\n  fn box_size(name: string, room: out clong): culong\n  fn box_open(n: cint): Box?\n}\nfn main() {\n  let (size, room) = box_size(\"a\")\n  print(\"${LIMIT} ${MASK} ${size} ${room} ${box_open(1).isNone()}\")\n}\n"
	wrong := "extern \"box.h\" checked {\n  const LIMIT: int\n  type Box = \"char *\"\n  fn box_size(name: string, room: out i32): int\n  fn box_open(n: cint): Box?\n}\nfn main() {\n  let (size, room) = box_size(\"a\")\n  print(\"${LIMIT} ${size} ${room} ${box_open(1).isNone()}\")\n}\n"
	unchecked, _ := strings.replace_all(wrong, " checked {", " {")
	// An `out` of the wrong size is refused whether or not anything is checked, as C would write past the end of it.
	wrong_out := strings.clone(unchecked)
	unchecked, _ = strings.replace_all(unchecked, "room: out i32", "room: out clong")
	compilers := make([dynamic]string)
	for cc in ([]string{"clang", "gcc"}) {
		if state, _, _, err := os.process_exec(os.Process_Desc{command = {cc, "--version"}}, context.allocator); err == nil && state.exit_code == 0 do append(&compilers, cc)
	}
	testing.expect(t, len(compilers) > 0, "there should be a C compiler to ask")
	for cc in compilers {
		env := []string{fmt.tprintf("SLOPPY_CC=%s", cc)}
		write_program(t, dir, {{"main.slop", right}, {"box.h", header}})
		code, output := sloppy_with_env(dir, env, "run", "main.slop")
		testing.expectf(t, code == 0 && output == "10 2147483648 2 4 true\n", "%s, as the header has it: exit %d:\n%s", cc, code, output)
		c_code, c_source := sloppy_with_env(dir, env, "emit-c", "main.slop")
		testing.expectf(t, c_code == 0 && strings.count(c_source, "sl_extern_check_") == 4, "%s: a check for each of the four declarations, exit %d", cc, c_code)

		write_program(t, dir, {{"main.slop", wrong}, {"box.h", header}})
		code, output = sloppy_with_env(dir, env, "build", "main.slop")
		testing.expectf(t, code == 1, "%s, not as the header has it: exit %d:\n%s", cc, code, output)
		// Each is at the declaration's line, says what the declaration makes it, and then has the C compiler say what the header does.
		// gcc and clang write a type their own way.
		for wants in ([][]string {
			{"main.slop:2:"},
			{"declared as box.h has it. This `extern` makes it `int64_t`"},
			{"main.slop:4:"},
			{"return what box.h has it return. This `extern` makes it return `int64_t`"},
			{"(aka 'unsigned long')", "selector of type 'long unsigned int'", "selector of type ‘long unsigned int’"},
			{"to parameter of type 'long *'", "expected 'long int *' but argument is of type 'int32_t *'", "expected ‘long int *’ but argument is of type ‘int32_t *’"},
			{"main.slop:5:"},
			{"return what box.h has it return. This `extern` makes it return `char *`"},
			{"box_t", "void *"},
			{"own types where they differ, as `csize` for a `size_t`."},
		}) {
			said := false
			for want in wants do said = said || strings.contains(output, want)
			testing.expectf(t, said, "%s should say %q:\n%s", cc, wants[0], output)
		}
		// Nothing asks when the block doesn't, and the same declarations build.
		write_program(t, dir, {{"main.slop", unchecked}, {"box.h", header}})
		code, output = sloppy_with_env(dir, env, "run", "main.slop")
		testing.expectf(t, code == 0 && output == "10 2 4 true\n", "%s, unchecked: exit %d:\n%s", cc, code, output)
		write_program(t, dir, {{"main.slop", wrong_out}, {"box.h", header}})
		code, output = sloppy_with_env(dir, env, "build", "main.slop")
		testing.expectf(t, code == 1 && strings.contains(output, "incompatible pointer type") && strings.contains(output, "int32_t *"), "%s, an `out` of the wrong size: exit %d:\n%s", cc, code, output)
	}
	_ = os.remove_all(dir)
}

// What the C compiler makes an error by default stays one in any block, though sloppy.h turns its warnings off. A function the header doesn't
// declare would otherwise be taken to return an `int`, and a string returned that way crashed the program. The compiler says which declaration
// it is first, and the C compiler's lines follow. That's so as one file, and split into files, where each file is compiled on its own.
@(test)
what_c_refuses_by_default_stays_an_error :: proc(t: ^testing.T) {
	on_the_c_path(C_PATH_ITSELF)
	dir := "build/c_default_errors_test"
	header := "static inline int answer(void) { return 42; }\n"
	undeclared := "extern \"answer.h\" {\n  fn answer(): cint\n  fn nowhere(): string\n}\nfn main() {\n  print(\"${answer()} ${nowhere()}\")\n}\n"
	wrong_return := "extern \"answer.h\" {\n  fn answer(): string\n}\nfn main() {\n  print(answer())\n}\n"
	for cc in ([]string{"clang", "gcc"}) {
		if state, _, _, err := os.process_exec(os.Process_Desc{command = {cc, "--version"}}, context.allocator); err != nil || state.exit_code != 0 do continue
		for split in ([]string{"SLOPPY_SPLIT_BYTES=", "SLOPPY_SPLIT_BYTES=100"}) {
			env := []string{fmt.tprintf("SLOPPY_CC=%s", cc), split}
			write_program(t, dir, {{"main.slop", undeclared}, {"answer.h", header}})
			code, output := sloppy_with_env(dir, env, "build", "main.slop")
			testing.expectf(t, code == 1, "%s %s, a function the header doesn't declare: exit %d:\n%s", cc, split, code, output)
			explained := strings.index(output, "main.slop:3: `nowhere` is in an `extern` block for answer.h, and C finds no declaration of it there")
			from_c := strings.index(output, fmt.tprintf("%s failed:", cc))
			testing.expectf(t, explained >= 0 && from_c > explained, "%s %s: the compiler's word, then the C compiler's:\n%s", cc, split, output)
			said := false
			for want in ([]string{"call to undeclared function 'nowhere'", "implicit declaration of function 'nowhere'", "implicit declaration of function ‘nowhere’"}) do said = said || strings.contains(output, want)
			testing.expectf(t, said, "%s %s: the C compiler's own error should be there:\n%s", cc, split, output)
			testing.expectf(t, !strings.contains(output, "`answer` is in an `extern` block"), "%s %s: only the one it's about:\n%s", cc, split, output)

			write_program(t, dir, {{"main.slop", wrong_return}, {"answer.h", header}})
			code, output = sloppy_with_env(dir, env, "build", "main.slop")
			testing.expectf(t, code == 1 && (strings.contains(output, "incompatible integer to pointer conversion") || strings.contains(output, "makes pointer from integer")), "%s %s, an `int` declared to return a string: exit %d:\n%s", cc, split, code, output)
			testing.expectf(t, !strings.contains(output, "is in an `extern` block"), "%s %s: that one is declared, so there's nothing to say of it:\n%s", cc, split, output)
		}
	}
	_ = os.remove_all(dir)
}

// A header that defines something, included by an `extern` block, defines it in every file of a split build, and in a linked file that includes it
// too. The link fails, and the compiler says why first, for what the header can be seen to define, and the linker's lines follow. lld links a
// debug build where the C compiler finds it, and the system's GNU ld a release build. Something two linked files define, which a header only declares, gets
// nothing more.
@(test)
a_header_that_defines_is_explained_when_the_link_fails :: proc(t: ^testing.T) {
	on_the_c_path(C_PATH_ITSELF)
	dir := "build/header_defines_test"
	lib := "#include <stdint.h>\nint64_t lib_twice(int64_t x);\n#ifdef LIB_IMPLEMENTATION\nconst char lib_error_bad[] = \"#bad\";\nint64_t lib_twice(int64_t x) { return 2 * x; }\n#endif\n"
	api := "#define LIB_IMPLEMENTATION\n#include \"lib.h\"\n"
	impl := "#define LIB_IMPLEMENTATION\n#include \"lib.h\"\n"
	main := "extern \"api.h\" {\n  fn lib_twice(x: int): int\n}\n\nfn other(n: int): int {\n  return n + 1\n}\n\nfn main() {\n  print(\"twice: ${lib_twice(other(20))}\")\n}\n"
	explained :: proc(t: ^testing.T, how, output, linker_says: string) {
		testing.expectf(t, strings.contains(output, linker_says), "%s: the linker's own lines should be there:\n%s", how, output)
		at := strings.index(output, "main.slop:2: `lib_twice` and `lib_error_bad` are defined in lib.h, which api.h includes, and `extern \"api.h\"` puts that in every file of the program's C.")
		if at < 0 do at = strings.index(output, "main.slop:2: `lib_error_bad` and `lib_twice` are defined in lib.h, which api.h includes")
		testing.expectf(t, at >= 0 && at < strings.index(output, linker_says), "%s: what the compiler says of them comes first:\n%s", how, output)
		testing.expectf(t, strings.count(output, "A header should only declare.") == 1, "%s: what to do, once:\n%s", how, output)
	}
	cc := os.get_env("SLOPPY_CC", context.temp_allocator)
	if cc == "" do cc = "clang"
	lld := !strings.contains(cc, "zig") && finds_lld(strings.fields(cc, context.temp_allocator))
	twice := lld ? "duplicate symbol" : "multiple definition of"
	write_program(t, dir, {{"main.slop", main}, {"api.h", api}, {"lib.h", lib}})
	code, output := sloppy_with_env(dir, {"SLOPPY_SPLIT_BYTES=100"}, "build", "main.slop")
	testing.expectf(t, code == 1, "split into files: exit %d:\n%s", code, output)
	explained(t, "split into files", output, lld ? "duplicate symbol: lib_twice" : "multiple definition of `lib_twice'")
	// As one file, with a linked file that defines the same, which is how the plan's codec first failed.
	with_link := strings.concatenate({"link \"impl.c\"\n", main})
	with_link, _ = strings.replace_all(with_link, "main.slop:2:", "main.slop:3:")
	write_program(t, dir, {{"main.slop", with_link}, {"api.h", api}, {"lib.h", lib}, {"impl.c", impl}})
	code, output = sloppy_with_env(dir, {"SLOPPY_SPLIT_BYTES="}, "build", "--release", "main.slop")
	testing.expectf(t, code == 1, "a release build: exit %d:\n%s", code, output)
	if strings.contains(output, "multiple definition of") {
		fixed, _ := strings.replace_all(output, "main.slop:3:", "main.slop:2:")
		explained(t, "GNU ld", fixed, "multiple definition of")
	}
	// The way that works: the header declares, and a linked file defines.
	fixed_main, _ := strings.replace_all(main, "extern \"api.h\"", "link \"impl.c\"\nextern \"lib.h\"")
	write_program(t, dir, {{"main.slop", fixed_main}, {"lib.h", lib}, {"impl.c", impl}})
	code, output = sloppy_with_env(dir, {"SLOPPY_SPLIT_BYTES=100"}, "run", "main.slop")
	testing.expectf(t, code == 0 && output == "twice: 42\n", "a header that declares and a linked file that defines: exit %d:\n%s", code, output)

	// Two linked files that define the same: the header only declares it, so there's nothing to say.
	write_program(t, dir, {{"main.slop", strings.concatenate({"link \"again.c\"\n", fixed_main})}, {"lib.h", lib}, {"impl.c", impl}, {"again.c", impl}})
	code, output = sloppy_with_env(dir, {"SLOPPY_SPLIT_BYTES=100"}, "build", "main.slop")
	testing.expectf(t, code == 1 && strings.contains(output, twice) && !strings.contains(output, "is defined in"), "two linked files: exit %d:\n%s", code, output)

	// What each linker says, as macOS's can't be run here.
	for said in ([]string{"ld.lld: error: duplicate symbol: lib_twice\n>>> defined at lib.h:5", "/usr/bin/ld: a.o: in function `lib_twice':\nimpl.c:(.text+0x0): multiple definition of `lib_twice'; b.o: first defined here", "ld: multiple definition of ‘lib_twice’; b.o: first defined here", "duplicate symbol '_lib_twice' in:\n    a.o\n    b.o\nld: 1 duplicate symbols"}) {
		names := duplicate_symbols(said)
		testing.expectf(t, len(names) == 1 && names[0] == "lib_twice", "%q: %v", said, names)
	}
	testing.expect(t, c_defines(lib, "lib_twice") && c_defines(lib, "lib_error_bad"), "what lib.h defines")
	testing.expect(t, c_mentions("bool sl_cancelled(void);", "sl_cancelled") && c_mentions("#define ASK() sl_cancelled()\n", "sl_cancelled"), "a declaration and a macro ask")
	testing.expect(t, !c_mentions("// sl_cancelled\n/* sl_cancelled */ const char *s = \"sl_cancelled \\\" sl_cancelled\"; int my_sl_cancelled;\n", "sl_cancelled"), "a comment, a string and a longer name don't")
	testing.expect(t, !c_defines("#include <stdint.h>\nstatic inline int64_t twice(int64_t n) { return n * 2; }\nstatic const int table[] = {1};\n", "twice") && !c_defines("static\nconst int table[] = {1};\n", "table"), "a static one is the file's own")
	for said in ([]string{"ld.lld: error: duplicate symbol: f\n>>> defined at a.c:2 (/p/a.c:2)\n>>>            /c/linked-a-1.o.12.tmp:(f)\n>>> defined at b.c:2\n>>>            /tmp/main-9f.o:(.text.f+0x0)", "/usr/bin/ld: /c/linked-a-1.o.12.tmp: in function `f':\nb.c:(.text.f+0x0): multiple definition of `f'; /tmp/main-9f.o:a.c:(.text.f+0x0): first defined here", "duplicate symbol '_f' in:\n    /c/linked-a-1.o.12.tmp\n    /tmp/main-9f.o\nld: 1 duplicate symbols"}) {
		objects := objects_named(said)
		testing.expectf(t, slice.equal(objects, []string{"/c/linked-a-1.o.12.tmp", "/tmp/main-9f.o"}), "%q: %v", said, objects)
	}
	testing.expect(t, !c_defines("int64_t lib_twice(int64_t x);\nint f(void) { return lib_twice(2); }\nint g(void) { int y; y = lib_twice(1); return y; }\n", "lib_twice"), "a declaration, a call and an assignment aren't definitions")
	_ = os.remove_all(dir)
}

// A `checked` function is compared through a call of it, a parameter at a time: each has to take what a call here passes, with nothing lost.
// So it can be a macro or take `...`, and it doesn't matter how many of its parameters C could write more than one way. What it returns is
// compared exactly.
@(test)
a_checked_extern_holds_each_parameter :: proc(t: ^testing.T) {
	on_the_c_path(C_PATH_ITSELF)
	dir := "build/checked_params_test"
	header := "enum shade { DARK, LIGHT };\ntypedef unsigned short narrow_t;\n#define TWICE(x) ((x) * 2)\nstatic inline void writes(char *room) { room[0] = 'w'; }\nstatic inline int reads(const char *data) { return data[0]; }\nstatic inline void ufill(unsigned int *x) { *x = 7; }\nstatic inline long narrow(int n) { return n; }\nstatic inline int vsum(int n, ...) { return n; }\nstatic inline enum shade other(enum shade s) { return s == DARK ? LIGHT : DARK; }\nstatic inline narrow_t narrowed(narrow_t n) { return n; }\nstatic inline int many(const char *a, char *b, const char *c, const char *d, const char *e, const char *f, const char *g, const void *h, const unsigned char *i, const signed char *j) { return a[0] + b[0] + c[0] + d[0] + e[0] + f[0] + g[0] + *(const char *)h + i[0] + j[0]; }\n"
	right := "extern \"calls.h\" checked {\n  type Shade = int \"enum shade\"\n  type Narrow = int \"narrow_t\"\n  fn writes(room: pointer MutBytes)\n  fn reads(data: pointer Bytes): cint\n  fn ufill(x: out cuint)\n  fn narrow(n: cint): clong\n  fn vsum(n: cint): cint\n  fn TWICE(x: cint): cint\n  fn other(s: Shade): Shade\n  fn narrowed(n: Narrow): Narrow\n  fn many(a: string, b: string, c: string, d: string, e: string, f: string, g: string, h: pointer Bytes, i: pointer Bytes, j: pointer Bytes): cint\n}\nfn main() {\n  let room = MutBytes.zeroed(1)\n  writes(room)\n  let one = Bytes.new([1])\n  print(\"${room.at(0)} ${reads(one)} ${ufill()} ${narrow(4)} ${vsum(5)} ${TWICE(3)} ${other(0)} ${narrowed(65535)} ${many(\"a\", \"a\", \"a\", \"a\", \"a\", \"a\", \"a\", one, one, one)}\")\n}\n"
	wrong := "extern \"calls.h\" checked {\n  fn writes(room: pointer Bytes)\n  fn ufill(x: out cint)\n  fn narrow(n: clong): clong\n  fn vsum(n: string): cint\n  fn TWICE(x: cint): clong\n  fn missing(x: cint)\n  fn reads(data: string): cint\n  type Wide = int \"double\"\n}\nfn main() {\n  writes(Bytes.new([1]))\n  print(\"${ufill()} ${narrow(4)} ${vsum(\"a\")} ${TWICE(3)} ${reads(\"a\")}\")\n  missing(1)\n}\n"
	// An `out` is held to its type in any block, as C writes through it: a string's, and a number's sign.
	unchecked := "extern \"calls.h\" {\n  fn ufill(x: out TYPE)\n}\nfn main() {\n  print(debug(ufill()))\n}\n"
	for cc in ([]string{"clang", "gcc"}) {
		if state, _, _, err := os.process_exec(os.Process_Desc{command = {cc, "--version"}}, context.allocator); err != nil || state.exit_code != 0 do continue
		env := []string{fmt.tprintf("SLOPPY_CC=%s", cc)}
		write_program(t, dir, {{"main.slop", right}, {"calls.h", header}})
		code, output := sloppy_with_env(dir, env, "run", "main.slop")
		testing.expectf(t, code == 0 && output == "119 1 7 4 5 6 1 65535 682\n", "%s, as the header has it: exit %d:\n%s", cc, code, output)

		write_program(t, dir, {{"main.slop", wrong}, {"calls.h", header}})
		code, output = sloppy_with_env(dir, env, "build", "main.slop")
		testing.expectf(t, code == 1, "%s, not as the header has it: exit %d:\n%s", cc, code, output)
		for wants in ([][]string {
			{"main.slop:2:"},
			{"to parameter of type 'char *' discards qualifiers", "discards 'const' qualifier", "discards ‘const’ qualifier"},
			{"main.slop:3:"},
			{"different sign", "differ in signedness"},
			{"main.slop:4:"},
			{"loses integer precision: 'long' to 'int'", "from 'long int' to 'int' may change value", "from ‘long int’ to ‘int’ may change value"},
			{"main.slop:5:"},
			{"pointer to integer conversion", "makes integer from pointer"},
			{"main.slop:6:"},
			{"return what calls.h has it return. This `extern` makes it return `long`"},
			{"main.slop:7:"},
			{"undeclared function 'missing'", "implicit declaration of function 'missing'", "implicit declaration of function ‘missing’"},
			{"main.slop:9:"},
			{"a whole number in calls.h, and `Wide` is declared as one"},
		}) {
			said := false
			for want in wants do said = said || strings.contains(output, want)
			testing.expectf(t, said, "%s should say %q:\n%s", cc, wants[0], output)
		}
		// A string is lent to a `const char *`, so nothing is said of line 8.
		testing.expectf(t, !strings.contains(output, "main.slop:8:"), "%s: a `string` passes for a `const char *`:\n%s", cc, output)

		for type in ([]string{"cint", "string"}) {
			as_type, _ := strings.replace_all(unchecked, "TYPE", type)
			write_program(t, dir, {{"main.slop", as_type}, {"calls.h", header}})
			code, output = sloppy_with_env(dir, env, "build", "main.slop")
			testing.expectf(t, code == 1 && strings.contains(output, "unsigned int *"), "%s, an `out %s` for an `unsigned int *`: exit %d:\n%s", cc, type, code, output)
		}
		as_cuint, _ := strings.replace_all(unchecked, "TYPE", "cuint")
		write_program(t, dir, {{"main.slop", as_cuint}, {"calls.h", header}})
		code, output = sloppy_with_env(dir, env, "run", "main.slop")
		testing.expectf(t, code == 0 && output == "7\n", "%s, an `out cuint` unchecked: exit %d:\n%s", cc, code, output)
	}
	_ = os.remove_all(dir)
}

// The checks of a program's declarations are written a kind at a time, each kind under one `#pragma` of its own: see `extern_checks`. So
// declarations that are wrong are said in that order, each at its own line: what a drop is in this compiler's words, then the C compiler's
// at the drop's call, each function's call, each `out`'s sign, and then what each returns. And a check more is no `#pragma` more.
@(test)
the_checks_of_wrong_externs_are_said_a_kind_at_a_time :: proc(t: ^testing.T) {
	on_the_c_path(C_PATH_ITSELF)
	dir := "build/checked_order_test"
	header := "#include <stdlib.h>\ntypedef struct { int n; } thing_t;\nstatic inline thing_t *thing_new(void) { return calloc(1, sizeof(thing_t)); }\nstatic inline void takes_number(int n) { (void)n; }\nstatic inline long first(int n) { return n; }\nstatic inline unsigned second(unsigned *x) { *x = 1; return 2; }\n"
	wrong := "extern \"two.h\" checked {\n  type Thing = \"thing_t *\" drops takes_number\n  fn first(n: clong): cint\n  fn thing_new(): Thing?\n  fn second(x: out cint): clong\n}\nfn main() {\n  let (a, b) = second()\n  print(\"${first(1)} ${a} ${b} ${thing_new().isSome()}\")\n}\n"
	for cc in ([]string{"clang", "gcc"}) {
		if state, _, _, err := os.process_exec(os.Process_Desc{command = {cc, "--version"}}, context.allocator); err != nil || state.exit_code != 0 do continue
		env := []string{fmt.tprintf("SLOPPY_CC=%s", cc)}
		write_program(t, dir, {{"main.slop", wrong}, {"two.h", header}})
		code, output := sloppy_with_env(dir, env, "build", "main.slop")
		testing.expectf(t, code == 1, "%s, not as the header has it: exit %d:\n%s", cc, code, output)
		// What the C compiler says of the checks, in order. The program's own C, which says some of the same of its calls, comes before.
		said := make([dynamic]string, context.temp_allocator)
		for line in strings.split_lines(output, context.temp_allocator) do if strings.contains(line, "main.slop:") && strings.contains(line, "error") do append(&said, line)
		at := 0
		for wants in ([][]string {
			{"main.slop:2:", "`takes_number` can"},
			{"main.slop:2:", "to parameter of type 'int'", "makes integer from pointer"},
			{"main.slop:3:", "loses integer precision: 'long' to 'int'", "from 'long int' to 'int' may change value", "from ‘long int’ to ‘int’ may change value"},
			{"main.slop:5:", "different sign", "differ in signedness"},
			{"main.slop:3:", "`first` doesn"},
			{"main.slop:3:", "(aka 'long')", "selector of type 'long int'", "selector of type ‘long int’"},
			{"main.slop:5:", "`second` doesn"},
			{"main.slop:5:", "(aka 'unsigned int')", "selector of type 'unsigned int'", "selector of type ‘unsigned int’"},
		}) {
			found := -1
			for line, i in said[at:] {
				if !strings.contains(line, wants[0]) do continue
				for want in wants[1:] do if strings.contains(line, want) do found = at + i
				if found >= 0 do break
			}
			testing.expectf(t, found >= 0, "%s should say %q at %s after what's before it:\n%s", cc, wants[1], wants[0], output)
			if found < 0 do break
			at = found + 1
		}
		testing.expectf(t, at == len(said), "%s: nothing more of the checks after what each returns:\n%s", cc, output)
	}
	// Two more functions to check, of each kind there is, set no warning more.
	settings :: proc(c_source: string) -> int {
		return strings.count(c_source, "#pragma GCC diagnostic error") + strings.count(c_source, "#pragma GCC diagnostic ignored")
	}
	write_program(t, dir, {{"main.slop", wrong}, {"two.h", header}})
	code, c_source := sloppy_in(dir, "emit-c", "main.slop")
	more, _ := strings.replace_all(wrong, "  fn thing_new", "  fn first_again(n: clong): cint\n  fn second_again(x: out cint): clong\n  fn thing_new")
	write_program(t, dir, {{"main.slop", more}, {"two.h", header}})
	more_code, more_source := sloppy_in(dir, "emit-c", "main.slop")
	testing.expectf(t, code == 0 && more_code == 0 && strings.count(more_source, "sl_extern_check_") == strings.count(c_source, "sl_extern_check_") + 2, "two more checks: exit %d and %d", code, more_code)
	testing.expectf(t, settings(c_source) > 0 && settings(more_source) == settings(c_source), "as many settings with two more checks: %d, then %d", settings(c_source), settings(more_source))
	_ = os.remove_all(dir)
}

// A struct's fields are held to the header too: each one's type, and that it's there. Whatever the block, a field is held to what copying it
// relies on: its size and kind of number, how many an array has, and that C lets it be assigned.
@(test)
a_checked_struct_is_compared_with_its_header :: proc(t: ^testing.T) {
	on_the_c_path(C_PATH_ITSELF)
	dir := "build/checked_struct_test"
	header := "typedef struct { float x; long n; int grid[3]; char *note; const int fixed; } Cell;\nstatic inline Cell cell_make(float x) { return (Cell){x, 7, {1, 2, 3}, 0}; }\nstatic inline long cell_sum(const Cell *c) { return c->n + c->grid[0] + c->grid[1] + c->grid[2]; }\n"
	right := "extern \"cell.h\" checked {\n  type Cell = struct {\n    x: f32\n    n: clong\n    grid: cint[3]\n  }\n  fn cell_make(x: f32): Cell\n  fn cell_sum(c: pointer Cell): clong\n}\nfn main() {\n  let cell = cell_make(1.5)\n  print(\"${cell.x} ${cell.n} ${cell.grid} ${cell_sum(cell)}\")\n}\n"
	wrong, _ := strings.replace_all(right, "x: f32\n", "x: float\n")
	wrong, _ = strings.replace_all(wrong, "n: clong\n", "n: cint\n    gone: cint\n")
	wrong, _ = strings.replace_all(wrong, "cint[3]", "cint[4]")
	// Unchecked, a field can be another type of the same size and kind, as it's assigned by name. One of another size would be cut short
	// with nothing said, and an array that's longer here would be copied past the end of C's, so neither compiles.
	unchecked, _ := strings.replace_all(right, " checked {", " {")
	unchecked, _ = strings.replace_all(unchecked, "n: clong\n", "n: int\n")
	unchecked_wrong, _ := strings.replace_all(unchecked, "x: f32\n", "x: float\n")
	unchecked_wrong, _ = strings.replace_all(unchecked_wrong, "n: int\n", "n: cint\n    fixed: cint\n")
	unchecked_wrong, _ = strings.replace_all(unchecked_wrong, "cint[3]", "cint[4]")
	for cc in ([]string{"clang", "gcc"}) {
		if state, _, _, err := os.process_exec(os.Process_Desc{command = {cc, "--version"}}, context.allocator); err != nil || state.exit_code != 0 do continue
		env := []string{fmt.tprintf("SLOPPY_CC=%s", cc)}
		write_program(t, dir, {{"main.slop", right}, {"cell.h", header}})
		code, output := sloppy_with_env(dir, env, "run", "main.slop")
		testing.expectf(t, code == 0 && output == "1.5 7 [1, 2, 3] 13\n", "%s, as the header has it: exit %d:\n%s", cc, code, output)
		c_code, c_source := sloppy_with_env(dir, env, "emit-c", "main.slop")
		testing.expectf(t, c_code == 0 && strings.count(c_source, "sl_extern_check_") == 5, "%s: a check for each of three fields and two functions, exit %d", cc, c_code)

		write_program(t, dir, {{"main.slop", wrong}, {"cell.h", header}})
		code, output = sloppy_with_env(dir, env, "build", "main.slop")
		testing.expectf(t, code == 1, "%s, not as the header has it: exit %d:\n%s", cc, code, output)
		for wants in ([][]string {
			{"main.slop:3:"},
			{"declared as cell.h has it. This `extern` makes it `double`"},
			{"(aka 'float')", "selector of type 'float'", "selector of type ‘float’"},
			{"main.slop:4:"},
			{"declared as cell.h has it. This `extern` makes it `int`,"},
			{"main.slop:5:"},
			{"no member named 'gone'", "has no member named 'gone'", "has no member named ‘gone’"},
			{"main.slop:6:"},
			{"declared as cell.h has it. This `extern` makes it `int[4]`"},
			{"int (*)[3]"},
		}) {
			said := false
			for want in wants do said = said || strings.contains(output, want)
			testing.expectf(t, said, "%s should say %q:\n%s", cc, wants[0], output)
		}
		write_program(t, dir, {{"main.slop", unchecked}, {"cell.h", header}})
		code, output = sloppy_with_env(dir, env, "run", "main.slop")
		testing.expectf(t, code == 0 && output == "1.5 7 [1, 2, 3] 13\n", "%s, unchecked: exit %d:\n%s", cc, code, output)
		write_program(t, dir, {{"main.slop", unchecked_wrong}, {"cell.h", header}})
		code, output = sloppy_with_env(dir, env, "build", "main.slop")
		testing.expectf(t, code == 1, "%s, unchecked and not as the header has it: exit %d:\n%s", cc, code, output)
		for want in ([]string {
			"main.slop:3:",
			"the size or the kind of number in cell.h that `double` is",
			"main.slop:4:",
			"the size or the kind of number in cell.h that `int` is",
			"main.slop:5:",
			"`fixed` of `Cell` is `const` in cell.h, so nothing can be copied into it",
			"main.slop:6:",
			"an array of 4 in cell.h",
		}) {
			testing.expectf(t, strings.contains(output, want), "%s, unchecked, should say %q:\n%s", cc, want, output)
		}
	}
	_ = os.remove_all(dir)
}

// `drops` can name a C function no block declares: C's own, as `free`. A `checked` block asks C whether it takes one of the type, and says so
// at the `drops` in this compiler's words, with the C compiler's after. A name C doesn't have fails in any block, and the compiler says which
// `drops` it is first. One that's declared, as a function here or as taking something else, is still held to its declaration.
@(test)
a_drop_no_block_declares_is_held_to_the_header :: proc(t: ^testing.T) {
	on_the_c_path(C_PATH_ITSELF)
	dir := "build/checked_drops_test"
	header := "#include <stdlib.h>\ntypedef struct { int n; } thing_t;\ntypedef struct { int n; } other_t;\nstatic inline thing_t *thing_new(void) { return calloc(1, sizeof(thing_t)); }\nstatic inline other_t *other_new(void) { return calloc(1, sizeof(other_t)); }\nstatic inline void takes_number(int n) { (void)n; }\nstatic inline void takes_other(other_t *o) { free(o); }\nstatic inline int takes_two(thing_t *t, int n) { free(t); return n; }\nstatic inline int thing_close(const thing_t *t) { free((void *)t); return 0; }\n#define THING_FREE(t) free(t)\n"
	program := "extern \"thing.h\" checked {\n  type Thing = \"thing_t *\" drops DROP\n  type Other = \"other_t *\" drops free\n  fn thing_new(): Thing?\n  fn other_new(): Other?\n}\nfn main() {\n  print(\"${thing_new().isSome()} ${other_new().isSome()}\")\n}\n"
	with :: proc(program, drop: string) -> string {
		made, _ := strings.replace_all(program, "DROP", drop)
		return made
	}
	for cc in ([]string{"clang", "gcc"}) {
		if state, _, _, err := os.process_exec(os.Process_Desc{command = {cc, "--version"}}, context.allocator); err != nil || state.exit_code != 0 do continue
		env := []string{fmt.tprintf("SLOPPY_CC=%s", cc), "SLOPPY_CHECK_LEAKS=1"}
		// `free` for both, and one that takes a pointer to `const` and returns a number.
		for drop in ([]string{"free", "thing_close"}) {
			write_program(t, dir, {{"main.slop", with(program, drop)}, {"thing.h", header}})
			code, output := sloppy_with_env(dir, env, "run", "--sanitize", "main.slop")
			testing.expectf(t, code == 0 && output == "true true\n", "%s, dropped with `%s`: exit %d:\n%s", cc, drop, code, output)
		}
		c_code, c_source := sloppy_with_env(dir, env, "emit-c", "main.slop")
		testing.expectf(t, c_code == 0 && strings.count(c_source, "static inline void sl_extern_check_") == 4, "%s: a check for each of two drops and two functions, exit %d", cc, c_code)
		unchecked, _ := strings.replace_all(with(program, "free"), " checked {", " {")
		write_program(t, dir, {{"main.slop", unchecked}, {"thing.h", header}})
		c_code, c_source = sloppy_with_env(dir, env, "emit-c", "main.slop")
		testing.expectf(t, c_code == 0 && !strings.contains(c_source, "sl_extern_check_"), "%s: nothing is asked when the block doesn't, exit %d", cc, c_code)

		// gcc writes a `'` in a message as `\'`, so what's looked for has none.
		for wrong in ([][]string {
			{"takes_number", "drop a `Thing`: in thing.h it", "to parameter of type 'int'", "makes integer from pointer"},
			{"takes_other", "drop a `Thing`: in thing.h it", "to parameter of type 'other_t *'", "incompatible pointer type"},
			{"takes_two", "drop a `Thing`: in thing.h it", "too few arguments"},
		}) {
			write_program(t, dir, {{"main.slop", with(program, wrong[0])}, {"thing.h", header}})
			code, output := sloppy_with_env(dir, env, "build", "main.slop")
			ours := strings.index(output, wrong[1])
			theirs := -1
			for want in wrong[2:] do theirs = max(theirs, strings.last_index(output, want))
			// One that takes more can't be called to ask what it returns, so what it is can't be compared, and the C compiler's count is all that's said.
			in_order := theirs > ours && ours >= 0 || wrong[0] == "takes_two" && theirs >= 0
			testing.expectf(t, code == 1 && strings.contains(output, "main.slop:2:") && in_order, "%s, `drops %s`: this compiler's words at the `drops`, then the C compiler's. exit %d:\n%s", cc, wrong[0], code, output)
		}
		// A name C doesn't have, whether or not the block is checked.
		for checked in ([]bool{true, false}) {
			source := with(program, "thing_gone")
			if !checked do source, _ = strings.replace_all(source, " checked {", " {")
			write_program(t, dir, {{"main.slop", source}, {"thing.h", header}})
			code, output := sloppy_with_env(dir, env, "build", "main.slop")
			explained := strings.index(output, "main.slop:2: `Thing` drops with `thing_gone`, which no `extern` block here declares, and C finds no declaration of it in thing.h either.")
			from_c := strings.index(output, fmt.tprintf("%s failed:", cc))
			testing.expectf(t, code == 1 && explained >= 0 && from_c > explained, "%s, a drop C doesn't have, checked %v: the compiler's word, then the C compiler's. exit %d:\n%s", cc, checked, code, output)
		}
		// A macro has no type to ask about, so it's declared, where a call is what's compared.
		declared, _ := strings.replace_all(with(program, "THING_FREE"), "  fn thing_new", "  fn THING_FREE(thing: Thing)\n  fn thing_new")
		write_program(t, dir, {{"main.slop", declared}, {"thing.h", header}})
		code, output := sloppy_with_env(dir, env, "run", "--sanitize", "main.slop")
		testing.expectf(t, code == 0 && output == "true true\n", "%s, a macro that's declared: exit %d:\n%s", cc, code, output)
		write_program(t, dir, {{"main.slop", with(program, "THING_FREE")}, {"thing.h", header}})
		code, output = sloppy_with_env(dir, env, "build", "main.slop")
		testing.expectf(t, code == 1 && strings.contains(output, "main.slop:2:"), "%s, a macro that isn't: exit %d:\n%s", cc, code, output)
	}
	_ = os.remove_all(dir)
}

// A struct with `..` keeps C's own struct in its record, so C has to complete the type: one it only names, as a library's decoder is, gets this
// compiler's word first, which says to make it opaque. The fields such a struct does name are held to the header as any struct's are, and a
// build split into files has C's type wherever the record is.
@(test)
a_struct_kept_whole_is_held_to_the_header :: proc(t: ^testing.T) {
	on_the_c_path(C_PATH_ITSELF)
	dir := "build/checked_rest_test"
	header := "#include <stdint.h>\ntypedef struct { struct { uint32_t width; } private_impl; long seen; } cfg_t;\ntypedef struct dec_s dec_t;\nstatic inline void cfg_set(cfg_t *c, uint32_t width) { c->private_impl.width = width; c->seen += 1; }\nstatic inline uint32_t cfg_width(const cfg_t *c) { return c->private_impl.width; }\nstatic inline void dec_reset(dec_t *d) { (void)d; }\n"
	right := "extern \"cfg.h\" checked {\n  type Config = struct \"cfg_t\" { seen: clong, .. }\n  fn cfg_set(c: inout Config, width: u32)\n  fn cfg_width(c: pointer Config): u32\n}\n\nfn other(n: int): int {\n  return n + 1\n}\n\nfn main() {\n  let c = cfg_set(Config { seen: other(1) }, 640)\n  print(\"width after set: ${cfg_width(c)}, seen ${c.seen}\")\n}\n"
	wrong, _ := strings.replace_all(right, "seen: clong, ..", "seen: cint, gone: cint, ..")
	wrong, _ = strings.replace_all(wrong, "Config { seen: other(1) }", "Config { seen: other(1), gone: 0 }")
	incomplete := "extern \"cfg.h\" checked {\n  type Decoder = struct \"dec_t\" { .. }\n  fn dec_reset(d: inout Decoder)\n}\nfn main() {\n  let d = dec_reset(Decoder {})\n  print(debug(d))\n}\n"
	for cc in ([]string{"clang", "gcc"}) {
		if state, _, _, err := os.process_exec(os.Process_Desc{command = {cc, "--version"}}, context.allocator); err != nil || state.exit_code != 0 do continue
		for split in ([]string{"SLOPPY_SPLIT_BYTES=", "SLOPPY_SPLIT_BYTES=100"}) {
			env := []string{fmt.tprintf("SLOPPY_CC=%s", cc), split}
			write_program(t, dir, {{"main.slop", right}, {"cfg.h", header}})
			code, output := sloppy_with_env(dir, env, "run", "main.slop")
			testing.expectf(t, code == 0 && output == "width after set: 640, seen 3\n", "%s %s, as the header has it: exit %d:\n%s", cc, split, code, output)

			write_program(t, dir, {{"main.slop", wrong}, {"cfg.h", header}})
			code, output = sloppy_with_env(dir, env, "build", "main.slop")
			testing.expectf(t, code == 1, "%s %s, not as the header has it: exit %d:\n%s", cc, split, code, output)
			// Split into files, the one that fails first may be one that uses the field and not the one with the checks.
			for wants in ([][]string {
				{split == "SLOPPY_SPLIT_BYTES=" ? "main.slop:2:" : "gone"},
				{split == "SLOPPY_SPLIT_BYTES=" ? "declared as cfg.h has it. This `extern` makes it `int`," : "gone"},
				{"no member named 'gone'", "has no member named 'gone'", "has no member named ‘gone’"},
			}) {
				said := false
				for want in wants do said = said || strings.contains(output, want)
				testing.expectf(t, said, "%s %s should say %q:\n%s", cc, split, wants[0], output)
			}

			write_program(t, dir, {{"main.slop", incomplete}, {"cfg.h", header}})
			code, output = sloppy_with_env(dir, env, "build", "main.slop")
			explained := strings.index(output, "main.slop:2: `Decoder` keeps C's `dec_t` whole, with `..`, and cfg.h only names that type")
			from_c := strings.index(output, fmt.tprintf("%s failed:", cc))
			testing.expectf(t, code == 1 && explained >= 0 && from_c > explained && strings.contains(output, "Make it an opaque type, `type Decoder = \"dec_t *\"`") && strings.contains(output, "incomplete type"), "%s %s, a type C only names: the compiler's word, then the C compiler's. exit %d:\n%s", cc, split, code, output)
			testing.expectf(t, strings.count(output, "keeps C's `dec_t` whole") == 1, "%s %s: said once:\n%s", cc, split, output)
		}
	}
	_ = os.remove_all(dir)
}

// What a `drops` that no block declares gets wrong, each said by this compiler before the C compiler's words, which don't say a drop is
// what they're about: a function that takes more than the value, in any block; a macro, which a `checked` block can't ask the type of;
// and a function the header declares that nothing defines. And in a `checked` block one that returns a pointer is refused, as a declared
// one is: what a drop returns is thrown away.
@(test)
a_drop_no_block_declares_says_what_is_wrong :: proc(t: ^testing.T) {
	on_the_c_path(C_PATH_ITSELF)
	dir := "build/checked_drops_said_test"
	header := "#include <stdlib.h>\ntypedef struct thing { int n; } thing;\nstatic inline thing *thing_new(void) { return calloc(1, sizeof(thing)); }\nstatic inline int thing_n(const thing *t) { return t->n; }\nstatic inline void thing_free2(thing *t, int flags) { (void)flags; free(t); }\nstatic inline thing *thing_free_ret(thing *t) { free(t); return NULL; }\nstatic inline int thing_free_int(thing *t) { free(t); return 0; }\nvoid thing_free_missing(thing *t);\n#define thing_free_macro(t) free(t)\n"
	Case :: struct { drops, checked: string, wants: []string }
	cases := []Case {
		{"thing_free_int", " checked", nil},
		{"thing_free_macro", "", nil},
		{"thing_free2", "", {"sloppy: main.slop:2: `T` drops with `thing_free2`, and in d.h that takes more than the one `T`", "Write a small C helper that takes one and calls `thing_free2` with the rest"}},
		{"thing_free2", " checked", {"sloppy: main.slop:2: `T` drops with `thing_free2`, and in d.h that takes more than the one `T`"}},
		{"thing_free_macro", " checked", {"sloppy: main.slop:2: `T` drops with `thing_free_macro`, which isn't a function in d.h: it's a macro", "Declare it in the block, as `fn thing_free_macro(value: T)`"}},
		{"thing_free_missing", "", {"sloppy: main.slop:2: `T` drops with `thing_free_missing`, which d.h declares and nothing that's linked defines", "`link` the C file or the library that has it"}},
		{"thing_free_ret", " checked", {"main.slop:2:", "in d.h it returns something that isn", "what a drop returns is thrown away"}},
	}
	for cc in ([]string{"clang", "gcc"}) {
		if state, _, _, err := os.process_exec(os.Process_Desc{command = {cc, "--version"}}, context.allocator); err != nil || state.exit_code != 0 do continue
		env := []string{fmt.tprintf("SLOPPY_CC=%s", cc)}
		for c in cases {
			source := fmt.tprintf("extern \"d.h\"%s {{\n  type T = \"thing *\" drops %s\n  fn thing_new(): T?\n  fn thing_n(t: T): cint\n}}\nfn main() {{\n  let t = thing_new() else {{ return }}\n  print(\"${{thing_n(t)}}\")\n}}\n", c.checked, c.drops)
			write_program(t, dir, {{"main.slop", source}, {"d.h", header}})
			code, output := sloppy_with_env(dir, env, "run", "main.slop")
			if c.wants == nil {
				testing.expectf(t, code == 0 && output == "0\n", "%s%s, %s: exit %d:\n%s", cc, c.checked, c.drops, code, output)
				continue
			}
			testing.expectf(t, code == 1, "%s%s, %s: exit %d:\n%s", cc, c.checked, c.drops, code, output)
			for want in c.wants do testing.expectf(t, strings.contains(output, want), "%s%s, %s should say %q:\n%s", cc, c.checked, c.drops, want, output)
			if strings.has_prefix(c.wants[0], "sloppy:") {
				testing.expectf(t, strings.index(output, c.wants[0]) < strings.index(output, fmt.tprintf("%s failed:", cc)) && strings.count(output, c.wants[0]) == 1, "%s%s, %s: said first, and once:\n%s", cc, c.checked, c.drops, output)
			}
		}
	}
	_ = os.remove_all(dir)
}

// The struct a `..` keeps is a member of a record, which is aligned to 16 bytes and no more. One that C aligns to more, as for AVX or a
// cache line, would reach C at an address it can't be at, so it's refused in any block, and told to be an opaque type. One aligned to 16,
// as with an SSE vector in it, is kept.
@(test)
a_struct_kept_whole_is_aligned_as_a_record_is :: proc(t: ^testing.T) {
	on_the_c_path(C_PATH_ITSELF)
	dir := "build/checked_align_test"
	header := "#include <stdint.h>\n#include <stdalign.h>\ntypedef struct { alignas(64) int32_t x; int32_t hidden; } line_t;\ntypedef struct { alignas(16) int32_t x; int32_t hidden; } vec_t;\nstatic inline void line_fill(line_t *a, int v) { a->x = v; a->hidden = v * 2; }\nstatic inline int line_hidden(const line_t *a) { return a->hidden + (int)((uintptr_t)a % alignof(line_t)); }\nstatic inline void vec_fill(vec_t *a, int v) { a->x = v; a->hidden = v * 2; }\nstatic inline int vec_hidden(const vec_t *a) { return a->hidden + (int)((uintptr_t)a % alignof(vec_t)); }\n"
	fits := "extern \"al.h\" {\n  type Vec = struct \"vec_t\" { x: i32, .. }\n  fn vec_fill(a: out Vec, v: cint)\n  fn vec_hidden(a: pointer Vec): cint\n}\nfn main() {\n  let kept: MutList<Vec> = MutList.empty()\n  for i in 0..9 { kept.push(vec_fill(i)) }\n  var sum = 0\n  for v in kept { sum += vec_hidden(v) + int(v.x) }\n  print(\"${sum}\")\n}\n"
	over, _ := strings.replace_all(fits, "vec_", "line_")
	over, _ = strings.replace_all(over, "Vec", "Line")
	for cc in ([]string{"clang", "gcc"}) {
		if state, _, _, err := os.process_exec(os.Process_Desc{command = {cc, "--version"}}, context.allocator); err != nil || state.exit_code != 0 do continue
		for checked in ([]string{"", " checked"}) {
			env := []string{fmt.tprintf("SLOPPY_CC=%s", cc)}
			block := fmt.tprintf("extern \"al.h\"%s {{", checked)
			source, _ := strings.replace_all(fits, "extern \"al.h\" {", block)
			write_program(t, dir, {{"main.slop", source}, {"al.h", header}})
			code, output := sloppy_with_env(dir, env, "run", "--release", "main.slop")
			testing.expectf(t, code == 0 && output == "108\n", "%s%s, aligned to 16: exit %d:\n%s", cc, checked, code, output)

			source, _ = strings.replace_all(over, "extern \"al.h\" {", block)
			write_program(t, dir, {{"main.slop", source}, {"al.h", header}})
			code, output = sloppy_with_env(dir, env, "build", "main.slop")
			testing.expectf(t, code == 1 && strings.contains(output, "main.slop:2:") && strings.contains(output, "al.h aligns `line_t`, which `Line` keeps whole with `..`, to more bytes than a record here is aligned to") && strings.contains(output, "Make it an opaque type, `type Line = \\\"line_t *\\\"`") , "%s%s, aligned to 64: exit %d:\n%s", cc, checked, code, output)
		}
	}
	_ = os.remove_all(dir)
}

// What `..` keeps is copied by value, so it has to be a struct in C, or a union that no field is named of. A number, an enum or a pointer
// isn't one, and says what it is here. A type that's an array, as GMP's `mpz_t`, gets this compiler's word before the C compiler's
// "incompatible pointer types", which is what its calls fail with.
@(test)
what_a_struct_keeps_whole_is_a_struct :: proc(t: ^testing.T) {
	on_the_c_path(C_PATH_ITSELF)
	dir := "build/checked_kind_test"
	header := "typedef struct thing { int n; } thing;\ntypedef int arr_t[4];\nstatic inline void arr_set(arr_t a) { a[0] = 5; }\ntypedef union { int i; float f; } un_t;\ntypedef enum { EA, EB } en_t;\nstatic inline void un_set(un_t *u, int i) { u->i = i; }\nstatic inline int un_get(const un_t *u) { return u->i; }\nstatic inline int en_get(en_t e) { return (int)e; }\nstatic inline int thing_get(thing *t) { return t ? t->n : -1; }\nstatic inline int int_get(int i) { return i; }\n"
	Case :: struct { type, calls, use: string, wants: []string }
	cases := []Case {
		{"type U = struct \"un_t\" { .. }", "fn un_set(u: inout U, i: cint)\n  fn un_get(u: pointer U): cint", "un_get(un_set(U {}, 7))", nil},
		{"type U = struct \"un_t\" { i: cint, .. }", "fn un_get(u: pointer U): cint", "un_get(U { i: 7 })", {"main.slop:2:", "`un_t` is a union in k.h, whose members share their bytes, so the fields `U` names would be written over each other", "Name none and keep it whole"}},
		{"type I = struct \"int\" { .. }", "fn int_get(i: I): cint", "int_get(I {})", {"main.slop:2:", "a struct in k.h, so `I` can", "A number has a type of its own here"}},
		{"type E = struct \"en_t\" { .. }", "fn en_get(e: E): cint", "en_get(E {})", {"main.slop:2:", "a struct in k.h, so `E` can"}},
		{"type P = struct \"thing *\" { .. }", "fn thing_get(t: P): cint", "thing_get(P {})", {"main.slop:2:", "a struct in k.h, so `P` can", "a pointer is an opaque type"}},
		{"type A = struct \"arr_t\" { .. }", "fn arr_set(a: inout A)", "debug(arr_set(A {}))", {"sloppy: main.slop:2: `A` keeps C's `arr_t` whole, with `..`, and k.h makes that type an array: C passes one as a pointer to its first item, never by value.", "Declare the struct it's an array of", "k.h makes `arr_t` an array, so `A` can"}},
	}
	for cc in ([]string{"clang", "gcc"}) {
		if state, _, _, err := os.process_exec(os.Process_Desc{command = {cc, "--version"}}, context.allocator); err != nil || state.exit_code != 0 do continue
		env := []string{fmt.tprintf("SLOPPY_CC=%s", cc)}
		for checked in ([]string{"", " checked"}) {
			for c in cases {
				source := fmt.tprintf("extern \"k.h\"%s {{\n  %s\n  %s\n}}\nfn main() {{\n  print(\"${{%s}}\")\n}}\n", checked, c.type, c.calls, c.use)
				write_program(t, dir, {{"main.slop", source}, {"k.h", header}})
				code, output := sloppy_with_env(dir, env, "run", "main.slop")
				if c.wants == nil {
					testing.expectf(t, code == 0 && output == "7\n", "%s%s, %s: exit %d:\n%s", cc, checked, c.type, code, output)
					continue
				}
				testing.expectf(t, code == 1, "%s%s, %s: exit %d:\n%s", cc, checked, c.type, code, output)
				for want in c.wants do testing.expectf(t, strings.contains(output, want), "%s%s, %s should say %q:\n%s", cc, checked, c.type, want, output)
				// The compiler's own word for an array comes before the C compiler's.
				if strings.has_prefix(c.wants[0], "sloppy:") do testing.expectf(t, strings.index(output, c.wants[0]) < strings.index(output, fmt.tprintf("%s failed:", cc)), "%s%s: said first:\n%s", cc, checked, output)
			}
		}
	}
	_ = os.remove_all(dir)
}

// A buffer lent in a struct's field is held to the header as a lent parameter is. In any block, C's field has to be a pointer to bytes and
// its length a number of the size it says, as both are copied in. In a `checked` block a `pointer Bytes` has to be a pointer to `const`
// there, as C that may write is lent a `MutBytes`, and the length is exactly the type it says.
@(test)
a_lent_field_is_held_to_the_header :: proc(t: ^testing.T) {
	on_the_c_path(C_PATH_ITSELF)
	dir := "build/checked_lent_test"
	header := "#include <stddef.h>\n#include <stdint.h>\ntypedef struct { uint8_t *ptr; size_t len; long at; } span_t;\ntypedef struct { const void *ptr; unsigned long long len; } view_t;\nstatic inline int span_first(span_t s) { return s.len > 0 ? s.ptr[0] : -1; }\nstatic inline void span_fill(span_t *s) { for (size_t i = 0; i < s->len; i++) s->ptr[i] = 9; s->at = (long)s->len; }\nstatic inline int view_first(view_t v) { return v.len > 0 ? *(const unsigned char *)v.ptr : -1; }\n"
	right := "extern \"span.h\" checked {\n  type Span = struct \"span_t\" {\n    ptr: pointer MutBytes\n    len: csize = lengthOf ptr\n    at: clong\n  }\n  type View = struct \"view_t\" {\n    ptr: pointer Bytes\n    len: culonglong = lengthOf ptr\n  }\n  fn span_first(s: Span): cint\n  fn span_fill(s: inout Span)\n  fn view_first(v: View): cint\n}\nfn main() {\n  let room = MutBytes.zeroed(3)\n  let filled = span_fill(Span { ptr: room, at: 0 })\n  print(\"${span_first(filled)} ${filled.at} ${room.at(2)} ${view_first(View { ptr: room.freeze() })}\")\n}\n"
	// Each on a line of its own, so what's said can be told apart: a `Bytes` where C may write, and lengths that aren't C's types.
	wrong, _ := strings.replace_all(right, "    ptr: pointer MutBytes\n", "    ptr: pointer Bytes\n")
	wrong, _ = strings.replace_all(wrong, "    len: csize = lengthOf ptr\n", "    len: culonglong = lengthOf ptr\n")
	wrong, _ = strings.replace_all(wrong, "Span { ptr: room, at: 0 }", "Span { ptr: room.freeze(), at: 0 }")
	wrong, _ = strings.replace_all(wrong, "room.at(2)", "filled.ptr.at(2)")
	// Unchecked, what's of the same size passes, and what copying relies on still doesn't: a length that's shorter, and a field that isn't a pointer.
	unchecked, _ := strings.replace_all(wrong, " checked {", " {")
	unchecked_wrong, _ := strings.replace_all(unchecked, "    len: culonglong = lengthOf ptr\n", "    len: cint = lengthOf ptr\n")
	unchecked_wrong, _ = strings.replace_all(unchecked_wrong, "    at: clong\n", "    at: clong\n    gone: cint = lengthOf ptr\n")
	not_pointer := "extern \"span.h\" {\n  type Span = struct \"span_t\" {\n    at: pointer MutBytes\n  }\n  fn span_first(s: Span): cint\n}\nfn main() {\n  print(\"${span_first(Span { at: MutBytes.zeroed(1) })}\")\n}\n"
	for cc in ([]string{"clang", "gcc"}) {
		if state, _, _, err := os.process_exec(os.Process_Desc{command = {cc, "--version"}}, context.allocator); err != nil || state.exit_code != 0 do continue
		env := []string{fmt.tprintf("SLOPPY_CC=%s", cc)}
		write_program(t, dir, {{"main.slop", right}, {"span.h", header}})
		code, output := sloppy_with_env(dir, env, "run", "main.slop")
		testing.expectf(t, code == 0 && output == "9 3 9 9\n", "%s, as the header has it: exit %d:\n%s", cc, code, output)

		write_program(t, dir, {{"main.slop", wrong}, {"span.h", header}})
		code, output = sloppy_with_env(dir, env, "build", "main.slop")
		testing.expectf(t, code == 1, "%s, not as the header has it: exit %d:\n%s", cc, code, output)
		for wants in ([][]string {
			{"main.slop:3:"},
			{"a pointer to `const` in span.h, so C may write through it, and a `Bytes` can"},
			{"Write `pointer MutBytes` for it, and lend a `MutBytes`"},
			{"main.slop:4:"},
			{"`len` of `span_t` isn", "declared as span.h has it. This `extern` makes it `unsigned long long`"},
			{"declared as span.h has it. This `extern` makes it `unsigned long long`"},
		}) {
			said := false
			for want in wants do said = said || strings.contains(output, want)
			testing.expectf(t, said, "%s should say %q:\n%s", cc, wants[0], output)
		}
		// C's `const void *` takes a `Bytes`, so nothing is said of the other struct.
		testing.expectf(t, !strings.contains(output, "main.slop:8:") && !strings.contains(output, "main.slop:9:"), "%s: a `Bytes` passes for a pointer to `const`:\n%s", cc, output)

		write_program(t, dir, {{"main.slop", unchecked}, {"span.h", header}})
		code, output = sloppy_with_env(dir, env, "run", "main.slop")
		// Unchecked, C is trusted not to write through what's lent as `Bytes`, as it is for a parameter. This C does, into the frozen copy, and the buffer it was frozen from is as it was.
		testing.expectf(t, code == 0 && output == "9 3 9 0\n", "%s, unchecked: exit %d:\n%s", cc, code, output)

		write_program(t, dir, {{"main.slop", unchecked_wrong}, {"span.h", header}})
		code, output = sloppy_with_env(dir, env, "build", "main.slop")
		testing.expectf(t, code == 1, "%s, unchecked and not as the header has it: exit %d:\n%s", cc, code, output)
		for wants in ([][]string {
			{"main.slop:4:"},
			{"the size or the kind of number in span.h that `int` is"},
			{"main.slop:6:"},
			{"no member named 'gone'", "has no member named 'gone'", "has no member named ‘gone’"},
		}) {
			said := false
			for want in wants do said = said || strings.contains(output, want)
			testing.expectf(t, said, "%s, unchecked, should say %q:\n%s", cc, wants[0], output)
		}
		write_program(t, dir, {{"main.slop", not_pointer}, {"span.h", header}})
		code, output = sloppy_with_env(dir, env, "build", "main.slop")
		testing.expectf(t, code == 1 && strings.contains(output, "main.slop:3:") && strings.contains(output, "a pointer to bytes in span.h, so a buffer can"), "%s, a field that isn't a pointer: exit %d:\n%s", cc, code, output)
	}
	_ = os.remove_all(dir)
}

@(test)
float_conversions_trap_in_release :: proc(t: ^testing.T) {
	for name in ([]string{"trap_float_nan", "trap_float_narrow"}) {
		path := fmt.aprintf("%s/run/%s.slop", TESTS_DIR, name)
		binary := fmt.aprintf("build/release_%s", name)
		code, output := sloppy_in(".", "build", "--release", "-o", binary, path)
		testing.expectf(t, code == 0, "%s didn't build:\n%s", path, output)
		state, _, stderr, _ := exec_through_signals(os.Process_Desc{command = {binary}})
		testing.expectf(t, state.exit_code == 101 && strings.contains(string(stderr), "doesn't fit in"), "%s: exit %d:\n%s", path, state.exit_code, string(stderr))
	}
}

// Each of these would take half a minute if it copied everything every time, and takes milliseconds otherwise. The margin keeps this from
// depending on how busy the machine is.
@(test)
updating_in_place_stays_linear :: proc(t: ^testing.T) {
	dir := "build/linear_test"
	write_program(t, dir, {{"a.slop", `mutable type Store = { var items: List<int> }

fn main() {
  let s = Store { items: [] }
  for i in 0..200000 { s.items = s.items.add(i) }
  var seen: List<int> = []
  let add = (n: int) => { seen = seen.add(n) }
  for i in 0..200000 { add(i) }
  var out = ""
  for _ in 0..2000000 { out = "${out}x" }
  print("${s.items.length} ${seen.length} ${out.length}")
}
`}})
	binary := fmt.aprintf("%s/run", dir)
	code, output := sloppy_in(".", "build", "--release", "-o", binary, dir)
	testing.expectf(t, code == 0, "didn't build:\n%s", output)
	state, stdout, _, _ := exec_through_signals(os.Process_Desc{command = {"timeout", "-s", "KILL", "15", binary}})
	testing.expectf(t, state.exit_code == 0 && strings.trim_space(string(stdout)) == "200000 200000 2000000", "exit %d: %s", state.exit_code, string(stdout))
	_ = os.remove_all(dir)
}

@(test)
standard_streams_work :: proc(t: ^testing.T) {
	dir := "build/streams_test"
	write_program(t, dir, {{"a.slop", `import std/io { stdin, stdout, stderr }

fn main() {
  stdout.write("prompt> ")
  print("[${stdin.readLine() ?? "none"}]")
  print("[${stdin.readLine() ?? "none"}]")
  stderr.write("to ")
  stderr.print("stderr")
  print("[${stdin.readAll().expect("reading")}]")
  print("[${stdin.readLine() ?? "none"}]")
  print("[${stdin.readAll().expect("reading")}]")
}
`}})
	binary := fmt.aprintf("%s/run", dir)
	code, output := sloppy_in(".", "build", "--sanitize", "-o", binary, dir)
	testing.expectf(t, code == 0, "didn't build:\n%s", output)
	script := fmt.aprintf("printf 'one\\n\\ntwo\\nthree' | SLOPPY_CHECK_LEAKS=1 %s 2>%s/err", binary, dir)
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"sh", "-c", script}})
	testing.expectf(t, state.exit_code == 0, "exit %d:\n%s", state.exit_code, string(stderr))
	testing.expect_value(t, string(stdout), "prompt> [one]\n[]\n[two\nthree]\n[none]\n[]\n")
	err, _ := os.read_entire_file(fmt.aprintf("%s/err", dir), context.allocator)
	testing.expect_value(t, string(err), "to stderr\n")
	_ = os.remove_all(dir)
}

// What's printed reaches a pipe once there's nothing to do, which is what a script waiting on a server's port waits for; nothing has to end first. Each is stopped by what reads it.
@(test)
what_is_printed_reaches_a_pipe_before_waiting :: proc(t: ^testing.T) {
	dir := "build/print_pipe_test"
	defer os.remove_all(dir)
	programs := [][2]string{
		{"a sleep", `fn main() {
  print("ready")
  sleep(Duration.minutes(1))
}
`},
		{"a server", `import std/http

fn main(): Result<void> {
  let server = try http.bind("127.0.0.1", 0)
  print("ready")
  http.app().get("/", _ => "hi").serve(server)
  return Ok()
}
`},
		{"a channel", `fn main() {
  let inbox: Channel<int> = Channel.bounded(1)
  scope s {
    s.spawn(() => {
      print("ready")
      inbox.send(1)
      inbox.send(2)
      inbox.send(3)
    })
    sleep(Duration.minutes(1))
    print("${inbox.recv() ?? 0}")
  }
}
`},
	}
	for program in programs {
		write_program(t, dir, {{"a.slop", program[1]}})
		binary := fmt.aprintf("%s/run", dir)
		code, output := sloppy_in(".", "build", "-o", binary, dir)
		testing.expectf(t, code == 0, "%s didn't build:\n%s", program[0], output)
		script := fmt.aprintf("sh -c 'echo $$ >%s/pid; exec timeout -k 1 20 %s' | {{ read line; echo \"$line\"; kill \"$(cat %s/pid)\"; }}", dir, binary, dir)
		_, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"sh", "-c", script}})
		testing.expectf(t, string(stdout) == "ready\n", "%s: what it printed should have got there, and it's %q, with %q", program[0], string(stdout), string(stderr))
	}
}

// What a failed assert prints, exactly, for each sort of assert: what each side of a comparison was, and what the pieces were.
@(test)
a_failed_assert_says_what_it_saw :: proc(t: ^testing.T) {
	dir := "build/assert_test"
	write_program(t, dir, {{"a.slop", `type P = { n: int }
type Pictured = { n: int }
fn Pictured.toString(self): string { return "shown ${self.n}" }
fn two(): int { return 2 }
test "numbers" { assert two() + 1 == 5 }
test "strings" { assert "a".upper() != "A" }
test "records" { assert P { n: 1 } == P { n: 2 } }
test "order" { assert 3 < two() }
test "floats" { assert 1.5 >= 2 }
test "toString" { assert Pictured { n: 1 } == Pictured { n: 2 } }
test "optional" { assert [1].first() == None }
test "plain" {
  let on = false
  assert on && two() == 2
}
test "not" { assert !(1 == 1) }
test "passes" { assert two() == 2 && [1].contains(1) || two() == 3 }
test "pieces" {
  let xs = [1, 2]
  let x = 3
  assert xs.contains(x)
}
test "either" {
  let s = "ab"
  assert s.length > 5 || s.startsWith("z")
}
test "both" {
  let item = P { n: 1 }
  assert item.n == 1 && [item.n].contains(two())
}
test "taken" {
  var name = "ada"
  name = "${name}!"
  assert name.upper().startsWith("B")
}
fn plus(n: int, by: int = two()): int { return n + by }
test "defaults" { assert plus(1) == 4 }
test "sides" {
  let x = 5
  let y = 7
  assert x == 1 || y == 2
}
test "sides of and" {
  let x = 5
  let y = 7
  assert x == 5 && y == 2
}
`}})
	code, output := sloppy_in(".", "test", "--sanitize", dir)
	testing.expectf(t, code == 1, "exit %d:\n%s", code, output)
	// Where pieces are shown, the next assert's line follows them, which is how this knows nothing more was shown.
	wanted := []string {
		"a.slop:5: assertion failed: two() + 1 == 5\n  left:  3\n  right: 5\n  two() = 2\nbuild/assert_test/a.slop:",
		"a.slop:6: assertion failed: \"a\".upper() != \"A\"\n  left:  \"A\"\n  right: \"A\"\n",
		"a.slop:7: assertion failed: P { n: 1 } == P { n: 2 }\n  left:  P { n: 1 }\n  right: P { n: 2 }\n",
		"a.slop:8: assertion failed: 3 < two()\n  left:  3\n  right: 2\n",
		"a.slop:9: assertion failed: 1.5 >= 2\n  left:  1.5\n  right: 2.0\n",
		"a.slop:10: assertion failed: Pictured { n: 1 } == Pictured { n: 2 }\n  left:  shown 1\n  right: shown 2\n",
		"a.slop:11: assertion failed: [1].first() == None\n  left:  Some(1)\n  right: None\n",
		"a.slop:14: assertion failed: on && two() == 2\n  on = false\nbuild/assert_test/a.slop:",
		"a.slop:16: assertion failed: !(1 == 1)\n  1 == 1 = true\nbuild/assert_test/a.slop:",
		"a.slop:21: assertion failed: xs.contains(x)\n  xs = [1, 2]\n  x = 3\nbuild/assert_test/a.slop:",
		"a.slop:25: assertion failed: s.length > 5 || s.startsWith(\"z\")\n  s.length > 5 = false\n  s.length = 2\n  s = \"ab\"\n  s.startsWith(\"z\") = false\nbuild/assert_test/a.slop:",
		"a.slop:29: assertion failed: item.n == 1 && [item.n].contains(two())\n  [item.n].contains(two()) = false\n  item.n = 1\n  item = P { n: 1 }\n  two() = 2\nbuild/assert_test/a.slop:",
		// `name` isn't shown: `upper()` took it as its own, so it's gone by the time the assert fails.
		"a.slop:34: assertion failed: name.upper().startsWith(\"B\")\n  name.upper() = \"ADA!\"\nbuild/assert_test/a.slop:",
		"a.slop:37: assertion failed: plus(1) == 4\n  left:  3\n  right: 4\n",
		// One comparison of several shows its sides by what they're written as, as "left" would read as the whole assert's.
		"a.slop:41: assertion failed: x == 1 || y == 2\n  y = 7\n  x == 1 = false\n  x = 5\nbuild/assert_test/a.slop:",
		"a.slop:46: assertion failed: x == 5 && y == 2\n  y = 7\n",
		"16 failed",
		"1 passed",
	}
	for want in wanted do testing.expectf(t, strings.contains(output, want), "wanted %q in:\n%s", want, output)
	// A default is written where its function is, so it isn't a piece of the assert, and the code generator once read its text from the wrong file.
	testing.expectf(t, !strings.contains(output, "right: 4\n  two()"), "a default shown as a piece:\n%s", output)
	_ = os.remove_all(dir)
}

// A failed assert directly inside a `for` in a test says what each enclosing loop was on, and moves on to the next item. Anywhere else, it ends the test.
@(test)
a_failed_assert_in_a_loop_says_which_case :: proc(t: ^testing.T) {
	dir := "build/assert_loop_test"
	write_program(t, dir, {{"a.slop", `fn parseAge(text: string): int? { return text.toInt() }
test "ages" {
  for (text, want) in [("41", Some(41)), ("-1", None), ("x", None), ("-2", None)] {
    assert parseAge(text) == want
  }
}
test "pairs" {
  for i, name in ["a".upper(), "b"] {
    for n in 0..2 {
      assert n + i != 1 && name.length == 1
    }
  }
}
test "while" {
  for x in [1, 2] {
    var k = 0
    while k < 1 {
      k += 1
      assert x == 5
    }
  }
}
test "after" {
  for x in [1, 2] { assert x > 0 }
  assert 1 == 2
  assert 3 == 4
}
test "passes" {
  for x in [1, 2] { assert x > 0 }
}
`}})
	code, output := sloppy_in(".", "test", "--sanitize", dir)
	testing.expectf(t, code == 1, "exit %d:\n%s", code, output)
	wanted := []string {
		"a.slop:4: assertion failed: parseAge(text) == want\n  left:  Some(-1)\n  right: None\n  case:  text = \"-1\", want = None\nbuild/assert_loop_test/a.slop:4: assertion failed: parseAge(text) == want\n  left:  Some(-2)\n  right: None\n  case:  text = \"-2\", want = None\n",
		"a.slop:10: assertion failed: n + i != 1 && name.length == 1\n  n + i = 1\n  case:  i = 0, name = \"A\", n = 1\nbuild/assert_loop_test/a.slop:10: assertion failed: n + i != 1 && name.length == 1\n  n + i = 1\n  case:  i = 1, name = \"b\", n = 0\n",
		// A `while` is unchanged: the test ends at the first failure.
		"a.slop:19: assertion failed: x == 5\n  left:  1\n  right: 5\nbuild/assert_loop_test/a.slop:25",
		"a.slop:25: assertion failed: 1 == 2\n  left:  1\n  right: 2\n",
		"FAILED  ages\n", "FAILED  pairs\n", "FAILED  while\n", "FAILED  after\n",
		"ok      passes\n",
		"4 failed",
	}
	for want in wanted do testing.expectf(t, strings.contains(output, want), "wanted %q in:\n%s", want, output)
	testing.expectf(t, !strings.contains(output, "3 == 4"), "an assert outside a loop should still end the test:\n%s", output)
	_ = os.remove_all(dir)
}

// A `cases` table is that loop: one test and one line for it, a `case:` line for each row that fails, by the header's names, and the rows after
// a failing one still run. What ends a test in a loop ends it in a table.
@(test)
a_failed_row_of_a_table_says_which :: proc(t: ^testing.T) {
	dir := "build/cases_test"
	write_program(t, dir, {{"a.slop", `fn parseAge(text: string): int? { return text.toInt() }
fn number(text: string): Result<int> {
  let n = text.toInt() else { return Err(Error("not a number: ${text}")) }
  return Ok(n)
}
fixture log(): MutList<string> {
  let it: MutList<string> = MutList.empty()
  provide it
}
test "ages" {
  cases {
    text | want
    "41" | 41
    "x"  | 3
    "7"  | None
    "8"  | 8
    "9"  | 10
  }
  assert parseAge(text) == want
}
test "one column" {
  cases {
    n: i64
    1
    2
    3
  }
  assert n * 2 != 4
}
test "an error ends it" {
  cases {
    text | want
    "1"  | 1
    "x"  | 2
    "3"  | 4
  }
  let n = try number(text)
  assert n == want
}
test "a skip ends it" {
  cases {
    n
    1
    2
    3
  }
  if n == 2 { skip "no twos" }
  assert n == 3
}
test "each row" {
  cases {
    word | size
    "a"  | 1
    "bc" | 3
    "d"  | 1
  }
  let seen = try use(log)
  defer seen.push(word)
  if word == "d" { continue }
  assert word.length == size && seen.length < 2
}
test "passes" {
  cases {
    a | b
    1 | 1
  }
  assert a == b
}
`}})
	code, output := sloppy_in(".", "test", "--sanitize", dir)
	testing.expectf(t, code == 1, "exit %d:\n%s", code, output)
	wanted := []string {
		"a.slop:19: assertion failed: parseAge(text) == want\n  left:  None\n  right: Some(3)\n  case:  text = \"x\", want = Some(3)\nbuild/cases_test/a.slop:19: assertion failed: parseAge(text) == want\n  left:  Some(7)\n  right: None\n  case:  text = \"7\", want = None\nbuild/cases_test/a.slop:19: assertion failed: parseAge(text) == want\n  left:  Some(9)\n  right: Some(10)\n  case:  text = \"9\", want = Some(10)\nbuild/cases_test/a.slop:28: assertion failed: n * 2 != 4\n  left:  4\n  right: 4\n  case:  n = 2\n",
		// What ends a test in a loop ends it here: the rows after an error or a `skip` don't run.
		"a.slop:37: test failed with an error: not a number: x\nbuild/cases_test/a.slop:48: assertion failed: n == 3\n  left:  1\n  right: 3\n  case:  n = 1\n",
		// The `defer` ran after the first row, and the fixture is the test's, so the second row sees what the first left. `continue` is the next row.
		"a.slop:60: assertion failed: word.length == size && seen.length < 2\n  word.length = 2\n  size = 3\n  case:  word = \"bc\", size = 3\n",
		"FAILED  ages\nFAILED  one column\nFAILED  an error ends it\nSKIP    a skip ends it: no twos\nFAILED  each row\nok      passes\n",
		"1 passed, 4 failed",
	}
	for want in wanted do testing.expectf(t, strings.contains(output, want), "wanted %q in:\n%s", want, output)
	testing.expectf(t, strings.count(output, "FAILED") == 4 && strings.count(output, "case:") == 6, "one line for a test, and one `case:` for a failing row:\n%s", output)
	_ = os.remove_all(dir)
}

// `check` has to say what `build` would, or it isn't much of a check.
@(test)
check_rejects_what_build_would :: proc(t: ^testing.T) {
	dir := "build/check_test"
	cases := [][2]string {
		// What a bound asks of a type is asked at the call.
		{"fn keyed<T: Ord>(xs: List<T>, key: fn(T): T): List<T> { return xs.sortedBy(key) }\nfn main() { print(\"${keyed([true], (b) => b)}\") }\n", "a.slop:2:22: error: `keyed` needs its `T` to have an order, and `bool` doesn't"},
		// Only found when a generic function is generated for a type.
		{"fn spawned<T>(x: T) { scope s { s.spawn(() => { let _ = x }) } }\nfn main() { spawned(MutList.empty<int>()) }\n", "this closure captures `x`, which here is `MutList<int>`"},
		// Neither call supplies both arguments. Only the one body made for both calls reaches `spawned`.
		{`fn spawned<T>(x: T) { scope s { s.spawn(() => { let _ = x }) } }
fn pair<T>(x: T, a: int? = None, b: int? = None) {
  let first = a else { return }
  let second = b else { return }
  print("${first + second}")
  spawned(x)
}
fn main() { pair(MutList.empty<int>(), a: 1); pair(MutList.empty<int>(), b: 2) }
`, "this closure captures `x`, which here is `MutList<int>`"},
		// The only call is in what a failed assertion shows of a local it borrowed.
		{"type Box<T> = { v: T }\nfn spawned<T>(x: T) { scope s { s.spawn(() => { let _ = x }) } }\nfn Box.toString(self): string { spawned(self.v); return \"\" }\nfn ok<T>(x: Box<T>): bool { return true }\nfn main() { let box = Box { v: MutList.empty<int>() }; assert ok(box) }\n", "this closure captures `x`, which here is `MutList<int>`"},
		// The same for what a generic function or a generic type's method makes into a plain interface's value.
		{"interface Bump { fn bump(self): int }\ntype Box<T>: Bump = { v: T }\nfn Box.bump(self): int { return 0 }\nfn wrap<T>(v: T): Bump { return Box { v: v } }\nfn main() { let _ = wrap(MutList.empty<int>()) }\n", "a.slop:4:33: error: `Box<MutList<int>>` can't be a `Bump` here: its field `v` is `MutList<int>`, which can change"},
		{"interface Bump { fn bump(self): int }\ntype Box<T>: Bump = { v: T }\nfn Box.bump(self): int { return 0 }\nfn Box.boxed(self): Bump { return self }\nfn main() { let _ = Box { v: MutList.empty<int>() }.boxed() }\n", "a.slop:4:35: error: `Box<MutList<int>>` can't be a `Bump` here"},
		// Discarding a local on its last use still converts it to the type written.
		{"interface Bump { fn bump(self): int }\ntype Box<T>: Bump = { v: T }\nfn Box.bump(self): int { return 0 }\nfn wrap<T>(v: T) { let x = Box { v: v }; let _: Bump = x }\nfn main() { wrap(MutList.empty<int>()) }\n", "`Box<MutList<int>>` can't be a `Bump` here"},
		// Said at the program's own call, and not in the prelude, when it's only found in what the prelude has the code generator write.
		{"import std/tasks { Weak }\nfn weakOf<T>(x: T): Weak<T> { return Weak.new(x) }\nfn main() { let _ = weakOf(1) }\n", "a.slop:2:38: error: a `Weak` can only refer to an object, and `int` isn't one"},
		// The same, in code that only tests reach.
		{"fn keyed<T: Ord>(xs: List<T>, key: fn(T): T): List<T> { return xs.sortedBy(key) }\ntest \"x\" { assert keyed([true], (b) => b).length == 1 }\n", "`keyed` needs its `T` to have an order, and `bool` doesn't"},
		// And one only the code generator finds, in a package with no `main`, whose test program has tasks from the start, as it's built.
		{"fn spawned<T>(x: T) { scope s { s.spawn(() => { let _ = x }) } }\ntest \"x\" { spawned(MutList.empty<int>()) }\n", "this closure captures `x`, which here is `MutList<int>`"},
	}
	for c_ in cases {
		write_program(t, dir, {{"a.slop", c_[0]}})
		code, output := sloppy_in(dir, "check", ".")
		testing.expectf(t, code == 1 && strings.contains(output, c_[1]), "%s\nexit %d:\n%s", c_[0], code, output)
		code_build, output_build := sloppy_in(dir, "emit-c", ".")
		if strings.contains(c_[0], "fn main") do testing.expectf(t, code_build == 1 && strings.contains(output_build, c_[1]), "emit-c, exit %d:\n%s", code_build, output_build)
	}
	// And nothing more: code nothing reaches, and a file that isn't a program yet, are still fine.
	write_program(t, dir, {{"a.slop", "fn keyed<T: Ord>(xs: List<T>, key: fn(T): T): List<T> { return xs.sortedBy(key) }\n"}})
	code, output := sloppy_in(dir, "check", ".")
	testing.expectf(t, code == 0, "exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
}

@(test)
tests_can_be_picked_by_name :: proc(t: ^testing.T) {
	dir := "build/only_test"
	write_program(t, dir, {{"a.slop", "test \"apple pie\" { assert true }\ntest \"apple tart\" { assert true }\ntest \"pear\" { assert false }\n"}})
	code, output := sloppy_in(dir, "test", "--only", "apple", ".")
	testing.expectf(t, code == 0 && strings.contains(output, "2 passed, 0 failed") && !strings.contains(output, "pear"), "exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "test", ".")
	testing.expectf(t, code == 1 && strings.contains(output, "2 passed, 1 failed"), "exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "test", "--only", "plum", ".")
	testing.expectf(t, code == 1 && strings.contains(output, "no test has `plum` in its name"), "exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
}

// `--jobs` spreads a package's tests over copies of its test program, each test run once, with one total. More copies than tests is
// fine, and a failure in any copy fails the run.
@(test)
tests_can_run_in_several_processes :: proc(t: ^testing.T) {
	dir := "build/jobs_test"
	write_program(t, dir, {{"a.slop", "test \"one\" { assert true }\ntest \"two\" { assert true }\ntest \"three\" { assert false }\ntest \"four\" { assert true }\ntest \"five\" { assert true }\n"}})
	for jobs in ([]string{"2", "3", "8"}) {
		code, output := sloppy_in(dir, "test", "--jobs", jobs, ".")
		ok := code == 1 && strings.count(output, "4 passed, 1 failed") == 1 && strings.count(output, "passed,") == 1 && strings.count(output, "FAILED  three") == 1
		for name in ([]string{"one", "two", "four", "five"}) do ok = ok && strings.count(output, fmt.tprintf("ok      %s\n", name)) == 1
		testing.expectf(t, ok, "--jobs %s, exit %d:\n%s", jobs, code, output)
	}
	write_program(t, dir, {{"a.slop", "test \"one\" { assert true }\ntest \"two\" { assert true }\n"}})
	code, output := sloppy_in(dir, "test", "--jobs", "2", ".")
	testing.expectf(t, code == 0 && strings.contains(output, "2 passed, 0 failed"), "exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
}

// An `assert` that isn't in a test's own body unwinds like a panic, so a test whose closure checks something fails, and the next one runs.
// A UI test's steps are in one, as the scope around an app's tasks is.
@(test)
an_assert_in_a_closure_fails_only_its_test :: proc(t: ^testing.T) {
	dir := "build/assert_closure_test"
	write_program(t, dir, {{"a.slop", "fn around(body: fn(int)) {\n  scope s {\n    s.spawn(() => {})\n    body(3)\n  }\n}\n\ntest \"inside\" {\n  around(n => {\n    assert n == 4\n  })\n  print(\"not reached\")\n}\n\ntest \"after\" { assert true }\n"}})
	code, output := sloppy_in(dir, "test", ".")
	testing.expectf(t, code == 1 && strings.contains(output, "FAILED  inside") && strings.contains(output, "ok      after") && strings.contains(output, "1 passed, 1 failed") && strings.contains(output, "left:  3") && !strings.contains(output, "not reached"), "exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
}

// `--bench` and `--counters` measure the program as it ships, so a test program for them has tasks only where the program needs them, as it did
// before every test program had them. Said by the test program that's built, which the cache keeps: the scheduler's name or its own words
// are in it only if it's linked. Held on the C path: a strict build's test program has tasks however it's run, as its `assert` and `bench` are lowered
// through them (round 52).
MEASURED_WITH_TASKS :: "a strict test program has tasks for `--bench` and `--counters` too"

@(test)
measuring_tests_leave_tasks_out :: proc(t: ^testing.T) {
	on_the_c_path(MEASURED_WITH_TASKS)
	env, cache := fresh_cache("measured_tests")
	dir := "build/measured_tests"
	write_program(t, dir, {{"a.slop", "fn add(a: int, b: int): int { return a + b }\ntest \"adds\" {\n  bench() { let _ = add(1, 2) }\n  assert add(1, 2) == 3\n}\n"}})
	has_tasks :: proc(t: ^testing.T, env: []string, cache: string, dir: string, flag: string) -> bool {
		_ = os.remove_all(fmt.aprintf("%s/sloppy", cache))
		command := make([dynamic]string)
		append(&command, "build/sloppy", "test")
		if flag != "" do append(&command, flag)
		append(&command, dir)
		state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = command[:], env = env})
		testing.expectf(t, state.exit_code == 0, "%s: exit %d:\n%s%s", flag, state.exit_code, string(stdout), string(stderr))
		for file in cache_entries(cache) {
			if !strings.contains(file.fullpath, "/programs/") || file.type != .Regular || strings.contains(file.name, ".") || .Execute_User not_in file.mode do continue
			program, _ := os.read_entire_file(file.fullpath, context.allocator)
			// The scheduler's symbol, where symbols are kept, and what it says of a deadlock, which a stripped program keeps.
			return strings.contains(string(program), "sl_scope_new") || strings.contains(string(program), "deadlock: every task is waiting")
		}
		testing.expectf(t, false, "%s: no test program in the cache:\n%s%s", flag, string(stdout), string(stderr))
		return false
	}
	for flag in ([]string{"--bench", "--counters"}) {
		testing.expectf(t, !has_tasks(t, env, cache, dir, flag), "%s: the test program has tasks", flag)
	}
	testing.expectf(t, has_tasks(t, env, cache, dir, ""), "a test program that doesn't measure has tasks")
	_ = os.remove_all(cache)
	_ = os.remove_all(dir)
}

// A generic function's parameter that's `None` unless it's given, which no call gives, and that a `let ... else` is on, isn't in the C at all:
// the function is made without it (`without_params`), and the `let ... else` is its `else`. One a call gives, or a function's value could, is
// a parameter, which is `None` to the C compiler only where nothing gives it (`emit_unasked`). That they're given the right values is
// `tests/run/unasked_parameters.slop` and `tests/run/left_out_parameters.slop`.
@(test)
a_parameter_no_call_gives_is_a_constant :: proc(t: ^testing.T) {
	dir := "build/unasked_fold_test"
	write_program(t, dir, {{"a.slop", `import std/json

type Order: Marshal = { orderId: int }

fn first<T>(x: T, extra: T? = None): T {
  let e = extra else { return x }
  return e
}

fn second<T>(x: T, extra: T? = None): T {
  let e = extra else { return x }
  return e
}

fn third<T>(x: T, extra: T? = None): T {
  let e = extra else { return x }
  return e
}

fn main() {
  print(json.write(json.Value.of(Order { orderId: 1 })))
  let f: fn(int, int?): int = third
  print("${first(1)} ${second(2, extra: Some(3))} ${f(4, None)}")
}
`}})
	code, output := sloppy_in(dir, "emit-c", "a.slop")
	testing.expectf(t, code == 0, "exit %d:\n%s", code, output)
	for name in ([]string{"of", "first"}) {
		made := ""
		for line in strings.split_lines(output) do if strings.has_prefix(line, "static ") && strings.contains(line, fmt.tprintf("_f_%s(", name)) && strings.has_suffix(line, ";") do made = line
		testing.expectf(t, made != "" && strings.count(made, " sl_a") == 1 && !strings.contains(output, fmt.tprintf("_f_%s_given1", name)), "`%s` should be made without the `None` no call gives: %q", name, made)
	}
	for name in ([]string{"second", "third"}) {
		testing.expectf(t, strings.contains(output, fmt.tprintf("_f_%s_given1 = 1 }};", name)), "`%s` is given its parameter, by a call or as a function's value", name)
	}
	code, output = sloppy_in(dir, "run", "a.slop")
	testing.expectf(t, code == 0 && output == "{\"orderId\":1}\n1 3 4\n", "exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
}

// The same in a test program whose tests use no tasks of their own, for an `assert`, a `snapshot` and a panic in whatever a test calls: each fails
// its test, says what it would have, and the tests after it run. What each function held on the way out is released, so nothing leaks.
@(test)
a_failure_in_what_a_test_calls_fails_only_that_test :: proc(t: ^testing.T) {
	dir := "build/helper_failure_test"
	write_program(t, dir, {{"a.slop", `import std/test

type Box = { items: List<string> }

fn Box.check(self) {
  assert self.items.length == 0
}

test fn holds(n: int) {
  let names = ["a", "b", "c"].map(s => "${s}${n}")
  assert names.map(s => s.upper()).length == n
}

test fn panics(n: int): int {
  let kept = ["x", "y"].map(s => "${s}${n}")
  if n > 1 {
    panic("too big: ${kept.length}")
  }
  return kept.length
}

test fn differs() {
  test.snapshot("kept", ["one", "two"].join("\n"))
}

test "a helper" {
  let held = ["p", "q"].map(s => "${s}!")
  holds(held.length)
}

test "a closure" {
  let check = (n: int) => {
    assert n == 0
  }
  check(3)
}

test "a method" {
  Box { items: ["z"] }.check()
}

test "a panic" {
  assert panics(5) == 2
}

test "a snapshot" {
  differs()
}

test "a table" {
  cases {
    n
    3
    1
  }
  holds(n)
}

test "with a timeout" (timeout: "30s") {
  holds(1)
}

test fn made(): string {
  defer holds(2)
  return "a".upper()
}

test "a defer" {
  assert made() == "A"
}

test "the last" {
  assert 1 + 1 == 2
}
`}, {"snapshots/a/kept.txt", "one\nthree\n"}})
	environ, _ := os.environ(context.allocator)
	env := make([dynamic]string)
	append(&env, ..environ)
	append(&env, "SLOPPY_CHECK_LEAKS=1")
	cwd, _ := os.get_working_directory(context.allocator)
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {fmt.aprintf("%s/build/sloppy", cwd), "test", "--sanitize", dir}, env = env[:]})
	output := strings.concatenate({string(stdout), string(stderr)})
	testing.expectf(t, state.exit_code == 1 && strings.contains(string(stdout), "FAILED  a helper\nFAILED  a closure\nFAILED  a method\nFAILED  a panic\nFAILED  a snapshot\nFAILED  a table\nFAILED  with a timeout\nFAILED  a defer\nok      the last\n1 passed, 8 failed\n"), "exit %d:\n%s", state.exit_code, output)
	for want in ([]string{"a.slop:11: assertion failed: names.map(s => s.upper()).length == n\n  left:  3\n  right: 2\n", "a.slop:6: assertion failed: self.items.length == 0", "a.slop:17: panic: too big: 2", "the snapshot `kept` differs", "  right: 1\n"}) {
		testing.expectf(t, strings.contains(output, want), "wanted %q in:\n%s", want, output)
	}
	// Nothing was left behind, which under ASan the exit code doesn't say.
	testing.expectf(t, !strings.contains(output, "leaked") && !strings.contains(output, "LeakSanitizer"), "a leak:\n%s", output)
	// What failed has been said, and isn't said again as a panic.
	testing.expectf(t, !strings.contains(output, "an assertion failed") && !strings.contains(output, "a snapshot differs"), "said twice:\n%s", output)
	code, shared := sloppy_in(".", "test", "--jobs", "3", dir)
	testing.expectf(t, code == 1 && strings.contains(shared, "1 passed, 8 failed\n") && strings.count(shared, "FAILED  ") == 8, "--jobs 3, exit %d:\n%s", code, shared)
	machine_output: string
	code, machine_output = sloppy_in(".", "test", "--machine", dir)
	testing.expectf(t, code == 1 && strings.count(machine_output, "test\tfail\t") == 8 && strings.contains(machine_output, "test\tpass\tthe last\t") && strings.has_suffix(machine_output, "summary\t1\t8\t1\t0\n"), "--machine, exit %d:\n%s", code, machine_output)
	_ = os.remove_all(dir)
}

@(test)
check_can_answer_for_an_editor :: proc(t: ^testing.T) {
	dir := "build/machine_test"
	write_program(t, dir, {{"a.slop", "fn f(): int {\n  return \"a\\\"b\"\n}\n"}})
	whole, _ := absolute_path(dir, context.allocator)
	code, output := sloppy_in(dir, "check", "--machine", "a.slop")
	testing.expect_value(t, code, 1)
	testing.expect_value(t, strings.trim_right(output, "\n"), fmt.aprintf("error\t%s/a.slop\t2\t10\t6\tthis return: expected `int`, but this is `string`\t\twrong-type\t\t", whole))
	write_program(t, dir, {{"a.slop", "fn f(): int { return 1 }\n"}})
	code, output = sloppy_in(dir, "check", "--machine", "a.slop")
	testing.expect_value(t, code, 0)
	testing.expect_value(t, output, "")

	// A message's contents can't be mistaken for what separates fields and results.
	testing.expect_value(t, machine_text("a\tb\nc\\d\re"), "a\\tb\\nc\\\\d\\re")
	_ = os.remove_all(dir)
}

// An editor's unsaved text, which stands in for that one file only.
@(test)
stdin_can_stand_in_for_a_file :: proc(t: ^testing.T) {
	dir := "build/stdin_as_test"
	write_program(t, dir, {{"a.slop", "fn one(): int { return 1 }\n"}, {"b.slop", "fn main() { print(\"${one()}\") }\n"}})
	code, output := sloppy_with_input(dir, "fn one(): int { return \"unsaved\" }\n", "check", "--machine", "--stdin-as", "a.slop", ".")
	testing.expectf(t, code == 1 && strings.contains(output, "/a.slop\t1\t") && strings.contains(output, "expected `int`"), "exit %d:\n%s", code, output)
	code, output = sloppy_with_input(dir, "fn main() { print(\"${two()}\") }\n", "check", "--machine", "--stdin-as", "b.slop", ".")
	testing.expectf(t, code == 1 && strings.contains(output, "/b.slop\t1\t") && !strings.contains(output, "/a.slop"), "in the other file, for its line. exit %d:\n%s", code, output)
	code, output = sloppy_with_input(dir, "fn one(): int { return 2 }\n", "check", "--machine", "--stdin-as", "a.slop", ".")
	testing.expectf(t, code == 0 && output == "", "and all's well in what's not saved. exit %d:\n%s", code, output)
	saved, _ := os.read_entire_file(fmt.aprintf("%s/a.slop", dir), context.allocator)
	testing.expect_value(t, string(saved), "fn one(): int { return 1 }\n")
	_ = os.remove_all(dir)

	// A package is read twice (once to see what SQL a program has), and stdin only gives it once.
	write_program(t, dir, {{"sloppy.scoop", "source: \".\"\n"}, {"main.slop", "import lib\nfn main() { print(\"${lib.one()}\") }\n"}, {"lib/lib.slop", "pub fn one(): int { return 1 }\n"}})
	code, output = sloppy_with_input(dir, "pub fn one(): int { return \"unsaved\" }\n", "check", "--machine", "--stdin-as", "lib/lib.slop", ".")
	testing.expectf(t, code == 1 && strings.contains(output, "/lib/lib.slop\t1\t") && strings.contains(output, "expected `int`"), "in a package. exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
}

@(test)
tests_can_answer_for_an_editor :: proc(t: ^testing.T) {
	dir := "build/machine_tests"
	write_program(t, dir, {{"sloppy.scoop", ""}, {"a.slop", "test \"adds\" { assert 1 + 1 == 2 }\ntest \"says no\" {\n  print(\"on stdout\")\n  assert 1 == 2\n}\ntest \"last\" { assert true }\n"}})
	code, output := sloppy_in(dir, "test", "--machine", "a.slop")
	testing.expect_value(t, code, 1)
	lines := strings.split_lines(strings.trim_right(output, "\n"))
	testing.expectf(t, len(lines) == 4, "%d lines:\n%s", len(lines), output)
	if len(lines) == 4 {
		fields := strings.split(lines[0], "\t")
		testing.expectf(t, len(fields) == 5 && fields[0] == "test" && fields[1] == "pass" && fields[2] == "adds" && fields[4] == "", "%v", fields)
		fields = strings.split(lines[1], "\t")
		testing.expectf(t, len(fields) == 5 && fields[1] == "fail" && fields[2] == "says no" && strings.contains(fields[4], "on stdout\\n") && strings.contains(fields[4], "assertion failed: 1 == 2"), "%v", fields)
		testing.expectf(t, strings.has_prefix(lines[2], "test\tpass\tlast\t"), "what's after a failure still runs: %s", lines[2])
		testing.expect_value(t, lines[3], "summary\t2\t1\t1\t0")
	}

	// A panic fails only its test, with what the panic said, and the run goes on to its summary.
	write_program(t, dir, {{"sloppy.scoop", ""}, {"a.slop", "test \"fine\" { assert true }\ntest \"blows up\" { panic(\"no!\") }\ntest \"after\" { assert true }\n"}})
	code, output = sloppy_in(dir, "test", "--machine", "a.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "test\tfail\tblows up\t") && strings.contains(output, "no!") && strings.contains(output, "test\tpass\tafter\t") && strings.has_suffix(output, "summary\t2\t1\t1\t0\n"), "exit %d:\n%s", code, output)

	// A whole project: which package, each test, one summary, and a mistake in the same form as `check`'s.
	write_program(t, dir, {{"sloppy.scoop", ""}, {"a.slop", "test \"ok\" { assert true }\n"}})
	add_package(t, dir, "other", "test \"also\" { assert true }\n")
	code, output = sloppy_in(dir, "test", "--machine")
	testing.expectf(t, code == 0 && strings.contains(output, "package\t.\n") && strings.contains(output, "package\tother\n") && strings.has_suffix(output, "summary\t2\t0\t2\t0\n") && strings.count(output, "summary\t") == 1, "exit %d:\n%s", code, output)
	add_package(t, dir, "broken", "test \"bad\" { let x: int = \"a\"\n  assert x == 1 }\n")
	code, output = sloppy_in(dir, "test", "--machine")
	testing.expectf(t, code == 1 && strings.contains(output, "error\t") && strings.contains(output, "/broken/") && strings.has_suffix(output, "summary\t2\t0\t3\t1\n"), "exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
}

// These carry on to the next line looking for another item, and what's there might not be one, or anything else they could step past.
// Each used to fill memory for as long as it was left running. The limits make a mistake here fail this test and nothing worse.
@(test)
half_typed_code_doesnt_hang :: proc(t: ^testing.T) {
	dir := "build/half_typed_test"
	sources := []string {
		"fn f() {\n  let a = [1\n}\n",
		"fn f() {\n  g([1\n)\n}\n",
		"type A = { x: int }\nfn f(): A {\n  return A { x: 1\n)\n}\n",
		"type A = { x: int }\nfn f(a: A): A {\n  return a with { x: 1\n)\n}\n",
		"type A = {\n  x: int\n  1\n}\n",
		"type A =\n  | B {\n  x: int\n  1\n  }\n",
		"type A = { x: int }\nfn f(a: A): int {\n  return match a {\n    A {\n      x\n      1\n    } => 1\n  }\n}\n",
		"fn f() {\n  let a = [Item { n: 1 }.5\n}\n",
	}
	for source in sources {
		write_program(t, dir, {{"a.slop", source}})
		script := fmt.aprintf("ulimit -v 2000000; exec timeout -s KILL 10 build/sloppy check %s/a.slop", dir)
		state, _, stderr, _ := exec_through_signals(os.Process_Desc{command = {"sh", "-c", script}})
		testing.expectf(t, state.exit_code == 1 && strings.contains(string(stderr), "error:"), "%s\nexit %d:\n%s", source, state.exit_code, string(stderr))
	}
	_ = os.remove_all(dir)
}

// A panic while showing the error is the only panic. It used to go on and report a second one, with half a message.
@(test)
a_panic_inside_expect_is_the_only_one :: proc(t: ^testing.T) {
	dir := "build/expect_test"
	write_program(t, dir, {{"a.slop", `import std/tasks { catchPanic }

type Boom = { why: string }
fn Boom.toString(self): string {
  panic("showing it")
  return ""
}
fn main() {
  let bad: Result<int, Boom> = Err(Boom { why: "x" })
  print(debug(catchPanic(() => bad.expect("reading"))))
}
`}})
	binary := fmt.aprintf("%s/run", dir)
	code, output := sloppy_in(".", "build", "--sanitize", "-o", binary, dir)
	testing.expectf(t, code == 0, "didn't build:\n%s", output)
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {binary}})
	testing.expectf(t, state.exit_code == 0 && strings.trim_space(string(stdout)) == `Err("showing it")`, "exit %d: %s", state.exit_code, string(stdout))
	testing.expectf(t, strings.count(string(stderr), "panic:") == 1, "one panic, but:\n%s", string(stderr))
	_ = os.remove_all(dir)
}

// The error is about what the calling line asked for, whether the function is written in C or in the prelude.
@(test)
scanning_panics_name_the_line :: proc(t: ^testing.T) {
	dir := "build/scanning_panic_test"
	lines := []string{`print("${"é".charAt(1)}")`, `print("${"é".byteAt(9)}")`, `for c in "é".chars(from: 1) { print("${c}") }`, `for c in "é".chars(from: 9) { print("${c}") }`, `print("${"é".toBytes().at(9)}")`}
	wants := []string{"in the middle of a character", "out of range", "in the middle of a character", "out of range", "out of range"}
	for line, i in lines {
		write_program(t, dir, {{"a.slop", fmt.aprintf("fn main() {{\n  print(\"start\")\n  %s\n}}\n", line)}})
		code, output := sloppy_in(".", "run", dir)
		testing.expectf(t, code != 0 && strings.contains(output, "a.slop:3: panic:") && strings.contains(output, wants[i]), "%s:\nexit %d: %s", line, code, output)
		_ = os.remove_all(dir)
	}
}

// The line that called it is blamed, not the prelude line that noticed. What it runs in between sets where it is too.
@(test)
an_atoms_panics_name_the_line_that_called_it :: proc(t: ^testing.T) {
	dir := "build/atom_panic_test"
	lines := []string{"a.update(n => {\n    a.set(1)\n    n\n  })", "let _ = a.modify(n => {\n    a.set(1)\n    print(\"é\".slice(0, to: 2))\n    (n, n)\n  })", "a.update(n => {\n    print(\"é\".slice(0, to: 2))\n    sleep(Duration.millis(1))\n    n\n  })", "let _ = a.modify(n => {\n    sleep(Duration.millis(1))\n    (n, n)\n  })", "a.update(n => {\n    a.update(m => {\n      a.set(2)\n      m\n    })\n    n\n  })"}
	wants := []string{"changed while", "changed while", "can't give way", "can't give way", "changed while"}
	for line, i in lines {
		write_program(t, dir, {{"a.slop", "fn other() { }\n"}, {"b.slop", fmt.aprintf("import std/tasks {{ Atom }}\n\nfn main() {{\n  let a = Atom.new(0)\n  %s\n}}\n", line)}})
		code, output := sloppy_in(".", "run", dir)
		testing.expectf(t, code != 0 && strings.contains(output, wants[i]), "%s:\nexit %d: %s", line, code, output)
		// The innermost `update` is what's being asked about, when there's one in another.
		at := i == 4 ? "b.slop:6: panic:" : "b.slop:5: panic:"
		testing.expectf(t, strings.contains(output, at) && !strings.contains(output, "<prelude>") && !strings.contains(output, "Atom.update:"), "%s:\nwanted %s and got: %s", line, at, output)
		_ = os.remove_all(dir)
	}
}

// A prelude function written in Sloppy, or one in C that panics in the runtime, names the line that called it, as `<prelude>:N` and a function's
// own name are nowhere a user can look.
@(test)
a_prelude_functions_panics_name_the_line_that_called_it :: proc(t: ^testing.T) {
	dir := "build/prelude_panic_test"
	write_program(t, dir, {{"a.slop", `import std/tasks { Cancel, Weak }

type User = { tags: List<string> }
type Keeper = { s: Scope }
fn keep(): Keeper {
  scope s { return Keeper { s } }
}

fn main(args: List<string>) {
  let what = args.first() ?? ""
  let big = args.length + 9223372036854775806
  if what == "item" {
    let u: User? = User { tags: ["a"] }
    print(u?.tags[args.length] ?? "none")
  } else if what == "channel" {
    let _: Channel<int> = Channel.bounded(args.length - 1)
  } else if what == "spawn" {
    keep().s.spawn(() => print("never"))
  } else if what == "seconds" {
    let _ = Duration.seconds(big)
  } else if what == "millis" {
    let _ = Duration.millis(big)
  } else if what == "weak" {
    let ch: Channel<fn(): string> = Channel.bounded(4)
    let target = "a heap string ${big}"
    let w = Weak.new(target)
    scope s {
      let t = s.parallel(() => {
        let f = ch.recv() else { return "" }
        return f()
      })
      ch.send(() => w.get() ?? "gone")
      print(t.wait())
    }
    print(target)
  }
}
`}})
	defer os.remove_all(dir)
	binary := fmt.aprintf("%s/run", dir)
	code, output := sloppy_in(".", "build", "--sanitize", "-o", binary, dir)
	testing.expectf(t, code == 0, "didn't build:\n%s", output)
	cases := [][3]string{{"item", "14", "out of range"}, {"channel", "16", "at least 1"}, {"spawn", "18", "already ended"}, {"seconds", "20", "overflow"}, {"millis", "22", "overflow"}, {"weak", "32", "can't go to another core"}}
	for c in cases {
		state, _, stderr, _ := exec_through_signals(os.Process_Desc{command = {binary, c[0]}})
		testing.expectf(t, state.exit_code == 101 && strings.contains(string(stderr), fmt.tprintf("a.slop:%s: panic:", c[1])) && strings.contains(string(stderr), c[2]), "%s: wanted line %s and %q, and got exit %d: %s", c[0], c[1], c[2], state.exit_code, string(stderr))
	}
}

// In a test, `callerName()` is the test's name, and a `test fn` helper that calls `panicAtCaller` names the test's line, which is what an
// assertion helper of a user's own wants: `tests/run/callers_package` has one in a package.
@(test)
a_tests_helpers_name_the_tests_line :: proc(t: ^testing.T) {
	dir := "build/caller_in_test_test"
	write_program(t, dir, {{"a.slop", `fn named(name: string = callerName()): string { return name }
test fn expectSmall(n: int) {
  if n > 9 { panicAtCaller("${n} isn't small") }
}

test "names the test it's in" {
  assert named() == "names the test it's in"
  let f = () => named()
  assert f() == "names the test it's in"
  expectSmall(1)
}

test "a helper names the test's line" {
  expectSmall(10)
}
`}})
	defer os.remove_all(dir)
	code, output := sloppy_in(".", "test", "--sanitize", dir)
	testing.expectf(t, code == 1 && strings.contains(output, "ok      names the test it's in") && strings.contains(output, "a.slop:14: panic: 10 isn't small") && strings.contains(output, "1 passed, 1 failed"), "exit %d:\n%s", code, output)
}

// A query's function is generated from text nobody sees, so a panic in one names its query, in whichever file of a directory that's in.
@(test)
a_panic_for_a_query_names_the_query :: proc(t: ^testing.T) {
	dir := "build/query_panic_test"
	schema := "schema sqlite {\n  create table notes (id integer primary key, body text unique not null);\n}\n"
	first := "// first\n\n\n\n\n\n\n\n\nfn before() { }\n"
	second := "import std/sql { Db }\nfn add(db: Db, body: string) {\n  let _ = db.sql { insert into notes (body) values (${body}) }\n}\nfn main() { add(Db.open(\":memory:\").expect(\"it opens\"), \"a\") }\n"
	write_program(t, dir, {{"a.slop", first}, {"b.slop", schema}, {"c.slop", second}})
	defer os.remove_all(dir)
	code, output := sloppy_in(".", "emit-c", dir)
	testing.expectf(t, code == 0, "exit %d: %s", code, output)
	testing.expectf(t, strings.contains(output, `c.slop:3", "sl_sqlite_error_state returned NULL`), "the query's own line, and nothing else, should be what it names")
	at := strings.index(output, "sl_sqlite_error_message returned NULL")
	for at >= 0 {
		line := output[strings.last_index(output[:at], "\n") + 1:at]
		testing.expectf(t, strings.contains(line, "c.slop:3") || strings.contains(line, "<sql sqlite>"), "it names: %s", line)
		next := strings.index(output[at + 1:], "sl_sqlite_error_message returned NULL")
		at = next < 0 ? -1 : at + 1 + next
	}
}

// A top-level `let` that calls something costs only where it's reached. One that nothing uses leaves the C as it was, apart from how its names are
// numbered, and one that's used is a static, a function that fills it, one call before `main` and the walk that makes it immortal, with no scheduler.
@(test)
top_level_calls_cost_nothing_unless_reached :: proc(t: ^testing.T) {
	dir := "build/top_level_calls"
	program := "type Point = { x: int, y: int }\nlet ORIGIN = Point { x: 0, y: 0 }\nfn far(p: Point): int { return p.x + p.y }\nfn main() { print(\"${far(ORIGIN)}\") }\n"
	write_program(t, dir, {{"a.slop", program}})
	code, without := sloppy_in(".", "emit-c", dir)
	testing.expectf(t, code == 0, "exit %d:\n%s", code, without)
	write_program(t, dir, {{"a.slop", program}, {"b.slop", "fn load(): Point { return Point { x: 1, y: 2 } }\nlet LOADED = load()\npub let DOUBLED: List<int> = [1, 2].map(n => n * 2)\n"}})
	code2, unreached := sloppy_in(".", "emit-c", dir)
	testing.expectf(t, code2 == 0, "exit %d:\n%s", code2, unreached)
	testing.expectf(t, c_without_positions(without) == c_without_positions(unreached), "a let nothing reaches changed the C:\n%s", unreached)
	testing.expectf(t, !strings.contains(without, "sl_start_lets") && !strings.contains(without, "sl_immortal") && !strings.contains(without, "sl_share_types"), "nothing to start:\n%s", without)

	write_program(t, dir, {{"a.slop", strings.concatenate({program, "fn more() { print(\"${far(LOADED)} ${DOUBLED}\") }\n"})}, {"b.slop", "fn load(): Point { return Point { x: 1, y: 2 } }\nlet LOADED = load()\npub let DOUBLED: List<int> = [1, 2].map(n => n * 2)\n"}})
	code3, reached := sloppy_in(".", "emit-c", dir)
	testing.expectf(t, code3 == 0, "exit %d:\n%s", code3, reached)
	testing.expectf(t, c_without_positions(without) == c_without_positions(reached), "what `main` doesn't reach isn't there, whatever else uses it:\n%s", reached)

	write_program(t, dir, {{"a.slop", strings.concatenate({strings.trim_suffix(program, "}\n"), "; print(\"${far(LOADED)} ${DOUBLED}\") }\n"})}, {"b.slop", "fn load(): Point { return Point { x: 1, y: 2 } }\nlet LOADED = load()\npub let DOUBLED: List<int> = [1, 2].map(n => n * 2)\n"}})
	code4, used := sloppy_in(".", "emit-c", dir)
	testing.expectf(t, code4 == 0, "exit %d:\n%s", code4, used)
	main_at := strings.index(used, "int main(int argc")
	testing.expectf(t, main_at >= 0 && strings.has_prefix(used[main_at:], "int main(int argc, char **argv) {\n  sl_start_lets();\n"), "`main` starts them first:\n%s", used)
	testing.expectf(t, strings.count(used, "static SlUnit start_let_") == 4 && strings.count(used, "sl_immortal_begin();") == 2, "one function each, and each made immortal:\n%s", used)
	testing.expectf(t, !strings.contains(used, "SLOPPY_USES_TASKS"), "and no scheduler:\n%s", used)
	code5, output := sloppy_in(".", "run", dir)
	testing.expectf(t, code5 == 0 && strings.trim_space(output) == "0\n3 [2, 4]", "exit %d:\n%s", code5, output)
	_ = os.remove_all(dir)
}

// What `import std/notify` keeps in the engines' headers is behind `SLOPPY_USES_NOTIFY`, which only a program that imports it defines. Its globals are
// `weak`, which the linker keeps whether or not anything uses them, so without that every program with a database would carry them.
@(test)
notify_costs_nothing_unless_imported :: proc(t: ^testing.T) {
	dir := "build/notify_unless_imported"
	body := "import std/sql { Db, DbError }\nschema sqlite {}\nfn main(): Result<void, DbError> {\n  let db = try Db.open(\":memory:\")\n  try db.transaction(() => {\n    let _ = try db.sql { select 1 as one }\n    return Ok()\n  })\n  return Ok()\n}\n"
	write_program(t, dir, {{"a.slop", body}})
	code, without := sloppy_in(".", "emit-c", dir)
	testing.expectf(t, code == 0, "exit %d:\n%s", code, without)
	testing.expectf(t, !strings.contains(without, "SLOPPY_USES_NOTIFY") && !strings.contains(without, "_notify_"), "a program that doesn't import it has none of it:\n%s", without)
	write_program(t, dir, {{"a.slop", strings.concatenate({"import std/notify\n", body, "type Posted: Marshal = { id: int }\nlet POSTED: notify.Topic<Posted> = notify.Topic { name: \"posted\" }\nfn post(db: Db): Result<void, DbError> { return notify.publish(db, POSTED, Posted { id: 1 }) }\n"})}})
	code2, with := sloppy_in(".", "emit-c", dir)
	testing.expectf(t, code2 == 0, "exit %d:\n%s", code2, with)
	at, first := strings.index(with, "#define SLOPPY_USES_NOTIFY\n"), strings.index(with, "#include")
	testing.expectf(t, at >= 0 && at < first, "one that does defines it before any header:\n%s", with)
	// Everything of it in each header comes after the line that asks for the definition.
	for header in ([]struct { text, asks: string, own: []string }{
		{RUNTIME_SQLITE_H, "#ifdef SLOPPY_USES_NOTIFY\n", {"sl_sqlite_notify_", "sl_sqlite_pending", "sl_sqlite_port", "sl_sqlite_heard", "SlSqlitePending", "SlSqlitePort"}},
		{RUNTIME_PG_H, "#if defined(SLOPPY_USES_TASKS) && defined(SLOPPY_USES_NOTIFY)\n", {"sl_pg_notify_", "sl_pg_heard", "sl_pg_queue_used", "sl_pg_listen", "sl_pg_hear("}},
	}) {
		from := strings.index(header.text, header.asks)
		testing.expectf(t, from >= 0, "the header asks with %s", header.asks)
		if from < 0 do continue
		for name in header.own do testing.expectf(t, !strings.contains(header.text[:from], name), "%s is before %s", name, strings.trim_space(header.asks))
	}
	_ = os.remove_all(dir)
}

// However many times it's used, there's one copy, made before the program starts, and using it allocates nothing.
@(test)
literal_data_is_laid_out_once :: proc(t: ^testing.T) {
	dir := "build/constant_test"
	write_program(t, dir, {{"a.slop", `type Style = { size: int, name: string }
let WORDS = ["fn", "let"]
let STYLE = Style { size: 1, name: "a" }
fn one(): int { return WORDS.length + STYLE.size }
fn two(): int { return WORDS.length + STYLE.size }
fn main() {
  for _ in 0..3 { print("${one() + two()} ${WORDS[0]} ${STYLE.name}") }
}
`}})
	code, output := sloppy_in(".", "emit-c", dir)
	testing.expectf(t, code == 0, "exit %d:\n%s", code, output)
	testing.expectf(t, strings.count(output, "static sl_T") >= 2 && strings.count(output, "items_") == 2, "the list's items should be declared and used once:\n%s", output)
	main_at := strings.index(output, "f_main(void) {")
	testing.expect(t, main_at >= 0)
	testing.expectf(t, !strings.contains(output[main_at:], "list_push_") && !strings.contains(output[main_at:], "sl_alloc(sizeof(sl_T"), "using it shouldn't build anything:\n%s", output[main_at:])
	_ = os.remove_all(dir)
}

// A path written out with every step known when the program is built is laid out once, as a constant is, so making one, however often,
// allocates nothing. The same path written twice is one, a generic function's has one for each type it's given, sharing their steps, and one
// with a step worked out when the program runs is built where it's reached.
@(test)
a_path_written_out_is_laid_out_once :: proc(t: ^testing.T) {
	dir := "build/constant_paths"
	write_program(t, dir, {{"a.slop", `import std/format { Located }
type Line = { quantity: int }
type Order = { total: int, lines: List<Line> }
type Box<T> = { inner: T, n: int }
fn inBox<T>(): string { return "${@Box<T>.n}" }
fn at(i: int): string { return "${@Order.lines[i].quantity}" }
fn main() {
  for _ in 0..3 {
    let a: Located<Order, int> = @Order.lines[2].quantity
    let b: Located<Order, int> = @Order.lines[2].quantity
    print("${a == b} ${@Order.total} ${@Order.lines[2].quantity}")
  }
  print("${at(1)} ${inBox<int>()} ${inBox<string>()}")
}
`}})
	code, output := sloppy_in(".", "emit-c", dir)
	testing.expectf(t, code == 0, "exit %d:\n%s", code, output)
	body :: proc(c, signature: string, from := 0) -> (string, int) {
		at := strings.index(c[from:], signature)
		if at < 0 do return "", -1
		at += from
		end := strings.index(c[at:], "\n}\n")
		return c[at:at + end], at + end
	}
	builds :: proc(text: string) -> bool {return strings.contains(text, "sl_alloc(sizeof(sl_T") || strings.contains(text, "list_new_")}
	main, found := body(output, "_f_main(void) {")
	testing.expectf(t, found >= 0 && !builds(main), "making a path shouldn't build anything:\n%s", main)
	first, after := body(output, "_f_inBox(void) {")
	second, _ := body(output, "_f_inBox(void) {", max(after, 0))
	testing.expectf(t, first != "" && second != "" && !builds(first) && !builds(second), "nor in a generic function:\n%s\n%s", first, second)
	at, _ := body(output, "_f_at(int64_t sl_a0) {")
	testing.expectf(t, strings.contains(at, "list_new_"), "a path with a step worked out when it runs is built there:\n%s", at)
	// One for each path, with the two of `inBox` sharing their list of steps.
	paths := 0
	lists := make(map[string]bool, context.temp_allocator)
	for line in strings.split_lines(output, context.temp_allocator) {
		if !strings.has_prefix(line, "static ") do continue
		steps := strings.index(line, ".f___steps = (&")
		if steps < 0 do continue
		paths += 1
		rest := line[steps + len(".f___steps = (&"):]
		lists[rest[:max(strings.index_byte(rest, ')'), 0)]] = true
	}
	testing.expectf(t, paths == 4 && len(lists) == 3, "%d paths and %d lists of steps, wanted 4 and 3:\n%s", paths, len(lists), output)
	_ = os.remove_all(dir)
}

// A function made from a query that's a template, as one with a `set ${...}` that takes a change is, is checked again for each change, in the
// text it was made in. Its positions are in that text, so read in the program's they could land anywhere: here on a `<`, which was taken for type
// arguments written in front of a `.`.
@(test)
a_query_made_for_each_change_is_read_in_its_own_text :: proc(t: ^testing.T) {
	dir := "build/set_template_text"
	program := `
import std/sql { Db, DbError }
import std/uuid { Uuid }

schema {
  create table cards (id uuid primary key, title text not null, done boolean not null);
}

type Card = { id: Uuid, title: string, done: bool }
type CardChange = changes Card { title, done }

fn change(db: Db, id: Uuid, change: CardChange): Result<Card?, DbError> {
  return db.sql<Card> { update cards set ${change} where id = ${id} returning id, title, done }
}

fn main() {
  let _ = change
}
`
	write_program(t, dir, {{"a.slop", fmt.aprintf("// %s%s", strings.repeat("<", 40000, context.temp_allocator), program)}})
	code, output := sloppy_in(".", "check", dir)
	testing.expectf(t, code == 0, "exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
}

// `test_sql.sh` runs these against PostgreSQL and isn't in the suite, so here each is only checked, which needs no server. `arrays.slop` stopped compiling
// when generated code's names for the standard library's packages became `$sqldecimal` and `$sqltime`, and nothing said so.
@(test)
the_sql_tests_check :: proc(t: ^testing.T) {
	for path in list_slop(TESTS_DIR + "/sql") {
		code, output := sloppy_in(".", "check", path)
		testing.expectf(t, code == 0, "%s: exit %d:\n%s", path, code, output)
	}
}

// A column bound to a type it can't be made of says what the column is as a program names it, whichever library's type that is: never a name
// generated code gives a library's package.
@(test)
a_columns_library_type_is_named_as_a_program_names_it :: proc(t: ^testing.T) {
	dir := "build/sql_shown_types"
	program := `
import std/sql { Db, DbError }

schema {
  create table ev (id int primary key, at timestamptz not null, day date not null, price numeric(10,2) not null);
}

type At(string)
type Day(int)
type Price(int)
column ev.at: At
column ev.day: Day
column ev.price: Price

fn main() {}
`
	write_program(t, dir, {{"a.slop", program}})
	code, output := sloppy_in(".", "check", dir)
	for said in ([]string{"`ev.at` is a `time.Instant`", "`ev.day` is a `time.PlainDate`", "`ev.price` is a `decimal.Decimal`"}) {
		testing.expectf(t, code == 1 && strings.contains(output, said), "no %s, exit %d:\n%s", said, code, output)
	}
	testing.expectf(t, !strings.contains(output, "$sql"), "a generated name:\n%s", output)
	_ = os.remove_all(dir)
}

// examples/spa needs Keycloak and PostgreSQL to run, which `test_spa.sh` starts, so here it's only checked: its server and the service that calls it.
@(test)
the_spa_example_checks :: proc(t: ^testing.T) {
	for path in ([]string{"../examples/spa", "../examples/spa/service.slop"}) {
		code, output := sloppy_in(".", "check", path)
		testing.expectf(t, code == 0, "%s: exit %d:\n%s", path, code, output)
		code, output = sloppy_in(".", "lint", path)
		testing.expectf(t, code == 0 && strings.trim_space(output) == "", "%s: lint says, with exit %d:\n%s", path, code, output)
	}
}

// The C of the first loop in a function's C, from its `for (` to the brace that closes it.
@(private = "file")
c_of_loop :: proc(function: string) -> string {
	start := strings.index(function, "for (")
	if start < 0 do return ""
	depth := 0
	for i in start ..< len(function) {
		switch function[i] {
		case '{':
			depth += 1
		case '}':
			depth -= 1
			if depth == 0 do return function[start:i + 1]
		}
	}
	return ""
}

@(test)
deferred_assertions_after_a_byte_range :: proc(t: ^testing.T) {
	dir := "build/deferred_byte_range_test"
	write_program(t, dir, {{"a.slop", `test "after the loop" {
  let data = "abc"
  defer { assert true }
  for i in 0..3 {
    let b = data.byteAt(i)
    assert b > 0
  }
}

test "inside another loop" {
  let data = Bytes("abc")
  defer {
    for j in 0..1 { assert j == 0 }
  }
  for i in 0..3 { let _ = data.at(i) }
}

test "on the first bad byte" {
  let data = Bytes("abc")
  var seen = 0
  defer { assert seen == 3 }
  for i in 0..4 {
    let _ = data.at(i)
    seen += 1
  }
}
`}})
	defer os.remove_all(dir)
	code, output := sloppy_in(".", "test", "--sanitize", dir)
	testing.expectf(t, code == 1 && strings.contains(output, "2 passed, 1 failed") && strings.contains(output, "byte 3 is out of range for 3 bytes") && !strings.contains(output, "assertion failed"), "exit %d:\n%s", code, output)
}

// What a loop in tests/run/loop_shapes.slop is made into: that program checks what they do, and this that their C leaves out what they don't need.
@(test)
loops_leave_out_what_they_can :: proc(t: ^testing.T) {
	code, c := sloppy_in(".", "emit-c", TESTS_DIR + "/run/loop_shapes.slop")
	if !testing.expectf(t, code == 0, "loop_shapes.slop didn't compile:\n%s", c) do return
	for name in ([]string{"_f_reds_lent", "_f_kept_lent"}) {
		loop := c_of_loop(c_of_function(c, name))
		// The item's local, from the line after the loop's first, as `T55944902 * v7 = e6[i5];`.
		item := ""
		if lines := strings.split_lines(loop); len(lines) > 1 {
			if before, _, after := strings.partition(lines[1], " = "); strings.contains(after, "[") do item = before[strings.last_index(before, " ") + 1:]
		}
		testing.expectf(t, item != "" && !strings.contains(loop, "sl_retain") && !strings.contains(loop, fmt.tprintf("sl_release(%s)", item)), "%s: a union whose variants hold nothing is never counted:\n%s", name, loop)
	}
	for name in ([]string{"_f_shouted_lent", "_f_shoutedSet_lent", "_f_spaced_lent"}) {
		loop := c_of_loop(c_of_function(c, name))
		header, _, body := strings.partition(loop, "\n")
		testing.expectf(t, header != "" && !strings.contains(header, "->") && !strings.contains(body, "->items[") && !strings.contains(body, "->entries[") && !strings.contains(body, "->bytes["), "%s: a loop over what never changes reads how many it has, and where, once:\n%s", name, loop)
	}
	for name in ([]string{"_f_byPosition_lent", "_f_withPosition_lent"}) {
		loop := c_of_loop(c_of_function(c, name))
		testing.expectf(t, strings.contains(loop, "[sl_i") && !strings.contains(loop, "sl_index_unfit"), "%s: `xs[i]` needs no check where the loop only goes through positions of `xs`:\n%s", name, loop)
	}
	// A `for i in` a range whose body calls nothing reads the length of each list it indexes, and where its items are, before it starts, and a
	// `MutList` it goes through needs no check either.
	by_position := c_of_loop(c_of_function(c, "_f_byPosition_lent"))
	testing.expectf(t, by_position != "" && !strings.contains(by_position, "->items[") && !strings.contains(by_position, "->f_length"), "a list is read once before a loop that calls nothing:\n%s", by_position)
	failing := c_of_function(c, "_f_failing")
	doubling := c_of_loop(failing[min(strings.index(failing, "for (") + 1, len(failing)):])
	testing.expectf(t, doubling != "" && !strings.contains(doubling, "->") && !strings.contains(doubling, "sl_index_unfit"), "nor is a `MutList`, which a loop that calls nothing can't change:\n%s", doubling)
	// The program has tasks, so a failed check returns, and the task's way out is in the branch that failed: a closure of `failing`'s that calls
	// nothing has checks and no look at whether its task is being stopped. `s.byteAt(i)` is written where it's called, as `xs[i]` is.
	plain := 0
	for chunk in strings.split(c, "\n\n") {
		header, _, _ := strings.partition(chunk, "\n")
		if !strings.has_suffix(header, "{") || !strings.contains(header, "lambda_") || !strings.contains(header, "_f_failing_") || strings.contains(chunk, " = fn_") do continue
		if !strings.contains(chunk, "_FAILS(") && !strings.contains(chunk, "_unfit(") && !strings.contains(chunk, "sl_string_byte_at(") do continue
		plain += 1
		testing.expectf(t, !strings.contains(chunk, "sl_unwinding"), "a check is followed by nothing:\n%s", chunk)
	}
	testing.expectf(t, plain >= 5, "`failing` has 5 closures that check and call nothing, and there are %d", plain)
	for name in ([]string{"_f_wholeBytes_lent", "_f_textWindow_lent", "_f_bytePrefix_lent", "_f_partial_lent"}) {
		loop := c_of_loop(c_of_function(c, name))
		checked := strings.contains(loop, "sl_string_byte_at(") || strings.contains(loop, "sl_bytes_index_unfit(")
		testing.expectf(t, strings.contains(loop, "->bytes[") && checked == (name == "_f_partial_lent"), "%s: keep the byte check unless both bounds hold:\n%s", name, loop)
	}
	// Where it might be out of range, it's checked, as tests/run/loop_shapes.slop sees each of these panic.
	closures := 0
	for chunk in strings.split(c, "\n\n") {
		header, _, _ := strings.partition(chunk, "\n")
		if !strings.has_suffix(header, "{") || !strings.contains(header, "lambda_") || !strings.contains(header, "_f_checked_") do continue
		closures += 1
		testing.expectf(t, strings.count(chunk, "sl_index_unfit(") == 1, "`xs[i]` where `i` could be out of range is checked:\n%s", chunk)
	}
	testing.expectf(t, closures == 5, "`checked` has 5 closures, and there are %d", closures)
	// The program has tasks, as it uses `parallelMap`, so a call is followed by a look at whether its task is being stopped, unless it's to
	// something that can't have started that, as `MutList.push`.
	kept := c_of_loop(c_of_function(c, "_f_kept_lent"))
	testing.expectf(t, strings.contains(kept, "_f_push_lent(") && !strings.contains(kept, "sl_unwinding"), "`push` can't panic or wait, so nothing looks after it:\n%s", kept)
	shouted := c_of_loop(c_of_function(c, "_f_shouted_lent"))
	testing.expectf(t, strings.contains(shouted, "sl_unwinding"), "after a call of the program's own, it still looks:\n%s", shouted)
	held := ""
	for chunk in strings.split(c, "\n\n") {
		header, _, _ := strings.partition(chunk, "\n")
		if strings.has_suffix(header, "{") && strings.contains(header, "lambda_") && strings.contains(header, "_f_holding_") do held = chunk
	}
	testing.expectf(t, held != "" && !strings.contains(held, "sl_retain") && !strings.contains(held, "sl_release"), "`let _ = item` of what a closure holds keeps nothing:\n%s", held)
}

// `"${value}"`, all of a string, of a value with a `toString` of its own is that `toString`'s call, as `value.toString()` is, for a value
// held as an interface too: nothing is built around it.
@(test)
a_value_shown_alone_is_its_to_string_call :: proc(t: ^testing.T) {
	emit :: proc(own, held: string) -> string {
		file := new(Source_File)
		file.path = "main.slop"
		file.text = strings.concatenate({"interface Said { fn toString(self): string }\ntype Why: Said = { n: int }\nfn Why.toString(self): string { return \"why \" }\nfn own(w: Why): string { return ", own, " }\nfn held(s: Said): string { return ", held, " }\nfn main() {\n  print(own(Why { n: 1 }))\n  print(held(Why { n: 2 }))\n}\n"})
		check_program(file)
		if program_has_errors(file) do return format_diagnostics(file)
		return c_without_positions(generate_c(file, .Program))
	}
	shown, called := emit("\"${w}\"", "\"${s}\""), emit("w.toString()", "s.toString()")
	testing.expectf(t, shown == called && !strings.contains(shown, "sl_b_init"), "shown alone, it's the call:\n%s\n\ncalled:\n%s", shown, called)
}

// Asks the rules and loops waiting to be, with the strict evaluator as a check does, or with no `kit`, leaves them for when the program runs.
@(private = "file")
ask_strictly :: proc(t: ^testing.T, file: ^Source_File, kit: bool) {
	if kit {
		problem := check_rules_strictly(file)
		testing.expectf(t, problem == "", "%s: the strict evaluator couldn't be asked: %s", file.path, problem)
	}
	clear(&pending_rules)
	clear(&comptime_uses)
}
