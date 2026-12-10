#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:unicode/utf8"

// `sloppy test --report`: the same run as `--machine`, as a child of this process, with its output handed to each report asked for. Reports live here rather than in the
// test program so a test that panics or hangs can't take them down, and a test still open when the output ends is one that didn't finish.

Report_Status :: enum {
	Passed,
	Failed,
	Unfinished,
	Skipped,
	Flaky, // with `--repeat`, failed some of its runs and not all
}

Report_Case :: struct {
	name, file: string,
	line, ms:   int,
	status:     Report_Status,
	message:    string,
}

Report_Suite :: struct {
	name:  string, // `layer/package`, in a project with layers
	layer: string,
	dir:   string,
	cases: [dynamic]Report_Case,
}

Open_Test :: struct {
	name, file: string,
	line:       int,
}

@(private = "file")
Report_State :: struct {
	console:      bool,
	default_name: string,
	layer:        string, // the one running, in a project that has layers
	suites:       [dynamic]Report_Suite,
	events:       strings.Builder, // what a command is given, plus a line for each test that didn't finish
	open:         Maybe(Open_Test),
	partial:      [dynamic]u8,
	since_rev:    string, // and with `--since`, what it said
	since_changed: int,
	untested:     [dynamic]Cover_Place,
	unknown:      [dynamic]string,
}

@(private = "file")
state: Report_State

// `console`, `junit:PATH` or `command:WHAT TO RUN`.
parse_report :: proc(spec: string) -> (report: Report, ok: bool) {
	if spec == "console" do return {kind = .Console}, true
	if strings.has_prefix(spec, "junit:") && len(spec) > len("junit:") do return {kind = .Junit, target = spec[len("junit:"):]}, true
	if strings.has_prefix(spec, "command:") && len(spec) > len("command:") do return {kind = .Command, target = spec[len("command:"):]}, true
	return {}, false
}

// Runs the tests `args` asks for (this run's own arguments without `--report`) and returns the exit code.
run_with_reports :: proc(reports: []Report, args: []string, path: string) -> int {
	command := make([dynamic]string)
	append(&command, os.args[0], "test", "--machine")
	for i := 1; i < len(args); i += 1 {
		if args[i] == "--report" {
			i += 1
			continue
		}
		append(&command, args[i])
	}
	for report in reports do state.console = state.console || report.kind == .Console
	state.default_name = path != "" ? path : "tests"
	strings.builder_init(&state.events)

	posix.setenv("SLOPPY_TEST_STARTS", "1", true)
	run := run_children({command[:]}, capture = true, on_stdout = take_output)[0]
	fmt.eprint(string(run.stderr))
	if run.cant_start != "" {
		fmt.eprintfln("sloppy: can't run %s: %s", command[0], run.cant_start)
		return 1
	}
	if len(state.partial) > 0 do take_line(string(state.partial[:]))
	close_open_test()

	// A failed run always reports it, even if no test can be blamed, as when a leak is found after every test has passed.
	if run.code != 0 && !anything_went_wrong() {
		message := fmt.aprintf("the test run ended with exit code %d\n%s", run.code, string(run.stderr))
		add_case({name = "the test run", status = .Unfinished, message = message})
		write_event_for_unfinished("the test run", message)
	}
	reports_made := make_reports(reports)
	if state.since_rev != "" do since_print(state.since_rev, state.untested[:], state.since_changed, state.unknown[:])
	exit_if_told_to_stop()
	return run.code != 0 ? run.code : reports_made ? 0 : 1
}

// Reports on event lines already written, which is how a script's checks or a whole suite's results get here. The exit code says whether anything in them went wrong.
report_events_from :: proc(reports: []Report, path: string) -> int {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintfln("sloppy: can't read %s: %s", path, os.error_string(err))
		return 1
	}
	for report in reports do state.console = state.console || report.kind == .Console
	state.default_name = "tests"
	strings.builder_init(&state.events)
	for line in strings.split_lines(strings.trim_right(string(data), "\n")) do take_line(line)
	close_open_test()
	reports_made := make_reports(reports)
	return anything_went_wrong() || !reports_made ? 1 : 0
}

@(private = "file")
make_reports :: proc(reports: []Report) -> bool {
	if state.console do print_totals()
	made := true
	for report in reports {
		switch report.kind {
		case .Console:
		case .Junit:
			path := report.target
			if report.dir != "" && !filepath.is_abs(path) do path, _ = filepath.join({report.dir, path}, context.allocator)
			if !write_junit(path) do made = false
		case .Command:
			if !run_report_command(report) do made = false
		}
	}
	return made
}

@(private = "file")
take_output :: proc(data: []u8) {
	append(&state.partial, ..data)
	start := 0
	for b, i in state.partial {
		if b != '\n' do continue
		take_line(string(state.partial[start:i]))
		start = i + 1
	}
	remove_range(&state.partial, 0, start)
}

@(private = "file")
current_suite :: proc() -> ^Report_Suite {
	if len(state.suites) == 0 do append(&state.suites, Report_Suite{name = state.default_name})
	return &state.suites[len(state.suites) - 1]
}

@(private = "file")
add_case :: proc(test: Report_Case) {
	append(&current_suite().cases, test)
}

@(private = "file")
anything_went_wrong :: proc() -> bool {
	for suite in state.suites {
		for test in suite.cases do if test.status == .Failed || test.status == .Unfinished || test.status == .Flaky do return true
	}
	return false
}

// The other way from `machine_text`.
unescaped :: proc(text: string) -> string {
	if strings.index_byte(text, '\\') < 0 do return strings.clone(text)
	b := strings.builder_make()
	for i := 0; i < len(text); i += 1 {
		if text[i] != '\\' || i + 1 == len(text) {
			strings.write_byte(&b, text[i])
			continue
		}
		i += 1
		switch text[i] {
		case 't': strings.write_byte(&b, '\t')
		case 'n': strings.write_byte(&b, '\n')
		case 'r': strings.write_byte(&b, '\r')
		case: strings.write_byte(&b, text[i])
		}
	}
	return strings.to_string(b)
}

@(private = "file")
number :: proc(text: string) -> int {
	value, _ := strconv.parse_int(text)
	return value
}

@(private = "file")
take_line :: proc(line: string) {
	strings.write_string(&state.events, line)
	strings.write_byte(&state.events, '\n')
	fields := strings.split(line, "\t")
	switch fields[0] {
	case "layer":
		if len(fields) < 2 do return
		close_open_test()
		state.layer = unescaped(fields[1])
	case "package":
		if len(fields) < 2 do return
		close_open_test()
		dir := unescaped(fields[1])
		name := state.layer != "" ? fmt.aprintf("%s/%s", state.layer, dir) : dir
		append(&state.suites, Report_Suite{name = name, layer = state.layer, dir = dir})
		if state.console {
			if state.layer != "" do fmt.printfln("== %s: %s", state.layer, dir)
			else do fmt.printfln("== %s", dir)
		}
	case "start":
		if len(fields) < 4 do return
		close_open_test()
		state.open = Open_Test{unescaped(fields[1]), unescaped(fields[2]), number(fields[3])}
	case "test":
		if len(fields) < 5 do return
		test := Report_Case {
			name    = unescaped(fields[2]),
			ms      = number(fields[3]),
			status  = status_of(fields[1]),
			message = unescaped(fields[4]),
		}
		if open, is_open := state.open.?; is_open && open.name == test.name {
			test.file, test.line = open.file, open.line
			state.open = nil
		}
		add_case(test)
		if state.console {
			fmt.printfln("%s  %s", test.status == .Passed ? "ok    " : test.status == .Skipped ? "SKIP  " : test.status == .Flaky ? "FLAKY " : "FAILED", test.name)
			print_indented(test.message)
		}
	case "error":
		if len(fields) < 7 do return
		close_open_test()
		file := unescaped(fields[1])
		message := unescaped(fields[5])
		if fields[6] != "" do message = fmt.aprintf("%s\n%s", message, unescaped(fields[6]))
		add_case({name = fmt.aprintf("%s:%s", filepath.base(file), fields[2]), file = file, line = number(fields[2]), status = .Failed, message = message})
		if state.console {
			fmt.printfln("FAILED  %s:%s", file, fields[2])
			print_indented(message)
		}
	case "summary":
		close_open_test()
	// What `--since` says, which is for whoever reads the run, so it's said as `sloppy test --since` says it, whichever reports there are.
	case "untested":
		if len(fields) < 4 do return
		append(&state.untested, Cover_Place{unescaped(fields[1]), number(fields[2]), unescaped(fields[3])})
	case "unknown":
		if len(fields) < 2 do return
		append(&state.unknown, unescaped(fields[1]))
	case "since":
		if len(fields) < 4 do return
		state.since_rev, state.since_changed = unescaped(fields[1]), number(fields[2])
	}
}

@(private = "file")
status_of :: proc(word: string) -> Report_Status {
	switch word {
	case "pass": return .Passed
	case "skip": return .Skipped
	case "flaky": return .Flaky
	}
	return .Failed
}

// A test that started and never reported a result: it hit the time limit, crashed the program silently, or the run was stopped.
@(private = "file")
close_open_test :: proc() {
	open, is_open := state.open.?
	if !is_open do return
	state.open = nil
	message := "it didn't finish: the time limit, a crash or a signal ended the run during this test"
	add_case({name = open.name, file = open.file, line = open.line, status = .Unfinished, message = message})
	write_event_for_unfinished(open.name, message)
	if state.console {
		fmt.printfln("DIDN'T FINISH  %s", open.name)
		print_indented(message)
	}
}

@(private = "file")
write_event_for_unfinished :: proc(name, message: string) {
	fmt.sbprintfln(&state.events, "test\tfail\t%s\t0\t%s", machine_text(name), machine_text(message))
}

@(private = "file")
print_indented :: proc(text: string) {
	if text == "" do return
	for line in strings.split_lines(text) do fmt.printfln("        %s", line)
}

@(private = "file")
print_totals :: proc() {
	passed, failed, unfinished, skipped, flaky := 0, 0, 0, 0, 0
	// Each layer where something went wrong, with where: `integration: 2 failed (tests/integration/orders)`.
	for at := 0; at < len(state.suites); {
		layer := state.suites[at].layer
		wrong, unsure := 0, 0
		blamed := make([dynamic]string, context.temp_allocator)
		for ; at < len(state.suites) && state.suites[at].layer == layer; at += 1 {
			before := wrong + unsure
			for test in state.suites[at].cases {
				if test.status == .Failed || test.status == .Unfinished do wrong += 1
				if test.status == .Flaky do unsure += 1
			}
			if wrong + unsure > before do append(&blamed, state.suites[at].dir)
		}
		said := wrong > 0 ? fmt.tprintf("%d failed", wrong) : ""
		if unsure > 0 do said = fmt.tprintf("%s%s%d flaky", said, said != "" ? ", " : "", unsure)
		if layer != "" && said != "" do fmt.printfln("%s: %s (%s)", layer, said, strings.join(blamed[:], ", ", context.temp_allocator))
	}
	for suite in state.suites {
		for test in suite.cases {
			switch test.status {
			case .Passed: passed += 1
			case .Failed: failed += 1
			case .Unfinished: unfinished += 1
			case .Skipped: skipped += 1
			case .Flaky: flaky += 1
			}
		}
	}
	fmt.printf("%d passed, %d failed", passed, failed)
	if flaky > 0 do fmt.printf(", %d flaky", flaky)
	if unfinished > 0 do fmt.printf(", and %d that didn't finish", unfinished)
	if skipped > 0 do fmt.printf(", with %d skipped", skipped)
	fmt.println()
}

// Text between tags or quotes, as XML 1.0 requires: a test's output can be anything, and control characters and bad UTF-8 can't even be escaped.
@(private = "file")
write_xml :: proc(b: ^strings.Builder, text: string, attribute := false) {
	for i := 0; i < len(text); {
		r, width := utf8.decode_rune(text[i:])
		invalid := r == utf8.RUNE_ERROR && width <= 1
		i += width
		switch {
		case r == '&': strings.write_string(b, "&amp;")
		case r == '<': strings.write_string(b, "&lt;")
		case r == '>': strings.write_string(b, "&gt;")
		case r == '"': strings.write_string(b, "&quot;")
		case r == '\r': strings.write_string(b, "&#13;")
		case attribute && r == '\n': strings.write_string(b, "&#10;")
		case attribute && r == '\t': strings.write_string(b, "&#9;")
		case r == '\n' || r == '\t': strings.write_rune(b, r)
		case invalid || r < 0x20 || r == 0xFFFE || r == 0xFFFF: strings.write_rune(b, utf8.RUNE_ERROR)
		case: strings.write_rune(b, r)
		}
	}
}

@(private = "file")
seconds :: proc(ms: int) -> string {
	return fmt.tprintf("%d.%03d", ms / 1000, ms % 1000)
}

// A package is a `testsuite`, and a test a `testcase`. A test that failed has a `failure`, and one that didn't finish an `error`.
@(private = "file")
junit_text :: proc() -> string {
	b := strings.builder_make()
	strings.write_string(&b, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n")
	tests, failures, errors, skips, ms := 0, 0, 0, 0, 0
	suites := strings.builder_make()
	for suite in state.suites {
		suite_failures, suite_errors, suite_skips, suite_ms := 0, 0, 0, 0
		cases := strings.builder_make()
		for test in suite.cases {
			// JUnit has no word for flaky, and one is a failure: what it said starts with how many of its runs failed.
			if test.status == .Failed || test.status == .Flaky do suite_failures += 1
			if test.status == .Unfinished do suite_errors += 1
			if test.status == .Skipped do suite_skips += 1
			suite_ms += test.ms
			strings.write_string(&cases, "    <testcase name=\"")
			write_xml(&cases, test.name, attribute = true)
			strings.write_string(&cases, "\" classname=\"")
			write_xml(&cases, suite.name, attribute = true)
			fmt.sbprintf(&cases, "\" time=\"%s\"", seconds(test.ms))
			if test.file != "" {
				strings.write_string(&cases, " file=\"")
				write_xml(&cases, test.file, attribute = true)
				fmt.sbprintf(&cases, "\" line=\"%d\"", test.line)
			}
			if test.status == .Passed {
				strings.write_string(&cases, "/>\n")
				continue
			}
			tag := test.status == .Failed || test.status == .Flaky ? "failure" : test.status == .Skipped ? "skipped" : "error"
			first := test.message
			if at := strings.index_byte(first, '\n'); at >= 0 do first = first[:at]
			fmt.sbprintf(&cases, ">\n      <%s message=\"", tag)
			write_xml(&cases, first, attribute = true)
			strings.write_string(&cases, "\">")
			write_xml(&cases, test.message)
			fmt.sbprintf(&cases, "</%s>\n    </testcase>\n", tag)
		}
		strings.write_string(&suites, "  <testsuite name=\"")
		write_xml(&suites, suite.name, attribute = true)
		fmt.sbprintf(&suites, "\" tests=\"%d\" failures=\"%d\" errors=\"%d\" skipped=\"%d\" time=\"%s\">\n", len(suite.cases), suite_failures, suite_errors, suite_skips, seconds(suite_ms))
		strings.write_string(&suites, strings.to_string(cases))
		strings.write_string(&suites, "  </testsuite>\n")
		tests += len(suite.cases)
		failures += suite_failures
		errors += suite_errors
		skips += suite_skips
		ms += suite_ms
	}
	fmt.sbprintf(&b, "<testsuites name=\"sloppy\" tests=\"%d\" failures=\"%d\" errors=\"%d\" skipped=\"%d\" time=\"%s\">\n", tests, failures, errors, skips, seconds(ms))
	strings.write_string(&b, strings.to_string(suites))
	strings.write_string(&b, "</testsuites>\n")
	return strings.to_string(b)
}

@(private = "file")
write_junit :: proc(path: string) -> bool {
	dir := filepath.dir(path)
	if err := os.make_directory_all(dir); err != nil && err != .Exist {
		fmt.eprintfln("sloppy: can't make %s for the report: %s", dir, os.error_string(err))
		return false
	}
	if err := os.write_entire_file(path, junit_text()); err != nil {
		fmt.eprintfln("sloppy: can't write the report to %s: %s", path, os.error_string(err))
		return false
	}
	return true
}

// The command gets every event on its stdin once the run is over, so a slow one can't hold up the tests and one that stops reading can't break them.
@(private = "file")
run_report_command :: proc(report: Report) -> bool {
	what := len(report.argv) > 0 ? strings.join(report.argv, " ") : report.target
	dir := os.get_env("TMPDIR", context.allocator)
	if dir == "" do dir = "/tmp"
	template := strings.clone_to_cstring(fmt.aprintf("%s/sloppy-test-events-XXXXXX", dir))
	fd := posix.mkstemp(template)
	if fd < 0 {
		fmt.eprintfln("sloppy: can't make a file for the report command: %s", posix.strerror(posix.errno()))
		return false
	}
	posix.close(fd)
	defer posix.unlink(template)
	if err := os.write_entire_file(string(template), strings.to_string(state.events)); err != nil {
		fmt.eprintfln("sloppy: can't write the events for the report command: %s", os.error_string(err))
		return false
	}
	command := make([dynamic]string)
	if len(report.argv) > 0 {
		append(&command, "sh", "-c", "exec <\"$0\"\ncd \"$1\" || exit 1\nshift\nexec \"$@\"", string(template), report.dir)
		append(&command, ..report.argv)
	} else {
		append(&command, "sh", "-c", fmt.aprintf("exec <\"$0\"\n%s", what), string(template))
	}
	run := run_child(command[:])
	exit_if_told_to_stop()
	if run.cant_start != "" {
		fmt.eprintfln("sloppy: can't run the report command: %s", run.cant_start)
		return false
	}
	if run.code != 0 {
		fmt.eprintfln("sloppy: the report command `%s` ended with exit code %d", what, run.code)
		return false
	}
	return true
}
