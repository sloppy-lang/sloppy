#+build !wasi
package opt

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:testing"

/*
Runs the cases in the .txt files of tests/opt, which are most of the optimizer's tests. Each file has comments and then cases, as

    === what the case shows
    passes: simplify, inline
    fn lab_fn_f(i64) i64 {      // functions as text.odin has them, comments too
    b0:
        v1 = add p0, 0
        return v1
    }
    --- gives
    fn lab_fn_f(i64) i64 {
    b0:
        return p0
    }

The functions are checked, given to each pass in turn, and checked again after each. `tidy` goes over them before that, where the pass doesn't see to it.
What's left at the end is what the case gives. Values may be called anything there, and it can have comments, so what's compared is what they mean.
Without `passes:` the functions are only checked. One that's wrong gives `wrong: ` and why, which is how check.odin and text.odin are tested. Where the first
pass is `tidy` they aren't checked before it. A line `arm64` after the passes makes it a program for that, and a line `runtime` one that's linked with the
kit's release runtime. `--- gives the same` is for a pass that has to leave something as it is.

`data NAME: 1:4, 2:2, 0:2, -5, &lab_fn_f, &con_b + 8` after the passes says what's at a symbol that never changes: numbers, of 8 bytes or as many as come
after the `:`, and addresses. `data NAME: "text"` says that it's a literal's, with that text, which goes up to the last quote and has no escapes.

`read` can be the first pass, and `write` the last. Then what goes in, or what comes out, is a module's functions as `show` has them, and lab_text.odin
says how to write those.

Each file has a test of its own here, so `-define:ODIN_TEST_NAMES=opt.lower_cases` runs lower.txt and nothing else. Which cases is said in the environment:

    SLOPPY_OPT_CASES=loop     only those with that in their names, or in their file's
    SLOPPY_OPT_UPDATE=1       writes what each gives now into its file, so read the difference. A case can be written without that part and have it filled in.
                              What `check` says of what a pass left is never written
*/
@(private = "file")
FOLDER :: #directory + "../tests/opt/"

@(private = "file", rodata)
CASE_FILES := []string{"check.txt", "choose.txt", "effects.txt", "inline.txt", "lower.txt", "read.txt", "simplify.txt", "text.txt", "tidy.txt", "write.txt"}

@(test)
check_cases :: proc(t: ^testing.T) {run_cases(t, "check.txt")}

@(test)
choose_cases :: proc(t: ^testing.T) {run_cases(t, "choose.txt")}

@(test)
effects_cases :: proc(t: ^testing.T) {run_cases(t, "effects.txt")}

@(test)
inline_cases :: proc(t: ^testing.T) {run_cases(t, "inline.txt")}

@(test)
lower_cases :: proc(t: ^testing.T) {run_cases(t, "lower.txt")}

@(test)
read_cases :: proc(t: ^testing.T) {run_cases(t, "read.txt")}

@(test)
simplify_cases :: proc(t: ^testing.T) {run_cases(t, "simplify.txt")}

@(test)
text_cases :: proc(t: ^testing.T) {run_cases(t, "text.txt")}

@(test)
tidy_cases :: proc(t: ^testing.T) {run_cases(t, "tidy.txt")}

@(test)
write_cases :: proc(t: ^testing.T) {run_cases(t, "write.txt")}

@(test)
every_file_of_cases_has_a_test :: proc(t: ^testing.T) {
	memory: Arena
	defer arena_clear(&memory)
	context.allocator = arena_allocator(&memory)
	files, err := os.read_all_directory_by_path(FOLDER, context.allocator)
	testing.expectf(t, err == nil, "%s can't be read: %v", FOLDER, err)
	only, some := os.get_env("SLOPPY_OPT_CASES", context.allocator), false
	for file in files {
		if !strings.has_suffix(file.name, ".txt") do continue
		testing.expectf(t, slice.contains(CASE_FILES, file.name), "%s has no test in cases_test.odin", file.name)
		for c in must(cases_in(file.name)) do some ||= is_chosen(c, file.name, only)
	}
	testing.expectf(t, some, "no case has `%s` in its name, or in its file's", only)
}

@(private = "file")
Case :: struct {
	name:            string,
	line:            int, // in its file, from 1
	passes:          []string,
	data:            map[string]Datum,
	arm64, runtime:  bool,
	input, expected: string,
	gives, same:     bool, // whether it says what it gives, and that that's what went in
	from, to:        int, // where in the file it says it, and where that ends
}

@(private = "file")
reads :: proc(c: Case) -> bool {
	return len(c.passes) > 0 && c.passes[0] == "read"
}

@(private = "file")
writes :: proc(c: Case) -> bool {
	return len(c.passes) > 0 && c.passes[len(c.passes) - 1] == "write"
}

@(private = "file")
is_chosen :: proc(c: Case, file, only: string) -> bool {
	return only == "" || strings.contains(file, only) || strings.contains(c.name, only)
}

@(private = "file")
run_cases :: proc(t: ^testing.T, file: string, loc := #caller_location) {
	now := new_running()
	testing.cleanup(t, proc(now: rawptr) { // which is kept in the allocator that's there now
		if what := (^string)(now); what^ != "" do fmt.eprintfln("FAILED %s: it ended the test", what^)
	}, now)
	memory: Arena // for what's there as long as the file is gone through
	defer arena_clear(&memory)
	context.allocator = arena_allocator(&memory)
	context.assertion_failure_proc = runtime.default_assertion_failure_proc // which says it at once, and not once the test is over

	all, err := os.read_entire_file(strings.concatenate({FOLDER, file}), context.allocator)
	if err != nil do testing.fail_now(t, fmt.aprintf("%s can't be read: %v", file, err))
	cases, problem := cases_of(file, string(all))
	if why, wrong := problem.?; wrong do testing.fail_now(t, why)
	only := os.get_env("SLOPPY_OPT_CASES", context.allocator)
	update := os.get_env("SLOPPY_OPT_UPDATE", context.allocator) != ""
	count, failed, changed, copied := 0, 0, 0, 0
	written := strings.builder_make()
	for &c in cases {
		if !is_chosen(c, file, only) do continue
		count += 1
		now^ = fmt.aprintf("%s:%d: %s", file, c.line, c.name)
		of_case: Arena
		defer arena_clear(&of_case)
		lasting := context.allocator
		context.allocator = arena_allocator(&of_case)
		context.temp_allocator = context.allocator

		got, broken := outcome(&c, &of_case)
		wanted := c.same ? meant(c.input, reads(c)) : meant(c.expected, writes(c))
		now^ = ""
		if c.gives && meant(got, writes(c)) == wanted do continue
		if update && !broken {
			context.allocator = lasting
			before := string(all)[copied:c.from]
			for strings.has_suffix(before, "\n\n") do before = before[:len(before) - 1]
			strings.write_string(&written, before)
			strings.write_string(&written, "--- gives\n")
			strings.write_string(&written, got)
			if c.to < len(all) do strings.write_string(&written, "\n")
			copied = c.to
			changed += 1
			continue
		}
		failed += 1
		at := loc
		at.file_path, at.line = file, i32(c.line)
		if c.gives do log.errorf("%s\n%s", c.name, difference(wanted, got), location = at)
		else do log.errorf("%s\nIt doesn't say what it gives, which SLOPPY_OPT_UPDATE=1 writes:\n%s", c.name, got, location = at)
	}
	if changed > 0 {
		strings.write_string(&written, string(all)[copied:])
		err = os.write_entire_file(strings.concatenate({FOLDER, file}), strings.to_string(written))
		testing.expectf(t, err == nil, "%s can't be written: %v", file, err)
		log.infof("updated %s: %d of %d cases", file, changed, count, location = loc)
	}
	if failed > 0 do log.errorf("%d of %d cases in %s fail", failed, count, file, location = loc)
	else do log.infof("%s: %d of %d cases", file, count, len(cases), location = loc)
}

// What a case gives. It's broken where that isn't what its passes are ever to give, whatever the file says.
@(private = "file")
outcome :: proc(c: ^Case, memory: ^Arena) -> (is: string, broken: bool) {
	is, broken = outcome_on(c, 0, memory)
	together := false
	for name in c.passes do if pass := find_pass(name); pass != nil && pass.program != nil do together = true
	if broken || !together do return
	// What a pass over the whole program makes is the same with threads.
	with, broken_with := outcome_on(c, 3, memory)
	if !broken_with && with == is do return
	return strings.concatenate({"wrong: with 3 threads it's something else:\n", with}), true
}

@(private = "file")
outcome_on :: proc(c: ^Case, threads: int, memory: ^Arena) -> (is: string, broken: bool) {
	wrong :: proc(why: string, rest := "") -> string {
		return strings.concatenate({"wrong: ", why, "\n", rest})
	}
	broken = len(c.passes) > 0
	functions: []^Function
	problem: Problem
	if reads(c^) do functions, problem = read_all(c.input, memory)
	else do functions, problem = parse(c.input, memory)
	if why, bad := problem.?; bad do return wrong(why), broken
	data := Data_At {
		ask = proc(data: rawptr, symbol: cstring) -> (is: Datum, known: bool) {
			is, known = (^map[string]Datum)(data)[string(symbol)]
			return
		},
		data = &c.data,
	}
	for f in functions { // its text is a function again, with the same text
		f.data = &data
		once := text_of(f)
		again, unread := parse(once, memory)
		if why, bad := unread.?; bad do return wrong("its text can't be read: ", strings.concatenate({why, "\n", once})), broken
		twice := strings.builder_make()
		for g in again do strings.write_string(&twice, text_of(g))
		if now := strings.to_string(twice); now != once {
			return wrong("its text isn't the same once it's read:", strings.concatenate({once, now})), broken
		}
	}
	program: ^Program
	program, problem = program_of(functions)
	if why, bad := problem.?; bad do return wrong(why), broken
	arenas := make([]Arena, threads)
	defer for &arena in arenas do arena_clear(&arena)
	program.arm64, program.runtime, program.arenas = c.arm64, c.runtime, threads > 0 ? arenas : nil
	if len(c.passes) == 0 || c.passes[0] != "tidy" {
		if why, bad := check(program).?; bad do return wrong(why, reads(c^) ? program_text(program) : ""), broken
	}
	for name in c.passes[int(reads(c^)):len(c.passes) - int(writes(c^))] {
		pass := find_pass(name)
		if pass == nil do return wrong(strings.concatenate({"there's no pass `", name, "` in passes.odin"})), broken
		why, bad := run_pass(program, pass).?
		if bad do return strings.concatenate({"wrong after ", name, ": ", why, "\n", program_text(program)}), broken
	}
	if !writes(c^) do return program_text(program), false
	written := make([dynamic]Lab_Fn)
	for f in program.functions {
		if f == nil do continue
		made, unwritten := write_one(f, memory)
		if why, bad := unwritten.?; bad do return wrong(why), broken
		append(&written, made)
		if why, bad := wrong_with(&made).?; bad do return wrong(why, lab_text_of({made})), broken
	}
	return lab_text_of(written[:]), false
}

// The functions of a module's text, as `read` has them. What it leaves in `context.allocator` is gone after each, as in `run_pass`.
@(private = "file")
read_all :: proc(text: string, arena: ^Arena) -> (functions: []^Function, problem: Problem) {
	code := parse_lab(text, arena) or_return
	functions = make([]^Function, len(code))
	for &f, i in code do functions[i] = read_one(&f, arena) or_return
	return
}

@(private = "file")
read_one :: proc(from: ^Lab_Fn, arena: ^Arena) -> (f: ^Function, problem: Problem) {
	outer := context.allocator
	memory: Arena
	defer arena_clear(&memory)
	context.allocator = arena_allocator(&memory)
	f, problem = read(from, arena)
	if why, wrong := problem.?; wrong do problem = clone_text(why, outer)
	return
}

@(private = "file")
write_one :: proc(f: ^Function, arena: ^Arena) -> (made: Lab_Fn, problem: Problem) {
	outer := context.allocator
	memory: Arena
	defer arena_clear(&memory)
	context.allocator = arena_allocator(&memory)
	made, problem = write(f, arena)
	if why, wrong := problem.?; wrong do problem = clone_text(why, outer)
	return
}

// What a text means: with the numbers and spaces that `text_of` or `show` gives it, and no comments. One that's no function is its lines.
@(private = "file")
meant :: proc(said: string, lab: bool) -> string {
	memory: Arena
	defer arena_clear(&memory)
	if lab {
		if functions, problem := parse_lab(said, &memory); problem == nil do return lab_text_of(functions)
	} else if functions, problem := parse(said, &memory); problem == nil {
		return program_text(&Program{functions = slice.to_dynamic(functions)})
	}
	b := strings.builder_make()
	rest := said
	for line in strings.split_lines_iterator(&rest) {
		if is := strings.trim_space(line); is != "" && !strings.has_prefix(is, "//") do fmt.sbprintln(&b, is)
	}
	return strings.to_string(b)
}

@(private = "file")
cases_in :: proc(file: string) -> (cases: []Case, problem: Problem) {
	all, err := os.read_entire_file(strings.concatenate({FOLDER, file}), context.allocator)
	if err != nil do return nil, fmt.aprintf("%s can't be read: %v", file, err)
	return cases_of(file, string(all))
}

@(private = "file")
cases_of :: proc(file, all: string) -> (cases: []Case, problem: Problem) {
	In :: enum {Before, Header, Input, Expected}
	made := make([dynamic]Case)
	input, expected := strings.builder_make(), strings.builder_make()
	in_: In
	number := 0
	for at := 0; at < len(all); {
		end := strings.index_byte(all[at:], '\n')
		end = end < 0 ? len(all) : at + end + 1
		line := all[at:end]
		is := strings.trim_space(line)
		nothing := is == "" || strings.has_prefix(is, "//")
		number += 1
		c := len(made) == 0 ? nil : &made[len(made) - 1]
		colon := strings.index_byte(is, ':')
		switch {
		case strings.has_prefix(line, "=== "):
			finish(c, &input, &expected, at)
			append(&made, Case{name = strings.trim_space(is[3:]), line = number})
			in_ = .Header
		case in_ == .Before:
			if !nothing do return nil, wrong_at_line(file, number, "expected `=== ` and the name of a case, or a comment")
		case in_ == .Header && strings.has_prefix(is, "passes:"):
			c.passes = strings.split(is[7:], ",")
			for &pass in c.passes do pass = strings.trim_space(pass)
		case in_ == .Header && is == "arm64": c.arm64 = true
		case in_ == .Header && is == "runtime": c.runtime = true
		case in_ == .Header && strings.has_prefix(is, "data ") && colon >= 0:
			datum, unread := datum_of(is[colon + 1:])
			if why, bad := unread.?; bad do return nil, wrong_at_line(file, number, why)
			c.data[strings.trim_space(is[5:colon])] = datum
		case strings.has_prefix(line, "--- "):
			if is != "--- gives" && is != "--- gives the same" do return nil, wrong_at_line(file, number, "expected `--- gives` or `--- gives the same`")
			c.gives, c.same, c.from = true, is == "--- gives the same", at
			in_ = .Expected
		case:
			if in_ == .Header && !nothing do in_ = .Input
			if in_ == .Expected && c.same && !nothing do return nil, wrong_at_line(file, number, "there's more after `--- gives the same`")
			strings.write_string(in_ == .Expected ? &expected : &input, line)
		}
		at = end
	}
	if len(made) > 0 do finish(&made[len(made) - 1], &input, &expected, len(all))
	return made[:], nil

	// What's known of a case once the next one starts.
	finish :: proc(c: ^Case, input, expected: ^strings.Builder, at: int) {
		if c == nil do return
		c.input, c.expected = strings.to_string(input^), strings.to_string(expected^)
		input^, expected^ = strings.builder_make(), strings.builder_make()
		if !c.gives do c.from = at
		c.to = at
	}
	wrong_at_line :: proc(file: string, line: int, why: string) -> Problem {
		return fmt.aprintf("%s:%d: %s", file, line, why)
	}
}

// What's at a symbol, as a case says it.
@(private = "file")
datum_of :: proc(text: string) -> (datum: Datum, problem: Problem) {
	number :: proc(text, item: string) -> (n: i64, problem: Problem) {
		digits := strings.trim_space(text)
		minus := strings.has_prefix(digits, "-")
		made, is := strconv.parse_u64(minus ? digits[1:] : digits)
		if !is do return 0, strings.concatenate({"`", item, "` isn't a number, or an address"})
		return i64(minus ? -made : made), nil
	}
	said := strings.trim_space(text)
	if len(said) > 1 && said[0] == '"' && said[len(said) - 1] == '"' do return {literal = true, text = said[1:len(said) - 1]}, nil
	bytes, addresses := make([dynamic]u8), make([dynamic]Datum_Address)
	for part in strings.split(said, ",") {
		item := strings.trim_space(part)
		if strings.has_prefix(item, "&") {
			name, _, add := strings.partition(item[1:], "+")
			to := strings.clone_to_cstring(strings.trim_space(name))
			append(&addresses, Datum_Address{u64(len(bytes)), to, add == "" ? 0 : number(add, item) or_return})
			for _ in 0 ..< 8 do append(&bytes, 0x11) // which nobody may take for what's there
			continue
		}
		before, _, after := strings.partition(item, ":")
		n, width := number(before, item) or_return, after == "" ? 8 : number(after, item) or_return
		if width < 1 || width > 8 do return {}, strings.concatenate({"`", item, "` has more than 8 bytes, or none"})
		for i in 0 ..< uint(width) do append(&bytes, u8(n >> (i * 8)))
	}
	return {bytes = bytes[:], addresses = addresses[:]}, nil
}

// What's different, a line each, with what was the same around it.
@(private = "file")
difference :: proc(wanted, got: string) -> string {
	a, b := strings.split_lines(strings.trim_suffix(wanted, "\n")), strings.split_lines(strings.trim_suffix(got, "\n"))
	common := make([][]int, len(a) + 1) // [i][j]: how many lines of a[i:] and b[j:] are the same, in their order
	for &row in common do row = make([]int, len(b) + 1)
	#reverse for from_a, i in a do #reverse for from_b, j in b {
		common[i][j] = from_a == from_b ? common[i + 1][j + 1] + 1 : max(common[i + 1][j], common[i][j + 1])
	}
	out := strings.builder_make()
	for i, j := 0, 0; i < len(a) || j < len(b); {
		switch {
		case i < len(a) && j < len(b) && a[i] == b[j]:
			fmt.sbprintln(&out, "   ", a[i])
			i += 1
			j += 1
		case j == len(b) || (i < len(a) && common[i + 1][j] >= common[i][j + 1]):
			fmt.sbprintln(&out, "  -", a[i])
			i += 1
		case:
			fmt.sbprintln(&out, "  +", b[j])
			j += 1
		}
	}
	return strings.to_string(out)
}
