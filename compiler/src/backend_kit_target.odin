#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"

// A build for another target than this machine, `--target TRIPLE`, which a kit can hold besides this machine's: kit/TRIPLE/, made by
// `compiler/kit/build.sh --target TRIPLE` with a zig that's there (backend_kit_make.odin). It has
//
//   runtime/    the runtime and the libraries' C compiled for the target, as runtime/ is for this machine, with the target's C library, its
//               startup files and compiler builtins, the link recipe that names them, and libc.names, what the C library defines
//   include/    the C library's headers for the target, which a package's own C is prepared with
//
// The writers are the kit's own, for every target: LLVM writes any of them, and the native writer x86-64 only, so a debug build for AArch64
// is LLVM's, unoptimized, as `--backend llvm` writes one (see choose_backend). What a build runs while it builds, a rule's or a `comptime`
// evaluator, is built for this machine, with this machine's kit.
//
// A musl target is linked statically, and a glibc one dynamically against the stubs zig made of its glibc.
// `--static` isn't a target: it's this machine's kit linked as runtime/link-static.txt says.

Kit_Target :: struct {
	triple:  string,
	arch:    Lab_Arch,
	headers: [4]string, // the directories zig has the C library's headers in, in the order that it looks through them
	loader:  string, // of a program that's linked with the C library's shared objects, as a glibc one is
}

// The targets a kit can hold.
@(rodata)
KIT_TARGETS := [?]Kit_Target {
	{"x86_64-linux-musl", .X86_64, {"x86_64-linux-musl", "generic-musl", "x86-linux-any", "any-linux-any"}, ""},
	{"aarch64-linux-musl", .AArch64, {"aarch64-linux-musl", "generic-musl", "aarch64-linux-any", "any-linux-any"}, ""},
	{"x86_64-linux-gnu", .X86_64, {"x86-linux-gnu", "generic-glibc", "x86-linux-any", "any-linux-any"}, "/lib64/ld-linux-x86-64.so.2"},
	{"aarch64-linux-gnu", .AArch64, {"aarch64-linux-gnu", "generic-glibc", "aarch64-linux-any", "any-linux-any"}, "/lib/ld-linux-aarch64.so.1"},
}

// The oldest glibc that runs what's built for a glibc target. kit/libs.sh and kit/gooey.sh build for the same one.
KIT_GLIBC :: "2.31"

// The kit's directory for `triple`, when the kit holds a runtime for it, or "".
kit_target_dir :: proc(kit, triple: string) -> string {
	if kit == "" do return ""
	for t in KIT_TARGETS do if t.triple == triple {
		dir := fmt.tprintf("%s/%s", kit, triple)
		if path_exists(fmt.tprintf("%s/runtime/runtime.id", dir)) do return dir
	}
	return ""
}

// Whether a kit can hold a runtime for `triple` at all: one of KIT_TARGETS.
kit_can_hold :: proc(triple: string) -> bool {
	for t in KIT_TARGETS do if t.triple == triple do return true
	return false
}

// The targets a kit can hold, as a message lists them: "x86_64-linux-musl, aarch64-linux-musl, x86_64-linux-gnu and aarch64-linux-gnu".
kit_targets_said :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	for t, i in KIT_TARGETS {
		if i > 0 do strings.write_string(&b, i == len(KIT_TARGETS) - 1 ? " and " : ", ")
		strings.write_string(&b, t.triple)
	}
	return strings.to_string(b)
}

// Which of them the kit holds, as the end of a sentence about one it doesn't: ": it has one for aarch64-linux-gnu", or "" where it holds none.
kit_targets_held :: proc(kit: string) -> string {
	held := make([dynamic]string, context.temp_allocator)
	for t in KIT_TARGETS do if kit_target_dir(kit, t.triple) != "" do append(&held, t.triple)
	if len(held) == 0 do return ""
	if len(held) == 1 do return fmt.tprintf(": it has one for %s", held[0])
	return fmt.tprintf(": it has them for %s and %s", strings.join(held[:len(held) - 1], ", ", context.temp_allocator), held[len(held) - 1])
}

// What a build is for where nothing said, on a machine a program can't be linked for as it is: one without its C library's development files or
// GCC's startup files, as an image with only the compiler has none. The kit's musl runtime for this architecture needs neither, and what it
// makes is one static file that runs on any Linux of it, this one too. So `build`, `run` and `test` use that there, and so does what a build
// runs while it builds. No triple where this machine links its own programs, or the kit holds no such runtime.
kit_own_target :: proc(kit: string) -> Lab_Target {
	when !LAB_HOST {
		return LAB_THIS_MACHINE
	} else {
		if kit == "" do return LAB_THIS_MACHINE
		if own, asked := kit_own_targets[kit]; asked do return own
		own := LAB_THIS_MACHINE
		triple := LAB_HOST_ARCH == .AArch64 ? "aarch64-linux-musl" : "x86_64-linux-musl"
		if dir := kit_target_dir(kit, triple); dir != "" && kit_cant_link_here(kit) {
			own = {triple = triple, arch = LAB_HOST_ARCH, dir = strings.clone(dir, os.heap_allocator()),
			       host_runtime = fmt.aprintf("%s/runtime", kit, allocator = os.heap_allocator()),
			       host_plugin  = fmt.aprintf("%s/%s", kit, path_exists(fmt.tprintf("%s/native.so", kit)) ? "native.so" : "llvm.so", allocator = os.heap_allocator())}
		}
		if kit_own_targets == nil do kit_own_targets = make(map[string]Lab_Target, os.heap_allocator())
		kit_own_targets[strings.clone(kit, os.heap_allocator())] = own
		return own
	}
}

@(private = "file")
kit_own_targets: map[string]Lab_Target

// Whether this machine lacks what the kit's own link recipe names of it. A recipe that names nothing by the words of a kit that's carried was
// made on this machine, for it.
@(private = "file")
kit_cant_link_here :: proc(kit: string) -> bool {
	text, err := os.read_entire_file(fmt.tprintf("%s/runtime/link.txt", kit), context.temp_allocator)
	if err != nil do return false
	_, problem := kit_link_lines(strings.split_lines(strings.trim_space(string(text)), context.temp_allocator), fmt.tprintf("%s/llvm.so", kit))
	return problem != ""
}

// Why a build that didn't ask for a target is for one, to end what's said when that's in the way: the kit's musl one (kit_own_target), or its glibc one, for
// a program with a window (kit_runs_gooey).
kit_target_why :: proc() -> string {
	return strings.has_suffix(lab_target.triple, "-gnu") ? KIT_DESKTOP_HERE : KIT_STATIC_HERE
}

@(private = "file")
KIT_DESKTOP_HERE :: "This compiler's kit was made without SDL, so a program with `import std/gooey` is built here with the kit's own SDL, and with only what the kit holds. A compiler and kit built here with install.sh, where SDL's development files and the library's own are, builds it for this machine."
@(private = "file")
KIT_STATIC_HERE :: "This machine has no C library to link with, so what's built here is static, with only what the kit holds. With the C library's development files and GCC's (`libc6-dev` and `gcc` on Debian and Ubuntu), and the library's own, it can be built for this machine."

// What libpq.a leaves to who links it, of the libraries a target's kit has where it was given them (kit/libs.sh).
@(rodata)
KIT_PQ_NEEDS := []string{"-lpgcommon_shlib", "-lpgport_shlib", "-lssl", "-lcrypto"}

// What pkg-config would say of these packages where a build is for a target whose kit has them all, as `link "pkg:libpq"` asks. The kit's
// headers for the target have theirs, so there's nothing to say of those.
kit_target_packages :: proc(names: []string) -> (flags: []string, held: bool) {
	if lab_target.triple == "" do return nil, false
	out := make([dynamic]string)
	for name in names {
		archive: string
		switch name {
		case "sqlite3":
			archive = "libsqlite3.a"
			append(&out, "-lsqlite3")
		case "libpq":
			archive = "libpq.a"
			append(&out, "-lpq")
			append(&out, ..KIT_PQ_NEEDS)
		case "openssl", "libssl":
			archive = "libssl.a"
			append(&out, "-lssl", "-lcrypto")
		case "libcrypto":
			archive = "libcrypto.a"
			append(&out, "-lcrypto")
		case:
			return nil, false
		}
		if !path_exists(fmt.tprintf("%s/runtime/%s", lab_target.dir, archive)) do return nil, false
	}
	return out[:], true
}

// This machine's, for "".
kit_target_arch :: proc(triple: string) -> Lab_Arch {
	for t in KIT_TARGETS do if t.triple == triple do return t.arch
	return LAB_HOST_ARCH
}

// Whether this machine's kit links statically: `--static`.
kit_has_static :: proc(kit: string) -> bool {
	return kit != "" && path_exists(fmt.tprintf("%s/runtime/link-static.txt", kit))
}

// The runtime's stamp names the target it was prepared for, so a runtime for one is never taken for another's.
lab_runtime_prefix :: proc() -> string {
	if lab_target.triple != "" do return fmt.tprintf("%s-v4", lab_target.triple)
	if lab_host_musl() do return LAB_HOST_ARCH == .AArch64 ? "linux-arm64-musl-v4" : "linux-amd64-musl-v4"
	return LAB_HOST_ARCH == .AArch64 ? "linux-arm64-v4" : "linux-amd64-v4"
}

// What a writer is told of the target, through its optional `lab_target` entry (kit/lab.h), each time it's loaded: the triple, or "" for
// this machine's. A writer without the entry writes x86-64 for Linux, which a musl target on x86-64 links as it is.
Lab_Target_Entry :: proc "c" (triple: cstring, error: [^]u8, capacity: uintptr) -> i32

lab_writer_target :: proc(entry: rawptr) -> string {
	if entry == nil {
		if lab_target.triple != "" && lab_target.arch != .X86_64 do return fmt.aprintf("this writer writes x86-64 only, and not %s", lab_target.triple)
		return ""
	}
	message: [256]u8
	if (Lab_Target_Entry(entry))(strings.clone_to_cstring(lab_target.triple, context.temp_allocator), raw_data(message[:]), len(message) - 1) != 0 {
		return strings.clone(string(cstring(raw_data(message[:]))))
	}
	return ""
}

// What's said where a target's kit leaves something out, because it needs one of this machine's libraries.
lab_target_lacks :: proc(name: string) -> string {
	if cross_target == "" do return fmt.tprintf("%s needs a library the kit for %s has none of. %s", name, lab_target.triple, kit_target_why())
	return fmt.tprintf("%s needs a library of this machine's, and the kit for %s has none of it: a build for another target links only what its kit holds", name, lab_target.triple)
}

// That a C file of std's isn't in the kit, which was made where it couldn't be compiled (Lab_IR_Lacks), or an archive, and what to do. A kit can have it for another
// target all the same: a release's is made with the OpenSSL of Ubuntu 22.04, which has no Argon2id, and a newer one for its static programs (kit/libs.sh).
kit_lacks :: proc(file: string) -> (not_there, help: string) {
	not_there = lab_target.triple == "" ? "isn't in this compiler's kit" : fmt.tprintf("isn't in the kit for %s", lab_target.triple)
	if file == KIT_GOOEY_C do return not_there, kit_lacks_gooey()
	if lab_target.triple != "" {
		if cross_target == "" do return not_there, kit_target_why()
		return not_there, fmt.tprintf("Prepare a kit that has it, with `KIT_LIBS=1 compiler/kit/build.sh --target %s`. A build for another target links only what its kit holds.", lab_target.triple)
	}
	for t in KIT_TARGETS do if t.arch == LAB_HOST_ARCH && kit_target_has(t.triple, file) {
		return not_there, fmt.tprintf("Build it with `--target %s`, whose part of the kit has it.", t.triple)
	}
	return not_there, "Install what it takes, then build the compiler and its kit here with install.sh."
}

// Whether the kit has that for a target.
@(private = "file")
kit_target_has :: proc(triple, file: string) -> bool {
	dir := kit_target_dir(kit_dir, triple)
	return dir != "" && kit_runtime_has(fmt.tprintf("%s/runtime", dir), file)
}

// Whether a kit's runtime has an archive, or what was made from a C file of std's.
kit_runtime_has :: proc(runtime, file: string) -> bool {
	if !lab_ir_compiled(file) do return path_exists(fmt.tprintf("%s/%s", runtime, file))
	prepared, _ := os.read_all_directory_by_path(fmt.tprintf("%s/%s", runtime, LAB_IR_STD), context.temp_allocator)
	for each in prepared {
		manifest, err := os.read_entire_file(fmt.tprintf("%s/manifest.txt", each.fullpath), context.temp_allocator)
		if err == nil && strings.contains(string(manifest), fmt.tprintf("\nsource\t%s\t", file)) do return !strings.contains(string(manifest), "\nlacks\t")
	}
	return false
}

// Gooey's C, which is the one thing of std's that the compiler knows more of than what it takes: see kit_lacks_gooey and kit_runs_gooey.
KIT_GOOEY_C :: STD_DIR + "/gooey.c"

// What to do about a program with a window where the kit can't build one. SDL opens the desktop's libraries while a program runs, which a static musl one
// can't, and this machine's kit has Gooey only if SDL was there when it was made, as it isn't for a release's. A glibc target's kit has an SDL of its own,
// where it was given one (kit/gooey.sh), as a release's was.
@(private = "file")
kit_lacks_gooey :: proc() -> string {
	triple := kit_gooey_triple(kit_target_arch(lab_target.triple))
	static := strings.has_suffix(lab_target.triple, "-musl") ? " A program with a window can't be static, as it opens the desktop's libraries while it runs." : ""
	if kit_target_has(triple, KIT_GOOEY_C) {
		return fmt.tprintf("Build it with `--target %s`, which puts SDL in it, for a Linux desktop with glibc 2.31 or newer.%s%s", triple, static, kit_cant_run_gooey)
	}
	if lab_target.triple == "" do return "Install SDL 3.4 or newer, SDL_ttf and libwayland-client, with their headers, then build the compiler and its kit here with install.sh."
	return fmt.tprintf("Prepare a kit that has it, with `KIT_GOOEY=1 compiler/kit/build.sh --target %s`.%s", triple, static)
}

@(private = "file")
kit_gooey_triple :: proc(arch: Lab_Arch) -> string {
	return arch == .AArch64 ? "aarch64-linux-gnu" : "x86_64-linux-gnu"
}

// Why `run`, `test` and `debug` didn't take that target by themselves, a sentence after a space, or "": see kit_runs_gooey.
@(private = "file")
kit_cant_run_gooey: string

// `run`, `test` and `debug` of a program that uses Gooey, with a kit that has it only for its glibc target, as a release's has: the program is built for
// that, since it's run here and nowhere else, whatever it has in it. `build` makes a file to keep, and is told to say what for. It's asked once the program
// is walked, as one that imports Gooey and reaches nothing of it is built for this machine as any other is.
//
// Only where the program would start: on glibc 2.31 or newer, with the desktop's libwayland-client. Elsewhere the build goes on as it was, and if it needs
// Gooey, kit_lacks_gooey says why it can't be had.
kit_runs_gooey :: proc(command: string, options: Options, runtime: ^string) {
	when LAB_HOST {
		if command != "run" && command != "test" && command != "debug" do return
		if !kit_beside || cross_target != "" || options.sanitize || options.tsan || !c.libraries_imported["gooey"] do return
		reached := false
		for inst in c.walked do if inst.f.library == "gooey" {
			reached = true
			break
		}
		triple := kit_gooey_triple(LAB_HOST_ARCH)
		if !reached || !kit_target_has(triple, KIT_GOOEY_C) || kit_runtime_has(runtime^, KIT_GOOEY_C) do return
		if has := machine_glibc(); has == "" || glibc_older(has, KIT_GLIBC) {
			kit_cant_run_gooey = fmt.aprintf(" `sloppy %s` does that by itself where it can run the program, and this machine %s.", command,
			                                 has == "" ? "has no glibc" : fmt.tprintf("has glibc %s", has))
			return
		}
		if posix.dlopen("libwayland-client.so.0", {.LAZY}) == nil {
			kit_cant_run_gooey = fmt.aprintf(" `sloppy %s` does that by itself where it can run the program, which takes libwayland-client, as a desktop has, and this machine has none. It's `libwayland-client0` on Debian and Ubuntu.", command)
			return
		}
		lab_target = {triple = triple, arch = LAB_HOST_ARCH, dir = strings.clone(kit_target_dir(kit_dir, triple)), host_runtime = aprintf("%s/runtime", kit_dir), host_plugin = options.lab_plugin}
		runtime^ = aprintf("%s/runtime", lab_target.dir)
	}
}

// What a package's own C is compiled for the target with, after the flags it's always prepared with: the kit's runtime/cflags.txt, which
// names the target and the kit's headers for it (backend_kit_make.odin), with @INCLUDE@ the kit's include/. For this machine, nothing.
lab_ir_target_flags :: proc() -> (flags: []string, problem: string) {
	if lab_target.triple == "" do return nil, ""
	path := fmt.tprintf("%s/runtime/cflags.txt", lab_target.dir)
	text, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return nil, fmt.aprintf("the kit for %s has no runtime/cflags.txt" + KIT_AGAIN, lab_target.triple)
	out := make([dynamic]string)
	for line in strings.split_lines(strings.trim_space(string(text)), context.temp_allocator) {
		with, _ := strings.replace_all(line, "@INCLUDE@", fmt.tprintf("%s/include", lab_target.dir))
		append(&out, strings.clone(with))
	}
	return out[:], ""
}
