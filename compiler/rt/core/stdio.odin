package core

import "../abi"
import "../libc"

// What `print`, `stdout`, `stderr` and `stdin` do. What's written goes through C's streams, as a program's C can write to them too.

@(export)
sl_print :: proc "c" (text: ^abi.String) { // takes its text, as do the two below
	libc.flockfile(libc.stdout) // so a line from another core can't land between these
	libc.fwrite(text.bytes, 1, uint(text.len), libc.stdout)
	libc.fputc('\n', libc.stdout)
	libc.funlockfile(libc.stdout)
	if sl_worker_thread do sl_worker_printed = true
	release(text)
}

@(export)
sl_stdout_write :: proc "c" (text: ^abi.String) {
	libc.fwrite(text.bytes, 1, uint(text.len), libc.stdout)
	if sl_worker_thread do sl_worker_printed = true
	release(text)
}

@(export)
sl_stdout_flush :: proc "c" () {
	libc.fflush(libc.stdout)
}

@(export)
sl_stderr_write :: proc "c" (text: ^abi.String, newline: bool) {
	libc.flockfile(libc.stderr)
	libc.fwrite(text.bytes, 1, uint(text.len), libc.stderr)
	if newline do libc.fputc('\n', libc.stderr)
	libc.funlockfile(libc.stderr)
	release(text)
}

// Set by `import std/term`: puts the terminal back as it was for a program `process.call` runs on it, and changes it again after.
@(export)
sl_terminal_lend: proc "c" (lend: bool)

// stdin is read here, and not through stdio, so it's known what's been read already, and a program with tasks waits for the rest without holding its thread.
@(private = "file")
stdin: struct {
	room:    []u8,
	at, end: int, // what's between these hasn't been given to anyone yet
	ended:   bool,
	reading: bool, // someone is waiting for more, which goes into `room`
	error:   libc.Errno, // why it ended, if that wasn't the end of the input
}

@(private = "file")
STDIN_LEAST :: 65536 // the room there is for each read

@(private = "file")
stdin_waiting :: #force_inline proc "contextless" () -> []u8 {
	return stdin.room[stdin.at:stdin.end]
}

// Making room for a second task would move what the first one's read is going into, and only one of them would be woken.
@(private = "file")
stdin_by_one_task :: proc "contextless" () {
	if stdin.reading do sl_panic("stdin", "two tasks are reading stdin at once: have one read it, and send what it reads to the others")
}

// Reads some more, and says how much came: nothing at the end of the input, or if `on` said the task was stopped while it waited.
@(private = "file")
stdin_more :: proc "contextless" (on: abi.Stdin_Read) -> int {
	for !stdin.ended {
		stdin_by_one_task()
		if stdin.at > 0 {
			stdin.end = copy(stdin.room, stdin_waiting())
			stdin.at = 0
		}
		if len(stdin.room) - stdin.end < STDIN_LEAST {
			room := len(stdin.room) * 2 + STDIN_LEAST
			grown := libc.realloc(raw_data(stdin.room), uint(room))
			if grown == nil do libc.abort()
			stdin.room = ([^]u8)(grown)[:room]
		}
		free := stdin.room[stdin.end:]
		stdin.reading = true
		got := int(on != nil ? on(raw_data(free), uint(len(free))) : i64(libc.read(0, raw_data(free), uint(len(free)))))
		stdin.reading = false
		if got == -2 do return 0
		if got > 0 {
			stdin.end += got
			return got
		}
		if got < 0 {
			error := libc.errno()
			if error == .EAGAIN && on == nil do wait_fd_here(0, {.Read}, -1) // another program that has it open too has marked it as one that doesn't wait
			if error == .EINTR || error == .EAGAIN do continue
			stdin.error = error
		}
		stdin.ended = true
	}
	return 0
}

@(export)
sl_stdin_line :: proc "c" (on: abi.Stdin_Read) -> ^abi.String { // nil at the end of the input
	libc.fflush(libc.stdout)
	came := len(stdin_waiting()) // how much at the end of what's waiting hasn't been looked at. Another task may take from its start with `sl_stdin_byte`.
	for came > 0 || !stdin.ended {
		waiting := stdin_waiting()
		if fresh := waiting[len(waiting) - came:]; len(fresh) > 0 {
			if end := libc.memchr(raw_data(fresh), '\n', uint(len(fresh))); end != nil {
				line := waiting[:int(uintptr(end) - uintptr(raw_data(waiting)))]
				stdin.at += len(line) + 1
				return sl_string_copy_valid(raw_data(line), i64(len(line)))
			}
		}
		came = stdin_more(on)
		if came == 0 && !stdin.ended do return nil
	}
	// What's left at the end is a line too.
	rest := stdin_waiting()
	if len(rest) == 0 do return nil
	stdin.at = stdin.end
	return sl_string_copy_valid(raw_data(rest), i64(len(rest)))
}

@(export)
sl_stdin_all :: proc "c" (text: bool, on: abi.Stdin_Read) -> (out: abi.File_Result) {
	libc.fflush(libc.stdout)
	for stdin_more(on) > 0 {}
	waiting := stdin_waiting()
	why: cstring
	switch {
	case !stdin.ended:
		why = "it was stopped"
	case stdin.error != nil:
		why = libc.strerror(stdin.error)
	case text && !sl_utf8_valid(raw_data(waiting), i64(len(waiting))):
		why = "stdin isn't valid UTF-8 text, so read it with `stdin.readBytes`"
	}
	if why != nil do out.error = sl_string_copy(([^]u8)(why), i64(len(why)))
	else do out.text = sl_string_copy(raw_data(waiting), i64(len(waiting)))
	if stdin.ended do stdin.at = stdin.end
	return
}

// One byte of stdin, for C that reads it itself, as `term`'s does, from what's been read already and then from stdin, so it and `stdin.readLine` share what
// each reads. Waits at most `wait_ns`, or with no limit if it's negative. Gives the byte, -1 at the end of the input or if the task was stopped, or -2 if the
// time ran out. Here the thread waits, and in a program with tasks C's calls are of the one in rt/tasks: see waiting.odin.
@(export)
sl_stdin_byte :: proc "c" (wait_ns: i64) -> i64 {
	return stdin_byte_here(wait_ns)
}

stdin_byte_here :: proc "contextless" (wait_ns: i64) -> i64 {
	wait :: proc "contextless" (ns: i64) -> abi.Fd_Wait {
		return ODIN_OS == .WASI ? .Ready : wait_fd_here(0, {.Read}, ns)
	}
	return stdin_byte_by(wait_ns, wait, nil)
}

// The same, by what waits up to `ns` for something to read, and by what reads.
stdin_byte_by :: proc "contextless" (wait_ns: i64, wait: proc "contextless" (ns: i64) -> abi.Fd_Wait, on: abi.Stdin_Read) -> i64 {
	for {
		if stdin.at < stdin.end {
			stdin.at += 1
			return i64(stdin.room[stdin.at - 1])
		}
		if stdin.ended do return -1
		if wait_ns >= 0 {
			stdin_by_one_task()
			stdin.reading = true
			waited := wait(wait_ns)
			stdin.reading = false
			if waited != .Ready do return waited == .Timeout ? -2 : -1
		}
		if stdin_more(on) == 0 && stdin.at == stdin.end do return -1
	}
}
