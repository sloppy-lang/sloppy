#+build !wasi
package sloppy

import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
FIXTURE_PROGRAM := `import std/sql { Db }

schema sqlite {
  create table counts (n integer not null);
}

fixture server(): string {
  print("start server")
  defer print("stop server")
  provide "localhost"
}

fixture conn(lifetime: .Test): string {
  let host = try use(server)
  print("connect")
  defer print("disconnect")
  provide "conn to ${host}"
}

fixture db(): Db {
  let it = try Db.open(":memory:")
  try it.migrate()
  provide it
}

fixture broken(): int {
  let bad: Result<int, Error> = Err(Error("no such thing"))
  let value = try bad
  provide value
}

fixture explodes(): int {
  panic("boom in setup")
  provide 1
}

fixture noDocker(): int {
  skip "no Docker here"
  provide 1
}

fixture badEnd(): int {
  defer panic("boom in teardown")
  provide 1
}

test "one of each" {
  let c = try use(conn)
  assert c == "conn to localhost"
  let again = try use(conn)
  assert again == c
  print("test body")
}

test "fails" {
  let c = try use(conn)
  assert c == "wrong"
}

test "panics" {
  let c = try use(conn)
  panic("blew up: ${c}")
}

test "a real database" {
  let d = try use(db)
  try d.sql { insert into counts (n) values (41) }
  let rows = try d.sql { select n from counts }
  assert rows[0] == 41
}

test "setup fails" {
  print("got ${try use(broken)}")
}

test "setup panics" {
  print("got ${try use(explodes)}")
}

test "fixture skips" {
  print("got ${try use(noDocker)}")
}

test "ending panics" {
  assert try use(badEnd) == 1
}

test "with a timeout" (timeout: "10s") {
  assert try use(conn) == "conn to localhost"
}
`

// The order is the point: a fixture is ready before what uses it, and ends after, whichever way the test went.
@(test)
fixtures_end_after_each_test_in_reverse :: proc(t: ^testing.T) {
	dir := "build/fixture_tests"
	write_program(t, dir, {{"sloppy.scoop", ""}, {"a.slop", FIXTURE_PROGRAM}})
	_ = os.set_env("SLOPPY_CHECK_LEAKS", "1")
	defer os.unset_env("SLOPPY_CHECK_LEAKS")
	code, output := sloppy_in(dir, "test", "--sanitize", "a.slop")
	testing.expect_value(t, code, 1)
	wants := []string {
		"start server\nconnect\ntest body\ndisconnect\nstop server\nok      one of each\n",
		"start server\nconnect\ndisconnect\nstop server\nFAILED  fails\n",
		"disconnect\nstop server\nFAILED  panics\n",
		"ok      a real database\n",
		"test failed with an error: no such thing",
		"FAILED  setup fails\n",
		"panic: boom in setup",
		"FAILED  setup panics\n",
		"SKIP    fixture skips: no Docker here\n",
		"doesn't change how the test went: boom in teardown",
		"ok      ending panics\n",
		"ok      with a timeout\n",
		"4 passed, 4 failed\n",
	}
	for want in wants do testing.expectf(t, strings.contains(output, want), "wanted %q in:\n%s", want, output)
	testing.expectf(t, !strings.contains(output, "still alive") && !strings.contains(output, "LeakSanitizer") && !strings.contains(output, "AddressSanitizer"), "nothing left behind:\n%s", output)
	testing.expectf(t, !strings.contains(output, "test failed with an error: no Docker"), "a skip isn't a failure:\n%s", output)

	code, output = sloppy_in(dir, "test", "--machine", "--only", "fixture skips", "a.slop")
	testing.expectf(t, code == 0 && strings.contains(output, "test\tskip\tfixture skips\t") && strings.contains(output, "\tno Docker here\n"), "exit %d:\n%s", code, output)
	code, output = sloppy_in(dir, "test", "--no-skips", "--only", "fixture skips", "a.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "FAILED  fixture skips\n"), "exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
}

// A fixture that's only in another package, and a program built from the same code that has none of it.
@(test)
fixtures_cross_packages_and_stay_out_of_programs :: proc(t: ^testing.T) {
	dir := "build/fixture_package_tests"
	write_program(t, dir, {{"sloppy.scoop", "source: \".\"\n"}, {"main.slop", "import shared\nfn main() { print(shared.name()) }\ntest \"uses it\" {\n  assert try use(shared.thing) == \"from shared\"\n}\n"}})
	add_package(t, dir, "shared", "pub fn name(): string { return \"program\" }\npub fixture thing(): string {\n  provide \"from shared\"\n}\npub fixture shared_by_the_run(lifetime: .Run): string {\n  provide \"for everyone\"\n}\n")
	code, output := sloppy_in(dir, "test", "main.slop")
	testing.expectf(t, code == 0 && strings.contains(output, "ok      uses it\n"), "exit %d:\n%s", code, output)

	built := built_program(t, strings.concatenate({dir, "/main.slop"}))
	fixtures := make([dynamic]string)
	for f in built.functions do if strings.contains(f.name, "fixture") || strings.contains(f.name, "thing") || strings.contains(f.name, "shared_by_the_run") do append(&fixtures, f.name)
	for name in ([]string{"sl_lab_fixture_use", "sl_chan_new"}) do if built_refers_to(built, name) do append(&fixtures, name)
	testing.expectf(t, built.ok && len(fixtures) == 0, "the program has %v of fixtures", fixtures)
	_ = os.remove_all(dir)
}

@(private = "file")
SCOPED_FIXTURE_PROGRAM := `// A client whose writer runs on the scope it's given, and which closes when that scope's body is left. The writer starts only then, so what it
// writes was all queued before the close.
import std/fetch
import std/http
import std/fs

type Client = { outbox: Channel<string> }

fn connect(s: Scope, name: string, say: fn(string)): Client {
  let c = Client { outbox: Channel.bounded(16) }
  let closing: Channel<bool> = Channel.bounded(1)
  s.spawn(() => {
    let _ = closing.recv()
    while let line = c.outbox.recv() { say("${name} wrote ${line}") }
    say("${name}'s writer done")
  })
  s.onEnd(() => {
    say("${name} closes")
    closing.close()
    c.outbox.close()
  })
  return c
}

fn note(what: string) { print(what) }

// What the host for the whole run says goes to a file, as its output isn't the test's.
fn hostNote(what: string) {
  let _ = fs.append("notes", "${what}\n")
}

fixture bus(): Client {
  note("start bus")
  defer note("bus ended")
  scope s {
    let c = connect(s, "bus", note)
    defer note("the scope's defer")
    provide c
  }
}

type Port: Marshal = { port: int }

fixture shared(lifetime: .Run): Port {
  defer hostNote("shared ended")
  scope s {
    let c = connect(s, "shared", hostNote)
    c.outbox.send("from the host")
    provide Port { port: 4222 }
  }
}

// A server started on the fixture's scope, which its end stops.
fixture web(): int {
  defer note("web ended")
  scope s {
    let server = try http.app().get("/", _ => "hello").start(s, "127.0.0.1", 0)
    provide server.port
  }
}

// One that takes longer to end than a server's requests get to drain by default, which is still well inside the limit.
fixture slowToClose(): int {
  defer note("slowToClose ended")
  scope s {
    let closing: Channel<bool> = Channel.bounded(1)
    s.spawn(() => {
      let _ = closing.recv()
      sleep(Duration.millis(5500))
    })
    s.onEnd(() => closing.close())
    provide 1
  }
}

test "a fixture that's slow to close" {
  assert try use(slowToClose) == 1
}

test "a server for the test" {
  let port = try use(web)
  let answer = try fetch.client().get("http://127.0.0.1:${port}/").context("asking")
  note("web said ${answer.text()}")
}

test "a kept client" {
  let c = try use(bus)
  c.outbox.send("a")
  c.outbox.send("b")
  note("test body")
}

test "a failed test still ends it" {
  let c = try use(bus)
  c.outbox.send("c")
  assert !c.outbox.trySend("e")
}

test "in a process of its own" (timeout: "10s") {
  let c = try use(bus)
  c.outbox.send("d")
}

test "for the whole run" {
  assert (try use(shared)).port == 4222
}
`

// `scope s { ...; provide x }` ends a fixture whose tasks go on: the test runs while it's held in the scope, and after, the scope's body carries on past
// `provide`, so what's queued is written before the scope's tasks are waited for, rather than being cancelled.
@(test)
fixtures_can_end_in_a_scope :: proc(t: ^testing.T) {
	dir := "build/fixture_scope_tests"
	_ = os.remove_all(dir)
	write_program(t, dir, {{"sloppy.scoop", ""}, {"a.slop", SCOPED_FIXTURE_PROGRAM}})
	_ = os.set_env("SLOPPY_CHECK_LEAKS", "1")
	defer os.unset_env("SLOPPY_CHECK_LEAKS")
	code, output := sloppy_in(dir, "test", "--sanitize", "a.slop")
	testing.expect_value(t, code, 1)
	wants := []string {
		"start bus\ntest body\nthe scope's defer\nbus closes\nbus wrote a\nbus wrote b\nbus's writer done\nbus ended\nok      a kept client\n",
		"start bus\nthe scope's defer\nbus closes\nbus wrote c\nbus wrote e\nbus's writer done\nbus ended\nFAILED  a failed test still ends it\n",
		"start bus\nthe scope's defer\nbus closes\nbus wrote d\nbus's writer done\nbus ended\nok      in a process of its own\n",
		"ok      for the whole run\n",
		"web said hello\nweb ended\nok      a server for the test\n",
		"slowToClose ended\nok      a fixture that's slow to close\n",
		"5 passed, 1 failed\n",
	}
	for want in wants do testing.expectf(t, strings.contains(output, want), "wanted %q in:\n%s", want, output)
	testing.expectf(t, !strings.contains(output, "still alive") && !strings.contains(output, "LeakSanitizer") && !strings.contains(output, "AddressSanitizer"), "nothing left behind:\n%s", output)
	// The host's lines are only in the file, which it has finished with by the time the run is over.
	notes, _ := os.read_entire_file(strings.concatenate({dir, "/notes"}, context.temp_allocator), context.temp_allocator)
	testing.expectf(t, strings.contains(string(notes), "shared closes\nshared wrote from the host\nshared's writer done\nshared ended\n"), "the host's scope ended as the scope of one for a test does:\n%s", string(notes))
	_ = os.remove_all(dir)
}

@(private = "file")
FAILING_SCOPE_FIXTURES := `import std/fs

type Client = { outbox: Channel<string> }

fn note(what: string) { print(what) }

// What the host for the whole run says goes to a file, as its output isn't the test's.
fn hostNote(what: string) {
  let _ = fs.append("notes", "${what}\n")
}

fn connect(s: Scope): Client {
  let c = Client { outbox: Channel.bounded(16) }
  s.spawn(() => {
    while let line = c.outbox.recv() {
      if line == "boom" { panic("the writer died") }
    }
  })
  s.onEnd(() => {
    note("closes")
    c.outbox.close()
  })
  return c
}

fixture bus(): Client {
  defer note("bus ended")
  scope s {
    provide connect(s)
  }
}

fixture ticker(): int {
  defer note("ticker ended")
  scope s {
    s.spawn(() => {
      while true { sleep(Duration.millis(50)) }
    })
    provide 1
  }
}

// The writer only runs once the test is over, as the test never waits, so what kills it is what was queued.
fixture drain(): Client {
  scope s {
    provide connect(s)
  }
}

// A panic in the fixture's own ending, and not in a task of its scope, is only reported.
fixture badEnd(): int {
  scope s {
    defer panic("its own defer")
    s.spawn(() => note("a task that ends"))
    provide 1
  }
}

type Port: Marshal = { port: int }

fixture shared(lifetime: .Run): Port {
  defer hostNote("shared ended")
  scope s {
    s.spawn(() => {
      sleep(Duration.millis(10))
      panic("the server died")
    })
    s.onEnd(() => hostNote("shared closes"))
    provide Port { port: 4222 }
  }
}

test "a task of its fixture dies" {
  let c = try use(bus)
  c.outbox.send("boom")
  sleep(Duration.millis(20))
  note("still open: ${c.outbox.trySend("after")}")
}

test "its fixture's task never ends" {
  assert try use(ticker) == 1
  note("ticker test body")
}

test "what it queued kills its writer after it" {
  let c = try use(drain)
  c.outbox.send("a")
  c.outbox.send("boom")
}

test "its fixture's defer panics" {
  assert try use(badEnd) == 1
}

test "one for the run" {
  assert (try use(shared)).port == 4222
  sleep(Duration.millis(100))
  hostNote("the test went on")
}
`

// What goes wrong in a fixture's scope while its test runs, or after. A panic among its tasks doesn't end the fixture under the test, and fails the test, or the
// run for one for the whole run. Tasks that never end are given 8 s, then cancelled, so the fixture's `defer`s still run, and that fails the test too.
@(test)
fixtures_that_end_in_a_scope_fail_their_tests :: proc(t: ^testing.T) {
	dir := "build/fixture_scope_failures"
	_ = os.remove_all(dir)
	write_program(t, dir, {{"sloppy.scoop", ""}, {"a.slop", FAILING_SCOPE_FIXTURES}})
	_ = os.set_env("SLOPPY_CHECK_LEAKS", "1")
	defer os.unset_env("SLOPPY_CHECK_LEAKS")
	code, output := sloppy_in(dir, "test", "--sanitize", "a.slop")
	testing.expect_value(t, code, 1)
	wants := []string {
		"a task of the fixture bus panicked, so the test failed: the writer died",
		"still open: true\ncloses\nbus ended\nFAILED  a task of its fixture dies\n",
		"the fixture ticker's scope was still waiting for 1 task 8 s after its tests, so it was cancelled",
		"ticker ended\nFAILED  its fixture's task never ends\n",
		"ok      one for the run\n",
		"a task of the fixture drain panicked, so the test failed: the writer died",
		"FAILED  what it queued kills its writer after it\n",
		"the fixture badEnd panicked while ending, which doesn't change how the test went: its own defer",
		"ok      its fixture's defer panics\n",
		"2 passed, 3 failed\n",
		"a task of a fixture for the whole run panicked, so the run failed: the server died",
	}
	for want in wants do testing.expectf(t, strings.contains(output, want), "wanted %q in:\n%s", want, output)
	testing.expectf(t, !strings.contains(output, "LeakSanitizer") && !strings.contains(output, "AddressSanitizer"), "nothing left behind:\n%s", output)
	notes, _ := os.read_entire_file(strings.concatenate({dir, "/notes"}, context.temp_allocator), context.temp_allocator)
	// The host ends as soon as its task has panicked, and the test goes on, so which comes first is a matter of timing.
	closes, ended := strings.index(string(notes), "shared closes\n"), strings.index(string(notes), "shared ended\n")
	testing.expectf(t, closes >= 0 && ended > closes && strings.contains(string(notes), "the test went on\n"), "the host ended, and the test went on:\n%s", string(notes))

	// A run whose tests all passed fails for it too.
	code, output = sloppy_in(dir, "test", "--only", "one for the run", "a.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "1 passed, 0 failed\n") && strings.contains(output, "sloppy: a fixture for the whole run failed, as it said above"), "exit %d:\n%s", code, output)
	_ = os.remove_all(dir)
}

// Under `--watch`, the watcher asks the broker after each run whether a host failed, and gives up on the answer after a while. An answer that comes after that
// is for the question it gave up on, so the next question passes it over rather than taking it for its own. Here a socket stands in for a broker that's late.
@(test)
a_late_answer_from_the_broker_is_passed_over :: proc(t: ^testing.T) {
	pair: [2]posix.FD
	testing.expect(t, posix.socketpair(.UNIX, .STREAM, .IP, &pair) == .OK, "a socket pair")
	defer posix.close(pair[0])
	defer posix.close(pair[1])
	testing.expect(t, !ask_whether_a_host_failed(pair[0], 1, 50), "nothing answered in time, so nothing failed")
	// The first question's answer, late, that a host failed, and then the second's, that none did.
	late := [4]u8{1, '1', 2, '0'}
	posix.send(pair[1], &late, 4, {})
	testing.expect(t, !ask_whether_a_host_failed(pair[0], 2, 1000), "a late answer was taken for the next question's")
	answer := [2]u8{3, '1'}
	posix.send(pair[1], &answer, 2, {})
	testing.expect(t, ask_whether_a_host_failed(pair[0], 3, 1000), "an answer in time that a host failed")
	heard: [6]u8
	got := posix.recv(pair[1], &heard, 6, {.WAITALL})
	testing.expectf(t, got == 6 && heard == [6]u8{'q', 1, 'q', 2, 'q', 3}, "each question has its tag: %v", heard)
}

// A fixture for the whole run is read back with something its file imports, so a second file with one needs that import too.
@(test)
two_files_of_a_package_can_each_have_a_fixture_for_the_run :: proc(t: ^testing.T) {
	dir := "build/fixtures_two"
	_ = os.remove_all(dir)
	_ = os.make_directory_all(dir)
	_ = os.write_entire_file(strings.concatenate({dir, "/a.slop"}), "fixture one(lifetime: .Run): int {\n  provide 1\n}\n")
	_ = os.write_entire_file(strings.concatenate({dir, "/b.slop"}), "fixture two(lifetime: .Run): string {\n  provide \"b\"\n}\n\ntest \"both\" {\n  let a = try use(one)\n  let b = try use(two)\n  assert \"${a}${b}\" == \"1b\"\n}\n")
	code, output := sloppy_in(dir, "check", ".")
	testing.expectf(t, code == 0 && output == "", "exit code %d:\n%s", code, output)
}
