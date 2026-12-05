#+build !wasi
package sloppy

import "core:encoding/xml"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
Junit_Case :: struct {
	name:   string,
	result: string, // "", "failure" or "error"
	line:   string,
}

// Read with a real XML parser, as their readers will: `contains` can't see what makes a report unreadable.
@(private = "file")
read_junit :: proc(t: ^testing.T, path: string) -> (cases: [dynamic]Junit_Case, totals: map[string]string) {
	data, err := os.read_entire_file(path, context.allocator)
	testing.expectf(t, err == nil, "%s: %v", path, err)
	doc, parse_err := xml.parse(data, xml.Options{flags = {.Ignore_Unsupported}})
	testing.expectf(t, parse_err == .None, "%s doesn't parse: %v\n%s", path, parse_err, string(data))
	if parse_err != .None do return
	totals = make(map[string]string)
	for attribute in doc.elements[0].attribs do totals[attribute.key] = attribute.val
	testing.expect_value(t, doc.elements[0].ident, "testsuites")
	for element in doc.elements {
		if element.ident != "testcase" do continue
		test: Junit_Case
		for attribute in element.attribs {
			if attribute.key == "name" do test.name = attribute.val
			if attribute.key == "line" do test.line = attribute.val
		}
		for value in element.value {
			if child, is_child := value.(xml.Element_ID); is_child do test.result = doc.elements[child].ident
		}
		append(&cases, test)
	}
	return
}

@(private = "file")
find_case :: proc(cases: []Junit_Case, name: string) -> (Junit_Case, bool) {
	for test in cases do if test.name == name do return test, true
	return {}, false
}

@(test)
reports_say_how_each_test_went :: proc(t: ^testing.T) {
	dir := "build/report_tests"
	write_program(t, dir, {{"sloppy.scoop", ""}, {"a.slop", "test \"adds\" { assert 1 + 1 == 2 }\ntest \"a <b> & c\" {\n  print(\"colour \\u{1b}[31m\")\n  assert 1 == 2\n}\ntest \"last\" { assert true }\n"}})
	code, output := sloppy_in(dir, "test", "--report", "console", "--report", "junit:out/deep/r.xml", "a.slop")
	testing.expect_value(t, code, 1)
	testing.expectf(t, strings.contains(output, "ok      adds\n") && strings.contains(output, "FAILED  a <b> & c\n") && strings.contains(output, "2 passed, 1 failed\n"), "%s", output)
	cases, totals := read_junit(t, fmt.tprintf("%s/out/deep/r.xml", dir))
	testing.expectf(t, totals["tests"] == "3" && totals["failures"] == "1" && totals["errors"] == "0", "%v", totals)
	failed, found := find_case(cases[:], "a <b> & c")
	testing.expectf(t, found && failed.result == "failure" && failed.line == "2", "%v", cases)
	_ = os.remove_all(dir)
}

// A test can't report either of these itself, which is why reports are made outside it. The test the run was in must be named, and what follows isn't made up.
@(test)
reports_name_the_test_that_ended_the_run :: proc(t: ^testing.T) {
	dir := "build/report_ending_tests"
	// A panic fails only its test, so this one crashes.
	write_program(t, dir, {{"sloppy.scoop", ""}, {"a.slop", "extern \"stdlib.h\" {\n  fn abort()\n}\n\ntest \"fine\" { assert true }\ntest \"blows up\" { abort() }\ntest \"after\" { assert true }\n"}})
	code, _ := sloppy_in(dir, "test", "--report", "junit:r.xml", "a.slop")
	testing.expect(t, code != 0)
	cases, totals := read_junit(t, fmt.tprintf("%s/r.xml", dir))
	test, found := find_case(cases[:], "blows up")
	testing.expectf(t, found && test.result == "error" && test.line == "6" && totals["tests"] == "2", "%v %v", cases, totals)

	write_program(t, dir, {{"sloppy.scoop", ""}, {"a.slop", "test \"quick\" { assert true }\ntest \"hangs\" { sleep(Duration.seconds(60)) }\ntest \"after\" { assert true }\n"}})
	output: string
	code, output = sloppy_in(dir, "test", "--timeout", "1", "--report", "console", "--report", "junit:r.xml", "a.slop")
	testing.expect_value(t, code, 124)
	testing.expectf(t, strings.contains(output, "DIDN'T FINISH  hangs"), "%s", output)
	cases, totals = read_junit(t, fmt.tprintf("%s/r.xml", dir))
	test, found = find_case(cases[:], "hangs")
	testing.expectf(t, found && test.result == "error" && test.line == "2" && totals["errors"] == "1", "%v %v", cases, totals)
	_ = os.remove_all(dir)
}

@(test)
reports_cover_shards_and_whole_projects :: proc(t: ^testing.T) {
	dir := "build/report_project_tests"
	write_program(t, dir, {{"sloppy.scoop", ""}, {"a.slop", "test \"one\" { assert true }\ntest \"two\" { assert 1 == 2 }\ntest \"three\" { assert true }\ntest \"four\" { assert true }\ntest \"five\" { assert 1 == 2 }\n"}})
	code, output := sloppy_in(dir, "test", "--jobs", "3", "--report", "junit:r.xml", "a.slop")
	testing.expectf(t, code == 1, "exit %d:\n%s", code, output)
	cases, totals := read_junit(t, fmt.tprintf("%s/r.xml", dir))
	testing.expectf(t, len(cases) == 5 && totals["failures"] == "2", "one report from all three: %v %v", cases, totals)

	// A package that doesn't compile is in the report; otherwise a mistake would just make a smaller report that passes.
	add_package(t, dir, "other", "test \"also\" { assert true }\n")
	add_package(t, dir, "broken", "test \"bad\" { let x: int = \"a\"\n  assert x == 1 }\n")
	code, output = sloppy_in(dir, "test", "--report", "junit:r.xml")
	testing.expectf(t, code == 1, "exit %d:\n%s", code, output)
	cases, totals = read_junit(t, fmt.tprintf("%s/r.xml", dir))
	_, also := find_case(cases[:], "also")
	broken, mistake_found := find_case(cases[:], "code.slop:1")
	testing.expectf(t, also && mistake_found && broken.result == "failure", "%v", cases)
	_ = os.remove_all(dir)
}

@(test)
a_report_command_gets_every_event :: proc(t: ^testing.T) {
	dir := "build/report_command_tests"
	write_program(t, dir, {{"sloppy.scoop", ""}, {"a.slop", "test \"adds\" { assert 1 + 1 == 2 }\n"}})
	code, output := sloppy_in(dir, "test", "--report", "command:cat > events.txt", "a.slop")
	testing.expectf(t, code == 0, "exit %d:\n%s", code, output)
	data, err := os.read_entire_file(fmt.tprintf("%s/events.txt", dir), context.allocator)
	testing.expect(t, err == nil)
	testing.expectf(t, strings.contains(string(data), "start\tadds\ta.slop\t1\n") && strings.contains(string(data), "test\tpass\tadds\t") && strings.contains(string(data), "summary\t1\t0\t"), "%s", string(data))

	// The tests passed but the report wasn't made, which a CI job must hear about.
	code, output = sloppy_in(dir, "test", "--report", "command:exit 3", "a.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "ended with exit code 3"), "exit %d:\n%s", code, output)

	code, output = sloppy_in(dir, "test", "--report", "nonsense", "a.slop")
	testing.expectf(t, code == 2 && strings.contains(output, "`console`, `junit:FILE` or `command:WHAT TO RUN`"), "exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
}

@(test)
a_test_can_say_it_cant_run_here :: proc(t: ^testing.T) {
	dir := "build/skip_tests"
	source := "test \"runs\" { assert true }\ntest \"no docker\" {\n  skip \"no Docker here\"\n}\ntest \"in a let\" {\n  let found: int? = None\n  let value = found else { skip \"nothing found\" }\n  assert value == 1\n}\n"
	write_program(t, dir, {{"sloppy.scoop", ""}, {"a.slop", source}})
	code, output := sloppy_in(dir, "test", "a.slop")
	testing.expectf(t, code == 0 && strings.contains(output, "SKIP    no docker: no Docker here\n") && strings.contains(output, "1 passed, 0 failed\n"), "exit %d:\n%s", code, output)

	code, output = sloppy_in(dir, "test", "--machine", "a.slop")
	testing.expectf(t, code == 0 && strings.contains(output, "test\tskip\tno docker\t") && strings.contains(output, "\tno Docker here\n") && strings.contains(output, "summary\t1\t0\t"), "exit %d:\n%s", code, output)

	code, output = sloppy_in(dir, "test", "--report", "junit:r.xml", "a.slop")
	testing.expectf(t, code == 0, "exit %d:\n%s", code, output)
	cases, totals := read_junit(t, fmt.tprintf("%s/r.xml", dir))
	test, found := find_case(cases[:], "no docker")
	testing.expectf(t, found && test.result == "skipped" && totals["skipped"] == "2" && totals["failures"] == "0", "%v %v", cases, totals)

	// On a CI job that should have everything, a skip is a failure.
	code, output = sloppy_in(dir, "test", "--no-skips", "a.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "FAILED  no docker\n") && strings.contains(output, "--no-skips"), "exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "test", "--no-skips", "--report", "junit:r.xml", "a.slop")
	testing.expectf(t, code == 1, "exit %d:\n%s", code, output)
	cases, totals = read_junit(t, fmt.tprintf("%s/r.xml", dir))
	testing.expectf(t, totals["skipped"] == "0" && totals["failures"] == "2", "%v", totals)
	_ = os.remove_all(dir)
}

@(test)
a_test_past_its_timeout_fails_and_the_rest_still_run :: proc(t: ^testing.T) {
	dir := "build/timeout_tests"
	source := "test \"before\" { assert true }\ntest \"too slow\" (timeout: \"200ms\") { sleep(Duration.seconds(60)) }\ntest \"fails in time\" (timeout: \"10s\") { assert 1 == 2 }\ntest \"passes in time\" (timeout: \"10s\") { assert true }\ntest \"skips in time\" (timeout: \"10s\") { skip \"not today\" }\ntest \"panics in time\" (timeout: \"10s\") { panic(\"no!\") }\ntest \"after\" { assert true }\n"
	write_program(t, dir, {{"sloppy.scoop", ""}, {"a.slop", source}})
	code, output := sloppy_in(dir, "test", "a.slop")
	testing.expect_value(t, code, 1)
	testing.expectf(t, strings.contains(output, "FAILED  too slow\n") && strings.contains(output, "longer than its timeout of 200ms") && strings.contains(output, "FAILED  fails in time\n") && strings.contains(output, "ok      passes in time\n") && strings.contains(output, "SKIP    skips in time: not today\n") && strings.contains(output, "FAILED  panics in time\n") && strings.contains(output, "ok      after\n") && strings.contains(output, "3 passed, 3 failed\n"), "%s", output)

	code, output = sloppy_in(dir, "test", "--jobs", "2", "--report", "junit:r.xml", "a.slop")
	testing.expectf(t, code == 1, "exit %d:\n%s", code, output)
	cases, totals := read_junit(t, fmt.tprintf("%s/r.xml", dir))
	testing.expectf(t, len(cases) == 7 && totals["failures"] == "3" && totals["skipped"] == "1" && totals["errors"] == "0", "%v %v", cases, totals)
	code, output = sloppy_in(dir, "fmt", "--check", "a.slop")
	testing.expectf(t, code == 0, "the formatter keeps the space before a timeout. exit %d:\n%s", code, output)
	slow, found := find_case(cases[:], "too slow")
	testing.expectf(t, found && slow.result == "failure", "%v", cases)
	skipped, skip_found := find_case(cases[:], "skips in time")
	testing.expectf(t, skip_found && skipped.result == "skipped", "%v", cases)
	_ = os.remove_all(dir)
}

// A plain `sloppy test` makes the reports the project lists, and only a plain one does.
@(test)
a_project_says_how_its_tests_are_reported :: proc(t: ^testing.T) {
	dir := "build/manifest_report_tests"
	defer os.remove_all(dir)
	manifest := "test: {\n  reports: [\n    .JUnit { path: \"out/deep/j.xml\" },\n    .Console,\n    .Command { run: [\"sh\", \"-c\", \"cat > got.txt\"] },\n  ]\n}\n"
	write_program(t, dir, {{"sloppy.scoop", manifest}, {"src/thing/a.slop", "test \"adds\" { assert 1 + 1 == 2 }\n"}})
	report := fmt.tprintf("%s/out/deep/j.xml", dir)
	got := fmt.tprintf("%s/got.txt", dir)

	code, output := sloppy_in(dir, "test")
	testing.expectf(t, code == 0 && strings.contains(output, "ok      adds\n"), "exit %d:\n%s", code, output)
	cases, totals := read_junit(t, report)
	testing.expectf(t, len(cases) == 1 && totals["tests"] == "1", "%v %v", cases, totals)
	events, err := os.read_entire_file(got, context.allocator)
	testing.expectf(t, err == nil && strings.contains(string(events), "test\tpass\tadds\t"), "the command is run from where the file is: %v %s", err, string(events))

	code, output = sloppy_in(dir, "fmt", "--check", "sloppy.scoop")
	testing.expectf(t, code == 0, "the formatter leaves it as it is. exit %d:\n%s", code, output)

	// Run from inside the project, the paths it names still start from the top.
	_ = os.remove_all(fmt.tprintf("%s/out", dir))
	code, output = sloppy_in(fmt.tprintf("%s/src", dir), "test", "thing")
	testing.expectf(t, code == 0 && path_exists(report), "exit %d:\n%s", code, output)

	// A report asked for replaces the project's, and an editor's run gets none of them.
	_ = os.remove_all(fmt.tprintf("%s/out", dir))
	_ = os.remove(got)
	code, output = sloppy_in(dir, "test", "--report", "junit:other.xml")
	testing.expectf(t, code == 0 && !path_exists(report) && !path_exists(got) && path_exists(fmt.tprintf("%s/other.xml", dir)), "exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "test", "--machine")
	testing.expectf(t, code == 0 && !path_exists(report) && !path_exists(got) && strings.contains(output, "test\tpass\tadds\t"), "exit %d:\n%s", code, output)

	// A mistake in the file is reported by the compiler, as any other would be.
	write_program(t, dir, {{"sloppy.scoop", "test: { reports: [.Tap] }\n"}, {"src/thing/a.slop", "test \"adds\" { assert true }\n"}})
	code, output = sloppy_in(dir, "test")
	testing.expectf(t, code != 0 && strings.contains(output, "this isn't a report"), "exit %d:\n%s", code, output)
}
