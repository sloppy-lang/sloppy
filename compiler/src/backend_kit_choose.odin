#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

// The commands `--backend` means something to.
backend_applies :: proc(command: string) -> bool {
	switch command {
	case "build", "run", "test", "debug", "check", "emit-c", "loops": return true
	}
	return false
}

backend_named :: proc(command, value: string, from := "`--backend`") -> Backend {
	if without_c() {
		// As it will be with the C generator gone: what's left to choose between.
		for name, b in BACKEND_NAMES do if b != .Default && b != .C && name == value do return b
		if value == "c" {
			fmt.eprintfln("sloppy: %s is `native` or `llvm`, and not `c`: there's no C path. Leave it out and a debug build is `native`'s, and `--release` `llvm`'s.", from)
		} else {
			fmt.eprintfln("sloppy: %s is `native` or `llvm`, and not `%s`. `sloppy help %s` says more.", from, value, command)
		}
		os.exit(2)
	}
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
// The lab's variables, set, choose as they always did. With SLOPPY_NO_C=1 (`without_c`), nothing takes the C path: what would is refused, as
// it will be once the C generator is gone, and each refusal says so in the words it will have then.
choose_backend :: proc(command: string, options: ^Options, watch: bool, runtime, plugin: ^string) {
	refuse :: proc(text: string, args: ..any) -> ! {
		fmt.eprintfln(text, ..args)
		os.exit(2)
	}
	no_c := without_c()
	if no_c && command == "emit-c" do refuse(NO_C_EMIT)
	if backend == .Default {
		if !backend_applies(command) do return
		said := os.get_env("SLOPPY_BACKEND", context.temp_allocator)
		if said != "" {
			backend = backend_named(command, said, "SLOPPY_BACKEND")
		} else if command != "check" && runtime^ == "" && plugin^ == "" && (strict_by_default(command, options) || no_c && strict_or_refused(command, options)) {
			backend = options.release ? .LLVM : .Native
			// The native writer writes x86-64 alone, so a debug build for AArch64, on it or as a target, is LLVM's, unoptimized, as `--backend llvm` writes one.
			if kit_target_arch(cross_target) != .X86_64 do backend = .LLVM
			backend_implied = true
		}
	} else {
		// What this run starts of itself gets the same: a project's packages, a watched program, a `--since` run.
		posix.setenv("SLOPPY_BACKEND", strings.clone_to_cstring(BACKEND_NAMES[backend]), true)
	}
	// Checking builds nothing, and is the same whichever writes the program. What it builds to answer a rule is built with the kit, where
	// there is one, unless C was asked for by name, which is how the C path's own is tested while there is one: see `rules_by_kit_to_check`.
	if command == "check" {
		rules_through_c = backend == .C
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
	if backend_implied && !no_c && !kit_has_what_it_takes(command, options) {
		// Nothing was asked for, and the kit that would build it isn't there, or was built without the part this needs: the C path, as before
		// the default was strict, said once. What this starts gets the C path too, and says nothing.
		backend, backend_implied = .Default, false
		posix.setenv("SLOPPY_BACKEND", "c", true)
		return
	}
	name := backend_said()
	switch command {
	case "emit-c": refuse("sloppy: `emit-c` prints the C that `--backend c` compiles, and %s writes no C.", name)
	case "loops": if backend == .Native do refuse("sloppy: `loops` reads what LLVM says as it optimizes a release build, which `--backend native` doesn't write. `--backend llvm` does.")
	}
	when !LAB_HOST {
		if no_c do refuse("sloppy: this compiler builds programs on Linux only, x86-64 and ARM64, for now, and this is %v %v. Here it checks them: `check`, `lint`, `fmt` and an editor's questions work as they do there.", ODIN_OS, ODIN_ARCH)
		refuse("sloppy: %s builds on Linux, x86-64 and ARM64, for now, and this is %v %v. `--backend c` builds here.", name, ODIN_OS, ODIN_ARCH)
	}
	// Another target, and `--static`, are built with what the kit beside the compiler holds for them, and the lab's variables name none.
	if cross_target != "" || options.static {
		if runtime^ != "" do refuse("sloppy: %s builds for another target, or `--static`, with the kit beside the compiler, and SLOPPY_LAB_IR_ONLY names a runtime for this machine.", name)
		kit := find_kit()
		if no_c && cross_target != "" && !kit_can_hold(cross_target) {
			refuse("sloppy: there's no kit for %s, so a program can't be built for it yet. A kit can hold a runtime for %s.", cross_target, kit_targets_said())
		}
		if no_c && kit == "" do refuse_no_kit(name, no_c)
		if no_c && cross_target != "" && kit_target_dir(kit, cross_target) == "" {
			refuse("sloppy: %s builds for %s with the kit's runtime for it, and the kit at %s has none%s. `compiler/kit/build.sh --target %s` prepares one, with zig.",
			       name, cross_target, kit, kit_targets_held(kit), cross_target)
		}
		if cross_target != "" && kit_target_dir(kit, cross_target) == "" {
			refuse("sloppy: %s builds for %s with the kit's runtime for it, and the kit%s has none. `compiler/kit/build.sh --target %s` prepares one, with zig; `--backend c` builds it with `zig cc`.",
			       name, cross_target, kit == "" ? "" : fmt.tprintf(" at %s", kit), cross_target)
		}
		if no_c && cross_target == "" && !kit_has_static(kit) {
			refuse("sloppy: %s links `--static` as the kit's runtime/link-static.txt says, and the kit at %s has none. `compiler/kit/build.sh` prepares it where this machine's C library has libc.a. `--target x86_64-linux-musl` is static too, with musl, where the kit has a runtime for it.",
			       name, kit)
		}
		if cross_target == "" && !kit_has_static(kit) {
			refuse("sloppy: %s links `--static` as the kit's runtime/link-static.txt says, and the kit%s has none. `compiler/kit/build.sh` prepares it where this machine's C library has libc.a; `--backend c` links it with clang.",
			       name, kit == "" ? "" : fmt.tprintf(" at %s", kit))
		}
		if backend == .Native && kit_target_arch(cross_target) != .X86_64 {
			refuse("sloppy: `--backend native` writes x86-64, and not %s. `--backend llvm` writes it, unoptimized without `--release`.", cross_target)
		}
	}
	when LAB_HOST_ARCH != .X86_64 do if backend == .Native && cross_target == "" {
		refuse("sloppy: `--backend native` writes x86-64, and this machine is %v. `--backend llvm` writes it, unoptimized without `--release`.", ODIN_ARCH)
	}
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
	if kit_dir == "" do refuse_no_kit(name, no_c)
	if older := kit_glibc_problem(kit_dir); older != "" {
		refuse("sloppy: %s: %s %s%s", name, older, KIT_GLIBC_FROM, no_c ? "" : " `--backend c` builds it with clang.")
	}
	kit_beside = true
	runtime^ = aprintf("%s/runtime", kit_dir)
	plugin^ = aprintf("%s/%s", kit_dir, writer)
	if cross_target != "" {
		// The writer is the same for every target, and told which it writes for. What runs while this builds is built with this machine's runtime.
		lab_target = {triple = cross_target, arch = kit_target_arch(cross_target), dir = kit_target_dir(kit_dir, cross_target), host_runtime = runtime^, host_plugin = plugin^}
		runtime^ = aprintf("%s/runtime", lab_target.dir)
	}
	lab_static = options.static
	if !path_exists(fmt.tprintf("%s/runtime.id", runtime^)) {
		refuse("sloppy: the kit at %s has no runtime, or one that isn't finished. `compiler/kit/build.sh` prepares it%s.", kit_dir, no_c ? "" : ", and `--backend c` builds without it")
	}
	if !path_exists(plugin^) {
		refuse("sloppy: the kit at %s has no %s, which %s writes with. `compiler/kit/build.sh` builds it, and needs `llvm-config` for llvm.so.", kit_dir, filepath.base(plugin^), name)
	}
	// A kit built without the sanitizers' runtimes, as a release's is, says so, rather than that it's out of date.
	if (options.sanitize || options.tsan) && cross_target == "" {
		variant := options.tsan ? "tsan" : "asan"
		if !path_exists(fmt.tprintf("%s/%s", runtime^, variant)) {
			refuse("sloppy: %s: %s %s%s", name, kit_no_sanitizer(kit_dir, variant), KIT_SANITIZERS_FROM, no_c ? "" : " `--backend c` builds it with clang's sanitizers.")
		}
	}
	// `--release`, `-g` and the sanitizers write with LLVM, whatever writes a plain debug build.
	// `debug` builds with `-g`, which isn't set yet.
	if (options.release || options.symbols || command == "debug" || options.sanitize || options.tsan || test_bench || lab_target.arch != .X86_64) && !path_exists(fmt.tprintf("%s/llvm.so", kit_dir)) {
		refuse("sloppy: the kit at %s has no llvm.so, which %s builds with. `compiler/kit/build.sh` builds it where there's `llvm-config`.", kit_dir,
		       options.release ? "`--release`" : options.symbols ? "`-g`" : command == "debug" ? "`debug`" : test_bench ? "`--bench`" : lab_target.arch != .X86_64 ? fmt.tprintf("`--target %s`", lab_target.triple) : "a sanitizer")
	}
}

// That there's no kit beside the compiler, where `find_kit` looks, and what to do.
@(private = "file")
refuse_no_kit :: proc(name: string, no_c: bool) -> ! {
	self, _ := os.get_executable_path(context.temp_allocator)
	at := filepath.dir(self)
	installed, _ := filepath.clean(fmt.tprintf("%s/../lib/sloppy/kit", at), context.temp_allocator)
	if no_c {
		fmt.eprintfln("sloppy: a build needs the kit, the writers and the runtime prepared for this machine, and there's none beside the compiler: not in %s/kit, nor in %s. In a checkout of the compiler, `compiler/kit/build.sh` builds it into compiler/build/kit, and SLOPPY_KIT names one elsewhere.",
		              at, installed)
	} else {
		fmt.eprintfln("sloppy: %s builds with the kit, the writers and the runtime prepared for this machine, and there's none beside the compiler: not in %s/kit, nor in %s. In a checkout of the compiler, `compiler/kit/build.sh` builds it into compiler/build/kit; SLOPPY_KIT names one elsewhere, and `--backend c` builds without one.",
		              name, at, installed)
	}
	os.exit(2)
}

// Whether a build given no backend can be strict, by how it was asked for: on Linux, and a command that builds a program through a
// writer. `emit-c` prints C, so it's the C path's. Another target, or `--static`, is strict where
// the kit beside the compiler has it (kit/TRIPLE, runtime/link-static.txt), and the C path's otherwise, without a word, as before there were any.
strict_by_default :: proc(command: string, options: ^Options) -> bool {
	when !LAB_HOST do return false
	if command == "emit-c" do return false
	if cross_target == "" && !options.static do return true
	if command != "build" || options.sanitize || options.tsan || cross_target != "" && options.static do return false
	kit := find_kit()
	return cross_target != "" ? kit_target_dir(kit, cross_target) != "" : kit_has_static(kit)
}

// With SLOPPY_NO_C=1, whether a build given no backend that `strict_by_default` would have sent through C is to be built strictly, or refused by
// `choose_backend` as one: true for all of them but `emit-c`, which is refused before, and what `main` refuses anyway as no build, which is left to
// it. `--static` with `--tsan` is refused here, as it is with `--sanitize`, where the C path linked it.
@(private = "file")
strict_or_refused :: proc(command: string, options: ^Options) -> bool {
	if options.static && cross_target == "" && command == "build" && options.tsan && !options.sanitize {
		fmt.eprintln("sloppy: `--static` doesn't go with `--tsan`, as it doesn't with `--sanitize`: a sanitizer's runtime isn't linked statically.")
		os.exit(2)
	}
	if options.static && (command != "build" || options.sanitize) do return false
	if cross_target != "" && (command != "build" || options.sanitize || options.tsan || options.static || !slice.contains(TARGETS, cross_target)) do return false
	return true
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
	llvm := options.release || options.symbols || options.sanitize || options.tsan || test_bench || command == "debug" || kit_target_arch(cross_target) != .X86_64
	variant := options.tsan ? "tsan" : options.sanitize ? "asan" : ""
	if dir != "" {
		if older := kit_glibc_problem(dir); older != "" {
			// As with the sanitizers: through C where there's a C compiler, and said plainly where there isn't.
			if os.get_env("SLOPPY_CC", context.temp_allocator) == "" && !on_path("clang") {
				fmt.eprintfln("sloppy: %s %s Through C, clang would build it, and there's no clang on the PATH. %s", older, KIT_GLIBC_FROM, KIT_CLANG_FROM)
				os.exit(2)
			}
			fmt.eprintfln("sloppy: %s %s So this builds through C, as `--backend c` does, which takes longer. SLOPPY_BACKEND=c chooses C without this note.", older, KIT_GLIBC_FROM)
			return false
		}
	}
	if dir == "" {
		missing = "there's no kit beside the compiler"
	} else if !path_exists(fmt.tprintf("%s/native.so", dir)) && !llvm {
		missing = fmt.tprintf("the kit at %s has no native.so", dir)
	} else if llvm && !path_exists(fmt.tprintf("%s/llvm.so", dir)) {
		missing = fmt.tprintf("the kit at %s has no llvm.so, which %s writes with, as it was built without `llvm-config`", dir,
		                      options.release ? "`--release`" : variant != "" ? "a sanitizer" : test_bench ? "`--bench`" : cross_target != "" ? fmt.tprintf("`--target %s`", cross_target) : "`-g`")
	} else if variant != "" && !path_exists(fmt.tprintf("%s/runtime/%s", dir, variant)) {
		// A release's kit has no sanitizers' runtimes. Through C, clang's sanitizers build it; without a C compiler that would only fail later,
		// saying the program's C needs one, which isn't what's missing.
		if os.get_env("SLOPPY_CC", context.temp_allocator) == "" && !on_path("clang") {
			fmt.eprintfln("sloppy: %s Through C, clang's sanitizers would build it, and there's no clang on the PATH. %s %s", kit_no_sanitizer(dir, variant),
			              KIT_CLANG_FROM, KIT_SANITIZERS_FROM)
			os.exit(2)
		}
		fmt.eprintfln("sloppy: %s So this builds through C, with clang's sanitizers, as `--backend c` does. %s SLOPPY_BACKEND=c chooses C without this note.",
		              kit_no_sanitizer(dir, variant), KIT_SANITIZERS_FROM)
		return false
	}
	if missing == "" do return true
	fmt.eprintfln("sloppy: %s, so this builds through C, as `--backend c` does, which takes longer and needs clang. `compiler/kit/build.sh` builds the kit in a checkout of the compiler; SLOPPY_BACKEND=c chooses C without this note.", missing)
	return false
}

// Where a kit for an older glibc comes from.
KIT_GLIBC_FROM :: "A kit built on this machine, from the compiler's source at the commit `sloppy version` names, by `compiler/kit/build.sh`, works here, and SLOPPY_KIT names it."

// Whether this machine's glibc is older than the one the kit was built with, which kit/build.sh writes in its `glibc`: its writers and runtime
// need that one or newer, and without this the loader would say so of llvm.so, or the link of a missing symbol. A sentence saying so, or "" where
// it's as new, or either isn't known (a kit from before the file, or a C library that isn't glibc).
kit_glibc_problem :: proc(dir: string) -> string {
	data, err := os.read_entire_file(fmt.tprintf("%s/glibc", dir), context.temp_allocator)
	if err != nil do return ""
	needs := strings.trim_space(string(data))
	buf: [64]u8
	// _CS_GNU_LIBC_VERSION, "glibc 2.44"; musl knows no such name.
	n := posix.confstr(posix.CS(2), raw_data(buf[:]), len(buf))
	if n == 0 || int(n) > len(buf) do return ""
	has := strings.trim_prefix(string(cstring(raw_data(buf[:]))), "glibc ")
	if !glibc_older(has, needs) do return ""
	return fmt.tprintf("the kit at %s was built with glibc %s, and its writers and the programs it builds need that or newer, and this machine has glibc %s.", dir, needs, has)
}

// Whether glibc version `a` is older than `b`, number by number: 2.9 before 2.36.
@(private = "file")
glibc_older :: proc(a, b: string) -> bool {
	x, y := strings.split(a, ".", context.temp_allocator), strings.split(b, ".", context.temp_allocator)
	for i in 0 ..< max(len(x), len(y)) {
		p, q := 0, 0
		if i < len(x) do p, _ = strconv.parse_int(x[i])
		if i < len(y) do q, _ = strconv.parse_int(y[i])
		if p != q do return p < q
	}
	return false
}

// Where a kit with the sanitizers' runtimes comes from, which a release's kit leaves out.
KIT_SANITIZERS_FROM :: "A kit with them is built from the compiler's source, at the commit `sloppy version` names, by `compiler/kit/build.sh`, and SLOPPY_KIT names it."

// That the kit has no runtime for `--sanitize` (asan) or `--tsan` (tsan), as a sentence.
@(private = "file")
kit_no_sanitizer :: proc(dir, variant: string) -> string {
	return fmt.tprintf("%s builds with the kit's %s runtime, and the kit at %s has none: it was built without the sanitizers' runtimes, as a release's kit is.",
	                   variant == "tsan" ? "`--tsan`" : "`--sanitize`", variant == "tsan" ? "TSan" : "ASan", dir)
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

// With SLOPPY_NO_C=1, where a command would go on through C, past everything `choose_backend` refuses: nothing should come here then, and what
// does is said, as a gap in what the switch covers, before the C generator starts.
refuse_c_path :: proc(command: string) {
	if !without_c() do return
	fmt.eprintfln("sloppy: `%s` would go on through C here, and %s=1 leaves it no C path.", command, NO_C_VARIABLE)
	os.exit(2)
}
