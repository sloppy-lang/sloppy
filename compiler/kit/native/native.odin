// The kit's native.so: the writers of each processor's machine code, behind the
// entries in kit/lab.h. A processor's package has its instructions, its rules
// for calls and its frames, and kit/codegen what they share: a debug build's
// frame, a release's register allocation, and the object file.
package native

import "base:runtime"
import "core:fmt"
import "core:sync"
import "../../opt"
import "../arm64"
import "../codegen"
import "../x86_64"

// The module, names and paths are the caller's, until the entry returns.
// The optimizer's arenas and mapped link inputs live just as long. The
// library keeps nothing between two calls but which processor to write for,
// as lab_target was last told. The C library makes no difference.
Lab_Release :: opt.Lab_Release

@(private)
target := host()

host :: proc "contextless" () -> ^codegen.Machine {
	when ODIN_ARCH == .arm64 do return &arm64.MACHINE
	else do return &x86_64.MACHINE
}

@(export)
lab_release_passes :: proc "c" () -> cstring {return x86_64.PASSES}

@(export)
lab_target :: proc "c" (triple: cstring, error: [^]u8, capacity: uintptr) -> i32 {
	context = runtime.default_context()
	to: ^codegen.Machine
	switch string(triple) {
	case "": to = host()
	case "x86_64-linux-gnu", "x86_64-linux-musl": to = &x86_64.MACHINE
	case "aarch64-linux-gnu", "aarch64-linux-musl": to = &arm64.MACHINE
	case: return fail(error, capacity, "native", "unsupported target ", string(triple))
	}
	sync.atomic_store(&target, to)
	return 0
}

fail :: proc(error: [^]u8, capacity: uintptr, who, why: string, more := "") -> i32 {
	if error != nil && capacity > 0 {
		text := fmt.bprint(error[:capacity-1], who, ": ", why, more, sep = "")
		error[len(text)] = 0
	}
	return 1
}

// The counts in lab.h are unsigned. Check them before indexing the
// corresponding Odin slices, including when a size_t came in negative.
check_module :: proc(module: ^opt.Lab_Module, release: bool) -> opt.Problem {
	if module == nil || module.version != opt.LAB_VERSION || module.inst_size != size_of(opt.Lab_Inst) do return "incompatible LabModule ABI"
	if uint(len(module.functions)) > uint(max(u32)) || len(module.functions) != 0 && raw_data(module.functions) == nil do return "invalid function list"
	NEEDS_LLVM :: "a release with debug information needs LLVM"
	if release && len(module.types) != 0 do return NEEDS_LLVM
	for &f in module.functions {
		if !opt.lab_named(f.sig.name) do return "missing function name"
		if raw_data(f.code) == nil || len(f.code) == 0 || uint(len(f.code)) > 1<<16 do return fmt.aprintf("%s: invalid instruction list", f.sig.name)
		if f.sig.count > opt.LAB_MAX_PARAMS || !release && len(f.code)+int(f.sig.count) > 32768 {
			return fmt.aprintf("%s: argument or frame limit exceeded", f.sig.name)
		}
		if release && (f.file != nil || f.name != nil || f.lines != nil || f.names != nil || f.name_count != 0) do return NEEDS_LLVM
	}
	return nil
}

@(export)
lab_emit :: proc "c" (module: ^opt.Lab_Module, path: cstring, error: [^]u8, capacity: uintptr) -> i32 {
	context = runtime.default_context()
	arena: opt.Arena
	defer opt.arena_clear(&arena)
	context.allocator = opt.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	machine := sync.atomic_load(&target)
	if why, wrong := check_module(module, false).?; wrong do return fail(error, capacity, machine.name, why)
	if string(path) == "" do return fail(error, capacity, machine.name, "missing object path")
	if why, wrong := codegen.write_debug(machine, module.functions, path).?; wrong do return fail(error, capacity, machine.name, why)
	return 0
}

@(export)
lab_emit_release :: proc "c" (module: ^opt.Lab_Module, path: cstring, error: [^]u8, capacity: uintptr) -> i32 {
	paths := [1]cstring{path}
	return lab_emit_release_parts(module, raw_data(paths[:]), 1, nil, error, capacity)
}

@(export)
lab_emit_release_parts :: proc "c" (module: ^opt.Lab_Module, paths: [^]cstring, count: uintptr, cache: cstring, error: [^]u8, capacity: uintptr) -> i32 {
	return lab_emit_release_parts_with(module, paths, count, cache, nil, error, capacity)
}

@(export)
lab_emit_release_parts_with :: proc "c" (module: ^opt.Lab_Module, paths: [^]cstring, count: uintptr, cache: cstring, release: ^Lab_Release, error: [^]u8, capacity: uintptr) -> i32 {
	context = runtime.default_context()
	arena: opt.Arena
	defer opt.arena_clear(&arena)
	context.allocator = opt.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	machine := sync.atomic_load(&target)
	if machine.release_parts == nil do return fail(error, capacity, machine.name, "a release needs LLVM")
	if why, wrong := check_module(module, true).?; wrong do return fail(error, capacity, machine.name, why)
	if count == 0 || count > uintptr(max(u32)) || paths == nil do return fail(error, capacity, machine.name, "invalid object count or paths")
	if why, wrong := machine.release_parts(module, paths[:count], release).?; wrong do return fail(error, capacity, machine.name, why)
	return 0
}
