#+build !wasi
package sloppy

import "core:c"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"

// Holds a whole run's fixtures: its own process, started by the outermost `sloppy test`, which test programs ask over a socket named in SLOPPY_TEST_BROKER.
// A fixture runs in a host: the test program that first asked, run again as `--fixture KEY` in its own session. It writes what it provides on descriptor 3, and
// ends when its stdin does. So whatever dies takes the right things with it: if the run is killed, the broker's stdin ends, and if the broker is, the hosts' do.
// A host can outlast the run of the package it's from, which removes its test program, so it's started by a name of its own for it, which goes when it ends.

@(private = "file")
Broker :: struct {
	pid:     posix.pid_t,
	control: posix.FD,
	path:    string,
	dir:     string,
	asked:   u8, // how many times a watcher has asked whether a host failed, which tags each question
}

@(private = "file")
broker: Broker

// Called before the first test program runs. Everything run under this inherits its address, so only the outermost `sloppy test` starts one.
start_test_broker :: proc() {
	if broker.pid != 0 || os.get_env("SLOPPY_TEST_BROKER", context.allocator) != "" do return
	base := os.get_env("TMPDIR", context.allocator)
	if base == "" || len(base) > 60 do base = "/tmp"
	template := strings.clone_to_cstring(fmt.aprintf("%s/sloppy-test-XXXXXX", base))
	if posix.mkdtemp(([^]u8)(rawptr(template))) == nil {
		fmt.eprintfln("sloppy: can't make a place for the run's fixtures: %s", posix.strerror(posix.errno()))
		os.exit(1)
	}
	broker.dir = string(template)
	broker.path = fmt.aprintf("%s/s", broker.dir)
	listener := posix.socket(.UNIX, .STREAM)
	address: posix.sockaddr_un
	address.sun_family = .UNIX
	copy(address.sun_path[:len(address.sun_path) - 1], transmute([]c.char)broker.path)
	if listener < 0 || posix.bind(listener, (^posix.sockaddr)(&address), size_of(address)) != .OK || posix.listen(listener, 64) != .OK {
		fmt.eprintfln("sloppy: can't listen for the run's fixtures: %s", posix.strerror(posix.errno()))
		os.exit(1)
	}
	// A socket, not a pipe, so writing to a broker that's gone is an error rather than SIGPIPE.
	control: [2]posix.FD
	if posix.socketpair(.UNIX, .STREAM, .IP, &control) != .OK {
		fmt.eprintfln("sloppy: can't start the run's fixtures: %s", posix.strerror(posix.errno()))
		os.exit(1)
	}
	// Before it starts, since the hosts it starts ask it for other fixtures.
	posix.setenv("SLOPPY_TEST_BROKER", strings.clone_to_cstring(broker.path), true)
	argv := []cstring{strings.clone_to_cstring(os.args[0]), "__test-broker", strings.clone_to_cstring(fmt.aprintf("%d", listener)), nil}
	broker.pid = posix.fork()
	if broker.pid == 0 {
		// Its own session, since a Ctrl-C at the terminal is meant for the tests. The broker stops when this process says so, once they've gone.
		posix.setsid()
		posix.dup2(control[0], 0)
		posix.close(control[0])
		posix.close(control[1])
		posix.execvp(argv[0], raw_data(argv))
		posix._exit(127)
	}
	posix.close(control[0])
	posix.close(listener)
	// So a test program left behind can't keep the broker from hearing that the run is over.
	close_on_exec(control[1])
	broker.control = control[1]
}

// For `--watch`, before each run. Each kept fixture is rechecked the first time this run asks for it.
tell_broker_a_run_begins :: proc() {
	if broker.pid == 0 do return
	word := u8('r')
	posix.send(broker.control, &word, 1, {.NOSIGNAL})
}

// For a watcher, at the end of a run: whether a task of a fixture for the whole run panicked since it last asked, which fails the run. That host is set up
// again when the next run begins. It said why on stderr.
a_run_fixture_failed :: proc() -> bool {
	if broker.pid == 0 do return false
	broker.asked += 1
	return ask_whether_a_host_failed(broker.control, broker.asked, 5000)
}

// Asks the broker at the other end of `control` once, as 'q' and a tag, and waits at most `limit_ms` for the answer: the tag, then '1' or '0'. An answer
// that came too late for an earlier question has that one's tag, so it's passed over rather than taken for this one's.
ask_whether_a_host_failed :: proc(control: posix.FD, tag: u8, limit_ms: int) -> bool {
	question := [2]u8{'q', tag}
	if posix.send(control, &question, 2, {.NOSIGNAL}) != 2 do return false
	deadline := time.tick_now()
	for {
		left := limit_ms - int(time.duration_milliseconds(time.tick_since(deadline)))
		if left <= 0 do return false
		answer := posix.pollfd{fd = control, events = {.IN}}
		if posix.poll(&answer, 1, c.int(left)) <= 0 do return false
		got: [2]u8
		if posix.recv(control, &got, 2, {.WAITALL}) != 2 do return false
		if got[0] == tag do return got[1] == '1'
	}
}

// Ends the fixtures and waits for them. Safe to call with none running, and more than once. Says whether one failed while tests were using it, which the
// host has said why on stderr, and which fails the run.
stop_test_broker :: proc() -> (failed: bool) {
	if broker.pid == 0 do return false
	pid := broker.pid
	broker.pid = 0
	posix.close(broker.control)
	status: i32
	for posix.waitpid(pid, &status, {}) < 0 && posix.errno() == .EINTR {}
	posix.unlink(strings.clone_to_cstring(broker.path))
	posix.rmdir(strings.clone_to_cstring(broker.dir))
	posix.unsetenv("SLOPPY_TEST_BROKER")
	return posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 1
}

// Whether any package here has a fixture for the whole run, found without parsing everything twice.
project_has_run_fixtures :: proc(dirs: []string) -> bool {
	for dir in dirs {
		for path in slop_files_in(dir) {
			text, err := os.read_entire_file(path, context.allocator)
			if err == nil && strings.contains(string(text), ".Run") do return true
		}
	}
	return false
}

@(private = "file")
Host :: struct {
	key:     string,
	pid:     posix.pid_t,
	stdin:   posix.FD,
	out:     posix.FD, // -1 once it's said what it provides
	said:    [dynamic]u8,
	answer:  string, // the whole line for whoever asks
	waiting: [dynamic]posix.FD,
	hash:    string, // of the code it's running; empty outside `--watch`
	run:     int, // the last watcher run that looked at it
	tells:   posix.FD, // what `out` was, once it has said what it provides: it says `failed` there if a task of its scope panics, or -1 once that's ended
	failed:  bool, // and it has, which fails the run and has it set up again before the next
	said_failed: bool, // a watcher has been told
	program: string, // its own name for the program it runs, or "" if it couldn't be given one
}

// How many this broker has started, for each to have a name of its own.
@(private = "file")
hosts_started: int

@(private = "file")
Asker :: struct {
	fd:   posix.FD,
	said: [dynamic]u8,
}

@(private = "file")
close_on_exec :: proc(fd: posix.FD) {
	posix.fcntl(fd, .SETFD, posix.FD_CLOEXEC)
}

@(private = "file")
write_all :: proc(fd: posix.FD, text: string) {
	for written := 0; written < len(text); {
		left := len(text) - written
		got := posix.write(fd, raw_data(text[written:]), c.size_t(left))
		if got < 0 && posix.errno() == .EINTR do continue
		if got <= 0 do return
		written += int(got)
	}
}

@(private = "file")
start_host :: proc(key, binary, cwd: string) -> ^Host {
	into, out: [2]posix.FD
	posix.pipe(&into)
	posix.pipe(&out)
	close_on_exec(into[1])
	close_on_exec(out[0])
	hosts_started += 1
	program := private_name(fmt.tprintf("%s.host-%d", binary, hosts_started))
	if posix.link(strings.clone_to_cstring(binary), strings.clone_to_cstring(program)) != .OK do program = ""
	argv := []cstring{strings.clone_to_cstring(program != "" ? program : binary), "--fixture", strings.clone_to_cstring(key), nil}
	where_ := strings.clone_to_cstring(cwd)
	pid := posix.fork()
	if pid == 0 {
		posix.setsid()
		posix.chdir(where_)
		high_in := posix.fcntl(into[0], .DUPFD, c.int(10))
		high_out := posix.fcntl(out[1], .DUPFD, c.int(10))
		posix.dup2(posix.FD(high_in), 0)
		posix.dup2(posix.FD(high_out), 3)
		posix.dup2(2, 1) // what its setup prints isn't what it provides, and stdout may be a report
		posix.close(posix.FD(high_in))
		posix.close(posix.FD(high_out))
		posix.close(into[0])
		posix.close(out[1])
		posix.execv(argv[0], raw_data(argv))
		posix._exit(127)
	}
	posix.close(into[0])
	posix.close(out[1])
	host := new(Host)
	host.key, host.pid, host.stdin, host.out, host.tells, host.program = key, pid, into[1], out[0], -1, program
	return host
}

@(private = "file")
tell :: proc(fd: posix.FD, answer: string) {
	write_all(fd, answer)
	posix.close(fd)
}

@(private = "file")
answered :: proc(host: ^Host, answer: string, finished: ^[dynamic]^Host) {
	host.answer = answer
	host.tells = host.out
	host.out = -1
	append(finished, host)
	for fd in host.waiting do tell(fd, answer)
	clear(&host.waiting)
}

// Ends a host, with time to tidy up. Hosts end in reverse order of becoming ready, as a later one may be using the others. What's left in its session goes with it.
// Says whether the host's process said that what it provided failed while it was in use, as when a task of a fixture's scope panicked, which fails the run.
@(private = "file")
end_host :: proc(host: ^Host) -> (failed: bool) {
	defer if host.program != "" do os.remove(host.program)
	posix.close(host.stdin)
	if host.tells >= 0 do posix.close(host.tells)
	host.tells = -1
	for tenths := 0; tenths < 100; tenths += 1 {
		status: i32
		got := posix.waitpid(host.pid, &status, {.NOHANG})
		if got == host.pid || (got < 0 && posix.errno() != .EINTR) {
			posix.kill(-host.pid, .SIGKILL)
			return host.failed || got == host.pid && posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == HOST_FAILED
		}
		pause := posix.timespec{tv_nsec = 100_000_000}
		posix.nanosleep(&pause, nil)
	}
	fmt.eprintfln("sloppy: the fixture %s didn't end in 10 seconds, so it was stopped", host.key)
	posix.kill(-host.pid, .SIGKILL)
	for posix.waitpid(host.pid, nil, {}) < 0 && posix.errno() == .EINTR {}
	return false
}

// What a host's process exits with when what it provided failed while in use, from `sl_host_finished` in the runtime.
HOST_FAILED :: 3

// Whether a host kept from an earlier run will do for this one. One whose setup failed gets another try, as the cause may have been outside the code.
@(private = "file")
still_good :: proc(host: ^Host, hash: string) -> bool {
	if host.hash != hash do return false
	return host.out >= 0 || strings.has_prefix(host.answer, "ok\t")
}

// Ends a host and any that became ready after it, as those may be using it. One that failed or skipped can't be in use, so only it is ended.
@(private = "file")
replace_host :: proc(host: ^Host, hosts: ^map[string]^Host, finished: ^[dynamic]^Host) {
	at, ready := slice.linear_search(finished[:], host)
	if ready && strings.has_prefix(host.answer, "ok\t") {
		#reverse for later in finished[at:] {
			end_host(later)
			delete_key(hosts, later.key)
		}
		resize(finished, at)
		return
	}
	if ready {
		ordered_remove(finished, at)
	} else {
		for fd in host.waiting do tell(fd, "err\tthe fixture changed while it was being set up\n")
		clear(&host.waiting)
		posix.close(host.out)
		host.out = -1
	}
	end_host(host)
	delete_key(hosts, host.key)
}

// At the start of a run, not when a fixture is asked for, since a fixture using a dead one can be asked for while the dead one never is.
@(private = "file")
replace_first_dead_host :: proc(hosts: ^map[string]^Host, finished: ^[dynamic]^Host) {
	for host in finished {
		if !strings.has_prefix(host.answer, "ok\t") || !host.failed && posix.waitpid(host.pid, nil, {.NOHANG}) != host.pid do continue
		name := host.key[strings.last_index_byte(host.key, '#') + 1:]
		if host.failed do fmt.eprintfln("[watch] a task of the fixture %s panicked, so it's being set up again", name)
		else do fmt.eprintfln("[watch] the fixture %s has ended by itself, so it's being set up again", name)
		replace_host(host, hosts, finished)
		return
	}
}

run_test_broker :: proc(args: []string) -> int {
	if len(args) != 1 do return 2
	number, number_ok := strconv.parse_int(args[0])
	if !number_ok do return 2
	listener := posix.FD(number)
	close_on_exec(listener)
	posix.signal(.SIGPIPE, auto_cast posix.SIG_IGN)

	hosts := make(map[string]^Host)
	finished := make([dynamic]^Host) // in the order they became ready
	askers := make([dynamic]^Asker)
	buffer: [65536]byte
	run := 0 // how many runs a watcher has begun; only a watcher sends this
	tag_next := false // the last byte from the watcher was a 'q', so the next is its question's tag
	for {
		polls := make([dynamic]posix.pollfd, context.temp_allocator)
		append(&polls, posix.pollfd{fd = 0, events = {.IN}}, posix.pollfd{fd = listener, events = {.IN}})
		for asker in askers do append(&polls, posix.pollfd{fd = asker.fd, events = {.IN}})
		starting := make([dynamic]^Host, context.temp_allocator)
		for _, host in hosts {
			if host.out < 0 do continue
			append(&polls, posix.pollfd{fd = host.out, events = {.IN}})
			append(&starting, host)
		}
		telling := make([dynamic]^Host, context.temp_allocator)
		for host in finished {
			if host.tells < 0 do continue
			append(&polls, posix.pollfd{fd = host.tells, events = {.IN}})
			append(&telling, host)
		}
		if posix.poll(raw_data(polls[:]), posix.nfds_t(len(polls)), -1) < 0 && posix.errno() != .EINTR do break
		// Whether a host failed, asked by a watcher at the end of a run, by the tags it gave: answered once what the hosts have said has been read.
		asked := make([dynamic]u8, context.temp_allocator)
		if polls[0].revents != {} {
			got := posix.read(0, raw_data(buffer[:]), len(buffer))
			if got == 0 || (got < 0 && posix.errno() != .EINTR) do break // the run is over
			begins := false
			for b in buffer[:max(got, 0)] {
				switch {
				case tag_next:
					append(&asked, b)
					tag_next = false
				case b == 'q': tag_next = true
				case: begins = true
				}
			}
			if begins {
				run += 1
				replace_first_dead_host(&hosts, &finished)
			}
		}

		done := make([dynamic]^Asker, context.temp_allocator)
		for asker, i in askers {
			revents := polls[2 + i].revents
			if revents == {} do continue
			got := posix.read(asker.fd, raw_data(buffer[:]), len(buffer))
			if got <= 0 {
				if got == 0 || posix.errno() != .EINTR do append(&done, asker)
				if got <= 0 do posix.close(asker.fd)
				continue
			}
			append(&asker.said, ..buffer[:got])
			end := strings.index_byte(string(asker.said[:]), '\n')
			if end < 0 do continue
			fields := strings.split(string(asker.said[:end]), "\t", context.temp_allocator)
			append(&done, asker)
			if len(fields) != 5 || fields[0] != "use" {
				tell(asker.fd, "err\tthe broker couldn't read that\n")
				continue
			}
			key := fields[1]
			host, known := hosts[key]
			// Only the first to ask in a run decides this, since two programs can compile the same fixture to different C and shouldn't take turns replacing it.
			if known && host.run != run {
				if still_good(host, fields[4]) {
					host.run = run
				} else {
					if host.hash != fields[4] do fmt.eprintfln("[watch] the fixture %s changed, so it's being set up again", key[strings.last_index_byte(key, '#') + 1:])
					replace_host(host, &hosts, &finished)
					known = false
				}
			}
			if !known {
				host = start_host(strings.clone(key), strings.clone(fields[2]), strings.clone(fields[3]))
				host.hash, host.run = strings.clone(fields[4]), run
				hosts[host.key] = host
			}
			if host.answer != "" {
				tell(asker.fd, host.answer)
			} else {
				append(&host.waiting, asker.fd)
			}
		}

		for host, i in starting {
			if host.out < 0 || polls[2 + len(askers) + i].revents == {} do continue // that's -1 if it's just been replaced
			got := posix.read(host.out, raw_data(buffer[:]), len(buffer))
			if got < 0 && posix.errno() == .EINTR do continue
			if got <= 0 {
				answered(host, fmt.aprintf("err\tthe process for this fixture ended before it said what it provides\n"), &finished)
				continue
			}
			append(&host.said, ..buffer[:got])
			if end := strings.index_byte(string(host.said[:]), '\n'); end >= 0 {
				answered(host, strings.clone(string(host.said[:end + 1])), &finished)
			}
		}

		for host, i in telling {
			if host.tells < 0 || polls[2 + len(askers) + len(starting) + i].revents == {} do continue // -1 if it's just been ended
			got := posix.read(host.tells, raw_data(buffer[:]), len(buffer))
			if got < 0 && posix.errno() == .EINTR do continue
			if got > 0 {
				host.failed ||= strings.contains(string(buffer[:got]), "failed\t")
				continue
			}
			posix.close(host.tells)
			host.tells = -1
		}
		for tag in asked {
			answer := [2]u8{tag, '0'}
			for host in finished {
				if !host.failed || host.said_failed do continue
				host.said_failed = true
				answer[1] = '1'
			}
			posix.write(0, raw_data(answer[:]), 2)
		}

		for gone in done {
			for asker, i in askers {
				if asker == gone {
					ordered_remove(&askers, i)
					delete(asker.said)
					free(asker)
					break
				}
			}
		}
		// Last, since `polls` matches `askers` up to here.
		if .IN in polls[1].revents {
			fd := posix.accept(listener, nil, nil)
			if fd >= 0 {
				close_on_exec(fd)
				asker := new(Asker)
				asker.fd = fd
				append(&askers, asker)
			}
		}
		free_all(context.temp_allocator)
	}

	// Any still getting ready are ended first, since nothing's using them.
	for _, host in hosts {
		if host.out >= 0 do end_host(host)
	}
	failed := false
	#reverse for host in finished do failed |= end_host(host)
	return failed ? 1 : 0
}
