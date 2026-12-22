#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:strings"

// A strict build for another target than this machine, `--target TRIPLE`, which a kit can hold besides this machine's: kit/TRIPLE/, made by
// `compiler/kit/build.sh --target TRIPLE` with a zig that's there (kit/prepare.py). It has
//
//   runtime/    the runtime and the libraries' C compiled for the target, as runtime/ is for this machine, with the target's C library, its
//               startup files and compiler builtins, the link recipe that names them, and libc.functions, what the C library defines
//   include/    the C library's headers for the target, which a package's own C is prepared with
//
// The writers are the kit's own, for every target: LLVM writes any of them, and the native writer x86-64 only, so a debug build for AArch64
// is LLVM's, unoptimized, as `--backend llvm` writes one (see choose_backend). What a build runs while it builds, a rule's or a `comptime`
// evaluator, is built for this machine, with this machine's kit.
//
// A musl target is linked statically, as stock's `zig cc` links it, and a glibc one dynamically against the stubs zig made of its glibc.
// `--static` isn't a target: it's this machine's kit linked as runtime/link-static.txt says, as stock's `-static-pie`.
// The targets a kit can hold, and their architecture. Must equal TARGETS in kit/prepare.py.
@(rodata)
KIT_TARGETS := [?]struct {
	triple: string,
	arch:   Lab_Arch,
}{{"x86_64-linux-musl", .X86_64}, {"aarch64-linux-musl", .AArch64}, {"aarch64-linux-gnu", .AArch64}}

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

// The targets a kit can hold, as a message lists them: "x86_64-linux-musl, aarch64-linux-musl and aarch64-linux-gnu".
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

// The libraries' kit stamp a target's kit leaves out, because they need one of this machine's libraries, as stock's `--target` can't link
// them either: what a build that imports one says.
lab_target_lacks :: proc(name: string) -> string {
	return fmt.tprintf("%s needs a library of this machine's, and the kit for %s has none of it, as `--backend c --target %s` can't link it either", name, lab_target.triple, lab_target.triple)
}

// What a package's own C is compiled for the target with, after the flags it's always prepared with: the kit's runtime/cflags.txt, which
// names the target and the kit's headers for it (kit/prepare.py), with @INCLUDE@ the kit's include/. For this machine, nothing.
lab_ir_target_flags :: proc() -> (flags: []string, problem: string) {
	if lab_target.triple == "" do return nil, ""
	path := fmt.tprintf("%s/runtime/cflags.txt", lab_target.dir)
	text, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return nil, fmt.aprintf("the kit for %s has no runtime/cflags.txt; run prepare29.py", lab_target.triple)
	out := make([dynamic]string)
	for line in strings.split_lines(strings.trim_space(string(text)), context.temp_allocator) {
		with, _ := strings.replace_all(line, "@INCLUDE@", fmt.tprintf("%s/include", lab_target.dir))
		append(&out, strings.clone(with))
	}
	return out[:], ""
}
