package x86_64

import "base:runtime"
import "core:c/libc"
import "core:fmt"
import "core:os"
import "../../opt"

// kit/lab.h. The module, names and paths are the caller's, until the
// entry returns. The optimizer's arenas and mapped link inputs live just
// as long. Don't keep state in the library, even for the target: the two
// C libraries use the same instructions, ABI and relocations.
Lab_Release :: opt.Lab_Release

@(export)
lab_release_passes :: proc "c" () -> cstring {return "inline,lower,choose"}

@(export)
lab_target :: proc "c" (triple: cstring, error: [^]u8, capacity: uintptr) -> i32 {
	context = runtime.default_context()
	name := string(triple)
	if name == "" && ODIN_ARCH == .amd64 || name == "x86_64-linux-gnu" || name == "x86_64-linux-musl" do return 0
	return fail(error, capacity, "unsupported target ", name == "" ? "host" : name)
}

fail :: proc(error: [^]u8, capacity: uintptr, why: string, more := "") -> i32 {
	if error != nil && capacity > 0 {
		text := fmt.bprint(error[:capacity-1], "x86-64: ", why, more, sep = "")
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
	if why, wrong := check_module(module, true).?; wrong do return fail(error, capacity, why)
	if count == 0 || count > uintptr(max(u32)) || paths == nil do return fail(error, capacity, "invalid object count or paths")
	if why, wrong := release_parts(module, paths[:count], release).?; wrong do return fail(error, capacity, why)
	return 0
}

release_parts :: proc(module: ^opt.Lab_Module, paths: []cstring, release: ^Lab_Release) -> opt.Problem {
	given := make(map[string]struct{}, len(paths))
	for path in paths {
		name := string(path)
		if name == "" || name in given do return "missing or repeated object path"
		given[name] = {}
	}
	opts := Options{layout = true, registers = GENERAL | FLOATING | bit(AX)}
	check := string(libc.getenv("LAB_OPT_CHECK"))
	opts.check = check != "" && check != "0"
	if layout := libc.getenv("LAB_X64_LAYOUT"); layout != nil {
		if layout != "input" do return "LAB_X64_LAYOUT takes 'input'"
		opts.layout = false
	}
	if regs := libc.getenv("LAB_X64_REGS"); regs != nil {
		switch string(regs) {
		case "0": opts.registers = 0
		case "few": opts.registers = bit(DI) | bit(BX) | bit(XMM0)
		case: return "LAB_X64_REGS takes '0' or 'few'"
		}
	}
	threads := max(os.get_processor_core_count(), 1)
	if text := libc.getenv("LAB_X64_THREADS"); text != nil {
		BAD :: "LAB_X64_THREADS takes a positive number"
		threads = 0
		for c in string(text) {
			if c < '0' || c > '9' do return BAD
			threads = threads*10 + int(c-'0')
			if threads > int(max(u32)) do return BAD
		}
		if threads == 0 do return BAD
	}
	threads = min(threads, len(paths))
	// Without a complete list of link inputs, any function can be a root.
	linked: ^opt.Linked
	defer if linked != nil do opt.linked_clear(linked)
	has_runtime := release != nil && string(release.runtime) != ""
	if release != nil && release.others != nil {
		if release.other_count > uintptr(max(u32)) do return "invalid link input count"
		others := make([]string, release.other_count)
		for &other, i in others {
			other = string(release.others[i])
			if other == "" do return "missing link input path"
		}
		linked = opt.read_linked(others, min(threads, len(others)), 62) or_return // EM_X86_64
		// Without bitcode, the kit's runtime object itself promises the
		// allocator names (kit/prepare/main.odin).
		marker := linked.data["sl_release_runtime.sloppy"]
		has_runtime ||= string(marker.bytes) == "\x01"
	} else if release != nil && release.other_count != 0 {
		return "missing link inputs"
	}
	passes := opt.passes_named(string(lab_release_passes())) or_return
	how := opt.Optimize{passes = passes, runtime = has_runtime, threads = threads, checked = opts.check}
	if linked != nil do how.needed, how.needed_data, how.data = opt.linked_needs, linked, opt.linked_data(linked)
	Output :: struct {paths: []cstring, threads: int, opts: Options}
	output := Output{paths, threads, opts}
	return opt.optimize_for(module, how, &output, proc(out: ^Output, program: ^opt.Program) -> opt.Problem {
		return write_parts(program.functions[:], out.paths, out.threads, out.opts)
	})
}
