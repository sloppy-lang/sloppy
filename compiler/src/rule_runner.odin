#+build !wasi
package sloppy

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import libc "core:c"
import "core:sys/posix"

// The host that asks rules by running them: the program of rules is built once, kept under a hash of its C, and started for each check. See
// `rule_asks.odin` for what's asked and what's made of the answers.
CAN_START_PROGRAMS :: true

@(private = "file")
rules: Runner

// Where the program of rules says what the rules read, for a watcher: beside it, in the directory it's made in.
rules_told :: proc(binary: string) -> string {
	return fmt.tprintf("%s.reads", binary)
}

answer_rules_binary :: proc(path, binary: string, requests: []string) -> (answers: []Rule_Answer, ok: bool) {
	answers = make([]Rule_Answer, len(requests))
	// It can be set already, for the program that makes a package, which this one may be building: what a rule reads isn't for that one's list.
	was, was_set := os.lookup_env(MAPPER_READS_VARIABLE, context.temp_allocator)
	os.set_env(MAPPER_READS_VARIABLE, watch_inputs_fd >= 0 ? rules_told(binary) : "")
	defer if was_set do os.set_env(MAPPER_READS_VARIABLE, was)
	else do os.unset_env(MAPPER_READS_VARIABLE)
	for request, i in requests {
		if rules.state != .Running {
			if start_program_to_ask(&rules, binary, true, rules_start_in(path)) != .Running do return nil, false
			rules.state = .Running
		}
		line, answered, slow := runner_round_trip(&rules, request)
		if answered && len(line) > 0 && line[0] == 0x1e {
			answers[i] = Rule_Answer{true, strings.clone(line[1:]), false}
			// What a rule that answered wrote is dropped, so a later one that fails says only what it wrote itself.
			drop_said_so_far(&rules)
			continue
		}
		// It ended, which is a panic in the rule or in something it calls, or it's still going.
		give_up_on_runner(&rules)
		said := runner_said(&rules)
		if said == "" || slow do said = too_slow()
		answers[i] = Rule_Answer{false, strings.clone(said), slow}
	}
	if rules.state == .Running {
		give_up_on_runner(&rules)
		runner_said(&rules)
	}
	rules.state = .Not_Asked
	return answers, true
}

Runner_State :: enum {
	Not_Asked,
	Running,
	Failed,
}


// A program this compiler started and asks things of, a line each way.
Runner :: struct {
	state:   Runner_State,
	pid:     posix.pid_t,
	socket:  posix.FD,
	said:    posix.FD, // what it writes to stderr, for a runner that's asked to keep it, or -1
	unread:  [dynamic]u8, // what's come from it and isn't a whole line yet
}


// The runner reads its end of one socket as stdin and writes it as stdout. It ends when this process does, as its stdin ends then, so it needs no guard.
// With `keep_stderr`, what it says there is kept for `runner_said`, and otherwise it goes where this process's does.
start_program_to_ask :: proc(r: ^Runner, binary: string, keep_stderr: bool, start_in: string = "") -> Runner_State {
	path := strings.clone_to_cstring(binary, context.temp_allocator)
	directory := strings.clone_to_cstring(start_in, context.temp_allocator)
	argv := [2]cstring{path, nil}
	ends: [2]posix.FD
	if posix.socketpair(.UNIX, .STREAM, .IP, &ends) != .OK do return .Failed
	// So a C compiler started later doesn't hold this end open, which would keep the runner waiting after this process has gone. The runner has its
	// ends as its stdin, stdout and stderr, and not twice.
	posix.fcntl(ends[0], .SETFD, posix.FD_CLOEXEC)
	posix.fcntl(ends[1], .SETFD, posix.FD_CLOEXEC)
	said: [2]posix.FD = {-1, -1}
	if keep_stderr && posix.pipe(&said) != .OK do said = {-1, -1}
	if said[0] >= 0 {
		posix.fcntl(said[0], .SETFD, posix.FD_CLOEXEC)
		posix.fcntl(said[0], .SETFL, posix.fcntl(said[0], .GETFL) | transmute(libc.int)posix.O_Flags{.NONBLOCK}) // see `drop_said_so_far`
	}
	if said[1] >= 0 do posix.fcntl(said[1], .SETFD, posix.FD_CLOEXEC)
	pid := start_plain(raw_data(argv[:]), ends[1], ends[1], said[1], start_in != "" ? directory : nil)
	if pid < 0 {
		posix.close(ends[0])
		posix.close(ends[1])
		if said[0] >= 0 {
			posix.close(said[0])
			posix.close(said[1])
		}
		return .Failed
	}
	posix.close(ends[1])
	if said[1] >= 0 do posix.close(said[1])
	r.pid, r.socket, r.said = pid, ends[0], said[0]
	r.unread = make([dynamic]u8, runtime.heap_allocator())
	return .Running
}

// What a runner that's ended wrote to stderr, which is why it ended if it panicked. Only after `give_up_on_runner`, as it's read to its end.
runner_said :: proc(r: ^Runner) -> string {
	if r.said < 0 do return ""
	out := make([dynamic]u8, context.temp_allocator)
	buffer: [4096]u8
	for {
		n := posix.read(r.said, &buffer[0], len(buffer))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 do break
		append(&out, ..buffer[:n])
	}
	posix.close(r.said)
	r.said = -1
	return strings.trim_space(string(out[:]))
}

// Reads away what a runner that's still going has written to stderr so far, without waiting for more. Its end of the pipe doesn't block.
@(private = "file")
drop_said_so_far :: proc(r: ^Runner) {
	if r.said < 0 do return
	buffer: [4096]u8
	for {
		n := posix.read(r.said, &buffer[0], len(buffer))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 do return
	}
}


// Sends one line and waits for one back, without its line break. `slow` is that it was still going when its time was up, rather than ended.
runner_round_trip :: proc(r: ^Runner, request: string) -> (line: string, ok: bool, slow: bool) {
	sent := 0
	for sent < len(request) {
		left := len(request) - sent
		n := posix.send(r.socket, raw_data(request)[sent:], libc.size_t(left), {.NOSIGNAL})
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 do return "", false, false
		sent += int(n)
	}
	clear(&r.unread)
	buffer: [4096]u8
	for {
		poll := posix.pollfd{fd = r.socket, events = {.IN}}
		ready := posix.poll(&poll, 1, RULE_PATIENCE_MS)
		if ready < 0 && posix.errno() == .EINTR do continue
		if ready <= 0 do return "", false, ready == 0
		n := posix.recv(r.socket, &buffer[0], len(buffer), {})
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 do return "", false, false
		append(&r.unread, ..buffer[:n])
		if buffer[n - 1] == '\n' do return string(r.unread[:len(r.unread) - 1]), true, false
	}
}

// After a runner that stopped answering, or took too long: it's ended, and the table checks the rest.
give_up_on_runner :: proc(r: ^Runner) {
	posix.close(r.socket)
	posix.kill(r.pid, .SIGKILL)
	posix.waitpid(r.pid, nil, {})
	r.state = .Failed
}


// The runtime and the native writer a program of rules is built with: SLOPPY_LAB_IR_ONLY's, or the kit beside the
// compiler. Nothing without either.
kit_for_rules :: proc() -> (runtime_dir, plugin: string) {
	runtime_dir = os.get_env("SLOPPY_LAB_IR_ONLY", context.temp_allocator)
	if runtime_dir != "" do return runtime_dir, fmt.tprintf("%s/native.so", filepath.dir(runtime_dir))
	kit := find_kit()
	if kit == "" do return "", ""
	return fmt.tprintf("%s/runtime", kit), fmt.tprintf("%s/native.so", kit)
}

// `check`'s rules, and `lint`'s, `fix`'s and an editor's, asked as a build asks them: a program of them built with the kit's native
// writer and run (`lab_ir_ask`), after which the program checked goes on as it was. All of them, and not first what a build
// knows without running anything (`lab_ir_rules`): a value that breaks one of those is an error that would keep the rest from being asked.
// False, with the rules still to ask, where there's no kit or the program of rules can't be built that way: they wait for the program to run.
rules_by_kit_to_check :: proc(file: ^Source_File) -> bool {
	if len(pending_rules) == 0 && len(comptime_uses) == 0 do return true
	runtime_dir, plugin := kit_for_rules()
	if runtime_dir == "" do return false
	pending, uses := slice.clone(pending_rules[:]), slice.clone(comptime_uses[:])
	sources := make([dynamic]^Source_File)
	append(&sources, file)
	if c.prelude != nil do append(&sources, c.prelude.file)
	for pkg in c.packages do if pkg.file != file do append(&sources, pkg.file)
	// What's said already is only values that broke a rule, or nothing would be asked (`run_pending_rules`). It's set aside while the program of
	// rules is built, as a build stops at what's said, and put back after: it changes nothing the program of rules is made of.
	said := make([][]Diagnostic, len(sources))
	for source, i in sources {
		for d in source.diagnostics do if !d.broken_rule do return false
		said[i] = slice.clone(source.diagnostics[:])
		clear(&source.diagnostics)
	}
	problem := lab_ir_ask(file, runtime_dir, plugin, false, checking = true)
	for source, i in sources {
		if problem != "" do clear(&source.diagnostics)
		inject_at(&source.diagnostics, 0, ..said[i])
	}
	if problem == "" do return true
	// Back where it started, with nothing said of what wasn't answered.
	clear(&pending_rules)
	clear(&comptime_uses)
	append(&pending_rules, ..pending)
	append(&comptime_uses, ..uses)
	return false
}

// The answers of `emit-ll`'s program of rules, which is IR for wasm32 and can't run here: the same roots built with the kit beside
// the compiler, or SLOPPY_LAB_IR_ONLY's, and run, as a build runs its own (lab_ir_ask). Without a kit, `ok` is false.
rules_answered_by_kit :: proc(file: ^Source_File, roots: []Rule_Root, requests: []string) -> (answers: []Rule_Answer, ok: bool) {
	runtime_dir, plugin := kit_for_rules()
	if runtime_dir == "" do return nil, false
	base := os.get_env("TMPDIR", context.temp_allocator)
	if base == "" do base = "/tmp"
	template := strings.clone_to_cstring(fmt.tprintf("%s/sloppy-eval-XXXXXX", base))
	if posix.mkdtemp(([^]u8)(rawptr(template))) == nil do return nil, false
	defer os.remove_all(string(template))
	binary := fmt.tprintf("%s/ask", string(template))
	staged := lab_stage_on
	defer lab_stage_on = staged
	lab_stage_on = false
	// It's for this machine, so its C is what the kit prepares, and not the page's.
	sigs, beside, dir := lab_ll_sigs, kit_beside, kit_dir
	defer lab_ll_sigs, kit_beside, kit_dir = sigs, beside, dir
	lab_ll_sigs, kit_beside, kit_dir = nil, true, filepath.dir(runtime_dir)
	if problem := lab_ir_build(file, runtime_dir, plugin, binary, false, false, roots); problem != "" do return nil, false
	return answer_rules_binary(file.path, binary, requests)
}
