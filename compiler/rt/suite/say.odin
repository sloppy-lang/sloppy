package suite

import "../libc"

// Where what's about the tests is said: on standard output to a person, and with `--machine` a line at a time to a program.
out :: proc "contextless" () -> ^libc.FILE {
	return machine.to if machine.to != nil else libc.stdout
}

// Whether that's a program.
by_machine :: proc "contextless" () -> bool {
	return machine.to != nil
}

// The name of the test that's running, for what's said about it.
test_name :: proc "contextless" () -> cstring {
	return test.name.value
}

// Text as `--machine` has it, on one line: a tab, a line break, a carriage return and a backslash are two characters each.
say_text :: proc "contextless" (to: ^libc.FILE, text: string) {
	for i in 0 ..< len(text) {
		switch text[i] {
		case '\t': libc.fputs("\\t", to)
		case '\n': libc.fputs("\\n", to)
		case '\r': libc.fputs("\\r", to)
		case '\\': libc.fputs("\\\\", to)
		case: libc.fputc(i32(text[i]), to)
		}
	}
}

@(private)
say_outcome :: proc "contextless" (outcome: Outcome) {
	if machine.to != nil {
		machine_end(outcome)
		return
	}
	@(static, rodata)
	WORDS := [Outcome]cstring{.Passed = "ok      ", .Failed = "FAILED  ", .Flaky = "FLAKY   ", .Skipped = "SKIP    "}
	libc.printf("%s%s", WORDS[outcome], test.name.value)
	switch {
	case outcome == .Skipped: libc.printf(": %s", skip_reason)
	case outcome == .Passed && repeats > 1: libc.printf(" (%d runs)", runs.ran)
	case runs.failed > 0: libc.printf(" (%d of %d runs failed)", runs.failed, runs.ran)
	}
	libc.printf("\n")
	libc.fflush(libc.stdout)
}

@(private)
say_totals :: proc "contextless" (went: [Outcome]i32) {
	if machine.to != nil {
		libc.fprintf(machine.to, "summary\t%d\t%d\t1\t0", went[.Passed], went[.Failed])
		if repeats > 1 do libc.fprintf(machine.to, "\t%d", went[.Flaky])
	} else {
		libc.printf("%d passed, %d failed", went[.Passed], went[.Failed])
		if repeats > 1 do libc.printf(", %d flaky", went[.Flaky])
	}
	libc.fputs("\n", out())
	libc.fflush(out())
}

// With `--machine`, what a test prints is kept in a file until it's over, so that a failing one's can be said with it.
@(private)
machine: struct {
	to:          ^libc.FILE, // what was standard output, or nil without `--machine`
	kept:        libc.FD,
	began:       i64,
	running:     bool, // the test hasn't been said anything of yet
	says_starts: bool,
}

// Standard output and error, as far as they've been written.
@(private)
flush :: proc "contextless" () {
	libc.fflush(libc.stdout)
	libc.fflush(libc.stderr)
}

@(private)
machine_begin :: proc "contextless" () {
	if machine.to == nil do return
	flush()
	if machine.says_starts {
		libc.fputs("start\t", machine.to)
		say_text(machine.to, string(test.name.value))
		libc.fputc('\t', machine.to)
		say_text(machine.to, string(test.path.value))
		libc.fprintf(machine.to, "\t%lld\n", test.line)
		libc.fflush(machine.to)
	}
	libc.ftruncate(machine.kept, 0)
	libc.lseek(machine.kept, 0, .SET)
	machine.running = true
	machine.began = now()
}

@(private)
machine_end :: proc "contextless" (outcome: Outcome) {
	flush()
	machine.running = false
	@(static, rodata)
	WORDS := [Outcome]cstring{.Passed = "pass", .Failed = "fail", .Flaky = "flaky", .Skipped = "skip"}
	libc.fprintf(machine.to, "test\t%s\t", WORDS[outcome])
	say_text(machine.to, string(test.name.value))
	libc.fprintf(machine.to, "\t%lld\t", (now() - machine.began) / 1_000_000)
	switch outcome {
	case .Passed:
	case .Skipped: say_text(machine.to, string(skip_reason))
	case .Failed, .Flaky:
		@(static)
		printed: [1 << 16]u8
		length := max(libc.pread(machine.kept, raw_data(printed[:]), len(printed), 0), 0)
		for length > 0 && (printed[length - 1] == '\n' || printed[length - 1] == ' ') do length -= 1
		say_text(machine.to, string(printed[:length]))
	}
	libc.fputc('\n', machine.to)
	libc.fflush(machine.to)
}
