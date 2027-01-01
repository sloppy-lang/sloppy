#+build linux, darwin
package suite

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

import "../core"
import "../libc"

@(test)
what_each_test_entered :: proc(t: ^testing.T) {
	folder := folder_for_test()
	defer os.remove_all(folder)
	told, left := fmt.ctprintf("%s/told", folder), fmt.ctprintf("%s/left", folder)
	_ = os.write_entire_file(string(left), "passes\n\nenters\n")

	enters :: proc "c" () -> u64 {
		sl_cover_enter(3)
		sl_cover_enter(65535)
		return 0
	}
	enters_and_fails :: proc "c" () -> u64 {
		sl_cover_enter(4)
		return asserts()
	}
	reads_what_the_environment_says :: proc "c" () -> u64 {
		rest := string(libc.getenv("READS"))
		for path in next_part(&rest, ':') do core.sl_test_reads(cstring(raw_data(path)), i64(len(path)))
		return 0
	}
	starts_a_program :: proc "c" () -> u64 {
		core.sl_test_reads("/tmp/tool", -9) // what it does can change wherever it is
		return 0
	}
	run_it :: proc(told, left, reads: cstring) -> (ran: Ran, lines: string) {
		ran = run_program({
			tests = {
				a_test("passes", passes), a_test("", enters), a_test("fails", enters_and_fails), a_test("has\na line break", enters),
				a_test("in a child", enters, 10_000), a_test("reads", reads_what_the_environment_says), a_test("starts a program", starts_a_program),
				a_test("enters nothing", passes),
			},
			flags = {.Cover},
			arguments = {"--leave", left},
			environment = {
				{"SLOPPY_TEST_COVER", told}, {"TMPDIR", "/made/for/tests/"}, {"READS", reads},
				{"SLOPPY_TEST_RERUN_ON", "/project\nconfig\n**/*.json\n\ndata/[ab]\n"},
			},
		})
		got, _ := os.read_entire_file(string(told), context.temp_allocator)
		os.remove(string(told))
		return ran, string(got)
	}
	ran, lines := run_it(told, left, "/tmp/a:/dev/null:/made/for/tests/b:/project/config:/project/config/deep/file:/project/src/../a.json:/project/data/a")
	testing.expect_value(t, ran.code, 1)
	testing.expect(t, !strings.contains(ran.out, "passes"), "a test that's left out ran")
	testing.expect_value(t, lines, strings.concatenate({
		"start\tpass\t\t\ntest\tpass\t3 65535 \t\ntest\trun\t4 \tfails\ntest\tpass\t3 65535 \tin a child\n",
		"test\tpass\t\treads\ntest\trun\t\tstarts a program\ntest\tpass\t\tenters nothing\n",
	}, context.temp_allocator))
	// What changes without the code changing has the test run each time, unless the watcher runs every test for it anyway.
	for path in ([]cstring{
		"/project/configs", "/project", "/project/src/a.js", "/projects/a.json", "/project/data/c", "/made/for", "/tmpfile", "/home/a", "relative.json",
	}) {
		_, lines = run_it(told, left, path)
		testing.expectf(t, strings.contains(lines, "test\trun\t\treads\n"), "%s: %s", path, lines)
	}
	// Nor is one that failed in some of its runs left out of the next.
	ran = run_program({
		tests = {a_test("is flaky", proc "c" () -> u64 {return runs.ran == 1 ? asserts() : 0})},
		flags = {.Cover}, arguments = {"--repeat", "3"}, environment = {{"SLOPPY_TEST_COVER", told}},
	})
	testing.expect_value(t, ran.code, 1)
	got, _ := os.read_entire_file(string(told), context.temp_allocator)
	testing.expect_value(t, string(got), "start\tpass\t\t\ntest\trun\t\tis flaky\n")
}

@(test)
patterns_of_paths :: proc(t: ^testing.T) {
	for example in ([]struct {path, pattern: string, matches: bool}{
		{"a/b/c.txt", "a/b/c.txt", true}, {"a/b/c.txt", "a/*/c.txt", true}, {"a/b/c.txt", "a/b/?.t[wx]t", true}, {"a/b/c.txt", "a/b", false},
		{"a/b", "a/b/c.txt", false}, {"a/b/c.txt", "*", false}, {"a/b/c.txt", "*.txt", false}, {"a/b/c.txt", "a/*", false}, {"a/b/c.txt", "**", true},
		{"a/b/c.txt", "**/c.txt", true}, {"c.txt", "**/c.txt", true}, {"a/b/c.txt", "a/**", true}, {"a/b/c.txt", "**/b/**", true}, {"a/b/c.txt", "**/b", false},
		{"a/x/b/x/c", "a/**/x/c", true}, {"a/x/b/x/c", "**/x/**/x/*", true}, {"", "", true}, {"a", "", false},
	}) {
		testing.expectf(t, matches(example.path, example.pattern) == example.matches, "`%s` and `%s`", example.path, example.pattern)
	}
	testing.expect(t, is_under("/a/b", "/a/b") && is_under("/a/b/c", "/a/b") && is_under("/a/b/c", "/a/b//"), "in a folder")
	testing.expect(t, !is_under("/a/bc", "/a/b") && !is_under("/a", "/a/b") && !is_under("/a", ""), "beside a folder")
}

@(test)
paths_without_their_dots :: proc(t: ^testing.T) {
	here, _ := os.get_working_directory(context.temp_allocator)
	for example in ([][2]string{
		{"/a/./b/../c", "/a/c"}, {"/a//b/", "/a/b"}, {"/..", "/"}, {"/../../a", "/a"}, {"/a/b/../..", "/"}, {"/", "/"}, {"/a/.b/..c", "/a/.b/..c"},
		{"x/./y", strings.concatenate({here, "/x/y"}, context.temp_allocator)}, {".", here},
	}) {
		room: [4096]u8
		whole, ok := without_dots(room[:], transmute([]u8)example[0])
		testing.expect(t, ok)
		testing.expect_value(t, whole, example[1])
	}
	room: [4096]u8
	_, ok := without_dots(room[:], make([]u8, 2048, context.temp_allocator))
	testing.expect(t, !ok, "a path of 2048 bytes")
}
