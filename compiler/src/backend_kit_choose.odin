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
	case "build", "run", "test", "debug", "check", "loops": return true
	}
	return false
}

backend_named :: proc(command, value: string, from := "`--backend`") -> Backend {
	for name, b in BACKEND_NAMES do if b != .Default && name == value do return b
	if value == "c" {
		fmt.eprintfln("sloppy: %s is `native` or `llvm`, and not `c`: there's no C path. Leave it out and a debug build is `native`'s, and `--release` `llvm`'s.", from)
	} else {
		fmt.eprintfln("sloppy: %s is `native` or `llvm`, and not `%s`. `sloppy help %s` says more.", from, value, command)
	}
	os.exit(2)
}

// What `--backend NAME`, or SLOPPY_BACKEND, asks of this command, checked against the rest of what it was given. Says what's wrong and exits.
// Sets where the build's runtime and writer are: `runtime^` and `plugin^`.
//
// With neither, it's the native writer for a debug build and LLVM for `--release`, as `--backend native` and `--backend llvm` would be. What the
// kit beside the compiler can't build is refused, saying what to do. SLOPPY_LAB_IR_ONLY, set, names the runtime in place of the kit's.
choose_backend :: proc(command: string, options: ^Options, watch: bool, runtime, plugin: ^string) {
	refuse :: proc(text: string, args: ..any) -> ! {
		fmt.eprintfln(text, ..args)
		os.exit(2)
	}
	if backend == .Default {
		if !backend_applies(command) do return
		said := os.get_env("SLOPPY_BACKEND", context.temp_allocator)
		if said != "" {
			backend = backend_named(command, said, "SLOPPY_BACKEND")
		} else if command != "check" && runtime^ == "" && builds_one(command, options) {
			// The writer must cover both the program and the evaluators that run here while it builds. An ARM64 kit has LLVM alone.
			backend = !options.release && LAB_HOST_ARCH == .X86_64 && kit_target_arch(cross_target) == .X86_64 ? .Native : .LLVM
			backend_implied = true
		}
	} else {
		// What this run starts of itself gets the same: a project's packages, a watched program, a `--since` run.
		posix.setenv("SLOPPY_BACKEND", strings.clone_to_cstring(BACKEND_NAMES[backend]), true)
	}
	// Checking builds nothing, and is the same whichever writes the program. What it builds to answer a rule is built with the kit, where
	// there is one: see `rules_by_kit_to_check`.
	if command == "check" {
		backend = .Default
		posix.unsetenv("SLOPPY_BACKEND")
		return
	}
	if backend == .Default do return
	name := backend_said()
	if command == "loops" && backend == .Native {
		refuse("sloppy: `loops` reads LLVM's optimization remarks. Use `--backend llvm` for this command.")
	}
	when !LAB_HOST {
		refuse("sloppy: this compiler builds programs on Linux only, x86-64 and ARM64, for now, and this is %v %v. Here it checks them: `check`, `lint`, `fmt` and an editor's questions work as they do there.", ODIN_OS, ODIN_ARCH)
	}
	// Another target, and `--static`, are built with what the kit beside the compiler holds for them, and the lab's variables name none.
	if cross_target != "" || options.static {
		if runtime^ != "" do refuse("sloppy: %s builds for another target, or `--static`, with the kit beside the compiler, and SLOPPY_LAB_IR_ONLY names a runtime for this machine.", name)
		kit := find_kit()
		if cross_target != "" && !kit_can_hold(cross_target) {
			refuse("sloppy: there's no kit for %s, so a program can't be built for it yet. A kit can hold a runtime for %s.", cross_target, kit_targets_said())
		}
		if kit == "" do refuse_no_kit()
		if cross_target != "" && kit_target_dir(kit, cross_target) == "" {
			refuse("sloppy: %s builds for %s with the kit's runtime for it, and the kit at %s has none%s. `compiler/kit/build.sh --target %s` prepares one, with zig.",
			       name, cross_target, kit, kit_targets_held(kit), cross_target)
		}
		if cross_target == "" && !kit_has_static(kit) && kit_own_target(kit).triple == "" {
			refuse("sloppy: %s links `--static` as the kit's runtime/link-static.txt says, and the kit at %s has none. `compiler/kit/build.sh` prepares it where this machine's C library has libc.a. `--target x86_64-linux-musl` is static too, with musl, where the kit has a runtime for it.",
			       name, kit)
		}
		if backend == .Native && cross_target != "" && kit_target_arch(cross_target) != .X86_64 {
			refuse("sloppy: `--backend native` writes x86-64, and not %s. `--backend llvm` writes it, unoptimized without `--release`.", cross_target)
		}
	}
	when LAB_HOST_ARCH != .X86_64 do if backend == .Native {
		refuse("sloppy: the kit on ARM64 has only `--backend llvm`, even when building for x86-64. Leave out `--backend native` here.")
	}
	needs_debug := options.symbols || command == "debug" || options.sanitize || options.tsan
	if backend == .Native && options.release && needs_debug {
		mode := command == "debug" ? "debug" : options.tsan ? "--tsan" : options.sanitize ? "--sanitize" : "-g"
		refuse("sloppy: `--backend native --release` can't write the debug information `%s` needs. Use `--backend llvm --release`.", mode)
	}
	ir_only_build = true
	// `--bench` measures an optimized build, which LLVM writes whichever backend was named.
	writer := backend == .Native && !test_bench ? "native.so" : "llvm.so"
	// The lab's runtime, when it names one, wins, and so does its writer: its tools pass `--backend` to builds they've given a kit.
	if runtime^ != "" {
		if plugin^ == "" || test_bench do plugin^ = aprintf("%s/%s", filepath.dir(runtime^), writer)
		return
	}
	kit_dir = find_kit()
	if kit_dir == "" do refuse_no_kit()
	if older := kit_glibc_problem(kit_dir); older != "" {
		refuse("sloppy: %s: %s %s", name, older, KIT_GLIBC_FROM)
	}
	kit_beside = true
	plugin^ = aprintf("%s/%s", kit_dir, writer)
	// `--static` too, there: it asks for one file that needs nothing, which is what this makes.
	if own := kit_own_target(kit_dir); cross_target == "" && own.triple != "" && !options.sanitize && !options.tsan {
		lab_target = own
		lab_target.host_plugin = plugin^ // what a build runs while it builds is written by the writer it's written by
		options.static = false
	}
	runtime^ = aprintf("%s/runtime", lab_target.triple != "" ? lab_target.dir : kit_dir)
	if cross_target != "" {
		// The writer is the same for every target, and told which it writes for. What runs while this builds is built with this machine's runtime.
		lab_target = {triple = cross_target, arch = kit_target_arch(cross_target), dir = kit_target_dir(kit_dir, cross_target), host_runtime = aprintf("%s/runtime", kit_dir), host_plugin = plugin^}
		runtime^ = aprintf("%s/runtime", lab_target.dir)
	}
	lab_static = options.static
	if !path_exists(fmt.tprintf("%s/runtime.id", runtime^)) {
		refuse("sloppy: the kit at %s has no runtime, or one that isn't finished. `compiler/kit/build.sh` prepares it.", kit_dir)
	}
	if !path_exists(plugin^) {
		if options.release && backend_implied && !test_bench && !needs_debug && lab_target.arch == .X86_64 && path_exists(fmt.tprintf("%s/native.so", kit_dir)) {
			refuse("sloppy: the kit at %s has no llvm.so, which `--release` uses by default. Use `--backend native --release` here, or build the kit with `compiler/kit/build.sh` where there's `llvm-config`.", kit_dir)
		}
		what := test_bench ? "`--bench`" : command == "loops" ? "`loops`" : name
		refuse("sloppy: the kit at %s has no %s, which %s writes with. `compiler/kit/build.sh` builds it, and needs `llvm-config` for llvm.so.", kit_dir, filepath.base(plugin^), what)
	}
	// A kit built without the sanitizers' runtimes, as a release's is, says so, rather than that it's out of date.
	if (options.sanitize || options.tsan) && cross_target == "" {
		variant := options.tsan ? "tsan" : "asan"
		if !path_exists(fmt.tprintf("%s/%s", runtime^, variant)) {
			refuse("sloppy: %s: %s %s", name, kit_no_sanitizer(kit_dir, variant), KIT_SANITIZERS_FROM)
		}
	}
	// `-g` and the sanitizers use LLVM even with the native debug writer selected. `debug` sets `-g` later.
	if needs_debug && !path_exists(fmt.tprintf("%s/llvm.so", kit_dir)) {
		refuse("sloppy: the kit at %s has no llvm.so, which %s builds with. `compiler/kit/build.sh` builds it where there's `llvm-config`.", kit_dir,
		       options.symbols ? "`-g`" : command == "debug" ? "`debug`" : "a sanitizer")
	}
}

// That there's no kit beside the compiler, where `find_kit` looks, and what to do.
@(private = "file")
refuse_no_kit :: proc() -> ! {
	self, _ := os.get_executable_path(context.temp_allocator)
	at := filepath.dir(self)
	installed, _ := filepath.clean(fmt.tprintf("%s/../lib/sloppy/kit", at), context.temp_allocator)
	fmt.eprintfln("sloppy: a build needs the kit, the writers and the runtime prepared for this machine, and there's none beside the compiler: not in %s/kit, nor in %s. In a checkout of the compiler, `compiler/kit/build.sh` builds it into compiler/build/kit, and SLOPPY_KIT names one elsewhere.",
	              at, installed)
	os.exit(2)
}

// Whether what was asked for is a build, to go on with or for `choose_backend` to refuse, rather than flags `main` refuses together as no
// build at all, which are left to it. `--static` with `--tsan` is refused here, as `main` refuses it with `--sanitize`.
@(private = "file")
builds_one :: proc(command: string, options: ^Options) -> bool {
	if options.static && cross_target == "" && command == "build" && options.tsan && !options.sanitize {
		fmt.eprintln("sloppy: `--static` doesn't go with `--tsan`, as it doesn't with `--sanitize`: a sanitizer's runtime isn't linked statically.")
		os.exit(2)
	}
	if options.static && (command != "build" || options.sanitize) do return false
	if cross_target != "" && (command != "build" || options.sanitize || options.tsan || options.static || !slice.contains(TARGETS, cross_target)) do return false
	return true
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
	has := machine_glibc()
	if has == "" || !glibc_older(has, needs) do return ""
	return fmt.tprintf("the kit at %s was built with glibc %s, and its writers and the programs it builds need that or newer, and this machine has glibc %s.", dir, needs, has)
}

// This machine's glibc, as "2.44", or "" where its C library isn't glibc.
machine_glibc :: proc() -> string {
	@(static) buf: [64]u8
	// _CS_GNU_LIBC_VERSION, "glibc 2.44"; musl knows no such name.
	n := posix.confstr(posix.CS(2), raw_data(buf[:]), len(buf))
	if n == 0 || int(n) > len(buf) do return ""
	return strings.trim_prefix(string(cstring(raw_data(buf[:]))), "glibc ")
}

// Whether glibc version `a` is older than `b`, number by number: 2.9 before 2.36.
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
