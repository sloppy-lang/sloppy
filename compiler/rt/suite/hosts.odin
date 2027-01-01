package suite

import "../abi"
import "../core"
import "../libc"
import "../tasks"

// Fixtures for the whole run. Each has a process of its own, its host, which is this same program started with `--fixture KEY`. The broker starts it when the
// first test asks, in whichever program that is, passes on what it provides to all that ask, and keeps it until the run is over.

@(private = "file")
Asked :: struct {
	next:   ^Asked,
	key:    string,
	answer: string, // a word for how it went, a tab and a text, on one line
}
@(private = "file")
asked: ^Asked
@(private = "file")
answer_text: ^abi.String

// What `use` of one calls first: 0 if it's there, and 1 if it isn't. `sl_lab_fixture_said` then gives what it provides, as JSON, or why it isn't.
@(export)
sl_lab_fixture_asked :: proc "c" (key: ^abi.String) -> i64 {
	before := asked
	for before != nil && before.key != core.text_of(key) do before = before.next
	if before == nil {
		before = (^Asked)(libc.malloc(size_of(Asked)))
		if before == nil do libc.abort()
		name := libc.strndup(cstring(key.bytes), uint(key.len))
		answer := ask_broker(name)
		line, _ := next_part(&answer, '\n')
		before^ = {asked, string(name), line}
		asked = before
	}
	text := before.answer
	word, _ := next_part(&text, '\t')
	answer_text = unescaped(text)
	switch word {
	case "ok": return 0
	case "skip": keep(&skip_reason, core.text_of(answer_text))
	case "panic":
		core.retain(answer_text)
		tasks.sl_panic_string_soft("a fixture for the whole run", answer_text)
	}
	return 1
}

@(export)
sl_lab_fixture_said :: proc "c" () -> ^abi.String {
	text := answer_text
	answer_text = nil
	return text
}

// The text as it was before `say_text` put it on one line.
@(private)
unescaped :: proc "contextless" (line: string) -> ^abi.String {
	text := core.space(u8, len(line))
	defer core.give_back(text)
	length := 0
	for at := 0; at < len(line); at += 1 {
		char := line[at]
		if char == '\\' && at + 1 < len(line) {
			at += 1
			switch line[at] {
			case 'n': char = '\n'
			case 'r': char = '\r'
			case 't': char = '\t'
			case: char = line[at]
			}
		}
		text[length] = char
		length += 1
	}
	return core.sl_string_copy(raw_data(text), i64(length))
}

// How it has gone in a process that hosts one.
@(private)
host: struct {
	said:           bool, // what it provides, or why it doesn't
	skipped:        bool,
	tasks_panicked: bool, // one of the tasks in the scope it provides from, while the run had it or as that scope ended
	failed:         bool, // and so the run has
}

// What a host provides, said to the broker, and then it waits until the run is over, with its other tasks going on.
@(export)
sl_lab_host_give :: proc "c" (json: ^abi.String) -> i64 {
	host_say("ok", core.text_of(json))
	wait_for_run()
	if tasks.sl_task_interrupted() {
		// A panic among its tasks ends it early. What it gave can't be used now, so the broker hears at once. As WebAssembly the process's end says it.
		host.tasks_panicked = true
		when !PAGE do host_say("failed", "")
	}
	return 0
}

@(export)
sl_lab_host_skip :: proc "c" (why: ^abi.String) -> i64 {
	host.skipped = true
	host_say("skip", core.text_of(why))
	return 0
}

@(private = "file")
host_say :: proc "contextless" (word: cstring, text: string) {
	line: Line
	libc.fprintf(line_begin(&line), "%s\t", word)
	say_text(line.to, text)
	libc.fputc('\n', line.to)
	said := line_end(&line)
	tell_broker(said)
	libc.free(raw_data(said))
	host.said = true
}

// `--fixture KEY`
@(private)
host_fixture :: proc "c" (key: cstring) -> i32 {
	for &hosted in rows(program.hosts) {
		if string(hosted.key.value) != string(key) do continue
		result := ([^]u8)(uintptr(hosted.setup.value()))
		error: ^abi.String
		if result != nil && result[size_of(abi.Object)] != 0 do error = (^abi.Word(^abi.String))(result[hosted.error_at:]).value
		code := host_ended(error)
		cover_say_hosted(key, hosted.recorded.value)
		core.release((^abi.Object)(result))
		program.end.value()
		return 99 if left_alive() else code
	}
	libc.fprintf(libc.stderr, "this program has no fixture %s\n", key)
	return 1
}

// Its function has returned. A failure is for the tests that ask, unless they've had what it provides by now.
@(private = "file")
host_ended :: proc "contextless" (error: ^abi.String) -> i32 {
	if tasks.sl_unwinding == .Panic {
		why := tasks.sl_take_panic()
		if !host.said {
			host_say("panic", core.text_of(why))
		} else if host.tasks_panicked {
			libc.fprintf(libc.stderr, "a task of a fixture for the whole run panicked, so the run failed: %.*s\n", i32(why.len), why.bytes)
			host.failed = true
		} else {
			libc.fprintf(libc.stderr, "a fixture for the whole run panicked while ending: %.*s\n", i32(why.len), why.bytes)
		}
		core.release(why)
	} else if error != nil && !host.said {
		// One that it uses was skipped, and its `try` passed that on. So is this one, as one for a test would be.
		host.skipped = skip_reason != nil && string(skip_reason) == core.text_of(error)
		host_say("skip" if host.skipped else "err", core.text_of(error))
	} else if error != nil && !host.skipped {
		libc.fprintf(libc.stderr, "a fixture for the whole run failed while ending: %.*s\n", i32(error.len), error.bytes)
	}
	tasks.sl_tasks_finish()
	return abi.TEST_HOST_FAILED if host.failed else 0
}
