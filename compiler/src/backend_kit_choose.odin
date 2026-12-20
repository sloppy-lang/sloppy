#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/posix"

// The commands `--backend` means something to.
backend_applies :: proc(command: string) -> bool {
	switch command {
	case "build", "run", "test", "debug", "check", "emit-c", "loops": return true
	}
	return false
}

backend_named :: proc(command, value: string) -> Backend {
	for name, b in BACKEND_NAMES do if b != .Default && name == value do return b
	fmt.eprintfln("sloppy: `--backend` is `native`, `llvm` or `c`, and not `%s`. `sloppy help %s` says more.", value, command)
	os.exit(2)
}

// What `--backend NAME`, or SLOPPY_BACKEND, asks of this command, checked against the rest of what it was given. Says what's wrong and exits.
// Sets where the strict build's runtime and writer are: `runtime^` and `plugin^`.
//
// With neither, a build is strict where it can be, with the kit beside the compiler: the native writer for a debug build and LLVM for
// `--release`, as `--backend native` and `--backend llvm` would be. What only the C path builds because of how it was asked for, and not because
// of the program, takes the C path without a word: see `strict_by_default`. A program it can't build yet is refused, saying `--backend c` can.
// The lab's variables, set, choose as they always did.
choose_backend :: proc(command: string, options: ^Options, watch: bool, runtime, plugin: ^string) {
	if backend == .Default {
		if !backend_applies(command) do return
		said := os.get_env("SLOPPY_BACKEND", context.temp_allocator)
		if said != "" {
			backend = backend_named(command, said)
		} else if command != "check" && runtime^ == "" && plugin^ == "" && strict_by_default(command, options) {
			backend = options.release ? .LLVM : .Native
			backend_implied = true
		}
	} else {
		// What this run starts of itself gets the same: a project's packages, a watched program, a `--since` run.
		posix.setenv("SLOPPY_BACKEND", strings.clone_to_cstring(BACKEND_NAMES[backend]), true)
	}
	// Checking builds nothing, and is the same whichever writes the program: what it builds to answer a rule is the C backend's, as ever.
	if command == "check" {
		backend = .Default
		posix.unsetenv("SLOPPY_BACKEND")
		return
	}
	if backend == .Default do return
	if backend == .C {
		// The lab's variables are a way to a strict build, and `--backend c` is asked for by name.
		runtime^, plugin^ = "", ""
		ir_only_build = false
		return
	}
	if backend_implied && !kit_has_what_it_takes(command, options) {
		// Nothing was asked for, and the kit that would build it isn't there, or was built without the part this needs: the C path, as before
		// the default was strict, said once. What this starts gets the C path too, and says nothing.
		backend, backend_implied = .Default, false
		posix.setenv("SLOPPY_BACKEND", "c", true)
		return
	}
	name := backend_said()
	refuse :: proc(text: string, args: ..any) -> ! {
		fmt.eprintfln(text, ..args)
		os.exit(2)
	}
	switch command {
	case "emit-c": refuse("sloppy: `emit-c` prints the C that `--backend c` compiles, and %s writes no C.", name)
	case "loops": refuse("sloppy: `loops` reads what the C compiler says of a release build's loops, so it's `--backend c` for now.")
	}
	when ODIN_OS != .Linux || ODIN_ARCH != .amd64 {
		refuse("sloppy: %s builds on Linux x86-64 for now, and this is %v %v. `--backend c` builds here.", name, ODIN_OS, ODIN_ARCH)
	}
	if cross_target != "" do refuse("sloppy: %s builds for this machine only for now, so `--target %s` is `--backend c`.", name, cross_target)
	if options.static do refuse("sloppy: `--static` is `--backend c` for now.")
	if backend == .Native && options.release do refuse("sloppy: `--backend native` writes debug builds. An optimized one is `--backend llvm --release`.")
	ir_only_build = true
	// `--bench` measures an optimized build, which LLVM writes whichever backend was named, as stock's is `--release`.
	writer := backend == .Native && !test_bench ? "native.so" : "llvm.so"
	// The lab's runtime, when it names one, wins, and so does its writer: its tools pass `--backend` to builds they've given a kit.
	if runtime^ != "" {
		if plugin^ == "" || test_bench do plugin^ = aprintf("%s/%s", filepath.dir(runtime^), writer)
		return
	}
	kit_dir = find_kit()
	if kit_dir == "" {
		self, _ := os.get_executable_path(context.temp_allocator)
		at := filepath.dir(self)
		installed, _ := filepath.clean(fmt.tprintf("%s/../lib/sloppy/kit", at), context.temp_allocator)
		refuse("sloppy: %s builds with the kit, the writers and the runtime prepared for this machine, and there's none beside the compiler: not in %s/kit, nor in %s. In a checkout of the compiler, `compiler/kit/build.sh` builds it into compiler/build/kit; SLOPPY_KIT names one elsewhere, and `--backend c` builds without one.",
		       name, at, installed)
	}
	kit_beside = true
	runtime^ = aprintf("%s/runtime", kit_dir)
	plugin^ = aprintf("%s/%s", kit_dir, writer)
	if !path_exists(fmt.tprintf("%s/runtime.id", runtime^)) {
		refuse("sloppy: the kit at %s has no runtime, or one that isn't finished. `compiler/kit/build.sh` prepares it, and `--backend c` builds without it.", kit_dir)
	}
	if !path_exists(plugin^) {
		refuse("sloppy: the kit at %s has no %s, which %s writes with. `compiler/kit/build.sh` builds it, and needs `llvm-config` for llvm.so.", kit_dir, filepath.base(plugin^), name)
	}
	// `--release`, `-g` and the sanitizers write with LLVM, whatever writes a plain debug build.
	if (options.release || options.symbols || options.sanitize || options.tsan || test_bench) && !path_exists(fmt.tprintf("%s/llvm.so", kit_dir)) {
		refuse("sloppy: the kit at %s has no llvm.so, which %s builds with. `compiler/kit/build.sh` builds it where there's `llvm-config`.", kit_dir,
		       options.release ? "`--release`" : options.symbols ? "`-g`" : test_bench ? "`--bench`" : "a sanitizer")
	}
}

// Whether a build given no backend can be strict, by how it was asked for: on Linux x86-64, for this machine, dynamically linked, and a
// command that builds a program through a writer. `emit-c` prints C and `loops` reads what the C compiler says, so they're the C path's.
strict_by_default :: proc(command: string, options: ^Options) -> bool {
	when ODIN_OS != .Linux || ODIN_ARCH != .amd64 do return false
	if command == "emit-c" || command == "loops" do return false
	return cross_target == "" && !options.static
}

// Whether the kit is there and has what a build given no backend takes: a writer, LLVM's for an optimized build, `-g`, `debug`, `--bench`
// or a sanitizer, and that sanitizer's runtime. When it doesn't, the build takes the C path and says so on stderr, once, with what to run.
// A kit that's there but out of date isn't this: the build refuses it, as it does when `--backend` is given.
@(private = "file")
kit_has_what_it_takes :: proc(command: string, options: ^Options) -> bool {
	// A kit named by SLOPPY_KIT was asked for: what it lacks is refused below, as with `--backend`.
	if os.get_env("SLOPPY_KIT", context.temp_allocator) != "" do return true
	dir := find_kit()
	missing := ""
	llvm := options.release || options.symbols || options.sanitize || options.tsan || test_bench || command == "debug"
	variant := options.tsan ? "tsan" : options.sanitize ? "asan" : ""
	if dir == "" {
		missing = "there's no kit beside the compiler"
	} else if !path_exists(fmt.tprintf("%s/native.so", dir)) && !llvm {
		missing = fmt.tprintf("the kit at %s has no native.so", dir)
	} else if llvm && !path_exists(fmt.tprintf("%s/llvm.so", dir)) {
		missing = fmt.tprintf("the kit at %s has no llvm.so, which %s writes with, as it was built without `llvm-config`", dir,
		                      options.release ? "`--release`" : variant != "" ? "a sanitizer" : test_bench ? "`--bench`" : "`-g`")
	} else if variant != "" && !path_exists(fmt.tprintf("%s/runtime/%s", dir, variant)) {
		missing = fmt.tprintf("the kit at %s has no %s runtime, as it was built with `--no-sanitizers`", dir, variant)
	}
	if missing == "" do return true
	fmt.eprintfln("sloppy: %s, so this builds through C, as `--backend c` does, which takes longer and needs clang. `compiler/kit/build.sh` builds the kit in a checkout of the compiler; SLOPPY_BACKEND=c chooses C without this note.", missing)
	return false
}

// The kit's directory: SLOPPY_KIT, or `kit/` beside the compiler, or `../lib/sloppy/kit` from it, as an install has it. "" if there's none.
find_kit :: proc() -> string {
	if named := os.get_env("SLOPPY_KIT", context.temp_allocator); named != "" {
		whole, err := absolute_path(named)
		return err == nil ? whole : named
	}
	// This is the file itself, from /proc/self/exe: a link to the compiler, as `~/.local/bin/sloppy` may be, has its kit beside what it links to.
	self, err := os.get_executable_path(context.temp_allocator)
	if err != nil do return ""
	at := filepath.dir(self)
	for dir in ([]string{fmt.tprintf("%s/kit", at), fmt.tprintf("%s/../lib/sloppy/kit", at)}) {
		clean, _ := filepath.clean(dir)
		if path_is_dir(clean) do return clean
	}
	return ""
}
