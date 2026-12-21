#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:testing"

TIME_PATTERNS :: TESTS_DIR + "/time_patterns.txt"

Time_Pattern :: struct {
	line:     int,
	of:       string,
	pattern:  string,
	at, end:  int,
	message:  string, // empty for one that's right
}

read_time_patterns :: proc(t: ^testing.T) -> []Time_Pattern {
	data, err := os.read_entire_file(TIME_PATTERNS, context.allocator)
	testing.expectf(t, err == nil, "can't read %s", TIME_PATTERNS)
	out := make([dynamic]Time_Pattern)
	for line, i in strings.split_lines(string(data)) {
		if line == "" || strings.has_prefix(line, "#") do continue
		fields := strings.split(line, "\t")
		p := Time_Pattern{line = i + 1}
		switch len(fields) {
		case 2:
			p.of, p.pattern = fields[0], fields[1]
		case 5:
			at, at_ok := strconv.parse_int(fields[2])
			end, end_ok := strconv.parse_int(fields[3])
			testing.expectf(t, at_ok && end_ok, "%s:%d: the bytes it's at aren't numbers", TIME_PATTERNS, i + 1)
			p.of, p.pattern, p.at, p.end, p.message = fields[0], fields[1], at, end, fields[4]
		case:
			testing.expectf(t, false, "%s:%d: a line is 2 or 5 fields split by tabs, and this has %d", TIME_PATTERNS, i + 1, len(fields))
			continue
		}
		append(&out, p)
	}
	testing.expect(t, len(out) >= 40, "the patterns should be there")
	return out[:]
}

// What `time.patternProblem` says of each pattern in the list, when a program asks it.
@(test)
a_pattern_is_judged_as_the_list_says :: proc(t: ^testing.T) {
	patterns := read_time_patterns(t)
	dir := "build/time_patterns"
	write_program(t, dir, {{"a.slop", `import std/time
import std/fs

fn main(args: List<string>): Result<void, Error> {
  for line in (try fs.readText(args[0])).lines() {
    if line == "" || line.startsWith("#") { continue }
    let fields = line.split("\t")
    print(time.patternProblem(fields[1], fields[0]) ?? "")
  }
  return Ok()
}
`}})
	cwd, _ := os.get_working_directory(context.allocator)
	code, output := sloppy_in(dir, "run", "a.slop", fmt.tprintf("%s/%s", cwd, TIME_PATTERNS))
	testing.expectf(t, code == 0, "the Sloppy side didn't run, exit %d:\n%s", code, output)
	said := strings.split_lines(output)
	testing.expectf(t, len(said) == len(patterns) + 1, "the Sloppy side said %d things about %d patterns:\n%s", len(said) - 1, len(patterns), output)
	for p, i in patterns {
		if i >= len(said) do break
		testing.expectf(t, said[i] == p.message, "%s:%d: `time.patternProblem` says, of %q on a %s:\n  %q\nand the list:\n  %q", TIME_PATTERNS, p.line, p.pattern, p.of, said[i], p.message)
	}
	_ = os.remove_all(dir)
}

// A program with a call of `format` for each pattern in the list that has a type to call it on, and the error each wrong one is, in order.
@(private = "file")
written_patterns :: proc(t: ^testing.T) -> (source: string, want: []Pattern_Want) {
	patterns := read_time_patterns(t)
	values := [][2]string{{"PlainDate", "date"}, {"PlainYearMonth", "month"}, {"PlainMonthDay", "day"}, {"PlainTime", "clock"}, {"PlainDateTime", "both"}, {"ZonedDateTime", "zoned"}, {"Instant", "instant"}}
	b := strings.builder_make()
	strings.write_string(&b, `import std/time

fn main() {
  let date = time.PlainDate.of(2026, 11, 2).expect("a date")
  let month = time.PlainYearMonth.of(2026, 11).expect("a month")
  let day = time.PlainMonthDay.of(11, 2).expect("a day")
  let clock = time.PlainTime.of(14, 5).expect("a time")
  let both = time.PlainDateTime.parse("2026-11-02T14:05").expect("both")
  let zoned = both.toZonedDateTime(time.TimeZone.utc()).expect("in range")
  let instant = time.Now.instant()
`)
	FIRST_LINE :: 11
	wanted := make([dynamic]Pattern_Want)
	line := FIRST_LINE
	for p in patterns {
		value := ""
		for pair in values do if pair[0] == p.of do value = pair[1]
		if value == "" do continue // a type with no `format` can't be written as a call
		prefix := fmt.tprintf("  print(%s.format(", value)
		fmt.sbprintfln(&b, "%s\"%s\"))", prefix, p.pattern)
		// The whole literal, quotes and all, counted in characters.
		if p.message != "" do append(&wanted, Pattern_Want{line, len(prefix) + 1, strings.rune_count(p.pattern) + 2, fmt.aprintf("this isn't a valid `time.Pattern<time.%s>`: %s", p.of, p.message), p.line})
		line += 1
	}
	strings.write_string(&b, "}\n")
	return strings.to_string(b), wanted[:]
}

Pattern_Want :: struct {
	line, col, length: int,
	message:           string,
	from:              int, // its line in the list
}

// A pattern written out for `format` is a `Pattern` of the type it's for, so the library's own rule is asked about it when the program is
// built: every wrong one in the list is an error at its literal, in the list's words, and the right ones are none. There's no second copy of
// the rules in the compiler to keep the same.
@(test)
a_pattern_thats_written_out_is_judged_when_the_program_is_built :: proc(t: ^testing.T) {
	source, want := written_patterns(t)
	dir := "build/written_patterns"
	write_program(t, dir, {{"a.slop", source}})
	cwd, _ := os.get_working_directory(context.allocator)
	env := make([dynamic]string)
	append(&env, fmt.aprintf("XDG_CACHE_HOME=%s/%s/cache", cwd, dir))
	environ, _ := os.environ(context.allocator)
	for each in environ {
		if !strings.has_prefix(each, RULES_VARIABLE + "=") && !strings.has_prefix(each, "XDG_CACHE_HOME=") do append(&env, each)
	}
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "check", "--machine", fmt.tprintf("%s/a.slop", dir)}, env = env[:]})
	testing.expectf(t, state.exit_code == 1, "exit %d:\n%s", state.exit_code, string(stderr))
	lines := strings.split_lines(strings.trim_right(string(stdout), "\n"))
	testing.expectf(t, len(lines) == len(want), "%d errors, not %d:\n%s%s", len(lines), len(want), string(stdout), string(stderr))
	for w, i in want {
		if i >= len(lines) do break
		fields := strings.split(lines[i], "\t")
		if !testing.expectf(t, len(fields) > 5, "a line of %d fields: %s", len(fields), lines[i]) do continue
		got := fmt.tprintf("%s:%s+%s %s", fields[2], fields[3], fields[4], fields[5])
		wanted := fmt.tprintf("%d:%d+%d %s", w.line, w.col, w.length, machine_text(w.message))
		testing.expectf(t, got == wanted, "%s:%d:\n  %s\nand the list\n  %s", TIME_PATTERNS, w.from, got, wanted)
	}
	_ = os.remove_all(dir)
}

// The same with no C written: the strict evaluator asks the library's rule of each, and works out what `format`'s `inline for` goes over for the
// right ones, as a check with no C generator would. A wrong one is the same error, and its loop stays a loop. Only where there's a writer and a
// runtime to make a program of the rules with (`strict_kit`).
@(test)
a_pattern_thats_written_out_is_judged_with_no_c :: proc(t: ^testing.T) {
	if _, _, kit := strict_kit(); !kit {
		fmt.println("SKIPPED: no SLOPPY_LAB_PLUGIN and SLOPPY_LAB_IR_ONLY to ask the rules with")
		return
	}
	source, want := written_patterns(t)
	dir := "build/written_patterns_strict"
	write_program(t, dir, {{"a.slop", source}})
	file := load_file(fmt.tprintf("%s/a.slop", dir))
	check_program(file)
	if !program_has_errors(file) do testing.expect_value(t, check_rules_strictly(file), "")
	if !program_has_errors(file) do lower_to_check(file)
	testing.expect_value(t, check_rules_strictly(file), "")
	said := file.diagnostics[:]
	slice.stable_sort_by(said, proc(a, b: Diagnostic) -> bool {return a.pos.offset < b.pos.offset})
	testing.expectf(t, len(said) == len(want), "%d errors, not %d:\n%s", len(said), len(want), format_diagnostics(file))
	for w, i in want {
		if i >= len(said) do break
		d := said[i]
		got := fmt.tprintf("%d:%d+%d %s", d.pos.line, d.pos.col, strings.rune_count(file.text[d.pos.offset:d.end]), d.message)
		wanted := fmt.tprintf("%d:%d+%d %s", w.line, w.col, w.length, w.message)
		testing.expectf(t, got == wanted, "%s:%d:\n  %s\nand the list\n  %s", TIME_PATTERNS, w.from, got, wanted)
	}
	pending_rules, comptime_uses = {}, {}
	_ = os.remove_all(dir)
}

// A rule that calls a function is asked about a value that's written out: one that doesn't hold is an error where it's written, a rule that panics
// says so there, and a top-level value has its moment to be checked. Turned off, the rules wait for the program to run, as they once all did.
@(test)
a_rule_that_calls_a_function_is_asked_in_a_build :: proc(t: ^testing.T) {
	dir := "build/rule_runner"
	write_program(t, dir, {{"a.slop", `fn daysIn(month: int): int {
  return match month {
    2 => 28
    4 | 6 | 9 | 11 => 30
    _ => 31
  }
}

type Day = { month: int, day: int } where self.month >= 1 && self.month <= 12 && self.day >= 1 && self.day <= daysIn(self.month)
type Email(string) where self.contains("@")
type Share = { top: float, bottom: float, on: bool, small: u8 } where under(self.top, self.bottom) && self.on && self.small < 9
type Slot(int) where pick(self) > 0

fn under(top: float, bottom: float): bool { return bottom != 0.0 && top / bottom < 1.5 }
fn pick(at: int): int { return [1, 2, 3][at] }

let HOME = Email("ada@example.com")
let LAST = 9

fn main() {
  let leap = Day { month: 2, day: 28 }
  let never = Day { month: 2, day: 30 }
  let nobody = Email("nobody")
  let tabbed = Email("a\t@b")
  let third = Share { top: 1, bottom: 3.0, on: true, small: 2 }
  let much = Share { top: 1e3, bottom: 0.25, on: true, small: 2 }
  let first = Slot(1)
  let past = Slot(LAST)
  print("${leap.day} ${never.day} ${nobody.value} ${tabbed.value} ${third.top} ${much.top} ${first.value} ${past.value} ${HOME.value}")
}
`}})
	cwd, _ := os.get_working_directory(context.allocator)
	on := make([dynamic]string)
	off := make([dynamic]string)
	append(&on, fmt.aprintf("XDG_CACHE_HOME=%s/%s/cache", cwd, dir))
	append(&off, RULES_VARIABLE + "=0")
	environ, _ := os.environ(context.allocator)
	for each in environ {
		if strings.has_prefix(each, RULES_VARIABLE + "=") do continue
		append(&off, each)
		if !strings.has_prefix(each, "XDG_CACHE_HOME=") do append(&on, each)
	}
	want := []string{
		"22:15+25 this isn't a valid `Day`, which has to satisfy `self.month >= 1 && self.month <= 12 && self.day >= 1 && self.day <= daysIn(self.month)`",
		"23:16+15 this isn't a valid `Email`, which has to satisfy `self.contains(\"@\")`",
		"26:14+52 this isn't a valid `Share`, which has to satisfy `under(self.top, self.bottom) && self.on && self.small < 9`",
		"28:14+10 the rule of `Slot`, `pick(self) > 0`, didn't say whether this is valid: ",
	}
	// Twice: the first builds the program of rules, and the second finds it there.
	for round in 0 ..< 2 {
		state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "check", "--machine", fmt.tprintf("%s/a.slop", dir)}, env = on[:]})
		testing.expectf(t, state.exit_code == 1, "exit %d:\n%s", state.exit_code, string(stderr))
		lines := strings.split_lines(strings.trim_right(string(stdout), "\n"))
		testing.expectf(t, len(lines) == len(want), "round %d: %d errors, not %d:\n%s%s", round, len(lines), len(want), string(stdout), string(stderr))
		for w, i in want {
			if i >= len(lines) do break
			fields := strings.split(lines[i], "\t")
			if !testing.expectf(t, len(fields) > 5, "a line of %d fields: %s", len(fields), lines[i]) do continue
			got := fmt.tprintf("%s:%s+%s %s", fields[2], fields[3], fields[4], fields[5])
			testing.expectf(t, strings.has_prefix(got, w), "round %d:\n  %s\nand not\n  %s", round, got, w)
		}
		if len(lines) == len(want) do testing.expectf(t, strings.contains(lines[3], "index 9 is out of range"), "the panic's own words: %s", lines[3])
	}
	runners, _ := os.read_all_directory_by_path(fmt.tprintf("%s/cache/sloppy/rule-runner", dir), context.allocator)
	testing.expectf(t, len(runners) == 1, "one program of rules should be in the cache, and %d files are", len(runners))
	// Off, only the top-level value is said, as nothing can ask its rule before the program runs.
	state, stdout, _, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "check", "--machine", fmt.tprintf("%s/a.slop", dir)}, env = off[:]})
	lines := strings.split_lines(strings.trim_right(string(stdout), "\n"))
	testing.expectf(t, state.exit_code == 1 && len(lines) == 1 && strings.contains(lines[0], "a top-level `Email` has to be known"), "off:\n%s", string(stdout))
	_ = os.remove_all(dir)
}

// A program of rules that's big is split into several C files, as any debug build is, where everything after the first includes is hidden from other
// programs. What its `main` includes from the system has to be before that, or it doesn't link. And what `main` calls has to be declared in its file,
// which it wasn't while an apostrophe in a `//` comment above it read as the start of a character. Either way its rules quietly waited for the
// program to run, as a settings file in YAML found, whose rules are that big. `SLOPPY_SPLIT_BYTES` splits a small one.
@(test)
a_program_of_rules_in_several_files_still_answers :: proc(t: ^testing.T) {
	dir := "build/rule_split"
	write_program(t, dir, {{"a.slop", `fn has(text: string): bool { return text.contains("@") }

type Email(string) where has(self)

fn main() {
  let nobody = Email("nobody")
  print(nobody.value)
}
`}})
	cwd, _ := os.get_working_directory(context.allocator)
	env := make([dynamic]string)
	// The C path's, which `check` takes for its rules only when asked for by name, as it builds them with the kit where there is one.
	append(&env, fmt.aprintf("XDG_CACHE_HOME=%s/%s/cache", cwd, dir), "SLOPPY_SPLIT_BYTES=2000", "SLOPPY_BACKEND=c")
	environ, _ := os.environ(context.allocator)
	for each in environ {
		if !strings.has_prefix(each, RULES_VARIABLE + "=") && !strings.has_prefix(each, "XDG_CACHE_HOME=") && !strings.has_prefix(each, "SLOPPY_SPLIT_BYTES=") && !strings.has_prefix(each, "SLOPPY_BACKEND=") do append(&env, each)
	}
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "check", "--machine", fmt.tprintf("%s/a.slop", dir)}, env = env[:]})
	testing.expectf(t, state.exit_code == 1 && strings.contains(string(stdout), "this isn't a valid `Email`"), "exit %d:\n%s%s", state.exit_code, string(stdout), string(stderr))
	_ = os.remove_all(dir)
}

// A rule that gives a `string?` holds when that's `None`, and otherwise says what's wrong in its own words, which a build shows where the value is
// written. Asked in a build, a rule can read a file and can't write one.
@(test)
a_rule_says_what_is_wrong_in_its_own_words :: proc(t: ^testing.T) {
	dir := "build/rule_words"
	write_program(t, dir, {{"a.slop", `import std/fs

fn portProblem(text: string): string? {
  let n = text.toInt() else { return Some("` + "`${text}`" + ` isn't a number") }
  if n < 1 || n > 65535 { return Some("${n} is out of range,\nas a port is from 1 to 65535") }
  return None
}

type Port(string) where portProblem(self)
type Note(string) where fs.writeText("written.txt", self).isOk()
type Kept(string) where fs.readText(self).isOk()

fn main() {
  let web = Port("8080")
  let none = Port("http")
  let far = Port("70000")
  let note = Note("hello")
  let kept = Kept("a.slop")
  let asked = Port("${web.value}x")
  print("${web.value} ${none.value} ${far.value} ${note.value} ${kept.value} ${asked.isOk()}")
}
`}})
	cwd, _ := os.get_working_directory(context.allocator)
	env := make([dynamic]string)
	append(&env, fmt.aprintf("XDG_CACHE_HOME=%s/%s/cache", cwd, dir))
	environ, _ := os.environ(context.allocator)
	for each in environ {
		if !strings.has_prefix(each, RULES_VARIABLE + "=") && !strings.has_prefix(each, "XDG_CACHE_HOME=") do append(&env, each)
	}
	want := make([dynamic]string)
	append(&want, "15:14+12 this isn't a valid `Port`: `http` isn't a number", "16:13+13 this isn't a valid `Port`: 70000 is out of range,\\nas a port is from 1 to 65535")
	// Only Linux has what keeps a rule from writing.
	when ODIN_OS == .Linux do append(&want, "17:14+13 this isn't a valid `Note`, which has to satisfy `fs.writeText(\"written.txt\", self).isOk()`")
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "check", "--machine", fmt.tprintf("%s/a.slop", dir)}, env = env[:]})
	testing.expectf(t, state.exit_code == 1, "exit %d:\n%s", state.exit_code, string(stderr))
	lines := strings.split_lines(strings.trim_right(string(stdout), "\n"))
	testing.expectf(t, len(lines) == len(want), "%d errors, not %d:\n%s%s", len(lines), len(want), string(stdout), string(stderr))
	for w, i in want {
		if i >= len(lines) do break
		fields := strings.split(lines[i], "\t")
		if !testing.expectf(t, len(fields) > 5, "a line of %d fields: %s", len(fields), lines[i]) do continue
		got := fmt.tprintf("%s:%s+%s %s", fields[2], fields[3], fields[4], fields[5])
		testing.expectf(t, got == w, "\n  %s\nand not\n  %s", got, w)
	}
	when ODIN_OS == .Linux do testing.expect(t, !os.exists(fmt.tprintf("%s/written.txt", dir)), "a rule wrote a file while a build asked it")
	_ = os.remove_all(dir)
}

// What a rule that answered printed isn't taken for what the next one that panics said, and what a rule says is cut short where it's long. A rule
// that reads stdin reads nothing, and one that writes to stdout doesn't answer for it, as the questions and answers are a copy of each.
@(test)
a_rule_is_told_only_what_it_said_itself :: proc(t: ^testing.T) {
	dir := "build/rule_said"
	write_program(t, dir, {{"a.slop", `import std/io { stdin, stdout }

fn chatty(text: string): string? {
  print("printed by ${text}")
  return None
}
type Chatty(string) where chatty(self)

fn fails(text: string): string? {
  print("printed before failing")
  let xs = [1]
  return Some("${xs[text.length]}")
}
type Fails(string) where fails(self)

fn long(text: string): string? { return Some("é".repeat(5000)) }
type Long(string) where long(self)

fn writes(text: string): string? {
  stdout.write("a line on stdout\n")
  stdout.flush()
  return None
}
type Writes(string) where writes(self)

fn reads(text: string): string? { return Some("read ${stdin.readLine() ?? "nothing"}") }
type Reads(string) where reads(self)

fn main() {
  let a = Chatty("one")
  let w = Writes("x")
  let b = Chatty("two")
  let c = Fails("xy")
  let d = Long("x")
  let r = Reads("x")
  let after = Writes("y")
  print("${a.value}${b.value}${c.value}${d.value}${w.value}${r.value}${after.value}")
}
`}})
	cwd, _ := os.get_working_directory(context.allocator)
	env := make([dynamic]string)
	append(&env, fmt.aprintf("XDG_CACHE_HOME=%s/%s/cache", cwd, dir))
	environ, _ := os.environ(context.allocator)
	for each in environ {
		if !strings.has_prefix(each, RULES_VARIABLE + "=") && !strings.has_prefix(each, "XDG_CACHE_HOME=") do append(&env, each)
	}
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "check", "--machine", fmt.tprintf("%s/a.slop", dir)}, env = env[:]})
	testing.expectf(t, state.exit_code == 1, "exit %d:\n%s", state.exit_code, string(stderr))
	lines := strings.split_lines(strings.trim_right(string(stdout), "\n"))
	testing.expectf(t, len(lines) == 3, "3 errors, not %d:\n%s%s", len(lines), string(stdout), string(stderr))
	if len(lines) == 3 {
		failed := strings.split(lines[0], "\t")[5]
		testing.expectf(t, strings.has_prefix(failed, "the rule of `Fails`, `fails(self)`, didn't say whether this is valid: printed before failing\\n") && !strings.contains(failed, "printed by"), "%s", failed)
		long := strings.split(lines[1], "\t")[5]
		testing.expectf(t, strings.has_prefix(long, "this isn't a valid `Long`: éé") && strings.has_suffix(long, "é... (10000 bytes in all)") && len(long) < 2100, "%s", long)
		read := strings.split(lines[2], "\t")[5]
		testing.expectf(t, read == "this isn't a valid `Reads`: read nothing", "%s", read)
	}
	_ = os.remove_all(dir)
}

// What a build runs is kept from every new socket, as each way to a network starts with one: TCP over IPv4 and IPv6, a UNIX socket such as a
// daemon's, a ring of io_uring that would make its own, and a helper that would look a name up in DNS. A pair of sockets that only reach each
// other is still allowed, and so is a rule that only works something out.
@(test)
what_a_build_runs_makes_no_sockets :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux do return
	dir := "build/limited_sockets"
	write_program(t, dir, {{"reach.h", `const char *open_socket(int family);
const char *reach_unix(const char *path);
const char *open_ring(void);
const char *ask_dns_helper(void);
const char *make_pair(void);
`}, {"reach.c", `#include <errno.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/un.h>
#include <unistd.h>

static const char *said(int ok) { return ok ? "made" : errno == EACCES ? "refused" : strerror(errno); }

const char *open_socket(int family) {
  int fd = socket(family, SOCK_STREAM, 0);
  if (fd >= 0) close(fd);
  return said(fd >= 0);
}

const char *reach_unix(const char *path) {
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) return said(0);
  struct sockaddr_un at = {0};
  at.sun_family = AF_UNIX;
  strncpy(at.sun_path, path, sizeof at.sun_path - 1);
  int ok = connect(fd, (struct sockaddr *)&at, sizeof at) == 0;
  close(fd);
  return ok ? "made" : strerror(errno);
}

const char *open_ring(void) {
  unsigned char params[120] = {0};
  long fd = syscall(425, 1, params);
  if (fd >= 0) close((int)fd);
  return said(fd >= 0);
}

const char *ask_dns_helper(void) { return said(syscall(SYS_request_key, "dns_resolver", "localhost", NULL, 0) >= 0); }

const char *make_pair(void) {
  int ends[2];
  int ok = socketpair(AF_UNIX, SOCK_STREAM, 0, ends) == 0;
  if (ok) {
    close(ends[0]);
    close(ends[1]);
  }
  return said(ok);
}
`}, {"a.slop", `link "reach.c"

extern "reach.h" {
  fn open_socket(family: i32): string
  fn reach_unix(path: string): string
  fn open_ring(): string
  fn ask_dns_helper(): string
  fn make_pair(): string
}

fn main() {
  print("inet ${open_socket(2)}, inet6 ${open_socket(10)}, unix ${reach_unix("/var/run/docker.sock")}")
  print("io_uring ${open_ring()}, request_key ${ask_dns_helper()}, socketpair ${make_pair()}")
}
`}, {"b.slop", `type Even(int) where halves(self)
fn halves(n: int): bool { return n / 2 * 2 == n }

fn main() {
  let odd = Even(3)
  print("${odd.value}")
}
`}})
	code, output := sloppy_in(dir, "run", "--limited", "a.slop")
	want := "inet refused, inet6 refused, unix refused\nio_uring refused, request_key refused, socketpair made\n"
	testing.expectf(t, code == 0 && output == want, "exit %d:\n%s", code, output)
	// Not limited, the same program makes a socket, so it's the limits that refused one.
	code, output = sloppy_in(dir, "run", "a.slop")
	testing.expectf(t, code == 0 && strings.has_prefix(output, "inet made"), "not limited, exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "check", "--machine", "b.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "this isn't a valid `Even`"), "a rule that only works something out, exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
}

// A value written out that breaks a rule with an `else` is told the author's text, which is what the program says of one when it runs, and the rule
// is the help. That's so whether the checker works the rule out or the rule is asked, and with a code as well.
@(test)
a_rules_else_is_what_a_build_says :: proc(t: ^testing.T) {
	dir := "build/rule_else"
	write_program(t, dir, {{"a.slop", `type Age(int) where self >= 0 else "an age can't be negative"

fn main() {
  let a = Age(-3)
  print("${a.value}")
}
`}, {"b.slop", `type Even(int) where isEven(self) else Invalid("odd", "has to be even")
fn isEven(n: int): bool { return n % 2 == 0 }

fn main() {
  let e = Even(3)
  print("${e.value}")
}
`}})
	cwd, _ := os.get_working_directory(context.allocator)
	env := make([dynamic]string)
	append(&env, fmt.aprintf("XDG_CACHE_HOME=%s/%s/cache", cwd, dir))
	environ, _ := os.environ(context.allocator)
	for each in environ {
		if !strings.has_prefix(each, RULES_VARIABLE + "=") && !strings.has_prefix(each, "XDG_CACHE_HOME=") do append(&env, each)
	}
	cases := [][2]string {
		{"a.slop", "4:11 this isn't a valid `Age`: an age can't be negative / Its rule is `self >= 0`."},
		{"b.slop", "5:11 this isn't a valid `Even`: has to be even / Its rule is `isEven(self)`."},
	}
	for each in cases {
		state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "check", "--machine", fmt.tprintf("%s/%s", dir, each[0])}, env = env[:]})
		testing.expectf(t, state.exit_code == 1, "%s: exit %d:\n%s", each[0], state.exit_code, string(stderr))
		lines := strings.split_lines(strings.trim_right(string(stdout), "\n"))
		fields := strings.split(lines[0], "\t")
		got := len(lines) == 1 && len(fields) > 6 ? fmt.tprintf("%s:%s %s / %s", fields[2], fields[3], fields[5], fields[6]) : string(stdout)
		testing.expectf(t, got == each[1], "%s:\n  %s\nand not\n  %s", each[0], got, each[1])
	}
	_ = os.remove_all(dir)
}

// Every value written out wrong is said, both those the checker works out and those whose rule is asked, as a broken rule leaves nothing that the
// program of rules can't be made from. Before, a value the checker had said was wrong kept the rest from being asked, so only the first was said.
// Any other mistake still does, and they're asked once it's put right.
@(test)
a_value_the_checker_refuses_doesnt_keep_the_rest_from_being_asked :: proc(t: ^testing.T) {
	dir := "build/rule_mixed"
	write_program(t, dir, {{"a.slop", `import std/money { Money }

type Age(int) where self >= 0
type Even(int) where isEven(self)
fn isEven(n: int): bool { return n % 2 == 0 }

fn main() {
  let a = Age(-3)
  let b = Money { amount: 1.505, currency: .NOK }
  let c = Even(3)
  let d = Money { amount: 2.505, currency: .NOK }
  print("${a.value} ${b} ${c.value} ${d}")
}
`}, {"b.slop", `type Even(int) where isEven(self)
fn isEven(n: int): bool { return n % 2 == 0 }

fn main() {
  let c = Even(3)
  let n: int = "two"
  print("${c.value} ${n}")
}
`}})
	cwd, _ := os.get_working_directory(context.allocator)
	env := make([dynamic]string)
	append(&env, fmt.aprintf("XDG_CACHE_HOME=%s/%s/cache", cwd, dir))
	environ, _ := os.environ(context.allocator)
	for each in environ {
		if !strings.has_prefix(each, RULES_VARIABLE + "=") && !strings.has_prefix(each, "XDG_CACHE_HOME=") do append(&env, each)
	}
	cases := []struct {
		file: string,
		want: []string,
	} {
		{"a.slop", {
			"8:11 this isn't a valid `Age`, which has to satisfy `self >= 0`",
			"9:11 this isn't a valid `Money`: `1.505` has more places than NOK's 2",
			"10:11 this isn't a valid `Even`, which has to satisfy `isEven(self)`",
			"11:11 this isn't a valid `Money`: `2.505` has more places than NOK's 2",
		}},
		{"b.slop", {"6:16 expected `int`, but this is `string`"}},
	}
	for each in cases {
		state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "check", "--machine", fmt.tprintf("%s/%s", dir, each.file)}, env = env[:]})
		testing.expectf(t, state.exit_code == 1, "%s: exit %d:\n%s", each.file, state.exit_code, string(stderr))
		lines := strings.split_lines(strings.trim_right(string(stdout), "\n"))
		testing.expectf(t, len(lines) == len(each.want), "%s: %d errors, not %d:\n%s%s", each.file, len(lines), len(each.want), string(stdout), string(stderr))
		for w, i in each.want {
			if i >= len(lines) do break
			fields := strings.split(lines[i], "\t")
			got := len(fields) > 5 ? fmt.tprintf("%s:%s %s", fields[2], fields[3], fields[5]) : lines[i]
			testing.expectf(t, got == w, "%s:\n  %s\nand not\n  %s", each.file, got, w)
		}
	}
	_ = os.remove_all(dir)
}

// A part of a value that's a record, a list, optional or another type with a rule is sent as the JSON its type is read from, so a rule about the
// whole value can be asked. A part that can't be sent, as a function can't, leaves the rule for when the program runs.
@(test)
a_rule_is_asked_about_a_value_with_parts_of_its_own :: proc(t: ^testing.T) {
	dir := "build/rule_parts"
	write_program(t, dir, {{"a.slop", `type Point = { x: int, y: int }
type Even(int) where isEven(self)
fn isEven(n: int): bool { return n % 2 == 0 }

type Line = { from: Point, to: Point, label: string?, tags: List<string>, weight: Even } where lineProblem(self)

fn lineProblem(line: Line): string? {
  if line.from == line.to { return Some("it starts and ends at ${line.from.x},${line.from.y}") }
  if line.tags.length > 2 { return Some("${line.tags.length} tags, and at most two fit") }
  if let label = line.label { if label.length == 0 { return Some("a label can't be empty") } }
  return None
}

type Evens(List<int>) where allEven(self)
fn allEven(items: List<int>): bool {
  for n in items { if n % 2 != 0 { return false } }
  return true
}

type Holder = { run: fn(): int, n: int } where positive(self.n)
fn positive(n: int): bool { return n > 0 }

fn main() {
  let a = Line { from: Point { x: 1, y: 2 }, to: Point { x: 3, y: 4 }, label: "a \"b\"\n", tags: ["x"], weight: Even(2) }
  let b = Line { from: Point { x: 1, y: 2 }, to: Point { x: 1, y: 2 }, label: None, tags: [], weight: Even(2) }
  let c = Line { from: Point { x: 1, y: 2 }, to: Point { x: 3, y: 4 }, label: None, tags: ["x", "y", "z"], weight: Even(2) }
  let d = Line { from: Point { x: 1, y: 2 }, to: Point { x: 3, y: 4 }, label: "", tags: [], weight: Even(4) }
  let e = Evens([2, 4, 6])
  let f = Evens([2, 5])
  let g = Holder { run: () => 1, n: 0 }
  print("${a.tags.length} ${b.tags.length} ${c.tags.length} ${d.tags.length} ${e.value.length} ${f.value.length} ${g.n}")
}
`}})
	cwd, _ := os.get_working_directory(context.allocator)
	env := make([dynamic]string)
	append(&env, fmt.aprintf("XDG_CACHE_HOME=%s/%s/cache", cwd, dir))
	environ, _ := os.environ(context.allocator)
	for each in environ {
		if !strings.has_prefix(each, RULES_VARIABLE + "=") && !strings.has_prefix(each, "XDG_CACHE_HOME=") do append(&env, each)
	}
	want := []string{
		"25:11 this isn't a valid `Line`: it starts and ends at 1,2",
		"26:11 this isn't a valid `Line`: 3 tags, and at most two fit",
		"27:11 this isn't a valid `Line`: a label can't be empty",
		"29:11 this isn't a valid `Evens`, which has to satisfy `allEven(self)`",
	}
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "check", "--machine", fmt.tprintf("%s/a.slop", dir)}, env = env[:]})
	testing.expectf(t, state.exit_code == 1, "exit %d:\n%s", state.exit_code, string(stderr))
	lines := strings.split_lines(strings.trim_right(string(stdout), "\n"))
	testing.expectf(t, len(lines) == len(want), "%d errors, not %d:\n%s%s", len(lines), len(want), string(stdout), string(stderr))
	for w, i in want {
		if i >= len(lines) do break
		fields := strings.split(lines[i], "\t")
		if !testing.expectf(t, len(fields) > 5, "a line of %d fields: %s", len(fields), lines[i]) do continue
		got := fmt.tprintf("%s:%s %s", fields[2], fields[3], fields[5])
		testing.expectf(t, got == w, "\n  %s\nand not\n  %s", got, w)
	}
	_ = os.remove_all(dir)
}

// A part is read back with the direct JSON reader, with no long way behind it, so what that reader takes decides which written-out values a
// build asks about. Since it reads every width of whole number, an `f32` and a type with a rule around one, a literal that breaks a rule
// with such a part is an error where it was a panic when the program ran. A `Char` still waits, as a part that can't be sent.
@(test)
a_rule_is_asked_about_parts_of_every_width :: proc(t: ^testing.T) {
	dir := "build/rule_widths"
	write_program(t, dir, {{"a.slop", `type Big = { n: u64, name: string } where small(self.n) else "u64 field"
fn small(n: u64): bool { return n < u64(10) }

type Bytes3 = { parts: List<u8> } where few(self.parts) else "list of u8"
fn few(parts: List<u8>): bool { return parts.length < 2 }

type Opt = { n: u8?, m: int } where unset(self.n) else "optional u8"
fn unset(n: u8?): bool { return n is None }

type Inner = { n: i16 }
type Outer = { inner: Inner, m: int } where zero(self.inner) else "record with an i16"
fn zero(inner: Inner): bool { return inner.n == i16(0) }

type Ratio = { parts: List<f32> } where none(self.parts) else "list of f32"
fn none(parts: List<f32>): bool { return parts.isEmpty() }

type Letter = { c: Char, m: int } where vowel(self.c) else "Char field"
fn vowel(c: Char): bool { return c == 'a' }

type Ident(u64) where tiny(self) else "a u64 itself"
fn tiny(n: u64): bool { return n < u64(10) }

fn main() {
  let a = Big { n: 50, name: "x" }
  let b = Bytes3 { parts: [1, 2, 3] }
  let c = Opt { n: 5, m: 1 }
  let d = Outer { inner: Inner { n: 7 }, m: 1 }
  let e = Ratio { parts: [1.5] }
  let f = Letter { c: 'x', m: 1 }
  let g = Ident(50)
  print("${a.name} ${b.parts.length} ${c.m} ${d.m} ${e.parts.length} ${f.m} ${g.value}")
}
`}})
	cwd, _ := os.get_working_directory(context.allocator)
	env := make([dynamic]string)
	append(&env, fmt.aprintf("XDG_CACHE_HOME=%s/%s/cache", cwd, dir))
	environ, _ := os.environ(context.allocator)
	for each in environ {
		if !strings.has_prefix(each, RULES_VARIABLE + "=") && !strings.has_prefix(each, "XDG_CACHE_HOME=") do append(&env, each)
	}
	want := []string{
		"24:11 this isn't a valid `Big`: u64 field",
		"25:11 this isn't a valid `Bytes3`: list of u8",
		"26:11 this isn't a valid `Opt`: optional u8",
		"27:11 this isn't a valid `Outer`: record with an i16",
		"28:11 this isn't a valid `Ratio`: list of f32",
		"30:11 this isn't a valid `Ident`: a u64 itself",
	}
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "check", "--machine", fmt.tprintf("%s/a.slop", dir)}, env = env[:]})
	testing.expectf(t, state.exit_code == 1, "exit %d:\n%s", state.exit_code, string(stderr))
	lines := strings.split_lines(strings.trim_right(string(stdout), "\n"))
	testing.expectf(t, len(lines) == len(want), "%d errors, not %d:\n%s%s", len(lines), len(want), string(stdout), string(stderr))
	for w, i in want {
		if i >= len(lines) do break
		fields := strings.split(lines[i], "\t")
		if !testing.expectf(t, len(fields) > 5, "a line of %d fields: %s", len(fields), lines[i]) do continue
		got := fmt.tprintf("%s:%s %s", fields[2], fields[3], fields[5])
		testing.expectf(t, got == w, "\n  %s\nand not\n  %s", got, w)
	}
	_ = os.remove_all(dir)
}

// A variant of a union of names is sent as its name, and a `Decimal` as the text it's written with, so `12.500` keeps its three places. Before, the
// first was a part that can't be sent, which left a written-out value to panic when the program ran, and the second went as a float. One with an
// exponent is sent written out, as `1e-40` is more digits than its text, which what's parsed is held to.
@(test)
a_variant_and_a_decimal_are_sent_as_written :: proc(t: ^testing.T) {
	dir := "build/rule_variant_decimal"
	write_program(t, dir, {{"a.slop", `import std/decimal { Decimal }

type Unit(places: int) =
  | Whole(0)
  | Cents(2)

type Amount = { value: Decimal, unit: Unit } where placesProblem(self)

fn placesProblem(a: Amount): string? {
  if a.value.scale > a.unit.places { return Some("${a.value} has more than ${a.unit.places} places") }
  return None
}

type Price(Decimal) where self.scale <= 2 || never(self)
fn never(_: Decimal): bool { return false }

fn main() {
  let a = Amount { value: 12.50, unit: .Cents }
  let b = Amount { value: 12.500, unit: Unit.Cents }
  let c = Amount { value: -0.5, unit: .Whole }
  let d = Amount { value: 1_000, unit: .Whole }
  let e = Price(12.500)
  let f = Price(-1_000.25)
  let g = Amount { value: 1.5e-3, unit: .Cents }
  let h = Price(1e-40)
  let i = Amount { value: 2.5e1, unit: .Whole }
  print("${a.value} ${b.value} ${c.value} ${d.value} ${e.value} ${f.value} ${g.value} ${h.value} ${i.value}")
}
`}})
	cwd, _ := os.get_working_directory(context.allocator)
	env := make([dynamic]string)
	append(&env, fmt.aprintf("XDG_CACHE_HOME=%s/%s/cache", cwd, dir))
	environ, _ := os.environ(context.allocator)
	for each in environ {
		if !strings.has_prefix(each, RULES_VARIABLE + "=") && !strings.has_prefix(each, "XDG_CACHE_HOME=") do append(&env, each)
	}
	want := []string{
		"19:11 this isn't a valid `Amount`: 12.500 has more than 2 places",
		"20:11 this isn't a valid `Amount`: -0.5 has more than 0 places",
		"22:11 this isn't a valid `Price`, which has to satisfy `self.scale <= 2 || never(self)`",
		"24:11 this isn't a valid `Amount`: 0.0015 has more than 2 places",
		"25:11 this isn't a valid `Price`, which has to satisfy `self.scale <= 2 || never(self)`",
	}
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "check", "--machine", fmt.tprintf("%s/a.slop", dir)}, env = env[:]})
	testing.expectf(t, state.exit_code == 1, "exit %d:\n%s", state.exit_code, string(stderr))
	lines := strings.split_lines(strings.trim_right(string(stdout), "\n"))
	testing.expectf(t, len(lines) == len(want), "%d errors, not %d:\n%s%s", len(lines), len(want), string(stdout), string(stderr))
	for w, i in want {
		if i >= len(lines) do break
		fields := strings.split(lines[i], "\t")
		if !testing.expectf(t, len(fields) > 5, "a line of %d fields: %s", len(fields), lines[i]) do continue
		got := fmt.tprintf("%s:%s %s", fields[2], fields[3], fields[5])
		testing.expectf(t, got == w, "\n  %s\nand not\n  %s", got, w)
	}
	_ = os.remove_all(dir)
}

// A literal for a `comptime` parameter is the value of the parameter's type, so that type's rule is asked when the program is built, in the
// rule's own words. A pattern's rule is the library's own compiling of it, which is C.
@(test)
a_wrong_literal_for_a_comptime_parameter_doesnt_compile :: proc(t: ^testing.T) {
	dir := "build/rule_comptime"
	write_program(t, dir, {{"a.slop", `import std/regex

fn portProblem(text: string): string? {
  let n = text.toInt() else { return Some("` + "`${text}`" + ` isn't a number") }
  if n < 1 || n > 65535 { return Some("${n} is out of range") }
  return None
}

type Port(string) where portProblem(self)

fn listen(comptime port: Port): string { return "listening on ${port.value}" }

fn main() {
  print(listen("8080"))
  print(listen("http"))
  print(listen("70000"))
  let word = regex.of("[a-z]+")
  let open = regex.of("[a-z")
  print("${word.isMatch("a")} ${open.isMatch("a")}")
}
`}})
	cwd, _ := os.get_working_directory(context.allocator)
	env := make([dynamic]string)
	append(&env, fmt.aprintf("XDG_CACHE_HOME=%s/%s/cache", cwd, dir))
	environ, _ := os.environ(context.allocator)
	for each in environ {
		if !strings.has_prefix(each, RULES_VARIABLE + "=") && !strings.has_prefix(each, "XDG_CACHE_HOME=") do append(&env, each)
	}
	want := []string{
		"15:16 this isn't a valid `Port`: `http` isn't a number",
		"16:16 this isn't a valid `Port`: 70000 is out of range",
		"18:23 this isn't a valid `Pattern`: `[a-z`: the `[` at byte 0 is never closed",
	}
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "check", "--machine", fmt.tprintf("%s/a.slop", dir)}, env = env[:]})
	testing.expectf(t, state.exit_code == 1, "exit %d:\n%s", state.exit_code, string(stderr))
	lines := strings.split_lines(strings.trim_right(string(stdout), "\n"))
	testing.expectf(t, len(lines) == len(want), "%d errors, not %d:\n%s%s", len(lines), len(want), string(stdout), string(stderr))
	for w, i in want {
		if i >= len(lines) do break
		fields := strings.split(lines[i], "\t")
		if !testing.expectf(t, len(fields) > 5, "a line of %d fields: %s", len(fields), lines[i]) do continue
		got := fmt.tprintf("%s:%s %s", fields[2], fields[3], fields[5])
		testing.expectf(t, got == w, "\n  %s\nand not\n  %s", got, w)
	}
	_ = os.remove_all(dir)
}

// A default for a `comptime` parameter whose type is of the function's own type parameters is written out at each call that leaves it out, so its
// rule is asked for the type it is there, and an `inline for` over it is worked out for that call, in a generic function as in any other. A function
// made for what a loop goes over is shared by every call whose loops go over the same, whatever else they pass.
@(test)
a_generic_comptime_default_is_asked_at_each_call :: proc(t: ^testing.T) {
	dir := "build/rule_generic_default"
	program :: proc(last: string) -> string {
		return strings.concatenate({`type Unit<T>(string) where unitProblem<T>(self)

fn unitProblem<T>(text: string): string? {
  return match type T {
    int => if text.isEmpty() { Some("a whole number needs a unit") } else { None }
    _ => None
  }
}

fn given(unit: string): List<string> { return if unit.isEmpty() { [] } else { [unit] } }

fn spelled(text: string): string { return "${text} (${text.length} letters)" }

fn label<T>(value: T, comptime note: string, comptime unit: Unit<T> = ""): string {
  var out = "${note}${value}"
  inline for u in given(unit.value) { out = "${out} ${spelled(u)}" }
  return out
}

fn main() {
  let n: int = 3
  print(label("plain", "a: "))
  print(label("other", "b: "))
  print(label(n, "c: ", unit: "kg"))
  `, last, `
}
`})
	}
	cwd, _ := os.get_working_directory(context.allocator)
	env := make([dynamic]string)
	append(&env, fmt.aprintf("XDG_CACHE_HOME=%s/%s/cache", cwd, dir))
	environ, _ := os.environ(context.allocator)
	for each in environ {
		if !strings.has_prefix(each, RULES_VARIABLE + "=") && !strings.has_prefix(each, "XDG_CACHE_HOME=") do append(&env, each)
	}
	write_program(t, dir, {{"a.slop", program(`print(label(n, "d: "))`)}})
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "check", "--machine", fmt.tprintf("%s/a.slop", dir)}, env = env[:]})
	testing.expectf(t, state.exit_code == 1, "exit %d:\n%s", state.exit_code, string(stderr))
	lines := strings.split_lines(strings.trim_right(string(stdout), "\n"))
	testing.expectf(t, len(lines) == 1, "one error, not %d:\n%s%s", len(lines), string(stdout), string(stderr))
	if len(lines) == 1 {
		fields := strings.split(lines[0], "\t")
		got := len(fields) > 5 ? fmt.tprintf("%s:%s %s", fields[2], fields[3], fields[5]) : lines[0]
		want := "25:9 this isn't a valid `Unit<int>`: a whole number needs a unit"
		testing.expectf(t, got == want, "\n  %s\nand not\n  %s", want, got)
	}
	// Without it, the rule isn't asked when the program runs, and the loop is no loop: what it goes over isn't worked out there.
	write_program(t, dir, {{"a.slop", program("")}})
	state, stdout, stderr, _ = exec_through_signals(os.Process_Desc{command = {"build/sloppy", "emit-c", fmt.tprintf("%s/a.slop", dir)}, env = env[:]})
	made := string(stdout)
	testing.expectf(t, state.exit_code == 0, "exit %d:\n%s", state.exit_code, string(stderr))
	testing.expectf(t, !strings.contains(made, "__where_Unit") && !strings.contains(made, "f_given("), "the rule and the loop are worked out in the build:\n%s", made)
	testing.expectf(t, strings.count(made, "_f_label_lent(SlString * sl_a0, SlString * sl_a1, SlString * sl_a2) {") == 1, "the two calls with no unit share one function:\n%s", made)
	state, stdout, stderr, _ = exec_through_signals(os.Process_Desc{command = {"build/sloppy", "run", fmt.tprintf("%s/a.slop", dir)}, env = env[:]})
	testing.expectf(t, state.exit_code == 0 && string(stdout) == "a: plain\nb: other\nc: 3 kg (2 letters)\n", "exit %d:\n%s%s", state.exit_code, string(stdout), string(stderr))
	_ = os.remove_all(dir)
}

// What an `inline for` goes over is worked out by a build for a call that writes its `comptime` arguments out. One that panics there would
// panic when the program runs too, so it's an error at the call, as a rule's panic is. A call that passes its own on stays a loop.
@(test)
a_loop_that_panics_in_a_build_is_an_error_at_the_call :: proc(t: ^testing.T) {
	dir := "build/rule_loop_panics"
	write_program(t, dir, {{"a.slop", `fn upTo(n: int): List<int> {
  if n == 3 { panic("three is not allowed") }
  return [n]
}

fn total(comptime n: int): int {
  var t = 0
  inline for i in upTo(n) { t += i }
  return t
}

fn passedOn(comptime n: int): int { return total(n) }

// Functions can't be written out as source, which is the build's limit and not a panic of the program's, so this stays a loop.
fn makers(n: int): List<fn(): int> { return [() => n] }

fn called(comptime n: int): int {
  var t = 0
  inline for f in makers(n) { t += f() }
  return t
}

fn main() {
  print("${total(2)}")
  print("${total(3)}")
  print("${passedOn(3)} ${called(1)}")
}
`}})
	cwd, _ := os.get_working_directory(context.allocator)
	env := make([dynamic]string)
	append(&env, fmt.aprintf("XDG_CACHE_HOME=%s/%s/cache", cwd, dir))
	environ, _ := os.environ(context.allocator)
	for each in environ {
		if !strings.has_prefix(each, RULES_VARIABLE + "=") && !strings.has_prefix(each, "XDG_CACHE_HOME=") do append(&env, each)
	}
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "check", "--machine", fmt.tprintf("%s/a.slop", dir)}, env = env[:]})
	testing.expectf(t, state.exit_code == 1, "exit %d:\n%s", state.exit_code, string(stderr))
	lines := strings.split_lines(strings.trim_right(string(stdout), "\n"))
	testing.expectf(t, len(lines) == 1, "one error, not %d:\n%s%s", len(lines), string(stdout), string(stderr))
	if len(lines) == 1 {
		fields := strings.split(lines[0], "\t")
		got := len(fields) > 5 ? fmt.tprintf("%s:%s %s", fields[2], fields[3], fields[5]) : lines[0]
		want := "25:12 `upTo(n)` panicked while the build evaluated the `inline for` in `total` for this call: "
		testing.expectf(t, strings.has_prefix(got, want) && strings.has_suffix(got, "a.slop:2: panic: three is not allowed"), "\n  %s...\nand not\n  %s", want, got)
	}
	_ = os.remove_all(dir)
}

// A value written out in a template whose type's rule is of the template's own `T` is asked for each instance, once code is generated, and a
// wrong one is said as the instance's mistakes are. A parameter's default is asked at each call that leaves it out, as before.
@(test)
a_rule_in_a_templates_instance_is_asked_for_its_types :: proc(t: ^testing.T) {
	dir := "build/rule_in_an_instance"
	write_program(t, dir, {{"a.slop", `type Cells<T>(int) where cellsProblem<T>(self)

fn cellsProblem<T>(n: int): string? {
  return match type T {
    int => None
    _ => Some("a cell can't hold this")
  }
}

fn decode<T>(text: string): string {
  match type T { _ => {} }
  let c: Cells<T> = Cells(0)
  return "${text}${c.value}"
}

fn main() {
  print(decode<int>("a"))
  print(decode<string>("b"))
}
`}})
	cwd, _ := os.get_working_directory(context.allocator)
	env := make([dynamic]string)
	append(&env, fmt.aprintf("XDG_CACHE_HOME=%s/%s/cache", cwd, dir))
	environ, _ := os.environ(context.allocator)
	for each in environ {
		if !strings.has_prefix(each, RULES_VARIABLE + "=") && !strings.has_prefix(each, "XDG_CACHE_HOME=") do append(&env, each)
	}
	for command in ([]string{"check", "build"}) {
		state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", command, "--machine", fmt.tprintf("%s/a.slop", dir)}, env = env[:]})
		testing.expectf(t, state.exit_code == 1, "%s: exit %d:\n%s", command, state.exit_code, string(stderr))
		said := strings.concatenate({string(stdout), string(stderr)})
		testing.expectf(t, strings.count(said, "this isn't a valid `Cells<string>`: a cell can't hold this") == 1 && !strings.contains(said, "Cells<int>"), "%s: one error, for `string`:\n%s", command, said)
	}
	_ = os.remove_all(dir)
}

// A pattern that reads its matches into a record has that record's fields as its named groups, which is the pattern's rule, asked when the
// program is built with the library's own compiling of it.
@(test)
a_pattern_and_the_record_it_reads_into_have_to_agree :: proc(t: ^testing.T) {
	dir := "build/rule_captures"
	write_program(t, dir, {{"a.slop", `import std/regex

type Stamp = { year: int, month: string }

fn main() {
  let right = regex.capturing<Stamp>("(?<year>\\d{4})-(?<month>\\d\\d)")
  let missing = regex.capturing<Stamp>("(?<year>\\d{4})")
  let extra = regex.capturing<Stamp>("(?<year>\\d{4})(?<month>\\d\\d)(?<day>\\d\\d)")
  let broken = regex.capturing<Stamp>("(?<year>\\d{4}")
  let skipped = regex.capturing<Stamp>("(?<year>\\d{4})(?:-(?<month>\\d\\d))?")
  let either = regex.capturing<Stamp>("(?<year>\\d{4})-(?<month>\\d\\d)|x")
  let optional = regex.capturing<Dated>("(?<year>\\d{4})(?:-(?<month>\\d\\d))?")
  print("${right.find("x") == Ok(None)} ${missing.find("x") == Ok(None)} ${extra.find("x") == Ok(None)} ${broken.find("x") == Ok(None)}")
  print("${skipped.find("x") == Ok(None)} ${either.find("x") == Ok(None)} ${optional.find("x") == Ok(None)}")
}

type Dated = { year: int, month: string? }
`}})
	cwd, _ := os.get_working_directory(context.allocator)
	env := make([dynamic]string)
	append(&env, fmt.aprintf("XDG_CACHE_HOME=%s/%s/cache", cwd, dir))
	environ, _ := os.environ(context.allocator)
	for each in environ {
		if !strings.has_prefix(each, RULES_VARIABLE + "=") && !strings.has_prefix(each, "XDG_CACHE_HOME=") do append(&env, each)
	}
	want := []string{
		"7:40 this isn't a valid `regex.Captures<Stamp>`: `(?<year>\\\\d{4})` has no group called `month`, which is a field of what it's read into",
		"8:38 this isn't a valid `regex.Captures<Stamp>`: the group `day` of `(?<year>\\\\d{4})(?<month>\\\\d\\\\d)(?<day>\\\\d\\\\d)` isn't a field of what it's read into",
		"9:39 this isn't a valid `regex.Captures<Stamp>`: `(?<year>\\\\d{4}`: the `(` at byte 0 is never closed",
		"10:40 this isn't a valid `regex.Captures<Stamp>`: the group `month` of `(?<year>\\\\d{4})(?:-(?<month>\\\\d\\\\d))?` might not take part in a match, so its field has to be optional, as `month: string?`, or have a default",
		"11:39 this isn't a valid `regex.Captures<Stamp>`: the group `year` of `(?<year>\\\\d{4})-(?<month>\\\\d\\\\d)|x` might not take part in a match, so its field has to be optional, as `year: int?`, or have a default",
	}
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "check", "--machine", fmt.tprintf("%s/a.slop", dir)}, env = env[:]})
	testing.expectf(t, state.exit_code == 1, "exit %d:\n%s", state.exit_code, string(stderr))
	lines := strings.split_lines(strings.trim_right(string(stdout), "\n"))
	testing.expectf(t, len(lines) == len(want), "%d errors, not %d:\n%s%s", len(lines), len(want), string(stdout), string(stderr))
	for w, i in want {
		if i >= len(lines) do break
		fields := strings.split(lines[i], "\t")
		if !testing.expectf(t, len(fields) > 5, "a line of %d fields: %s", len(fields), lines[i]) do continue
		got := fmt.tprintf("%s:%s %s", fields[2], fields[3], fields[5])
		testing.expectf(t, got == w, "\n  %s\nand not\n  %s", got, w)
	}
	_ = os.remove_all(dir)
}

// A template written out with its pattern is checked against that pattern when the program is built, in the words `Regex.replacement` would
// give as its `Err`, and a pattern written out as a top-level value counts as written out.
@(test)
a_replacement_written_out_with_its_pattern_is_checked_when_the_program_is_built :: proc(t: ^testing.T) {
	dir := "build/rule_rewrite"
	write_program(t, dir, {{"a.slop", `import std/regex

let DATE = "(?<year>\\d{4})-(\\d{2})"
let swap = regex.rewrite(.{ pattern: "(\\d+)-(\\d+)", to: "$2-$1" })

fn main() {
  let slashed = regex.rewrite(.{ pattern: DATE, to: "$2/$<year>" })
  let number = regex.rewrite(.{ pattern: DATE, to: "$3" })
  let name = regex.rewrite(.{ pattern: DATE, to: "$<day>" })
  let open = regex.rewrite(.{ pattern: DATE, to: "x $<year" })
  let broken = regex.rewrite(.{ pattern: "(\\d+", to: "$1" })
  print("${swap.replace("1-2")} ${slashed} ${number} ${name} ${open} ${broken}")
}
`}})
	cwd, _ := os.get_working_directory(context.allocator)
	env := make([dynamic]string)
	append(&env, fmt.aprintf("XDG_CACHE_HOME=%s/%s/cache", cwd, dir))
	environ, _ := os.environ(context.allocator)
	for each in environ {
		if !strings.has_prefix(each, RULES_VARIABLE + "=") && !strings.has_prefix(each, "XDG_CACHE_HOME=") do append(&env, each)
	}
	want := []string{
		"8:30 this isn't a valid `Rewrite`: `$3` names group 3, and `(?<year>\\\\d{4})-(\\\\d{2})` has groups 0 to 2, and `$$` is a dollar sign",
		"9:28 this isn't a valid `Rewrite`: `$<day>` names the group `day`, which `(?<year>\\\\d{4})-(\\\\d{2})` doesn't have, and `$$` is a dollar sign",
		"10:28 this isn't a valid `Rewrite`: the `$<` at byte 2 of `x $<year` is never closed with a `>`",
		"11:30 this isn't a valid `Rewrite`: `(\\\\d+`: the `(` at byte 0 is never closed",
	}
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "check", "--machine", fmt.tprintf("%s/a.slop", dir)}, env = env[:]})
	testing.expectf(t, state.exit_code == 1, "exit %d:\n%s", state.exit_code, string(stderr))
	lines := strings.split_lines(strings.trim_right(string(stdout), "\n"))
	testing.expectf(t, len(lines) == len(want), "%d errors, not %d:\n%s%s", len(lines), len(want), string(stdout), string(stderr))
	for w, i in want {
		if i >= len(lines) do break
		fields := strings.split(lines[i], "\t")
		if !testing.expectf(t, len(fields) > 5, "a line of %d fields: %s", len(fields), lines[i]) do continue
		got := fmt.tprintf("%s:%s %s", fields[2], fields[3], fields[5])
		testing.expectf(t, got == w, "\n  %s\nand not\n  %s", got, w)
	}
	_ = os.remove_all(dir)
}

// A settings file that's there when a program is built is read then, with its profiles' files, by the rule of `config.File`: a setting there isn't
// and a value of the wrong type don't compile. A setting that isn't given is left, as the environment may give it, and so is a path that isn't
// written out. The files are found beside the program wherever the compiler is started, which here is somewhere else.
@(test)
a_settings_file_is_read_when_the_program_is_built :: proc(t: ^testing.T) {
	dir := "build/rule_config"
	program := `import std/config

type Pool = { max: int = 10, wait: Duration = Duration.seconds(5) }
type App = { port: int = 8080, url: string, pool: Pool = Pool {} }

fn main(args: List<string>): Result<void> {
  if args.length > 0 {
    let other = try config.loadFrom<App>(args[0], profiles: [])
    print("${other.port}")
    return Ok()
  }
  let app = try config.load<App>("config/app.scoop", profiles: [])
  print("${app.port} ${app.pool.max} ${app.url}")
  return Ok()
}
`
	cwd, _ := os.get_working_directory(context.allocator)
	env := make([dynamic]string)
	append(&env, fmt.aprintf("XDG_CACHE_HOME=%s/%s-cache", cwd, dir))
	environ, _ := os.environ(context.allocator)
	for each in environ {
		if !strings.has_prefix(each, RULES_VARIABLE + "=") && !strings.has_prefix(each, "XDG_CACHE_HOME=") do append(&env, each)
	}
	said :: proc(t: ^testing.T, env: []string, args: ..string) -> (int, string) {
		command := make([dynamic]string)
		append(&command, "build/sloppy")
		append(&command, ..args)
		state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = command[:], env = env})
		return state.exit_code, strings.concatenate({string(stdout), string(stderr)})
	}
	source := fmt.tprintf("%s/a.slop", dir)

	write_program(t, dir, {{"a.slop", program}, {"config/app.scoop", "prot: 9090\npool: { max: \"many\" }\n"}, {"config/app.prod.scoop", "pool: { wait: \"soon\" }\n"}, {"config/other.scoop", "nothing: 1\n"}})
	code, output := said(t, env[:], "check", source)
	testing.expectf(t, code == 1, "exit %d:\n%s", code, output)
	for want in ([]string{
		"config/app.scoop:1:1: error: prot: there's no such setting, and what there is here is port, url, pool",
		"a.slop:12:34: read as a `config.File<App>` here",
		"config/app.scoop:2:14: error: pool.max: this has to be a whole number, and it's text",
		"config/app.prod.scoop:1:15: error: pool.wait: this isn't a duration",
	}) {
		testing.expectf(t, strings.contains(output, want), "it should say\n  %s\nand says\n%s", want, output)
	}
	testing.expectf(t, !strings.contains(output, "url:") && !strings.contains(output, "other.scoop") && strings.count(output, "prot: there's") == 1, "a setting that isn't given, a file that's no profile's, and the same thing twice aren't said:\n%s", output)
	// Each is said in its file, at the key that's no setting or the value that doesn't fit, with the path in the program as where it's read.
	code, output = said(t, env[:], "check", "--machine", source)
	for want in ([]string{
		"config/app.scoop\t1\t1\t4\tprot: there's no such setting",
		"a.slop\t12\t34\t18\tread as a `config.File<App>` here",
		"config/app.scoop\t2\t14\t6\tpool.max: this has to be a whole number",
		"config/app.prod.scoop\t1\t15\t6\tpool.wait: this isn't a duration",
	}) {
		testing.expectf(t, strings.contains(output, want), "it should say\n  %s\nand says\n%s", want, output)
	}

	// A `{` that's never closed is said where it's opened, in a profile's file as in the program's own.
	write_program(t, dir, {{"a.slop", program}, {"config/app.scoop", "port: 9090\n"}, {"config/app.prod.scoop", "pool: {\n  max: 3\n"}})
	code, output = said(t, env[:], "check", "--machine", source)
	testing.expectf(t, code == 1 && strings.contains(output, "config/app.prod.scoop\t1\t7\t1\tthis `{` is never closed"), "exit %d:\n%s", code, output)

	// What's wrong in a file can be that it can't be read as one, which is said where, and not with what the file has there.
	write_program(t, dir, {{"a.slop", program}, {"config/app.scoop", "port 9090\n"}})
	code, output = said(t, env[:], "check", source)
	testing.expectf(t, code == 1 && strings.contains(output, "config/app.scoop:1:6: error: a `:` should be here, after the key, and then its value"), "exit %d:\n%s", code, output)

	// With the file right, a setting nothing gives is said by the program, as an `Err`, and a path that's only known then is read then.
	write_program(t, dir, {{"a.slop", program}, {"config/app.scoop", "port: 9090\npool: { max: 40 }\n"}, {"config/app.prod.scoop", "url: \"there\"\n"}, {"wrong.scoop", "prot: 1\n"}})
	code, output = said(t, env[:], "check", source)
	testing.expectf(t, code == 0, "a file that's right, exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "run", "a.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "url: this has to be there"), "exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "run", "a.slop", "wrong.scoop")
	testing.expectf(t, code == 1 && strings.contains(output, "the configuration has 2 problems") && strings.contains(output, "prot: there's no such setting"), "exit %d:\n%s", code, output)

	// And with no file, there's nothing to read, which is fine for a type whose defaults are enough and the program's to say otherwise.
	write_program(t, dir, {{"a.slop", program}})
	code, output = said(t, env[:], "check", source)
	testing.expectf(t, code == 0, "no file, exit %d:\n%s", code, output)

	// Left for when the program runs, nothing is read in a build, and the program reads the file as it always did, and doesn't panic over it.
	write_program(t, dir, {{"a.slop", program}, {"config/app.scoop", "prot: 9090\n"}})
	off := make([dynamic]string)
	append(&off, ..env[:])
	append(&off, RULES_VARIABLE + "=0")
	code, output = said(t, off[:], "check", source)
	testing.expectf(t, code == 0, "with rules left for run time, exit %d:\n%s", code, output)
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {fmt.tprintf("%s/build/sloppy", cwd), "run", "a.slop"}, env = off[:], working_dir = dir})
	output = strings.concatenate({string(stdout), string(stderr)})
	testing.expectf(t, state.exit_code == 1 && strings.contains(output, "the configuration has 2 problems") && !strings.contains(output, "panic"), "exit %d:\n%s", state.exit_code, output)

	// A `Decimal` is read as it's written, however long its exponent makes it, as an operator's text is trusted: in a build and when it runs.
	rated := `import std/config
import std/decimal { Decimal }

type Rates = { rate: Decimal, big: Decimal = 0 }

fn main(): Result<void> {
  let r = try config.load<Rates>("config/app.scoop", profiles: ["prod"])
  print("${r.rate} ${r.big}")
  return Ok()
}
`
	write_program(t, dir, {{"a.slop", rated}, {"config/app.scoop", "rate: 1e-40\n"}, {"config/app.prod.scoop", "big: 1e40\n"}})
	code, output = said(t, env[:], "check", source)
	testing.expectf(t, code == 0, "rate: 1e-40, exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "run", "a.slop")
	testing.expectf(t, code == 0 && strings.contains(output, "0.0000000000000000000000000000000000000001 10000000000000000000000000000000000000000"), "exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
	_ = os.remove_all(fmt.tprintf("%s-cache", dir))
}

// `cli.parse`'s `positional` and `short` name fields of the type they're read into, and a written-out list is checked when the program is built: a
// name that isn't a field is an error at its literal, in front of whoever wrote it. A subcommand that only holds a record stands for that record's
// fields, one that holds a single value has none, and so does a union of names. With the rules left for when the program runs, the same words are a
// panic there, where a wrong name used to be quietly dropped.
@(test)
the_fields_positional_and_short_name_are_checked_when_the_program_is_built :: proc(t: ^testing.T) {
	dir := "build/rule_cli"
	program := `import std/cli

type Options: Marshal = {
  verbose: bool, // say more
  jobs: int?, // how many at once
  files: List<string>, // what to work on
}

type Command: Marshal =
  | Build(Options) // make it
  | Clean // start over

type Word: Marshal = | Start | Stop

fn main(args: List<string>) {
  let good = cli.parseOrExit<Options>(args, name: "tool", positional: ["files"], short: [("v", "verbose")])
  let cmd = cli.parseOrExit<Command>(args, name: "tool", positional: ["files"], short: [("j", "jobs")])
  let wrong = cli.parseOrExit<Options>(args, name: "tool", positional: ["fle"])
  let brief = cli.parseOrExit<Options>(args, name: "tool", short: [("v", "verbos"), ("h", "verbose")])
  let word = cli.parseOrExit<Word>(args, name: "w", positional: ["x"])
  let flag = cli.parseOrExit<Options>(args, name: "tool", positional: ["verbose"])
  print("${good.files.length} ${cmd} ${debug(wrong.jobs)} ${debug(brief.jobs)} ${word} ${flag.verbose}")
}
`
	cwd, _ := os.get_working_directory(context.allocator)
	env := make([dynamic]string)
	append(&env, fmt.aprintf("XDG_CACHE_HOME=%s/%s-cache", cwd, dir))
	environ, _ := os.environ(context.allocator)
	for each in environ {
		if !strings.has_prefix(each, RULES_VARIABLE + "=") && !strings.has_prefix(each, "XDG_CACHE_HOME=") do append(&env, each)
	}
	said :: proc(t: ^testing.T, env: []string, args: ..string) -> (int, string) {
		command := make([dynamic]string)
		append(&command, "build/sloppy")
		append(&command, ..args)
		state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = command[:], env = env})
		return state.exit_code, strings.concatenate({string(stdout), string(stderr)})
	}
	source := fmt.tprintf("%s/a.slop", dir)
	write_program(t, dir, {{"a.slop", program}})
	code, output := said(t, env[:], "check", source)
	testing.expectf(t, code == 1, "exit %d:\n%s", code, output)
	// The good calls on the two lines before aren't said, and each wrong name is, at the list that names it. What can be positional leaves out a
	// `bool`, which is a switch, and a `bool` named there is said too, where it used to wait for the program to run.
	for want in ([]string{
		"a.slop:18:72: error: this isn't a valid `cli.Positionals<Options>`: there's no field `fle` to be positional, and what can be is jobs, files",
		"a.slop:19:67: error: this isn't a valid `cli.Shorts<Options>`: there's no field `verbos` for `-v` to be short for, and what there is is verbose, jobs, files",
		"`-h` is always help, so no field can be short for it",
		"a.slop:20:65: error: this isn't a valid `cli.Positionals<Word>`: there's no field `x` to be positional",
		"a.slop:21:71: error: this isn't a valid `cli.Positionals<Options>`: `verbose` is a `bool`, so it can't be positional",
	}) {
		testing.expectf(t, strings.contains(output, want), "it should say\n  %s\nand says\n%s", want, output)
	}
	testing.expectf(t, strings.count(output, "error:") == 4, "only the four wrong lists are said:\n%s", output)
	code, output = said(t, env[:], "check", "--machine", source)
	for want in ([]string{
		"a.slop\t18\t72\t7\tthis isn't a valid `cli.Positionals<Options>`: there's no field `fle` to be positional",
		"a.slop\t19\t67\t35\tthis isn't a valid `cli.Shorts<Options>`: there's no field `verbos` for `-v` to be short for",
		"a.slop\t20\t65\t5\tthis isn't a valid `cli.Positionals<Word>`: there's no field `x` to be positional",
	}) {
		testing.expectf(t, strings.contains(output, want), "it should say\n  %s\nand says\n%s", want, output)
	}
	// Left for when the program runs, nothing is said in a build, and the same words are a panic where the name was quietly dropped.
	off := make([dynamic]string)
	append(&off, ..env[:])
	append(&off, RULES_VARIABLE + "=0")
	code, output = said(t, off[:], "check", source)
	testing.expectf(t, code == 0, "with rules left for run time, exit %d:\n%s", code, output)
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {fmt.tprintf("%s/build/sloppy", cwd), "run", "a.slop", "build"}, env = off[:], working_dir = dir})
	output = strings.concatenate({string(stdout), string(stderr)})
	testing.expectf(t, state.exit_code != 0 && strings.contains(output, "panic: there's no field `fle` to be positional, and what can be is jobs, files"),"exit %d:\n%s", state.exit_code, output)
	_ = os.remove_all(dir)
	_ = os.remove_all(fmt.tprintf("%s-cache", dir))
}

// patterns in its C, and one with a format has them, in a second pass, and both read and write as they should. `__` names are the libraries' own,
// so it's asked through `xml.field`'s `format`, which is what they're for.
@(test)
a_branch_on_a_mark_is_made_only_in_a_program_with_the_mark :: proc(t: ^testing.T) {
	dir := "build/marks"
	program :: proc(entry: string) -> string {
		return strings.concatenate({`import std/xml
import std/time { PlainDate }

type Bill = { issued: PlainDate }

let bill = xml.shape<Bill>(at: [`, entry, `])

fn main() {
  let text = bill.encode(Bill { issued: PlainDate.of(2026, 11, 24).expect("a date") }, declaration: false).expect("text")
  print("${text} ${bill.decode(text).isOk()}")
}
`})
	}
	cwd, _ := os.get_working_directory(context.allocator)
	env := make([dynamic]string)
	append(&env, fmt.aprintf("XDG_CACHE_HOME=%s/%s/cache", cwd, dir))
	environ, _ := os.environ(context.allocator)
	for each in environ {
		if !strings.has_prefix(each, RULES_VARIABLE + "=") && !strings.has_prefix(each, "XDG_CACHE_HOME=") do append(&env, each)
	}
	Case :: struct {
		entry, printed: string,
		has_reader:     bool,
	}
	cases := []Case {
		{`xml.field(@.issued, "issued")`, "<Bill><issued>2026-11-24</issued></Bill> true\n", false},
		{`xml.field(@.issued, "issued", format: "dd.MM.yyyy")`, "<Bill><issued>24.11.2026</issued></Bill> true\n", true},
	}
	for each in cases {
		write_program(t, dir, {{"a.slop", program(each.entry)}})
		state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "emit-c", fmt.tprintf("%s/a.slop", dir)}, env = env[:]})
		made := string(stdout)
		testing.expectf(t, state.exit_code == 0, "exit %d:\n%s", state.exit_code, string(stderr))
		testing.expectf(t, strings.contains(made, "_f_readFields(") == each.has_reader && strings.contains(made, "_f_written(") == each.has_reader, "%s: the reader is there only with a format", each.entry)
		state, stdout, stderr, _ = exec_through_signals(os.Process_Desc{command = {"build/sloppy", "check", fmt.tprintf("%s/a.slop", dir)}, env = env[:]})
		testing.expectf(t, state.exit_code == 0, "%s: check exits %d:\n%s%s", each.entry, state.exit_code, string(stdout), string(stderr))
		state, stdout, stderr, _ = exec_through_signals(os.Process_Desc{command = {"build/sloppy", "run", fmt.tprintf("%s/a.slop", dir)}, env = env[:]})
		testing.expectf(t, state.exit_code == 0 && string(stdout) == each.printed, "%s: exit %d:\n%s%s", each.entry, state.exit_code, string(stdout), string(stderr))
	}
	_ = os.remove_all(dir)
}

// The object writer and runtime a strict build is given, SLOPPY_LAB_PLUGIN and SLOPPY_LAB_IR_ONLY, as the gate runs the lab tests with them. A
// test that needs a program of the rules with no C written is held to less without them.
strict_kit :: proc() -> (runtime, plugin: string, ok: bool) {
	plugin = os.get_env("SLOPPY_LAB_PLUGIN", context.allocator)
	runtime = os.get_env("SLOPPY_LAB_IR_ONLY", context.allocator)
	return runtime, plugin, plugin != "" && strings.has_prefix(runtime, "/")
}

// Asks what's waiting to be asked of the rules with the strict evaluator, as a check with no C would: what it can't work out is left for when the
// program runs, and the rest is said. Gives what kept it from being asked.
check_rules_strictly :: proc(file: ^Source_File) -> string {
	runtime, plugin, _ := strict_kit()
	lab_ir_rules(file)
	if len(pending_rules) == 0 && len(comptime_uses) == 0 do return ""
	return lab_ir_ask(file, runtime, plugin, false, checking = true)
}
