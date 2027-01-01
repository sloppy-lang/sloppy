#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// What the kit beside the compiler can't build is refused, and so are `--backend c` and `emit-c`, which an old script may still ask for: each
// says what to do.

// The compiler at `compiler` (build/sloppy where it's ""), run in `dir` with `more` added to the environment.
@(private = "file")
kit_test_run :: proc(dir, compiler: string, more: []string, args: ..string) -> (code: int, output: string) {
	cwd, _ := os.get_working_directory(context.allocator)
	command := make([dynamic]string)
	append(&command, compiler != "" ? compiler : fmt.aprintf("%s/build/sloppy", cwd))
	append(&command, ..args)
	env := make([dynamic]string)
	append(&env, ..more)
	environ, _ := os.environ(context.allocator)
	kept := make([dynamic]string)
	for entry in environ do if !strings.has_prefix(entry, "SLOPPY_BACKEND=") && !strings.has_prefix(entry, "SLOPPY_KIT=") do append(&kept, entry)
	state, stdout, stderr, err := exec_through_signals(os.Process_Desc{command = command[:], working_dir = dir, env = overriding(kept[:], env[:])})
	if err != nil do return -1, fmt.aprintf("couldn't run %s: %v", command[0], err)
	return state.exit_code, strings.concatenate({string(stdout), string(stderr)})
}

// A kit like build/kit, made of links to its files, with what `drop` names left out, and `glibc` for its glibc where that's not "".
kit_without :: proc(t: ^testing.T, dir, name: string, drop: []string, glibc := "") -> string {
	cwd, _ := os.get_working_directory(context.allocator)
	kit := fmt.aprintf("%s/%s/kits/%s", cwd, dir, name)
	_ = os.remove_all(kit)
	testing.expect(t, os.make_directory_all(fmt.tprintf("%s/runtime", kit)) == nil)
	link_all :: proc(from, to: string, drop: []string) {
		entries, _ := os.read_all_directory_by_path(from, context.allocator)
		names: for entry in entries {
			for d in drop do if strings.has_suffix(entry.fullpath, fmt.tprintf("/%s", d)) do continue names
			os.symlink(entry.fullpath, fmt.tprintf("%s/%s", to, entry.name))
		}
	}
	link_all(fmt.tprintf("%s/build/kit", cwd), kit, {"runtime", "glibc"})
	link_all(fmt.tprintf("%s/build/kit/runtime", cwd), fmt.tprintf("%s/runtime", kit), drop)
	if glibc != "" do testing.expect(t, os.write_entire_file(fmt.tprintf("%s/glibc", kit), glibc) == nil)
	else if path_exists(fmt.tprintf("%s/build/kit/glibc", cwd)) do os.symlink(fmt.tprintf("%s/build/kit/glibc", cwd), fmt.tprintf("%s/glibc", kit))
	return kit
}

@(private = "file")
kit_test_refused :: proc(t: ^testing.T, dir, what: string, code: int, output, says: string) {
	testing.expectf(t, code == 2, "%s: exit %d, not 2:\n%s", what, code, output)
	testing.expectf(t, strings.contains(output, says), "%s: doesn't say %q:\n%s", what, says, output)
	testing.expectf(t, !strings.contains(output, "--backend c") && !strings.contains(output, "through C"), "%s: names a C path:\n%s", what, output)
	testing.expectf(t, !path_exists(fmt.tprintf("%s/out", dir)), "%s: built something", what)
}

@(test)
what_the_kit_cant_build_is_refused :: proc(t: ^testing.T) {
	DIR :: "build/no_c_refused"
	when ODIN_OS != .Linux || ODIN_ARCH != .amd64 do return
	if !path_exists("build/kit/runtime/runtime.id") do return
	write_program(t, DIR, {{"a.slop", "fn main() {\n  print(\"hello\")\n}\n"}})
	defer os.remove_all(DIR)

	code, output := kit_test_run(DIR, "", nil, "emit-c", "a.slop")
	kit_test_refused(t, DIR, "emit-c", code, output, "`emit-c` printed the C a build compiled")
	code, output = kit_test_run(DIR, "", nil, "build", "--backend", "c", "-o", "out", "a.slop")
	kit_test_refused(t, DIR, "--backend c", code, output, "`--backend` is `native` or `llvm`, and not `c`")
	code, output = kit_test_run(DIR, "", nil, "check", "--backend", "c", "a.slop")
	kit_test_refused(t, DIR, "check --backend c", code, output, "`--backend` is `native` or `llvm`, and not `c`")
	code, output = kit_test_run(DIR, "", {"SLOPPY_BACKEND=c"}, "run", "a.slop")
	kit_test_refused(t, DIR, "SLOPPY_BACKEND=c", code, output, "SLOPPY_BACKEND is `native` or `llvm`, and not `c`")
	code, output = kit_test_run(DIR, "", nil, "build", "--target", "wasm32-wasi", "-o", "out", "a.slop")
	kit_test_refused(t, DIR, "--target wasm32-wasi", code, output, "there's no kit for wasm32-wasi, so a program can't be built for it yet. A kit can hold a runtime for x86_64-linux-musl, aarch64-linux-musl, x86_64-linux-gnu and aarch64-linux-gnu.")
	code, output = kit_test_run(DIR, "", nil, "build", "--target", "aarch64-macos", "-o", "out", "a.slop")
	kit_test_refused(t, DIR, "--target aarch64-macos", code, output, "there's no kit for aarch64-macos")
	if !path_exists("build/kit/aarch64-linux-gnu/runtime/runtime.id") {
		code, output = kit_test_run(DIR, "", nil, "build", "--target", "aarch64-linux-gnu", "-o", "out", "a.slop")
		kit_test_refused(t, DIR, "--target with no runtime for it", code, output, "`compiler/kit/build.sh --target aarch64-linux-gnu` prepares one, with zig.")
	}
	code, output = kit_test_run(DIR, "", nil, "build", "--static", "--tsan", "-o", "out", "a.slop")
	kit_test_refused(t, DIR, "--static --tsan", code, output, "`--static` doesn't go with `--tsan`")

	// A kit without what the build takes: a release's, with no sanitizers' runtimes; one without static linking; one for a newer glibc.
	kit := kit_without(t, DIR, "no-sanitizers", {"asan", "asan-sim", "tsan", "tsan-sim"})
	code, output = kit_test_run(DIR, "", {fmt.tprintf("SLOPPY_KIT=%s", kit)}, "build", "--sanitize", "-o", "out", "a.slop")
	kit_test_refused(t, DIR, "--sanitize with a release's kit", code, output, "it was built without the sanitizers' runtimes, as a release's kit is. A kit with them is built")
	code, output = kit_test_run(DIR, "", {fmt.tprintf("SLOPPY_KIT=%s", kit)}, "build", "--tsan", "-o", "out", "a.slop")
	kit_test_refused(t, DIR, "--tsan with a release's kit", code, output, "`--tsan` builds with the kit's TSan runtime")
	kit = kit_without(t, DIR, "no-static", {"link-static.txt"})
	code, output = kit_test_run(DIR, "", {fmt.tprintf("SLOPPY_KIT=%s", kit)}, "build", "--static", "-o", "out", "a.slop")
	kit_test_refused(t, DIR, "--static with a kit without it", code, output, "`--target x86_64-linux-musl` is static too")
	// A machine without glibc has nothing to compare, and its compiler has no such kit.
	if path_exists("/etc/alpine-release") do return
	kit = kit_without(t, DIR, "newer-glibc", nil, "99.0")
	code, output = kit_test_run(DIR, "", {fmt.tprintf("SLOPPY_KIT=%s", kit)}, "build", "-o", "out", "a.slop")
	kit_test_refused(t, DIR, "a kit for a newer glibc", code, output, "was built with glibc 99.0")
}

// The release entry of native.so is enough for an explicit x86-64 release. An ordinary release and a benchmark still need LLVM.
@(test)
native_releases_are_opt_in :: proc(t: ^testing.T) {
	DIR :: "build/native_release"
	when ODIN_OS != .Linux || ODIN_ARCH != .amd64 do return
	if !path_exists("build/kit/runtime/runtime.id") do return
	context.allocator = context.temp_allocator
	write_program(t, DIR, {{"a.slop", "fn main() {\n  print(\"hello\")\n}\n\ntest \"it adds\" {\n  assert 1 + 1 == 2\n}\n"}})
	defer os.remove_all(DIR)
	kit := kit_without(t, DIR, "native", nil)
	_ = os.remove(fmt.tprintf("%s/llvm.so", kit))
	env := fmt.aprintf("SLOPPY_KIT=%s", kit)
	code, output := kit_test_run(DIR, "", {env, "SLOPPY_BACKEND=llvm"}, "run", "--backend", "native", "--release", "--time", "a.slop")
	testing.expectf(t, code == 0 && strings.has_prefix(output, "hello\n") && strings.contains(output, "backend lab: release parts=") && strings.contains(output, "writer=native.so"), "run: exit %d\n%s", code, output)
	code, output = kit_test_run(DIR, "", {env, "SLOPPY_BACKEND=native"}, "test", "--release", "a.slop")
	testing.expectf(t, code == 0 && strings.contains(output, "1 passed"), "test: exit %d\n%s", code, output)
	code, output = kit_test_run(DIR, "", {env}, "build", "--release", "-o", "out", "a.slop")
	kit_test_refused(t, DIR, "default release", code, output, "no llvm.so, which `--release` uses by default. Use `--backend native --release`")
	code, output = kit_test_run(DIR, "", {env}, "test", "--backend", "native", "--bench", "a.slop")
	kit_test_refused(t, DIR, "bench", code, output, "no llvm.so, which `--bench`")
	code, output = kit_test_run(DIR, "", {env}, "build", "--backend", "llvm", "--release", "-o", "out", "a.slop")
	kit_test_refused(t, DIR, "named LLVM", code, output, "no llvm.so, which `--backend llvm`")
	for mode in ([]string{"-g", "--sanitize", "--tsan"}) {
		code, output = kit_test_run(DIR, "", {env}, "build", "--backend", "native", "--release", mode, "-o", "out", "a.slop")
		kit_test_refused(t, DIR, mode, code, output, fmt.tprintf("`%s` needs. Use `--backend llvm --release`", mode))
	}
	code, output = kit_test_run(DIR, "", {env, "SLOPPY_BACKEND=native"}, "debug", "--release", "a.slop")
	kit_test_refused(t, DIR, "debug --release", code, output, "`debug` needs")
	code, output = kit_test_run(DIR, "", {env}, "loops", "--backend", "native", "a.slop")
	kit_test_refused(t, DIR, "loops", code, output, "LLVM's optimization remarks")
}

// A compiler with no kit beside it refuses to build, and its `check` leaves a rule it can't ask without building to the program's run.
@(test)
a_compiler_with_no_kit_refuses_to_build :: proc(t: ^testing.T) {
	DIR :: "build/no_c_no_kit"
	when ODIN_OS != .Linux || ODIN_ARCH != .amd64 do return
	if !path_exists("build/kit/runtime/runtime.id") do return
	write_program(t, DIR, {{"a.slop", "fn main() {\n  print(\"hello\")\n}\n"}, {"ruled.slop", `fn even(n: int): bool {
  var m = n
  while m > 1 { m = m - 2 }
  return m == 0
}
type Even(n: int) where even(self)

fn main() {
  let e = Even(3)
  print("${e.n}")
}
`}})
	defer os.remove_all(DIR)
	cwd, _ := os.get_working_directory(context.allocator)
	alone := fmt.aprintf("%s/%s/alone", cwd, DIR)
	testing.expect(t, os.make_directory_all(alone) == nil)
	data, err := os.read_entire_file(fmt.tprintf("%s/build/sloppy", cwd), context.allocator)
	if !testing.expect(t, err == nil) do return
	compiler := fmt.aprintf("%s/sloppy", alone)
	testing.expect(t, os.write_entire_file(compiler, data) == nil)
	testing.expect(t, os.chmod(compiler, {.Read_User, .Write_User, .Execute_User}) == nil)

	for args in ([][]string{{"build", "-o", "out", "a.slop"}, {"run", "a.slop"}, {"test", "a.slop"}, {"build", "--static", "-o", "out", "a.slop"},
	                        {"build", "--sanitize", "-o", "out", "a.slop"}, {"build", "--target", "x86_64-linux-musl", "-o", "out", "a.slop"}}) {
		code, output := kit_test_run(DIR, compiler, nil, ..args)
		kit_test_refused(t, DIR, strings.join(args, " "), code, output, fmt.tprintf("there's none beside the compiler: not in %s/kit", alone))
		testing.expectf(t, strings.contains(output, "`compiler/kit/build.sh` builds it into compiler/build/kit, and SLOPPY_KIT names one elsewhere."), "%v:\n%s", args, output)
	}
	code, output := kit_test_run(DIR, compiler, nil, "check", "ruled.slop")
	testing.expectf(t, code == 0, "with no kit, the rule waits for the program to run: exit %d\n%s", code, output)
	// With the kit, it's asked.
	code, output = kit_test_run(DIR, "", nil, "check", "ruled.slop")
	testing.expectf(t, code == 1 && strings.contains(output, "this isn't a valid `Even`"), "with the kit, the rule is asked: exit %d\n%s", code, output)
}

@(test)
what_the_kit_builds_is_built :: proc(t: ^testing.T) {
	DIR :: "build/no_c_built"
	when ODIN_OS != .Linux || ODIN_ARCH != .amd64 do return
	if !path_exists("build/kit/runtime/runtime.id") do return
	write_program(t, DIR, {{"a.slop", "fn main() {\n  print(\"hello\")\n}\n\ntest \"it adds\" {\n  assert 1 + 1 == 2\n}\n"}})
	defer os.remove_all(DIR)
	code, output := kit_test_run(DIR, "", nil, "run", "a.slop")
	testing.expectf(t, code == 0 && output == "hello\n", "run: exit %d\n%s", code, output)
	code, output = kit_test_run(DIR, "", nil, "run", "--release", "a.slop")
	testing.expectf(t, code == 0 && output == "hello\n", "run --release: exit %d\n%s", code, output)
	code, output = kit_test_run(DIR, "", nil, "test", "a.slop")
	testing.expectf(t, code == 0 && strings.contains(output, "1 passed"), "test: exit %d\n%s", code, output)
	if path_exists("build/kit/runtime/link-static.txt") {
		code, output = kit_test_run(DIR, "", nil, "build", "--static", "-o", "static", "a.slop")
		testing.expectf(t, code == 0, "--static: exit %d\n%s", code, output)
	}
}
