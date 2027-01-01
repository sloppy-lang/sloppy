#+build linux
package main

import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"
import lab "../"

// The program that runs what was written, which answers for as long as this is.
Runner :: struct {
	pid:      posix.pid_t, // 0 where there's none
	to, from: posix.FD,
}

end_runner :: proc(r: ^Runner) {
	if r.pid == 0 do return
	posix.close(r.to)
	posix.close(r.from)
	posix.kill(r.pid, .SIGKILL)
	wait_for(r.pid)
	r^ = {}
}

// Starts it, and has it answer a question about nothing. If it doesn't, no module is to blame.
begin_runner :: proc(r: ^Runner) {
	command := strings.join(options.runner, " ")
	words := make([dynamic]cstring)
	for word in options.runner do append(&words, strings.clone_to_cstring(word))
	append(&words, nil)
	if !os.exists(options.runner[0]) do fail("there's no %s. opt/lab/build.sh builds lab-runner", command)
	into, out: [2]linux.Fd
	if err := linux.pipe2(&into, {.CLOEXEC}); err != nil do fail("no pipe: %v", err)
	if err := linux.pipe2(&out, {.CLOEXEC}); err != nil do fail("no pipe: %v", err)
	pid, is_child := fork()
	if is_child {
		posix.dup2(posix.FD(into[0]), 0)
		posix.dup2(posix.FD(out[1]), 1)
		posix.execv(words[0], raw_data(words))
		fail("can't run %s: %s", command, posix.strerror())
	}
	linux.close(into[0])
	linux.close(out[1])
	r^ = {pid, posix.FD(into[1]), posix.FD(out[0])}
	nothing := lab.Ask{magic = lab.RUNNER_MAGIC}
	answer: lab.Answer
	if give(r, mem.ptr_to_bytes(&nothing)) && take(r, mem.ptr_to_bytes(&answer), 30) && answer.magic == lab.RUNNER_MAGIC && answer.count == 0 do return
	end_runner(r)
	fail("%s ended, or didn't answer, before it was given a module", command)
}

@(private = "file")
give :: proc(r: ^Runner, what: []u8) -> bool {
	for left := what; len(left) > 0; {
		put := posix.write(r.to, raw_data(left), len(left))
		if put < 0 && posix.errno() == .EINTR do continue
		if put <= 0 do return false
		left = left[put:]
	}
	return true
}

@(private = "file")
take :: proc(r: ^Runner, into: []u8, seconds: i32 = 120) -> bool {
	for left := into; len(left) > 0; {
		ready := posix.pollfd{fd = r.from, events = {.IN}}
		is := posix.poll(&ready, 1, seconds * 1000)
		if is < 0 && posix.errno() == .EINTR do continue
		if is <= 0 do return false
		got := posix.read(r.from, raw_data(left), len(left))
		if got < 0 && posix.errno() == .EINTR do continue
		if got <= 0 do return false
		left = left[got:]
	}
	return true
}

// Runs functions of a module's objects, each with so many seeds from `first` on, but for those that `skip` has a 1 for. What's wrong if they can't be, or "".
// With `talk`, which is for one function and one seed, it gives what was said too.
ask_runner :: proc(r: ^Runner, objects, functions: []string, first: u64, seeds: int, skip: []u8, talk := false) -> (ran: []lab.Ran, said, wrong: string) {
	paths, names := strings.join(objects, "\n"), strings.join(functions, "\n")
	ask := lab.Ask {
		magic      = lab.RUNNER_MAGIC,
		paths_size = u32(len(paths)),
		names_size = u32(len(names)),
		functions  = u32(len(functions)),
		seeds      = u32(seeds),
		talk       = u32(talk),
		// The interpreter takes no more than 32,768 steps, which take a writer's code far less than this. An emulator needs longer.
		ticks      = options.target == "" ? 10 : 200,
		seed       = first,
	}
	// One that ends is asked again, as that can be the machine's doing. What was written is to blame only if it happens twice.
	for _ in 0 ..< 2 {
		if r.pid == 0 do begin_runner(r)
		answer: lab.Answer
		if give(r, mem.ptr_to_bytes(&ask)) && give(r, transmute([]u8)paths) && give(r, transmute([]u8)names) && give(r, skip) && take(r, mem.ptr_to_bytes(&answer)) &&
		   answer.magic == lab.RUNNER_MAGIC && int(answer.count) == len(skip) {
			error, words := make([]u8, answer.error_size), make([]u8, answer.said_size)
			ran = make([]lab.Ran, answer.count)
			if take(r, error) && take(r, words) && take(r, mem.slice_to_bytes(ran)) do return ran, string(words), string(error)
		}
		end_runner(r)
	}
	return nil, "", "the runner ended, or didn't answer"
}
