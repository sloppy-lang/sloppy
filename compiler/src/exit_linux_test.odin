#+build linux
package sloppy

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
PR_SET_CHILD_SUBREAPER :: 36

@(private = "file")
Left_Behind :: struct {
	code:   c.int, // what the compiler, or the program it became, ended with
	others: c.int, // how many processes it left behind
	failed: c.int, // and how many of those didn't end with 0
}

// Runs the compiler in `dir`, with a cache of its own there, under a process that gets what it leaves behind as its children, and waits for those to end.
// `as_first` runs it as process 1 of a container, which gets them itself.
@(private = "file")
run_to_the_last :: proc(t: ^testing.T, dir: string, args: ..string, as_first := false) -> (left: Left_Behind, output: string) {
	cwd, _ := os.get_working_directory(context.allocator)
	argv := make([dynamic]cstring)
	append(&argv, "/usr/bin/env", fmt.caprintf("XDG_CACHE_HOME=%s/%s/cache", cwd, dir))
	if as_first do append(&argv, "unshare", "-Urpf", "--mount-proc")
	append(&argv, fmt.caprintf("%s/build/sloppy", cwd))
	for arg in args do append(&argv, strings.clone_to_cstring(arg))
	append(&argv, nil)
	said, answer: [2]posix.FD
	if !testing.expect(t, closed_on_exec(&said) && closed_on_exec(&answer)) do return
	where_ := strings.clone_to_cstring(dir)
	over := posix.fork()
	if over == 0 {
		// Nothing here allocates, as the suite's other threads aren't in this copy of it.
		prctl(PR_SET_CHILD_SUBREAPER, 1)
		posix.alarm(120)
		compiler := posix.fork()
		if compiler == 0 {
			posix.chdir(where_)
			posix.dup2(said[1], 1)
			posix.dup2(said[1], 2)
			posix.execv(argv[0], raw_data(argv))
			_exit(127)
		}
		posix.close(said[1])
		left: Left_Behind
		for {
			status: c.int
			got := posix.waitpid(-1, &status, {})
			if got < 0 && posix.errno() == .EINTR do continue
			if got < 0 do break
			if got == compiler {
				left.code = posix.WIFEXITED(status) ? posix.WEXITSTATUS(status) : -1
			} else {
				left.others += 1
				if status != 0 do left.failed += 1
			}
		}
		posix.write(answer[1], ([^]u8)(&left), size_of(left))
		_exit(0)
	}
	posix.close(said[1])
	posix.close(answer[1])
	text := strings.builder_make()
	buffer: [4096]u8
	for {
		n := posix.read(said[0], &buffer[0], len(buffer))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 do break
		strings.write_bytes(&text, buffer[:n])
	}
	n := posix.read(answer[0], ([^]u8)(&left), size_of(left))
	testing.expectf(t, n == size_of(left), "what ran it didn't say how it went, after:\n%s", strings.to_string(text))
	posix.close(said[0])
	posix.close(answer[0])
	for posix.waitpid(over, nil, {}) < 0 && posix.errno() == .EINTR {}
	return left, strings.to_string(text)
}

// A run that used a lot leaves its memory to a process that gives it back, which has to end by itself, and which the program that `run` becomes
// mustn't find among its children. A cache that isn't there yet has nothing to prune, so the first build starts nothing else that outlives it.
//
// In a container there's none, as what's process 1 there may never wait for it.
@(test)
memory_is_given_back_by_a_process_that_ends :: proc(t: ^testing.T) {
	dir := "build/exit_test"
	// With an API described, so that building it uses 50 MB or more, whatever pages the system gives.
	kids := `import std/fs
import std/http
import std/openapi

type Item: Marshal = { id: string, name: string, tags: List<string> = [] }

fn main(): Result<void> {
  let api = http.api(collect: openapi.collector()).post<Body = Item>("/items", req => Ok(req.body))
  print("described: ${openapi.document(api, title: "items", version: "1").contains("Item")}")
  for t in try fs.list("/proc/self/task") { print("children: [${fs.readText("/proc/self/task/${t}/children") ?? ""}]") }
  return Err(Error("and that's all"))
}
`
	alone := "described: true\nchildren: []\n"
	keepers := c.int(init_adopts() ? 1 : 0)
	write_program(t, dir, {{"kids.slop", kids}, {"wrong.slop", strings.concatenate({kids, "let wrong: int = \"text\"\n"})}})
	left, output := run_to_the_last(t, dir, "build", "-o", "kids", "kids.slop")
	testing.expectf(t, left == {code = 0, others = keepers}, "a build and what gives its memory back: %v\n%s", left, output)
	left, output = run_to_the_last(t, dir, "check", "wrong.slop")
	testing.expectf(t, left == {code = 1, others = keepers} && strings.contains(output, "1 error"), "a check that finds a mistake: %v\n%s", left, output)
	left, output = run_to_the_last(t, dir, "run", "kids.slop")
	testing.expectf(t, left.code == 1 && left.others >= keepers && left.failed == 0, "a program that fails, run: %v\n%s", left, output)
	testing.expectf(t, strings.has_prefix(output, alone) && strings.contains(output, "and that's all"), "which has no children of its own. Got:\n%s", output)
	// Not everyone may make a container here.
	left, output = run_to_the_last(t, dir, "run", "kids.slop", as_first = true)
	testing.expectf(t, strings.has_prefix(output, alone) || strings.has_prefix(output, "unshare: "), "nor as process 1. Got:\n%s", output)
}
