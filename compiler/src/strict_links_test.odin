#+build !wasi
package sloppy

// What a build links, and what it says when a link can't be made, tested by the program it builds.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

// A program that logs and has no tasks doesn't link the scheduler, and one that doesn't log has nothing of `log`: a `TaskLocal`, as `log`
// keeps its context in, is a slot of the program's where there are no tasks.
@(test)
logging_alone_links_no_scheduler :: proc(t: ^testing.T) {
	env, cache := fresh_cache("logs_alone_strict")
	build :: proc(t: ^testing.T, path, cache: string, env: []string) -> string {
		state, _, stderr, _ := exec_through_signals(os.Process_Desc{command = {"build/sloppy", "build", "-o", fmt.aprintf("%s/out", cache), path}, env = env})
		testing.expectf(t, state.exit_code == 0, "%s didn't build:\n%s", path, string(stderr))
		data, _ := os.read_entire_file(fmt.aprintf("%s/out", cache), context.allocator)
		testing.expectf(t, len(data) > 0, "%s built nothing", path)
		return string(data)
	}
	testing.expect(t, !strings.contains(build(t, TESTS_DIR + "/run/math.slop", cache, env), "sl_log_"), "a program that doesn't log shouldn't have `log` linked")
	dir := "build/logs_alone_strict"
	write_program(t, dir, {{"a.slop", "import std/log\nfn main() {\n  let l = log.Logger(\"a\")\n  log.context(\"rid\", 7, () => l.info(\"hi\"))\n}\n"}})
	linked := build(t, dir, cache, env)
	testing.expect(t, strings.contains(linked, "sl_log_") && !strings.contains(linked, "sl_scope_new") && !strings.contains(linked, "deadlock: every task is waiting"), "a program that logs shouldn't need the scheduler")
	_ = os.remove_all(dir)
	_ = os.remove_all(cache)
}

// A test program for `--bench` or `--counters` has no tasks unless what it measures needs them (measuring_tests_leave_tasks_out), and a test in it
// fails as any does: an `assert` or a `try` in its body says why and ends it, its defers run, and the next test runs; one in a
// function it calls ends the run, as a panic does.
@(test)
a_measured_test_fails_without_tasks :: proc(t: ^testing.T) {
	env, cache := fresh_cache("measured_fails_strict")
	cwd, _ := os.get_working_directory(context.allocator)
	dir := fmt.aprintf("%s/%s/program", cwd, cache)
	program :: `fn parse(s: string): Result<int, Error> {
  let n = s.toInt() else { return Err(Error("not a number: ${s}")) }
  return Ok(n)
}

fn over(n: int) { assert n > 10 }

test "in its body" {
  bench(label: "a") { let _ = 1 }
  defer print("its defer ran")
  let xs = [1, 2, 3]
  assert xs.length == 4
  print("not reached")
}

test "in a for" {
  bench(label: "b") { let _ = 1 }
  for i in 0..3 { assert i != 1 }
  print("the for went on")
}

test "with an error" {
  bench(label: "c") { let _ = 1 }
  let n = try parse("x")
  print("not reached ${n}")
}

test "passes" { bench(label: "d") { let _ = 1 } }

test "in a function" {
  bench(label: "e") { let _ = 1 }
  over(3)
}

test "after the end" { bench(label: "f") { let _ = 1 } }
`
	write_program(t, dir, {{"a.slop", program}})
	code, output := sloppy_in_env(dir, env, "test", "--bench", ".")
	// What's printed and what's said apart, as both are read whole.
	said := []string{"its defer ran\nFAILED  in its body\n", "the for went on\nFAILED  in a for\n", "FAILED  with an error\n", "ok      passes\n",
	                 "a.slop:12: assertion failed: xs.length == 4\n  left:  3\n  right: 4\n  xs = [1, 2, 3]\na.slop:18: assertion failed: i != 1\n  left:  1\n  right: 1\n  case:  i = 1\na.slop:24: test failed with an error: not a number: x\na.slop:6: assertion failed: n > 10\n"}
	for line in said do testing.expectf(t, strings.contains(output, line), "should say %q:\n%s", line, output)
	testing.expectf(t, code == 101 && !strings.contains(output, "not reached") && !strings.contains(output, "after the end") && !strings.contains(output, "FAILED  in a function"), "exit %d:\n%s", code, output)
	_ = os.remove_all(cache)
}

// A program with no `main` is the program's mistake, which a build says as that, debug and release, and not as something the compiler can't build yet.
@(test)
a_program_with_no_main_is_told_so :: proc(t: ^testing.T) {
	env, cache := fresh_cache("no_main_strict")
	cwd, _ := os.get_working_directory(context.allocator)
	dir := fmt.aprintf("%s/%s/program", cwd, cache)
	write_program(t, dir, {{"a.slop", "fn helper(): int {\n  return 1\n}\n\ntest \"helps\" {\n  assert helper() == 1\n}\n"}})
	said :: "a.slop:1:1: error: this program needs a `fn main()` to run\n"
	for flags in ([][]string{{}, {"--release"}}) {
		args := make([dynamic]string)
		append(&args, "build")
		append(&args, ..flags)
		append(&args, "-o", fmt.aprintf("%s/a", dir), ".")
		code, output := sloppy_in_env(dir, env, ..args[:])
		testing.expectf(t, code == 1 && strings.contains(output, said) && !strings.contains(output, "can't build this yet"), "%v: exit %d:\n%s", flags, code, output)
	}
	_ = os.remove_all(cache)
}

// As check_test.odin's: an unused cache, the only XDG_CACHE_HOME these get, and `sloppy_in` with exactly that environment.
@(private = "file")
fresh_cache :: proc(name: string) -> (env: []string, cache: string) {
	cache = fmt.aprintf("build/cache-%s", name)
	_ = os.remove_all(cache)
	_ = os.make_directory_all(cache)
	cwd, _ := os.get_working_directory(context.allocator)
	found := make([dynamic]string)
	environ, _ := os.environ(context.allocator)
	for entry in environ {
		if !strings.has_prefix(entry, "TZ=") && !strings.has_prefix(entry, "XDG_CACHE_HOME=") do append(&found, entry)
	}
	append(&found, fmt.aprintf("XDG_CACHE_HOME=%s/%s", cwd, cache))
	return found[:], cache
}

@(private = "file")
sloppy_in_env :: proc(dir: string, env: []string, args: ..string) -> (exit_code: int, output: string) {
	cwd, _ := os.get_working_directory(context.allocator)
	command := make([dynamic]string)
	append(&command, fmt.aprintf("%s/build/sloppy", cwd))
	append(&command, ..args)
	state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = command[:], working_dir = dir, env = env})
	return state.exit_code, strings.concatenate({string(stdout), string(stderr)})
}

// A `clang` first on the PATH that writes a line to a log each time it's started, does what `before` says, where `$real` is the machine's own, and is then that: a
// build prepares the C a program links with it. Gives the environment to build in, and the log.
watched_clang :: proc(t: ^testing.T, env: []string, dir: string, before := "") -> (with: []string, log: string) {
	cwd, _ := os.get_working_directory(context.allocator)
	bin := fmt.aprintf("%s/%s", cwd, dir)
	_ = os.make_directory_all(bin)
	log = fmt.aprintf("%s/started", bin)
	path := os.get_env("PATH", context.allocator)
	real := ""
	for each in strings.split(path, ":") do if real == "" && each != "" && os.exists(fmt.tprintf("%s/clang", each)) do real = fmt.aprintf("%s/clang", each)
	testing.expect(t, real != "", "there's no clang on the PATH")
	script := fmt.aprintf("%s/clang", bin)
	testing.expect(t, os.write_entire_file(script, fmt.tprintf("#!/bin/sh\nreal=%s\nprintf '%%s\\n' \"$*\" >>%s\n%s\nexec $real \"$@\"\n", real, log, before)) == nil, script)
	testing.expect(t, os.chmod(script, {.Read_User, .Write_User, .Execute_User}) == nil, script)
	return overriding(env, {fmt.aprintf("PATH=%s:%s", bin, path)}), log
}

// How many times it was started since this was last asked.
clang_starts :: proc(log: string) -> int {
	text, _ := os.read_entire_file(log, context.temp_allocator)
	_ = os.remove(log)
	return strings.count(string(text), "\n")
}

// The C a program links is prepared once and kept, so a build starts a C compiler again only when the file, or a header it reaches, has changed,
// however the header is found: beside the one that includes it, through the program's directory, by `#include <...>`, or by a name a macro
// gives. A header that appears where it's found first counts too. An edit to the program alone starts none.
@(test)
a_linked_c_file_is_prepared_again_only_when_it_changes :: proc(t: ^testing.T) {
	cached, cache := fresh_cache("linked_c_strict")
	env, log := watched_clang(t, cached, fmt.aprintf("%s/bin", cache))
	dir := fmt.aprintf("%s/program", cache)
	program :: proc(says: string) -> string {
		return strings.concatenate({"link \"impl.c\"\n\nextern \"impl.h\" {\n  fn level(): int\n}\n\nfn main() {\n  print(\"", says, ": ${level()}\")\n}\n"})
	}
	write_program(t, dir, {
		{"main.slop", program("level")},
		{"impl.h", "#include <stdint.h>\nint64_t level(void);\n"},
		{"impl.c", "#include \"impl.h\"\n#include \"inner/conf.h\"\n#include <angle.h>\n#define CONF \"conf/macro.h\"\n#include CONF\nint64_t level(void) { return LEVEL + ANGLE + MACRO; }\n"},
		{"inner/conf.h", "#include \"base.h\"\n#define LEVEL (BASE + 1)\n"},
		{"base.h", "#define BASE 10\n"}, // not beside conf.h, so it's found through the program's directory
		{"angle.h", "#define ANGLE 0\n"},
		{"conf/macro.h", "#define MACRO 0\n"},
	})
	Step :: struct {
		file, text, prints: string,
		compiles:           bool,
	}
	for step in ([]Step {
		{"", "", "level: 11", true},
		{"", "", "level: 11", false},
		{"main.slop", program("level then"), "level then: 11", false},
		{"base.h", "#define BASE 20\n", "level then: 21", true},
		{"", "", "level then: 21", false},
		{"inner/base.h", "#define BASE 30\n", "level then: 31", true}, // beside the header that includes it, which comes first
		{"angle.h", "#define ANGLE 100\n", "level then: 131", true},
		{"conf/macro.h", "#define MACRO 1000\n", "level then: 1131", true},
		{"", "", "level then: 1131", false},
		{"impl.c", "#include \"impl.h\"\n#include \"inner/conf.h\"\nint64_t level(void) { return LEVEL * 2; }\n", "level then: 62", true},
		{"", "", "level then: 62", false},
	}) {
		if step.file != "" do testing.expect(t, os.write_entire_file(fmt.tprintf("%s/%s", dir, step.file), step.text) == nil)
		code, output := sloppy_in_env(dir, env, "run", "main.slop")
		starts := clang_starts(log)
		testing.expectf(t, code == 0 && output == fmt.tprintf("%s\n", step.prints), "after %q: exit %d, wanted %q:\n%s", step.file, code, step.prints, output)
		testing.expectf(t, (starts > 0) == step.compiles, "after %q: a C compiler was started %d times", step.file, starts)
	}
	// However often it changed, one preparation of it is kept.
	kept, _ := os.read_all_directory_by_path(fmt.tprintf("%s/sloppy/prepared-c/plain", cache), context.allocator)
	preparations := 0
	for e in kept do if e.type == .Directory && !strings.has_prefix(e.name, ".") do preparations += 1
	testing.expectf(t, preparations == 1, "one file is linked, and %d preparations are kept: %v", preparations, kept)
	// Sanitized, it's prepared with the same checks as the program, and a release build is its own too: each once.
	for mode in ([]string{"--sanitize", "--release"}) {
		for time in ([]string{"first", "second"}) {
			code, output := sloppy_in_env(dir, env, "run", mode, "main.slop")
			starts := clang_starts(log)
			testing.expectf(t, code == 0 && output == "level then: 62\n", "%s: exit %d:\n%s", mode, code, output)
			if time == "second" do testing.expectf(t, starts == 0, "%s, again: a C compiler was started %d times", mode, starts)
		}
	}
	_ = os.remove_all(cache)
}

// The second build of a program in a fresh cache starts no C compiler: what the first wrote to the cache isn't a change to the program's C. That's
// so of a file it links, its header, a C macro it calls and a library's C.
@(test)
a_second_build_in_a_fresh_cache_starts_no_c_compiler :: proc(t: ^testing.T) {
	cached, cache := fresh_cache("second_build_strict")
	env, log := watched_clang(t, cached, fmt.aprintf("%s/bin", cache))
	dir := fmt.aprintf("%s/program", cache)
	write_program(t, dir, {
		{"main.slop", "link \"k.c\"\nimport std/crypto\n\nextern \"k.h\" {\n  fn k(): int\n  fn TWICE(n: cint): cint\n}\n\nfn main() {\n  scope s {\n    s.spawn(() => print(\"${k()} ${TWICE(4)} ${crypto.hashFile(crypto.Hash.Sha256, \"main.slop\").isOk()}\"))\n  }\n}\n"},
		{"k.h", "#include <stdint.h>\nint64_t k(void);\n#define TWICE(n) ((n) * 2)\n"},
		{"k.c", "#include \"k.h\"\nint64_t k(void) { return 3; }\n"},
	})
	for mode in ([]string{"", "--release"}) {
		for time in ([]string{"first", "second"}) {
			args := make([dynamic]string)
			append(&args, "run")
			if mode != "" do append(&args, mode)
			append(&args, "main.slop")
			code, output := sloppy_in_env(dir, env, ..args[:])
			starts := clang_starts(log)
			testing.expectf(t, code == 0 && output == "3 8 true\n", "%s, the %s: exit %d:\n%s", mode, time, code, output)
			if time == "second" do testing.expectf(t, starts == 0, "%s, the second starts a C compiler %d times", mode, starts)
			else if mode == "" do testing.expect(t, starts > 0, "the first has to start one, or this sees none")
		}
	}
	_ = os.remove_all(cache)
}

// A header saved while the C that includes it is prepared leaves nothing kept that isn't of what it holds then: here the C compiler is a script that
// saves it, before the compile that makes an object of it, or once that has read it. That build has what was saved, and so has the next, and the
// header set back as it was is prepared again. One that's saved each time it's read is said to be, and nothing is kept of it.
@(test)
a_header_saved_while_its_prepared_is_prepared_again :: proc(t: ^testing.T) {
	cached, cache := fresh_cache("saved_mid_prepare")
	cwd, _ := os.get_working_directory(context.allocator)
	one := "#include <stdint.h>\n#ifdef ONE_IMPL\nint64_t one_value(void) { return 1; }\n#endif\n"
	two := "#include <stdint.h>\n#ifdef ONE_IMPL\nint64_t one_value(void) { return 2; }\n#endif\n"
	for moment in ([]string{"before", "after", "always"}) {
		dir := fmt.aprintf("%s/%s/%s", cwd, cache, moment)
		write_program(t, dir, {
			{"main.slop", "link \"one.h\" defines [\"ONE_IMPL\"]\n\nextern \"decl.h\" {\n  fn one_value(): int\n}\n\nfn main() {\n  print(\"${one_value()}\")\n}\n"},
			{"decl.h", "#include <stdint.h>\nint64_t one_value(void);\n"},
			{"one.h", one},
			{"two.h", two},
			{"save", ""},
		})
		save: string
		switch moment {
		case "before": save = fmt.aprintf("if [ -f %s/save ]; then cp %s/two.h %s/one.h; rm %s/save; fi", dir, dir, dir, dir)
		case "after": save = fmt.aprintf("if [ -f %s/save ]; then rm %s/save; $real \"$@\"; code=$?; cp %s/two.h %s/one.h; exit $code; fi", dir, dir, dir, dir)
		case "always": save = fmt.aprintf("echo >>%s/one.h", dir)
		}
		env, _ := watched_clang(t, cached, fmt.aprintf("%s/bin-%s", cache, moment), fmt.aprintf("case \" $* \" in *\" -c \"*) %s ;; esac", save))
		code, output := sloppy_in_env(dir, env, "run", "main.slop")
		if moment == "always" {
			testing.expectf(t, code == 1 && strings.contains(output, "/one.h` was saved each time it was prepared, 5 times"), "saved each time: exit %d:\n%s", code, output)
			continue
		}
		testing.expectf(t, !os.exists(fmt.tprintf("%s/save", dir)), "%s: the script should have saved the header: exit %d:\n%s", moment, code, output)
		testing.expectf(t, code == 0 && output == "2\n", "saved %s it's read: exit %d:\n%s", moment, code, output)
		code, output = sloppy_in_env(dir, env, "run", "main.slop")
		testing.expectf(t, code == 0 && output == "2\n", "saved %s it's read, built again: exit %d:\n%s", moment, code, output)
		testing.expect(t, os.write_entire_file(fmt.tprintf("%s/one.h", dir), one) == nil)
		code, output = sloppy_in_env(dir, env, "run", "main.slop")
		testing.expectf(t, code == 0 && output == "1\n", "saved %s it's read, and set back: exit %d:\n%s", moment, code, output)
	}
	_ = os.remove_all(cache)
}

// Compilers that all find a program's C unprepared, under a C compiler slow enough that some look while another is mid-write: each has to see only
// what's finished, make a program that runs, and leave nothing half-made.
@(test)
compilers_can_share_what_they_prepare :: proc(t: ^testing.T) {
	COUNT :: 8
	cached, cache := fresh_cache("race_strict")
	env, log := watched_clang(t, cached, fmt.aprintf("%s/bin", cache), "out=; previous=\nfor arg in \"$@\"; do [ \"$previous\" = -o ] && out=$arg; previous=$arg; done\ncase \" $* \" in *\" -c \"*) printf 'not an object yet' >\"$out\"; sleep 0.3 ;; esac")
	dir := fmt.aprintf("%s/program", cache)
	write_program(t, dir, {
		{"main.slop", "link \"k.c\"\n\nextern \"k.h\" {\n  fn k(): int\n  fn TWICE(n: cint): cint\n}\n\nfn main() {\n  print(\"${k()} ${TWICE(4)}\")\n}\n"},
		{"k.h", "#include <stdint.h>\nint64_t k(void);\n#define TWICE(n) ((n) * 2)\n"},
		{"k.c", "#include \"k.h\"\nint64_t k(void) { return 3; }\n"},
	})
	running: [COUNT]os.Process
	for i in 0 ..< COUNT {
		process, err := os.process_start(os.Process_Desc{command = {"build/sloppy", "build", "-o", fmt.aprintf("%s/out%d", cache, i), fmt.aprintf("%s/main.slop", dir)}, env = env})
		testing.expectf(t, err == nil, "couldn't start a compiler: %v", err)
		running[i] = process
		time.sleep(50 * time.Millisecond)
	}
	for i in 0 ..< COUNT {
		state, _ := os.process_wait(running[i])
		testing.expectf(t, state.exit_code == 0, "compiler %d failed", i)
		ran, stdout, _, _ := exec_through_signals(os.Process_Desc{command = {fmt.aprintf("%s/out%d", cache, i)}, env = env})
		testing.expectf(t, ran.exit_code == 0 && string(stdout) == "3 8\n", "what compiler %d built: exit %d: %q", i, ran.exit_code, string(stdout))
	}
	objects := 0
	started, _ := os.read_entire_file(log, context.allocator)
	for line in strings.split_lines(string(started)) do if strings.contains(line, "k.c") && strings.contains(line, " -c ") do objects += 1
	testing.expectf(t, objects == 1, "one of them compiles the linked file, and %d did:\n%s", objects, string(started))
	left_behind :: proc(t: ^testing.T, dir: string) {
		entries, _ := os.read_all_directory_by_path(dir, context.allocator)
		for e in entries {
			testing.expectf(t, !is_private_name(e.name) && !strings.has_prefix(e.name, ".work"), "left behind: %s", e.fullpath)
			if e.type == .Directory do left_behind(t, e.fullpath)
		}
	}
	left_behind(t, fmt.aprintf("%s/sloppy", cache))
	_ = os.remove_all(cache)
}

// A kit like build/kit whose linker is a script that does what `before` says and is then the real one, for SLOPPY_KIT: a build runs the linker that
// link.txt names first.
@(private = "file")
watched_linker :: proc(t: ^testing.T, dir, before: string) -> (kit: string) {
	kit = kit_without(t, dir, "linker", {"link.txt", "artifacts.sha256"})
	cwd, _ := os.get_working_directory(context.allocator)
	recipe, _ := os.read_entire_file("build/kit/runtime/link.txt", context.allocator)
	real, _, rest := strings.partition(string(recipe), "\n")
	switch real { // as kit_link_lines finds a carried kit's
	case "@LLD@": real = fmt.aprintf("%s/build/kit/ld.lld", cwd)
	case "@LD@": real = path_exists(KIT_LINKERS[0]) ? KIT_LINKERS[0] : KIT_LINKERS[1]
	}
	script := fmt.aprintf("%s/watched/ld.lld", kit)
	_ = os.make_directory_all(filepath.dir(script))
	testing.expect(t, os.write_entire_file(script, fmt.tprintf("#!/bin/sh\n%s\nexec %s \"$@\"\n", before, real)) == nil, script)
	testing.expect(t, os.chmod(script, {.Read_User, .Write_User, .Execute_User}) == nil, script)
	watched := fmt.aprintf("%s\n%s", script, rest)
	artifacts, _ := os.read_entire_file("build/kit/runtime/artifacts.sha256", context.allocator)
	named, renamed := strings.replace_all(string(artifacts), fmt.tprintf("link.txt %s\n", sha256_hex(recipe)), fmt.tprintf("link.txt %s\n", sha256_hex(transmute([]u8)watched)))
	testing.expect(t, renamed, "the kit doesn't say what's in its link.txt")
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/runtime/link.txt", kit), watched) == nil)
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/runtime/artifacts.sha256", kit), named) == nil)
	return kit
}

// The files in a cache, or in one of its folders, by where they are in it, but for those whose name or directory's starts with a dot, as a lock's does.
@(private = "file")
files_kept :: proc(cache: string) -> []string {
	found := make([dynamic]string)
	walk :: proc(dir, inside: string, found: ^[dynamic]string) {
		entries, _ := os.read_all_directory_by_path(dir, context.allocator)
		for e in entries {
			if strings.has_prefix(e.name, ".") do continue
			at := inside == "" ? e.name : fmt.aprintf("%s/%s", inside, e.name)
			if e.type == .Directory do walk(e.fullpath, at, found)
			else do append(found, at)
		}
	}
	walk(cache, "", &found)
	slice.sort(found[:])
	return found[:]
}

@(private = "file")
C_AND_A_MADE_PACKAGE := [][2]string {
	{"sloppy.scoop", "source: \".\"\n"},
	{"main.slop", `import maker

link "k.c"

extern "k.h" {
  fn k(): int
  fn TWICE(n: cint): cint
}

let made = maker.make()

fn main() {
  print("${k()} ${TWICE(4)} ${made.said()}")
}

test "all of it" {
  assert k() == 3 && TWICE(4) == 8 && made.said() == "made"
}
`},
	{"k.h", "#include <stdint.h>\nint64_t k(void);\n#define TWICE(n) ((n) * 2)\n"},
	{"k.c", "#include \"sloppy.h\"\n#include \"k.h\"\nint64_t k(void) { return 3; }\n"},
	{"maker/maker.slop", `import std/build

pub fn make(): Result<build.PackageSource, Error> {
  return Ok(build.PackageSource.of("pub fn said(): string { return \"made\" }\n"))
}
`},
}

// `sloppy clean` takes nothing from a build that's running, whatever that's doing. Here the C compiler and the linker clean the cache before they start, so
// it's cleaned at each step of preparing the C a program links and the entry for its macro, as what makes a package is linked, and as the program is.
// What the build used is still there once it's done, so the next prepares nothing, though the cache is cleaned as that one links too. With no build
// running, everything goes: what several used, what a single one made, and what one that was killed was making.
@(test)
a_build_goes_on_while_its_cache_is_cleaned :: proc(t: ^testing.T) {
	ROOT :: "build/cleaned_meanwhile"
	cwd, _ := os.get_working_directory(context.allocator)
	dir := fmt.aprintf("%s/program", ROOT)
	write_program(t, dir, C_AND_A_MADE_PACKAGE)
	cleaned := fmt.aprintf("%s/%s/cleaned", cwd, ROOT)
	clean := fmt.aprintf("%s/build/sloppy clean >>%s 2>&1", cwd, cleaned)
	kit := watched_linker(t, ROOT, clean)
	Case :: struct {
		args: []string,
		says: string,
	}
	for c in ([]Case {
		{{"run", "."}, "3 8 made\n"},
		{{"run", "--release", "."}, "3 8 made\n"},
		{{"test", "."}, "ok      all of it\n1 passed, 0 failed\n"},
		{{"loops", "."}, "no loops in this program's own code that LLVM compiled\n"},
	}) {
		cached, cache := fresh_cache("cleaned_meanwhile")
		env, log := watched_clang(t, cached, fmt.aprintf("%s/bin", ROOT), clean)
		env = overriding(env, {fmt.aprintf("SLOPPY_KIT=%s", kit)})
		for time in ([]string{"first", "second"}) {
			_ = os.remove(cleaned)
			code, output := sloppy_in_env(dir, env, ..c.args)
			testing.expectf(t, code == 0 && output == c.says, "%v, the %s time: exit %d:\n%s", c.args, time, code, output)
			said, _ := os.read_entire_file(cleaned, context.allocator)
			testing.expectf(t, strings.contains(string(said), " that builds running now are using\n"), "%v, the %s time: the cache should have been cleaned meanwhile:\n%s", c.args, time, string(said))
			starts := clang_starts(log)
			testing.expectf(t, (starts > 0) == (time == "first"), "%v, the %s time: a C compiler was started %d times", c.args, time, starts)
		}
		everything_goes(t, dir, cache, env, c.args)
		_ = os.remove_all(cache)
	}
	everything_goes :: proc(t: ^testing.T, dir, cache: string, env, after: []string) {
		code, output := sloppy_in_env(dir, env, "clean")
		testing.expectf(t, code == 0 && !strings.contains(output, "running now"), "clean after %v: exit %d:\n%s", after, code, output)
		left := files_kept(fmt.tprintf("%s/sloppy", cache))
		testing.expectf(t, len(left) == 0 || len(left) == 1 && left[0] == "pruned", "%v: cleaning with nothing running left %v", after, left)
	}
	cached, cache := fresh_cache("cleaned_meanwhile")
	env, _ := watched_clang(t, cached, fmt.aprintf("%s/bin", ROOT), "case \" $* \" in *\" -c \"*) kill -9 $PPID ;; esac")
	unfinished :: proc(cache: string) -> []string {
		found := make([dynamic]string)
		for folder in ([]string{"prepared-c/plain", "."}) {
			entries, _ := os.read_all_directory_by_path(fmt.tprintf("%s/sloppy/%s", cache, folder), context.allocator)
			for e in entries do if strings.has_prefix(e.name, ".") || strings.has_prefix(e.name, "loops-") do append(&found, e.name)
		}
		return found[:]
	}
	sloppy_in_env(dir, env, "loops", ".")
	left := unfinished(cache)
	testing.expectf(t, len(left) == 3, "the build should have been killed with a lock and two directories there: %v", left)
	code, output := sloppy_in_env(dir, env, "clean")
	left = unfinished(cache)
	testing.expectf(t, code == 0 && len(left) == 0, "clean: exit %d, and it left what a killed build was making: %v\n%s", code, left, output)
	env, _ = watched_clang(t, cached, fmt.aprintf("%s/bin", ROOT))
	code, output = sloppy_in_env(dir, env, "run", ".")
	testing.expectf(t, code == 0 && output == "3 8 made\n", "after one that was killed: exit %d:\n%s", code, output)
	everything_goes(t, dir, cache, env, {"a single build"})
	_ = os.remove_all(cache)
	_ = os.remove_all(ROOT)
}

// Holding what it uses of the cache takes a build an open file for each C file it links, and a program can link more of those than a process may have open.
// With most of its files open from the start, as if it had linked many already, a build still prepares twelve, and then finds them prepared. With 64 to
// itself it holds all twelve, so they're still there once the cache is cleaned as it links.
@(test)
a_build_can_link_more_c_than_it_may_have_open :: proc(t: ^testing.T) {
	ROOT :: "build/many_links"
	cwd, _ := os.get_working_directory(context.allocator)
	dir := fmt.aprintf("%s/program", ROOT)
	links, externs, sum: strings.Builder
	files := make([dynamic][2]string)
	for i in 0 ..< 12 {
		fmt.sbprintf(&links, "link \"c%d.c\"\n", i)
		fmt.sbprintf(&externs, "extern \"c%d.h\" {{\n  fn given%d(): int\n}}\n\n", i, i)
		fmt.sbprintf(&sum, "%sgiven%d()", i == 0 ? "" : " + ", i)
		append(&files, [2]string{fmt.aprintf("c%d.h", i), fmt.aprintf("#include <stdint.h>\nint64_t given%d(void);\n", i)})
		append(&files, [2]string{fmt.aprintf("c%d.c", i), fmt.aprintf("#include \"c%d.h\"\nint64_t given%d(void) {{ return %d; }}\n", i, i, i)})
	}
	append(&files, [2]string{"main.slop", fmt.aprintf("%s\n%sfn main() {{\n  print(\"${{%s}}\")\n}}\n", strings.to_string(links), strings.to_string(externs), strings.to_string(sum))})
	write_program(t, dir, files[:])
	runs_with :: proc(t: ^testing.T, dir: string, env: []string, limited, what: string) {
		cwd, _ := os.get_working_directory(context.allocator)
		command := fmt.aprintf("%s; exec %s/build/sloppy run .", limited, cwd)
		state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {"bash", "-c", command}, working_dir = dir, env = env})
		testing.expectf(t, state.exit_code == 0 && string(stdout) == "66\n", "%s: exit %d:\n%s%s", what, state.exit_code, string(stdout), string(stderr))
	}
	env, cache := fresh_cache("many_links")
	for time in ([]string{"first", "second"}) {
		runs_with(t, dir, env, "ulimit -n 64; for n in {3..42}; do eval \"exec $n</dev/null\"; done", fmt.tprintf("with few files left, the %s time", time))
	}
	env, cache = fresh_cache("many_links")
	cleaned := fmt.aprintf("%s/%s/cleaned", cwd, ROOT)
	kit := watched_linker(t, ROOT, fmt.aprintf("%s/build/sloppy clean >%s 2>&1", cwd, cleaned))
	runs_with(t, dir, overriding(env, {fmt.aprintf("SLOPPY_KIT=%s", kit)}), "ulimit -n 64", "cleaned as it links")
	said, _ := os.read_entire_file(cleaned, context.allocator)
	testing.expectf(t, strings.contains(string(said), " that builds running now are using\n"), "the cache should have been cleaned as it was linked:\n%s", string(said))
	_ = os.remove_all(cache)
	_ = os.remove_all(ROOT)
}

// What a build uses again is as good as new to pruning, however long ago it was made: a package's prepared C and a macro's entry, which take a C compiler
// to make, what LLVM wrote, and what of the kit was checked. What none has used goes.
@(test)
what_a_build_uses_again_isnt_pruned :: proc(t: ^testing.T) {
	cached, cache := fresh_cache("used_again")
	env, log := watched_clang(t, cached, fmt.aprintf("%s/bin", cache))
	dir := fmt.aprintf("%s/program", cache)
	write_program(t, dir, {
		{"main.slop", "link \"k.c\"\n\nextern \"k.h\" {\n  fn k(): int\n  fn TWICE(n: cint): cint\n}\n\nfn main() {\n  print(\"${k()} ${TWICE(4)}\")\n}\n"},
		{"k.h", "#include <stdint.h>\nint64_t k(void);\n#define TWICE(n) ((n) * 2)\n"},
		{"k.c", "#include \"k.h\"\nint64_t k(void) { return 3; }\n"},
	})
	base := fmt.aprintf("%s/sloppy", cache)
	run_both :: proc(t: ^testing.T, dir: string, env: []string) {
		for flags in ([][]string{{"run", "main.slop"}, {"run", "--release", "main.slop"}}) {
			code, output := sloppy_in_env(dir, env, ..flags)
			testing.expectf(t, code == 0 && output == "3 8\n", "%v: exit %d:\n%s", flags, code, output)
		}
	}
	// As if everything was made and last used a month ago.
	made_a_month_ago :: proc(dir: string) {
		entries, _ := os.read_all_directory_by_path(dir, context.allocator)
		for e in entries do if e.type == .Directory do made_a_month_ago(e.fullpath)
		at := time.time_add(time.now(), -30 * 24 * time.Hour)
		for e in entries do _ = os.change_times(e.fullpath, at, at)
	}
	run_both(t, dir, env)
	testing.expect(t, clang_starts(log) > 0, "nothing was prepared")
	made_a_month_ago(base)
	run_both(t, dir, env)
	before := files_kept(base)
	for folder in ([]string{"prepared-c/", "macros/", "strict-objects/", "kit/"}) {
		there := false
		for f in before do there ||= strings.has_prefix(f, folder)
		testing.expectf(t, there, "nothing in %s: %v", folder, before)
	}
	code, output := sloppy_in_env(".", env, "__prune", base, "14")
	testing.expectf(t, code == 0 && output == "", "exit %d:\n%s", code, output)
	after := files_kept(base)
	testing.expectf(t, slice.equal(before, after), "a build used all of\n%v\nand pruning left\n%v", before, after)
	run_both(t, dir, env)
	testing.expectf(t, clang_starts(log) == 0, "the C was prepared again")
	made_a_month_ago(base)
	code, output = sloppy_in_env(".", env, "__prune", base, "14")
	after = files_kept(base)
	testing.expectf(t, code == 0 && len(after) == 0, "exit %d, and pruning left what nothing had used for a month: %v\n%s", code, after, output)
	_ = os.remove_all(cache)
}

// Looking through all that LLVM wrote takes as long as there's much of it, so a build does that only when it has added to it. What a writer that was stopped
// left there, an hour ago or more, shows when it does.
@(test)
a_release_build_looks_through_whats_kept_only_after_adding_to_it :: proc(t: ^testing.T) {
	env, cache := fresh_cache("kept_objects")
	env = overriding(env, {"LAB_LLVM_PRUNE=1"}) // which `test.sh` turns off
	dir := fmt.aprintf("%s/program", cache)
	write_program(t, dir, {{"a.slop", "fn main() {\n  print(\"one\")\n}\n"}})
	left := fmt.aprintf("%s/sloppy/strict-objects/0123.o.tmp.1.0", cache)
	build :: proc(t: ^testing.T, dir, left: string, env: []string) -> bool {
		_ = os.make_directory_all(filepath.dir(left))
		testing.expect(t, os.write_entire_file(left, "x") == nil)
		ago := time.time_add(time.now(), -2 * time.Hour)
		_ = os.change_times(left, ago, ago)
		code, output := sloppy_in_env(dir, env, "build", "--release", "-o", "out", "a.slop")
		testing.expectf(t, code == 0, "exit %d:\n%s", code, output)
		return path_exists(left)
	}
	testing.expect(t, !build(t, dir, left, env), "a build that wrote every part looks")
	testing.expect(t, build(t, dir, left, env), "one that wrote none has no need to")
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/a.slop", dir), "fn main() {\n  print(\"two\")\n}\n") == nil)
	testing.expect(t, !build(t, dir, left, env), "one that wrote a part again looks")
	_ = os.remove_all(cache)
}

// A build checks the kit's files against its manifest, and remembers which it found right. Once that's cleaned they're all checked again, and not taken as
// right: a kit whose runtime was changed meanwhile is refused.
@(test)
a_cleaned_kit_record_is_checked_again :: proc(t: ^testing.T) {
	env, cache := fresh_cache("kit_record")
	kit := kit_without(t, cache, "changed", {"runtime.o"})
	runtime := fmt.aprintf("%s/runtime/runtime.o", kit)
	object, _ := os.read_entire_file("build/kit/runtime/runtime.o", context.allocator)
	testing.expect(t, os.write_entire_file(runtime, object) == nil)
	env = overriding(env, {fmt.aprintf("SLOPPY_KIT=%s", kit)})
	dir := fmt.aprintf("%s/program", cache)
	write_program(t, dir, {{"a.slop", "fn main() {\n  print(\"hello\")\n}\n"}})
	build :: proc(dir: string, env: []string) -> (code: int, output: string) {return sloppy_in_env(dir, env, "build", "-o", "out", "a.slop")}
	records := fmt.aprintf("%s/sloppy/kit", cache)
	code, output := build(dir, env)
	testing.expectf(t, code == 0 && len(files_kept(records)) == 1, "exit %d, and what was checked is in %v:\n%s", code, files_kept(records), output)
	code, output = sloppy_in_env(".", env, "clean")
	testing.expectf(t, code == 0 && len(files_kept(records)) == 0, "exit %d, and cleaning left %v:\n%s", code, files_kept(records), output)
	object[len(object) / 2] ~= 1
	testing.expect(t, os.write_entire_file(runtime, object) == nil)
	code, output = build(dir, env)
	testing.expectf(t, code == 1 && strings.contains(output, "missing or stale runtime.o"), "a changed runtime: exit %d:\n%s", code, output)
	object[len(object) / 2] ~= 1
	testing.expect(t, os.write_entire_file(runtime, object) == nil)
	code, output = build(dir, env)
	testing.expectf(t, code == 0 && len(files_kept(records)) == 1, "the runtime set back: exit %d, %v:\n%s", code, files_kept(records), output)
	_ = os.remove_all(cache)
}

// A header that defines something, which an `extern` block names, is compiled beside what a program links, so a linked file that includes it too
// defines it again. That's an error, as what two linked files both define is, and each is said for what it is before anything's linked. Alone, such a
// header works, as it's defined once.
@(test)
a_header_that_defines_is_explained_in_a_strict_build :: proc(t: ^testing.T) {
	dir := "build/header_defines_strict"
	lib := "#include <stdint.h>\nint64_t lib_twice(int64_t x);\n#ifdef LIB_IMPLEMENTATION\nconst char lib_error_bad[] = \"#bad\";\nint64_t lib_twice(int64_t x) { return 2 * x; }\n#endif\n"
	impl := "#define LIB_IMPLEMENTATION\n#include \"lib.h\"\n"
	body := "  fn lib_twice(x: int): int\n}\n\nfn main() {\n  print(\"twice: ${lib_twice(21)}\")\n}\n"
	for mode in ([]string{"debug", "--release"}) {
		build :: proc(dir, mode: string, command := "build") -> (int, string) {
			if mode == "debug" do return sloppy_in(dir, command, "main.slop")
			return sloppy_in(dir, command, mode, "main.slop")
		}
		write_program(t, dir, {{"main.slop", strings.concatenate({"extern \"api.h\" {\n", body})}, {"api.h", impl}, {"lib.h", lib}})
		code, output := build(dir, mode, "run")
		testing.expectf(t, code == 0 && output == "twice: 42\n", "%s, a header that defines, alone: exit %d:\n%s", mode, code, output)

		write_program(t, dir, {{"main.slop", strings.concatenate({"link \"impl.c\"\nextern \"api.h\" {\n", body})}, {"api.h", impl}, {"lib.h", lib}, {"impl.c", impl}})
		code, output = build(dir, mode)
		explained := strings.has_prefix(output, "main.slop:3:6: error: `lib_error_bad` and `lib_twice` are defined in lib.h, which api.h includes, and `extern \"api.h\"` compiles that beside the C that's linked.\n")
		testing.expectf(t, code == 1 && explained && len(duplicate_symbols(output)) == 0, "%s, and a linked file that defines the same: exit %d:\n%s", mode, code, output)
		testing.expectf(t, strings.count(output, "A header should only declare. Define it in a `.c` file that `link` names.") == 1, "%s: what to do, once:\n%s", mode, output)

		right := strings.concatenate({"link \"impl.c\"\nextern \"lib.h\" {\n", body})
		write_program(t, dir, {{"main.slop", right}, {"lib.h", lib}, {"impl.c", impl}})
		code, output = build(dir, mode, "run")
		testing.expectf(t, code == 0 && output == "twice: 42\n", "%s, a header that declares and a linked file that defines: exit %d:\n%s", mode, code, output)

		write_program(t, dir, {{"main.slop", strings.concatenate({"link \"again.c\"\n", right})}, {"lib.h", lib}, {"impl.c", impl}, {"again.c", impl}})
		code, output = build(dir, mode)
		explained = strings.has_prefix(output, "main.slop:2:6: error: `impl.c` and `again.c` both define `lib_error_bad` and `lib_twice`\n")
		testing.expectf(t, code == 1 && explained && !strings.contains(output, "defined in lib.h"), "%s, two linked files: exit %d:\n%s", mode, code, output)
	}
	_ = os.remove_all(dir)
}

// A linked file is held to the header that the block names, whether it includes it or not.
@(test)
a_linked_definition_is_held_to_the_header :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux do return
	dir := "build/held_to_header"
	declared :: "and lib.h:2 declares it as `int64_t (int64_t)`"
	for one in ([][3]string {
		{"#include <stdint.h>\nint64_t lib_twice(int64_t n) { return 2 * n; }\n", "42\n", ""},
		{"#include <stdint.h>\nint64_t lib_twice(int n) { return 2 * n; }\n", "main.slop:1:6: error: impl.c:2 defines `lib_twice` as `int64_t (int)`, ", declared},
		{"#include <stdint.h>\nint32_t lib_twice(int64_t n) { return 2 * (int32_t)n; }\n", "main.slop:1:6: error: impl.c:2 defines `lib_twice` as `int32_t (int64_t)`, ", declared},
		{"static int real(int n) { return 2 * n; }\nint lib_twice(int n);\nint lib_twice(int n) { return real(n); }\n", "main.slop:1:6: error: impl.c:3 defines `lib_twice` as `int (int)`, ", declared},
		{"#include \"lib.h\"\nint64_t lib_twice(int n) { return 2 * n; }\n", "impl.c:2:9: error: conflicting types for 'lib_twice'", ""},
	}) {
		write_program(t, dir, {
			{"main.slop", "link \"impl.c\"\n\nextern \"lib.h\" checked {\n  fn lib_twice(n: int): int\n}\n\nfn main() { print(\"${lib_twice(21)}\") }\n"},
			{"lib.h", "#include <stdint.h>\nint64_t lib_twice(int64_t n);\n"},
			{"impl.c", one[0]},
		})
		code, output := sloppy_in(dir, "run", "main.slop")
		testing.expectf(t, (code == 0) == (one[1] == "42\n") && strings.contains(output, one[1]) && strings.contains(output, one[2]), "exit %d:\n%s\n%s", code, output, one[0])
	}
	_ = os.remove_all(dir)
}

// What a header declares can be in any of the files that its package links, whether or not one of them includes it.
@(test)
a_header_goes_with_all_of_its_packages_c :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux do return
	dir := "build/header_of_all"
	make :: "#include <stdlib.h>\nstruct Jar { int n; };\nstruct Jar *jar_new(int n) { struct Jar *j = malloc(sizeof *j); j->n = n; return j; }\nint jar_has(const struct Jar *j) { return j->n; }\n"
	free :: "#include <stdio.h>\n#include <stdlib.h>\nstruct Jar;\nvoid jar_free(struct Jar *j) { puts(\"freed\"); free(j); }\n"
	for one in ([][3]string {
		// Neither names it.
		{make, free, "7\nfreed\n"},
		// Both have it by another header.
		{"#include \"in.h\"\nJar *jar_new(int n) { Jar *j = malloc(sizeof *j); j->n = n; return j; }\nint jar_has(const Jar *j) { return j->n; }\n", "#include \"in.h\"\nvoid jar_free(Jar *j) { puts(\"freed\"); free(j); }\n", "7\nfreed\n"},
		// One does, and the other doesn't.
		{"#include \"jar.h\"\n" + make, free, "7\nfreed\n"},
		// What a parameter says of itself is no part of the function's type. What it says of what it points to is.
		{"#include <stdlib.h>\nstruct Jar { int n; };\nstruct Jar *jar_new(const int n) { struct Jar *j = malloc(sizeof *j); j->n = n; return j; }\nint jar_has(const struct Jar *restrict j) { return j->n; }\n",
		 "#include <stdio.h>\n#include <stdlib.h>\nstruct Jar;\nvoid jar_free(struct Jar *const j) { puts(\"freed\"); free(j); }\n", "7\nfreed\n"},
		{"#include <stdlib.h>\nstruct Jar { int n; };\nstruct Jar *jar_new(int n) { struct Jar *j = malloc(sizeof *j); j->n = n; return j; }\nint jar_has(struct Jar *j) { return j->n; }\n", free,
		 "main.slop:1:6: error: make.c:4 defines `jar_has` as `int (struct Jar *)`, and jar.h:3 declares it as `int (const Jar *)`"},
		// Something it declares isn't in either, or isn't what it says.
		{make, "static void jar_free(void) {}\nvoid (*jar_used)(void) = jar_free;\n", "main.slop:5:28: error: `Jar` drops with `jar_free`, which jar.h:4 declares and nothing that's linked defines"},
		{"#include \"jar.h\"\nstruct Jar { int n; };\nint jar_has(const Jar *j) { return j->n; }\n", free, "main.slop:6:6: error: `jar_new` is declared in jar.h:2, and nothing that's linked defines it"},
		{make, "struct Jar;\nint jar_free(struct Jar *j) { return j != 0; }\n", "main.slop:2:6: error: free.c:2 defines `jar_free` as `int (struct Jar *)`, and jar.h:4 declares it as `void (Jar *)`"},
	}) {
		write_program(t, dir, {
			{"main.slop", "link \"make.c\"\nlink \"free.c\"\n\nextern \"jar.h\" checked {\n  type Jar = \"Jar *\" drops jar_free\n  fn jar_new(n: cint): Jar\n  fn jar_has(jar: Jar): cint\n}\n\nfn main() { print(\"${jar_has(jar_new(7))}\") }\n"},
			{"jar.h", "typedef struct Jar Jar;\nJar *jar_new(int n);\nint jar_has(const Jar *jar);\nvoid jar_free(Jar *jar);\n"},
			{"in.h", "#include <stdio.h>\n#include <stdlib.h>\n#include \"jar.h\"\nstruct Jar { int n; };\n"},
			{"make.c", one[0]},
			{"free.c", one[1]},
		})
		code, output := sloppy_in(dir, "run", "main.slop")
		testing.expectf(t, (code == 0) == (one[2] == "7\nfreed\n") && strings.contains(output, one[2]), "exit %d:\n%s\n%s\n%s", code, output, one[0], one[1])
	}
	_ = os.remove_all(dir)
}

// A package can keep what needs a library in a file of its own. A program that calls nothing there is built and runs where the library isn't to be found,
// and one that does needs it for both. Such a program has the C that takes the place of a function in the library too, though nothing else names it.
@(test)
a_library_is_needed_only_for_the_c_that_calls_it :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux do return
	env, cache := fresh_cache("optional_library")
	dir := "build/optional_library"
	write_program(t, dir, {
		{"sloppy.scoop", "source: \".\"\n"},
		{"near.slop", "import shelf\n\nfn main() { print(\"${shelf.near(20)}\") }\n"},
		{"far.slop", "import shelf\n\nfn main() { print(\"${shelf.far(20)}\") }\n"},
		{"shelf/shelf.slop", "link \"near.c\"\nlink \"far.c\"\nlink \"times.c\"\nlink \"far\"\n\nextern \"shelf.h\" checked {\n  fn shelf_near(n: int): int\n  fn shelf_far(n: int): int\n}\n\npub fn near(n: int): int { return shelf_near(n) }\npub fn far(n: int): int { return shelf_far(n) }\n"},
		{"shelf/shelf.h", "#include <stdint.h>\nint64_t shelf_near(int64_t n);\nint64_t shelf_far(int64_t n);\n"},
		{"shelf/near.c", "#include \"shelf.h\"\nint64_t shelf_near(int64_t n) { return n + 1; }\n"},
		{"shelf/far.c", "#include \"shelf.h\"\nint far_real(int n);\nint64_t shelf_far(int64_t n) { return far_real((int)n); }\n"},
		{"shelf/times.c", "int far_times(void) { return 3; }\n"},
		{"lib/far.c", "int far_times(void) { return 2; }\nint far_real(int n) { return far_times() * n; }\n"},
	})
	cwd, _ := os.get_working_directory(context.allocator)
	program, lib := fmt.aprintf("%s/%s/out", cwd, dir), fmt.aprintf("%s/%s/lib", cwd, dir)
	made := run_child({"clang", "-shared", "-fPIC", fmt.aprintf("%s/far.c", lib), "-o", fmt.aprintf("%s/libfar.so", lib)}, capture = true)
	if !testing.expectf(t, made.code == 0, "clang: %s", string(made.stderr)) do return
	there := overriding(env, {fmt.aprintf("LIBRARY_PATH=%s", lib)})
	run :: proc(program: string, env: []string) -> string {
		state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {program}, env = env})
		return fmt.aprintf("%s%s(%d)", string(stdout), string(stderr), state.exit_code)
	}
	for mode in ([]string{"--debug", "--release", "--sanitize"}) {
		build :: proc(dir, mode, program: string, env: []string) -> (int, string) {
			if mode == "--debug" do return sloppy_in_env(dir, env, "build", "-o", "out", program)
			return sloppy_in_env(dir, env, "build", mode, "-o", "out", program)
		}
		for with, i in ([][]string{env, there}) {
			code, output := build(dir, mode, "near.slop", with)
			said := code == 0 ? run(program, env) : ""
			testing.expectf(t, said == "21\n(0)", "%s, without what calls the library, which is %s: exit %d:\n%s%s", mode, i == 0 ? "gone" : "there", code, output, said)
		}
		code, output := build(dir, mode, "far.slop", env)
		testing.expectf(t, code == 1 && strings.contains(output, "-lfar"), "%s, with it, and no library: exit %d:\n%s", mode, code, output)
		code, output = build(dir, mode, "far.slop", there)
		said := code == 0 ? run(program, overriding(env, {fmt.aprintf("LD_LIBRARY_PATH=%s", lib)})) : ""
		testing.expectf(t, said == "60\n(0)" && !strings.contains(run(program, env), "60"), "%s, with it: exit %d:\n%s%s", mode, code, output, said)
	}
	_ = os.remove_all(dir)
	_ = os.remove_all(cache)
}

// C that needs a library's header that isn't there, or whose own `#error` says it can't be compiled here, is an error only in a program that needs something from
// it. So a package can be used where a library that only a part of it needs isn't there. What's likely a mistake in the package is an error in every program that
// imports it, and so is C that would do something unasked.
@(test)
c_that_cant_be_compiled_here_is_needed_only_where_its_called :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux do return
	env, cache := fresh_cache("uncompiled")
	defer os.remove_all(cache)
	cwd, _ := os.get_working_directory(context.allocator)
	dir := fmt.aprintf("%s/%s/program", cwd, cache)
	far :: "#include \"shelf.h\"\nint64_t shelf_far(int64_t n) { return 3 * n; }\n"
	missing :: "#include <far/real.h>\n"
	needs :: "shelf/shelf.slop:2:6: error: `shelf/far.c` "
	Case :: struct {
		name:      string,
		far:       string, // shelf/far.c
		near_says: string, // what a program says or prints that calls nothing in it
		far_says:  string, // and one that does
	}
	write_program(t, dir, {
		{"sloppy.scoop", "source: \".\"\n"},
		{"near.slop", "import shelf\n\nfn main() { print(\"${shelf.near(20)}\") }\n"},
		{"far.slop", "import shelf\n\nfn main() { print(\"${shelf.far(20)}\") }\n"},
		{"shelf/shelf.slop", "link \"near.c\"\nlink \"far.c\"\n\nextern \"shelf.h\" checked {\n  fn shelf_near(n: int): int\n  fn shelf_far(n: int): int\n}\n\npub fn near(n: int): int { return shelf_near(n) }\npub fn far(n: int): int { return shelf_far(n) }\n"},
		{"shelf/shelf.h", "#include <stdint.h>\nint64_t shelf_near(int64_t n);\nint64_t shelf_far(int64_t n);\n"},
		{"shelf/near.c", "#include \"shelf.h\"\nint64_t shelf_near(int64_t n) { return n + 1; }\n"},
		{"shelf/all.h", missing},
		{"include/far/real.h", ""},
	})
	write :: proc(t: ^testing.T, dir, name, text: string) {
		testing.expect(t, os.write_entire_file(fmt.tprintf("%s/%s", dir, name), text) == nil, name)
	}
	// What it prints where it's right, or what it says.
	run :: proc(dir: string, env: []string, args: ..string) -> string {
		code, output := sloppy_in_env(dir, env, ..args)
		return fmt.aprintf("%s%s", code == 0 ? "" : "refused: ", output)
	}
	install :: "help: Install the library that has this header, or link it as `pkg:name` if pkg-config knows it. The program needs `shelf_far` from `far.c`."
	for one in ([]Case {
		{"a library's header", missing + far, "21\n", needs + "needs `<far/real.h>`, which isn't there\n"},
		{"one that a header of the package includes", "#include \"all.h\"\n" + far, "21\n", needs + "needs `<far/real.h>`, which isn't there (`shelf/all.h:1` includes it)\n"},
		{"what its own `#error` says", "#error \"it takes FAR's version 3\"\n" + far, "21\n", needs + "can't be compiled here: it takes FAR's version 3\n"},
		{"a header of the package's own", "#include \"far/real.h\"\n" + far, "", "fatal error: 'far/real.h' file not found"},
		{"a mistake", "int shelf = more;\n" + far, "", "error: use of undeclared identifier 'more'"},
		{"a mistake the preprocessor finds", "#if FAR(3)\n#endif\n" + far, "", "error: function-like macro 'FAR' is not defined"},
		{"a file that runs something by itself", missing + "__attribute__((constructor)) static void starts(void) {}\n" + far, "", "fatal error: 'far/real.h' file not found"},
		{"one that keeps something", missing + "__attribute__((used, __section__ (\"kept\"))) static int kept = 1;\n" + far, "", "fatal error: 'far/real.h' file not found"},
		{"one with a longer word", missing + "int intersection(int);\nvoid constructors(void);\n" + far, "21\n", needs + "needs `<far/real.h>`, which isn't there\n"},
	}) {
		write(t, dir, "shelf/far.c", one.far)
		for program in ([]string{"near.slop", "far.slop"}) {
			said := run(dir, env, "run", program)
			if program == "near.slop" && one.near_says != "" {
				testing.expectf(t, said == one.near_says, "%s, and nothing calls it:\n%s", one.name, said)
				continue
			}
			testing.expectf(t, strings.has_prefix(said, "refused: ") && strings.contains(said, one.far_says), "%s, in %s:\n%s", one.name, program, said)
			if strings.contains(one.far_says, "needs `") do testing.expectf(t, strings.contains(said, install), "%s, and what to do:\n%s", one.name, said)
		}
	}

	// A release asks the same, and a build where the header is there by then finds it.
	write(t, dir, "shelf/far.c", missing + far)
	said := run(dir, env, "run", "--release", "near.slop")
	testing.expect_value(t, said, "21\n")
	said = run(dir, env, "run", "--release", "far.slop")
	testing.expectf(t, strings.contains(said, needs), "--release:\n%s", said)
	said = run(dir, overriding(env, {fmt.aprintf("CPATH=%s/include", dir)}), "run", "far.slop")
	testing.expect_value(t, said, "60\n")

	// Its author is told by a check of the package, and who uses it isn't.
	warning :: "shelf.slop:2:6: warning: `far.c` needs `<far/real.h>`, which isn't there\n  help: Install the library that has this header, or link it as `pkg:name` if pkg-config knows it. Until then, only a program that needs nothing from `far.c` can be built here.\n"
	said = run(fmt.aprintf("%s/shelf", dir), env, "check", "shelf.slop")
	testing.expect_value(t, said, warning)
	said = run(dir, env, "check", "near.slop")
	testing.expect_value(t, said, "")

	// What's called from C counts, and the file that has it is the one that's named. Where another has it too, the program has that one's.
	write(t, dir, "shelf/near.c", "#include \"shelf.h\"\nint64_t shelf_far_off(void);\nint64_t shelf_near(int64_t n) { return n + shelf_far_off(); }\n")
	write(t, dir, "shelf/far.c", missing + far + "int64_t shelf_far_off(void) { return 2; }\n")
	said = run(dir, env, "run", "near.slop")
	testing.expectf(t, strings.contains(said, needs) && strings.contains(said, "The program needs `shelf_far_off` from `far.c`."), "what C calls:\n%s", said)
	package_of :: proc(links: string) -> string {
		return strings.concatenate({links, "\nextern \"shelf.h\" checked {\n  fn shelf_near(n: int): int\n  fn shelf_far(n: int): int\n}\n\npub fn near(n: int): int { return shelf_near(n) }\npub fn far(n: int): int { return shelf_far(n) }\n"})
	}
	write(t, dir, "shelf/off.c", "#include <off/real.h>\n#include \"shelf.h\"\nint64_t shelf_far_off(void) { return 3; }\n")
	write(t, dir, "shelf/far.c", missing + far)
	write(t, dir, "shelf/shelf.slop", package_of("link \"near.c\"\nlink \"far.c\"\nlink \"off.c\"\n"))
	said = run(dir, env, "run", "near.slop")
	testing.expectf(t, strings.contains(said, "shelf/shelf.slop:3:6: error: `shelf/off.c` needs `<off/real.h>`, which isn't there\n"), "one of two:\n%s", said)
	write(t, dir, "shelf/off.c", "#include \"shelf.h\"\nint64_t shelf_far_off(void) { return 4; }\nint64_t shelf_far(int64_t n) { return 5 * n; }\n")
	said = run(dir, env, "run", "far.slop")
	testing.expectf(t, said == "100\n", "one that another file has:\n%s", said)

	// Nor is the library it's for.
	write(t, dir, "shelf/near.c", "#include \"shelf.h\"\nint64_t shelf_near(int64_t n) { return n + 1; }\n")
	write(t, dir, "shelf/shelf.slop", package_of("link \"near.c\"\nlink \"far.c\"\nlink \"shelf_real\"\n"))
	for way in ([]string{"--release", "--sanitize"}) {
		said = run(dir, env, "run", way, "near.slop")
		testing.expectf(t, said == "21\n", "without its library either, with %s:\n%s", way, said)
	}
	said = run(dir, env, "run", "far.slop")
	testing.expectf(t, strings.contains(said, needs), "without its library either:\n%s", said)
}

// A package can keep what only some numbers need in a C file of its own, as its high levels. A release of a program whose calls all write out other numbers has
// none of it, by whatever way the number gets there.
@(test)
c_that_no_number_leads_to_isnt_in_a_release :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux do return
	env, cache := fresh_cache("levels")
	defer os.remove_all(cache)
	cwd, _ := os.get_working_directory(context.allocator)
	dir := fmt.aprintf("%s/%s/program", cwd, cache)
	write_program(t, dir, {
		{"sloppy.scoop", "source: \".\"\n"},
		{"pack/pack.slop", "link \"low.c\"\nlink \"high.c\"\n\nextern \"pack.h\" checked {\n  fn pack_run(n: int, level: int): int\n  fn pack_high()\n}\n\nfn checked(level: int): int {\n  if level > 4 { pack_high() }\n  return level\n}\n\npub fn run(n: int, level: int = 3): int { return pack_run(n, checked(level)) }\npub fn all(n: int, level: int = 3): int { return pack_run(n, checked(level)) + 1 }\n"},
		{"pack/pack.h", "#include <stdint.h>\nint64_t pack_run(int64_t n, int64_t level);\nvoid pack_high(void);\nvoid pack_with(int64_t (*finder)(int64_t));\n"},
		{"pack/low.c", "#include \"pack.h\"\nstatic int64_t (*finder)(int64_t);\nvoid pack_with(int64_t (*with)(int64_t)) { finder = with; }\nint64_t pack_run(int64_t n, int64_t level) { return level > 4 ? finder(n) : n * level; }\n"},
		{"pack/high.c", "#include \"pack.h\"\nstatic const char table[] = \"what only the high levels need\";\nstatic int64_t far(int64_t n) { return n + table[n & 15]; }\nvoid pack_high(void) { pack_with(far); }\n"},
	})
	Case :: struct {
		main:  string,
		says:  string,
		high: bool,
	}
	for one in ([]Case {
		{"fn main() { print(\"${pack.run(5)} ${pack.all(5)}\") }", "15 16\n", false},
		{"let LEVEL = 4\nfn main() { print(\"${pack.run(5, level: 2)} ${pack.run(5, level: LEVEL)} ${pack.all(5, level: 1)}\") }", "10 20 6\n", false},
		{"fn making(level: int = 3): fn(int): int { return n => pack.run(n, level: level) }\nfn main() {\n  let (a, b) = (making(), making(level: 1))\n  print(\"${a(5)} ${b(5)}\")\n}", "15 5\n", false},
		{"fn main() { print(\"${pack.run(1, level: 2)} ${pack.run(1, level: 5)}\") }", "2 105\n", true},
		{"fn making(level: int = 3): fn(int): int { return n => pack.run(n, level: level) }\nfn main() {\n  let (a, b) = (making(), making(level: 9))\n  print(\"${a(1)} ${b(1)}\")\n}", "3 105\n", true},
		{"fn main(args: List<string>) { print(\"${pack.run(1, level: args.length + 5)}\") }", "105\n", true},
		{"fn main() {\n  let f = pack.run\n  print(\"${f(1, 5)}\")\n}", "105\n", true},
	}) {
		testing.expect(t, os.write_entire_file(fmt.tprintf("%s/main.slop", dir), strings.concatenate({"import pack\n\n", one.main, "\n"})) == nil)
		// Each writer has an optimizer of its own, and the native one is for x86-64.
		for writer in ([]string{"llvm", "native"}) do if writer == "llvm" || ODIN_ARCH == .amd64 {
			code, output := sloppy_in_env(dir, env, "build", "--backend", writer, "--release", "-o", "out", "main.slop")
			if !testing.expectf(t, code == 0, "%s: it doesn't build:\n%s\n%s", writer, one.main, output) do continue
			_, stdout, _, _ := exec_through_signals(os.Process_Desc{command = {fmt.tprintf("%s/out", dir)}, env = env})
			testing.expectf(t, string(stdout) == one.says, "%s: it prints %q:\n%s", writer, string(stdout), one.main)
			built, _ := os.read_entire_file(fmt.tprintf("%s/out", dir), context.allocator)
			testing.expectf(t, strings.contains(string(built), "what only the high levels need") == one.high, "%s: the C for the high levels is %s:\n%s", writer, one.high ? "missing" : "there", one.main)
		}
	}
}

// The compiler's word on a mistake in linked C is only said where it's true: a function an `extern` block declares that a linked file calls without
// its header is that file's error, in the C compiler's words, and not the block's; and a header's `static` function isn't what two linked files both
// define. A header that defines what's called, which one linked file includes, has nothing wrong with it.
@(test)
what_is_said_of_linked_c_is_true :: proc(t: ^testing.T) {
	dir := "build/true_of_linked_c"
	Case :: struct {
		name, header, lib, other: string,
		wants:                    string, // what it says, or prints where it's right
		fails:                    bool,
	}
	for one in ([]Case {
		{"a linked file without the header", "#include <stdint.h>\nint64_t helper(void);\n", "#include \"lib.h\"\nint64_t helper(void) { return 1; }\n",
		 "#include <stdint.h>\nint64_t other(void) { return helper() + 1; }\n", "other.c:2:30: error: call to undeclared function 'helper'", true},
		{"a static function and two linked ones", "#include <stdint.h>\nstatic inline int64_t twice(int64_t n) { return n * 2; }\nint64_t helper(void);\n",
		 "#include <stdint.h>\nint64_t twice(int64_t n) { return n * 2; }\nint64_t helper(void) { return twice(1); }\n", "#include <stdint.h>\nint64_t twice(int64_t n) { return n * 3; }\n",
		 "main.slop:2:6: error: `other.c` and `lib.c` both define `twice`", true},
		{"a header that defines", "#include <stdint.h>\nint64_t helper(void) { return 4; }\n", "#include \"lib.h\"\nint64_t used(void) { return helper(); }\n", "", "4\n", false},
	}) {
		write_program(t, dir, {{"main.slop", "link \"lib.c\"\nlink \"other.c\"\n\nextern \"lib.h\" {\n  fn helper(): int\n}\n\nfn main() {\n  print(\"${helper()}\")\n}\n"},
			{"lib.h", one.header}, {"lib.c", one.lib}, {"other.c", one.other}})
		for mode in ([]string{"debug", "--release"}) {
			args := mode == "debug" ? []string{"run", "main.slop"} : []string{"run", mode, "main.slop"}
			code, output := sloppy_in(dir, ..args)
			if !one.fails {
				testing.expectf(t, code == 0 && output == one.wants, "%s, %s: exit %d:\n%s", one.name, mode, code, output)
				continue
			}
			testing.expectf(t, code == 1 && strings.contains(output, one.wants) && !strings.contains(output, "`extern` block") && !strings.contains(output, "defined in lib.h"), "%s, %s: exit %d:\n%s", one.name, mode, code, output)
		}
	}
	_ = os.remove_all(dir)
}

// A program with no C of its own needs nothing but the kit: no C compiler, no pkg-config and nowhere to keep anything. One that has some, linked or as a
// macro of a header, needs clang and a cache, and one that links a library by its pkg-config name needs that. What's missing is named, with what to do.
@(test)
what_a_programs_own_c_needs_is_named :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux do return
	here, _ := os.get_working_directory(context.allocator)
	dir := fmt.aprintf("%s/build/needs_named", here)
	main :: "\nfn main() {\n  print(\"${n()}\")\n}\n"
	write_program(t, dir, {
		{"plain.slop", "fn n(): int { return 7 }\n" + main},
		{"linked.slop", "link \"n.c\"\nextern \"n.h\" {\n  fn n(): cint\n}\n" + main},
		{"macro.slop", "extern \"n.h\" {\n  fn TWICE(n: cint): cint\n}\nfn n(): int { return TWICE(4) }\n" + main},
		{"library.slop", "link \"pkg:sqlite3\"\nextern \"sqlite3.h\" {\n  fn sqlite3_libversion_number(): cint\n}\nfn n(): int { return sqlite3_libversion_number() }\n" + main},
		{"n.h", "int n(void);\n#define TWICE(n) ((n) * 2)\n"},
		{"n.c", "#include \"n.h\"\nint n(void) { return 7; }\n"},
		{"bin/keep", ""},
	})
	nothing, cache := fmt.aprintf("PATH=%s/bin", dir), fmt.aprintf("XDG_CACHE_HOME=%s/cache", dir)
	everything := fmt.aprintf("PATH=%s", os.get_env("PATH", context.allocator))
	no_clang :: "there's no clang on the PATH. It comes with `clang` on Debian, Ubuntu, Fedora, Arch and Alpine."
	no_cache :: "neither HOME nor XDG_CACHE_HOME is set. Set XDG_CACHE_HOME to a directory for it."
	for each in ([]struct {
		program: string,
		env:     []string,
		says:    string, // nothing where it builds
	} {
		{"plain", {nothing}, ""},
		{"linked", {nothing, cache}, no_clang},
		{"macro", {nothing, cache}, no_clang},
		{"library", {nothing, cache}, "and there's no `pkg-config` to find it with"},
		{"linked", {everything}, no_cache},
		{"macro", {everything}, no_cache},
		{"linked", {everything, cache}, ""},
	}) {
		state, stdout, stderr, _ := exec_through_signals(os.Process_Desc{command = {fmt.tprintf("%s/build/sloppy", here), "build", "-o", "out", fmt.tprintf("%s.slop", each.program)}, env = each.env, working_dir = dir})
		output := strings.concatenate({string(stdout), string(stderr)})
		if each.says == "" do testing.expectf(t, state.exit_code == 0 && output == "", "%s needs none of what's missing with %v: exit %d:\n%s", each.program, each.env, state.exit_code, output)
		else do testing.expectf(t, state.exit_code == 1 && strings.contains(output, each.says) && strings.count(output, "\n") < 4, "%s with %v: exit %d:\n%s", each.program, each.env, state.exit_code, output)
	}
	// With clang there and only that, what's linked is prepared.
	_ = os.symlink(kit_find_program("clang"), fmt.tprintf("%s/bin/clang", dir))
	state, _, stderr, _ := exec_through_signals(os.Process_Desc{command = {fmt.tprintf("%s/build/sloppy", here), "build", "-o", "out", "linked.slop"}, env = {nothing, cache}, working_dir = dir})
	testing.expectf(t, state.exit_code == 0, "clang alone is enough: exit %d:\n%s", state.exit_code, string(stderr))
	_ = os.remove_all(dir)
}

// A header the package has as a link to a file elsewhere is prepared as that file, and is the package's by the name it's written by: a header of only
// `static` functions, one with C of its own, and a package reached through a link.
@(test)
a_header_can_be_a_link_to_one_elsewhere :: proc(t: ^testing.T) {
	env, cache := fresh_cache("linked_header")
	defer os.remove_all(cache)
	cwd, _ := os.get_working_directory(context.allocator)
	dir := fmt.aprintf("%s/%s/program", cwd, cache)
	write_program(t, dir, {
		{"real/k.h", "#include <stdint.h>\nstatic inline int64_t two(int64_t n) { return n * 2; }\nint64_t four(int64_t n);\n"},
		{"real/k.c", "#include \"k.h\"\nint64_t four(int64_t n) { return n * 4; }\n"},
		{"alone/main.slop", "extern \"k.h\" {\n  fn two(n: int): int\n}\n\nfn main() {\n  print(\"${two(3)}\")\n}\n"},
		{"with_c/main.slop", "link \"k.c\"\nextern \"k.h\" {\n  fn four(n: int): int\n}\n\nfn main() {\n  print(\"${four(3)}\")\n}\n"},
	})
	for name in ([]string{"alone/k.h", "with_c/k.h", "with_c/k.c"}) {
		testing.expect(t, os.symlink(fmt.tprintf("../real/%s", filepath.base(name)), fmt.tprintf("%s/%s", dir, name)) == nil, name)
	}
	testing.expect(t, os.symlink("alone", fmt.tprintf("%s/reached", dir)) == nil)
	for program in ([][2]string{{"alone", "6\n"}, {"with_c", "12\n"}, {"reached", "6\n"}}) {
		code, output := sloppy_in_env(dir, env, "run", program[0])
		testing.expectf(t, code == 0 && output == program[1], "%s: exit %d:\n%s", program[0], code, output)
	}
}

// A C name that starts as the runtime's or the generated code's do could take the place of one of theirs in the link, so it's refused where it's
// declared, whatever the header says of it.
@(test)
a_c_name_the_runtime_could_have_is_refused :: proc(t: ^testing.T) {
	env, cache := fresh_cache("reserved_names")
	defer os.remove_all(cache)
	cwd, _ := os.get_working_directory(context.allocator)
	dir := fmt.aprintf("%s/%s/program", cwd, cache)
	for name in ([]string{"sl_ws_text", "fn_mine", "lab_mine"}) {
		write_program(t, dir, {
			{"k.h", fmt.tprintf("#include <stdint.h>\nint64_t %s(int64_t n);\n", name)},
			{"k.c", strings.concatenate({"#include \"k.h\"\nint64_t ", name, "(int64_t n) { return n + 1; }\n"}, context.temp_allocator)},
			{"main.slop", strings.concatenate({"link \"k.c\"\nextern \"k.h\" {\n  fn ", name, "(n: int): int\n}\n\nfn main() {\n  print(\"${", name, "(3)}\")\n}\n"}, context.temp_allocator)},
		})
		for mode in ([]string{"", "--release"}) {
			args := make([dynamic]string, context.temp_allocator)
			append(&args, "build", "-o", "out")
			if mode != "" do append(&args, mode)
			append(&args, "main.slop")
			code, output := sloppy_in_env(dir, env, ..args[:])
			testing.expectf(t, code != 0 && strings.contains(output, fmt.tprintf("main.slop:3:6: error: `%s` can't be declared here: C names that start with `sl_`, `fn_` or `lab_` are the runtime's and the compiler's own", name)), "%s %s: exit %d:\n%s", name, mode, code, output)
			testing.expectf(t, !path_exists(fmt.tprintf("%s/out", dir)), "%s %s: nothing is built", name, mode)
		}
	}
}
