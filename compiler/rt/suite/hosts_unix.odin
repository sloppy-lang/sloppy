#+build linux, darwin
package suite

import "core:c"

import "../libc"
import "../tasks"

UNREACHABLE :: "err\tthe fixtures for this run can't be reached"

// Asks the broker for a fixture, and waits for as long as its setup takes.
@(private)
ask_broker :: proc "contextless" (key: cstring) -> string {
	where_it_is := libc.getenv("SLOPPY_TEST_BROKER")
	if where_it_is == nil do return "err\tnothing is keeping fixtures for this run, as it's only started by sloppy test"
	broker := libc.socket(.UNIX, .STREAM)
	if broker < 0 do return UNREACHABLE
	defer libc.close(broker)
	address := libc.sockaddr_un{sun_family = .UNIX}
	libc.strncpy(raw_data(address.sun_path[:]), where_it_is, len(address.sun_path) - 1)
	if libc.connect(broker, (^libc.sockaddr)(&address), size_of(address)) != .OK do return UNREACHABLE

	folder := libc.getcwd(nil, 0)
	defer libc.free(rawptr(folder))
	made_of: cstring = ""
	for hosted in rows(program.hosts) do if string(hosted.key.value) == string(key) && hosted.made_of.value != nil do made_of = hosted.made_of.value
	line: Line
	libc.fprintf(line_begin(&line), "use\t%s\t%s\t%s\t%s\n", key, program_path, folder, made_of)
	question := line_end(&line)
	write_all(broker, question)
	libc.free(raw_data(question))

	answer: []u8
	length := 0
	for {
		if length == len(answer) {
			room := max(2 * len(answer), 4096)
			more := ([^]u8)(libc.realloc(raw_data(answer), uint(room)))
			if more == nil do libc.abort()
			answer = more[:room]
		}
		left := answer[length:]
		got := libc.read(broker, raw_data(left), len(left))
		if got < 0 && libc.errno() == .EINTR do continue
		if got <= 0 do return UNREACHABLE
		length += got
		if answer[length - 1] == '\n' do return string(answer[:length])
	}
}

// The broker has the other end of the third descriptor it started this process with.
@(private)
tell_broker :: proc "contextless" (said: string) {
	write_all(3, said)
}

// Until the broker closes its end of standard input.
@(private)
wait_for_run :: proc "contextless" () {
	flags := transmute(libc.O_Flags)libc.fcntl(0, .GETFL)
	libc.fcntl(0, .SETFL, transmute(c.int)(flags + {.NONBLOCK}))
	tasks.sl_fd_register(0)
	defer tasks.sl_fd_forget(0)
	for {
		nothing: [64]u8
		got := libc.read(0, raw_data(nothing[:]), len(nothing))
		if got == 0 do return
		if got > 0 || libc.errno() == .EINTR do continue
		if libc.errno() != .EAGAIN && libc.errno() != .EWOULDBLOCK do return
		if tasks.sl_fd_wait(0, false, 0) == .Cancelled do return
	}
}
