#+build !wasi
package sloppy

// What a strict build links, and what it says when a link can't be made, tested by the program it builds: the same as the tests of the
// C path's that read its C (check_test.odin), which go with it.

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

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

// C in an archive that calls `sl_cancelled`, which nothing this build reads has the name of, is told so, not shown the linker's words.
@(test)
c_in_an_archive_that_asks_is_told :: proc(t: ^testing.T) {
	env, cache := fresh_cache("asks_archive_strict")
	cwd, _ := os.get_working_directory(context.allocator)
	dir := fmt.aprintf("%s/%s/program", cwd, cache)
	impl :: "#include <stdint.h>\n#include <stdbool.h>\n#include <time.h>\n#define CAT(a, b) a##b\nbool CAT(sl_, cancelled)(void);\nint64_t work(int64_t ms) { for (int64_t i = 0; i < ms; i++) { if (CAT(sl_, cancelled)()) return -1; struct timespec t = {0, 1000000}; nanosleep(&t, NULL); } return ms; }\n"
	main :: "import std/time { Duration }\nimport std/tasks { Cancel }\nlink \"built/libask.a\"\n\nextern \"api.h\" {\n  blocking fn work(ms: int): int\n}\n\nfn main() {\n  scope s {\n    s.spawn(() => {\n      let r = Cancel.after(Duration.millis(20)).run(() => Ok(work(3000)))\n      print(\"${r.isErr()}\")\n    })\n  }\n}\n"
	write_program(t, dir, {{"main.slop", main}, {"api.h", "#include <stdint.h>\nint64_t work(int64_t ms);\n"}, {"built/impl.c", impl}})
	for command in ([][]string{{"clang", "-c", "built/impl.c", "-o", "built/impl.o"}, {"ar", "rcs", "built/libask.a", "built/impl.o"}}) {
		state, _, stderr, _ := exec_through_signals(os.Process_Desc{command = command, working_dir = dir})
		testing.expectf(t, state.exit_code == 0, "%v: %s", command, string(stderr))
	}
	for mode in ([]string{"", "--release"}) {
		args := make([dynamic]string)
		append(&args, "build")
		if mode != "" do append(&args, mode)
		append(&args, "-o", "out", "main.slop")
		code, output := sloppy_in_env(dir, slice.concatenate([][]string{env, {"SLOPPY_SPLIT_BYTES="}}), ..args[:])
		testing.expectf(t, code == 1 && output == "sloppy: C calls `sl_cancelled`, and nothing of the C this build reads has its name, so nothing answers it.\n  A library that's linked as it was built, a `.a` or one pkg-config names, isn't read. Declare `bool sl_cancelled(void);` in the header its `extern` block names.\n", "an archive, %s: exit %d:\n%s", mode, code, output)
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
