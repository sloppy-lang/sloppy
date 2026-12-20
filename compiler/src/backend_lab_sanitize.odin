#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:strings"

// `--sanitize` and `--tsan` in a strict build.
//
// The program's code goes through the LLVM writer, at -O1 with AddressSanitizer or ThreadSanitizer last in its pipeline, in the
// parts a debug build in LLVM would have (`lab_emit_asan_parts`, `lab_emit_tsan_parts`). The LLVM writer is llvm.so beside
// SLOPPY_LAB_PLUGIN, whichever writer that names. What it links is a runtime of its own: prepare29.py `--sanitizers asan,tsan`
// prepares the kit's runtime again as asan/ and tsan/, every object compiled with the sanitizer as a stock build compiles it,
// with compiler-rt's archives and a link recipe of `clang -fsanitize=...`, so nothing here runs clang. A package's own C is
// prepared for it in that runtime's packages/ (prepare31.py `--sanitize`). Each variant has its own manifest and stamps, so
// what's kept is kept by its contents as a plain build's is, and never shared with a plain build or the other sanitizer's.
//
// A build-time evaluator a sanitized build asks for is built plain, as stock builds a rule program.
lab_sanitizer: string // "address", "thread", or "" for none: set from `--sanitize` and `--tsan`

// A test program with a `sim test` in it, whose runtime and libraries are compiled with the simulation (-DSL_SIM) as stock compiles them for one:
// the kit's sim/, or asan-sim/ or tsan-sim/ with a sanitizer, which also have runtime/any.c as any.o. Set for a test build, and never for an
// evaluator it asks for, which is built plain.
lab_sim: bool

// The variant of the kit a build reads, sim/ or a sanitizer's, if it reads one.
lab_kit_variant :: proc() -> string {
	if lab_sanitizer != "" do return fmt.tprintf("%s%s", lab_sanitizer == "thread" ? "tsan" : "asan", lab_sim ? "-sim" : "")
	return lab_sim ? "sim" : ""
}

// The variant of the kit a sanitized build or one with a `sim test` reads, and the writer it uses: a sanitized build's is the LLVM writer.
lab_sanitized_kit :: proc(runtime, plugin: string) -> (variant, writer, problem: string) {
	kind := lab_kit_variant()
	variant = fmt.aprintf("%s/%s", runtime, kind)
	writer = plugin
	if !path_exists(fmt.tprintf("%s/runtime.id", variant)) {
		if lab_sanitizer == "" do return variant, writer, fmt.aprintf("unsupported: a `sim test` needs the kit's runtime with the simulation, %s; `compiler/kit/build.sh` builds it, as does prepare29.py", variant)
		return variant, writer, fmt.aprintf("unsupported: %s needs the kit's sanitized runtime %s; run prepare29.py with --sanitizers %s", lab_sanitizer == "thread" ? "--tsan" : "--sanitize", variant, kind)
	}
	// The kit's manifest names the variant's, so the kit's digest is the whole kit's: a variant prepared again without it is out of step.
	kit_manifest, kit_err := os.read_entire_file(fmt.tprintf("%s/artifacts.sha256", runtime), context.temp_allocator)
	own_manifest, own_err := os.read_entire_file(fmt.tprintf("%s/artifacts.sha256", variant), context.temp_allocator)
	if kit_err != nil || own_err != nil || !strings.contains(string(kit_manifest), fmt.tprintf("%s/artifacts.sha256 %s\n", kind, sha256_hex(own_manifest))) {
		return variant, writer, fmt.aprintf("missing or stale %s runtime %s; run prepare29.py with --sanitizers %s", lab_sanitizer != "" ? "sanitized" : "simulated", variant, kind)
	}
	if lab_sanitizer == "" do return variant, writer, ""
	dir := "."
	if slash := strings.last_index_byte(plugin, '/'); slash >= 0 do dir = plugin[:slash]
	writer = fmt.aprintf("%s/llvm.so", dir)
	flag := lab_sanitizer == "thread" ? "--tsan" : "--sanitize"
	if !path_exists(writer) do return variant, writer, fmt.aprintf("unsupported: %s needs the LLVM writer, %s, beside SLOPPY_LAB_PLUGIN", flag, writer)
	entry := lab_sanitizer == "thread" ? cstring("lab_emit_tsan_parts") : cstring("lab_emit_asan_parts")
	if !lab_release_parts_entry(writer, entry) do return variant, writer, fmt.aprintf("unsupported: %s needs a writer with %s; %s has none", flag, entry, writer)
	return variant, writer, ""
}

// The writer's entry for a sanitized build's parts.
lab_sanitized_entry :: proc() -> cstring {
	return lab_sanitizer == "thread" ? "lab_emit_tsan_parts" : "lab_emit_asan_parts"
}

// What a sanitized runtime's link recipe names in the kit, compiler-rt's archives and their symbol lists, as @RUNTIME@/NAME, alone
// or as an option's value (`--dynamic-list=@RUNTIME@/NAME`): the runtime's directory, wherever the kit is. Anything else is as written.
lab_link_argument :: proc(line, runtime: string) -> (arg: string, ok: bool) {
	PLACE :: "@RUNTIME@/"
	// Where a target's kit has what -lm and the like find (kit/prepare.py's target_recipe).
	if line == "-L@RUNTIME@" do return fmt.aprintf("-L%s", runtime), true
	at := strings.index(line, PLACE)
	if at < 0 do return line, true
	name := line[at + len(PLACE):]
	if at != 0 && !(strings.has_prefix(line, "--") && line[at - 1] == '=') do return "", false
	if name == "" || strings.contains_rune(name, '/') || strings.contains(name, "..") do return "", false
	return fmt.aprintf("%s%s/%s", line[:at], runtime, name), true
}

// The flags a package's own C was prepared with for a sanitized runtime, after LAB_IR_PREPARED_FLAGS. Must equal SANITIZED in
// prepare31.py: stock's sanitizer flags, the UBSan checks a program's own C leaves out (see compile_linked in main.odin), and line tables.
@(rodata)
LAB_IR_PREPARED_ASAN := []string{"-fsanitize=address,undefined", "-fno-omit-frame-pointer", "-fno-sanitize-recover=undefined",
                                 "-fno-sanitize=alignment,null,pointer-overflow", "-g1"}
@(rodata)
LAB_IR_PREPARED_TSAN := []string{"-fsanitize=thread", "-fno-omit-frame-pointer", "-g1"}

// And with a `sim test`, -DSL_SIM after those, as stock compiles everything in such a program: prepare31.py `--sim`.
lab_ir_prepared_sanitized :: proc() -> []string {
	flags: []string
	switch lab_sanitizer {
	case "address": flags = LAB_IR_PREPARED_ASAN
	case "thread": flags = LAB_IR_PREPARED_TSAN
	}
	if !lab_sim do return flags
	with := make([dynamic]string, 0, len(flags) + 1, context.temp_allocator)
	append(&with, ..flags)
	append(&with, "-DSL_SIM")
	return with[:]
}

// SLOPPY_LAB_BREAK_RELEASE=NAME is for the lab alone: it shows that a sanitized build sees a lowering mistake. The first release
// in the function NAME, its symbol or FILE:LINE where it's declared, is made twice once the function is packed, after the verifier
// has checked it, as a lowering that released once too often would. The object is then freed while it's still owned, which ASan
// reports as a use after free or a double free. With `-NAME`, that release is left out instead, as a lowering that forgot one
// would: the object leaks, which SLOPPY_CHECK_LEAKS and LeakSanitizer report. Without the variable, nothing changes.
// The function's lines, and the instructions its names are of, move with its code.
lab_break_release :: proc(f: ^Lab_Function, code: []Lab_ABI_Inst, lines: [^]u32, names: []Lab_ABI_Name) -> ([]Lab_ABI_Inst, [^]u32) {
	wanted := os.get_env("SLOPPY_LAB_BREAK_RELEASE", context.temp_allocator)
	if wanted == "" do return code, lines
	leak := strings.has_prefix(wanted, "-")
	if leak do wanted = wanted[1:]
	name := f.name
	if wanted != name {
		file, _, line := strings.partition(wanted, ":")
		if f.file == "" || !strings.has_suffix(f.file, file) || line != fmt.tprint(f.line) do return code, lines
		name = fmt.tprintf("%s (%s)", wanted, f.name)
	}
	at := -1
	for ins, i in code {
		if ins.op == .Call && ins.callee != nil && ins.callee.name == "lab_release" {
			at = i
			break
		}
	}
	if at < 0 do return code, lines
	fmt.eprintfln("SLOPPY_LAB_BREAK_RELEASE: %s at instruction %d of %s", leak ? "leaving out the release" : "releasing twice", at, name)
	// Every instruction after `at` moves by `delta`, and so does every reference to one.
	delta := leak ? -1 : 1
	out := make([]Lab_ABI_Inst, len(code) + delta)
	moved :: proc(v: u16, at, delta: int) -> u16 {return int(v) > at ? u16(int(v) + delta) : v}
	for ins, i in code {
		if leak && i == at do continue
		dst := &out[i > at ? i + delta : i]
		dst^ = ins
		#partial switch ins.op {
		case .Arg: // a parameter's number
		case: dst.a, dst.b = moved(ins.a, at, delta), moved(ins.b, at, delta)
		}
		if ins.target != 0 || ins.op == .Jump do dst.target = moved(ins.target, at, delta)
		if ins.callee != nil {
			count := int(ins.callee.count)
			if count <= len(dst.few) {
				for k in 0 ..< count do dst.few[k] = ins.args[k]
				dst.args = raw_data(dst.few[:])
			} else {
				many := make([]u16, count)
				for k in 0 ..< count do many[k] = ins.args[k]
				dst.args = raw_data(many)
			}
			for k in 0 ..< count do dst.args[k] = moved(dst.args[k], at, delta)
		}
	}
	if !leak {
		out[at + 1] = out[at]
		out[at + 1].args = raw_data(out[at + 1].few[:])
	}
	for &name in names {
		name.value = moved(name.value, at, delta)
		for &m in name.more[:name.more_count] do m = moved(m, at, delta)
		for &m in name.gone[:name.gone_count] do m = moved(m, at, delta)
		if name.scope_last > 0 do name.scope_head, name.scope_last = moved(name.scope_head, at, delta), moved(name.scope_last, at, delta)
	}
	if lines == nil do return out, nil
	moved_lines := make([]u32, len(out))
	for i in 0 ..< len(code) {
		if leak && i == at do continue
		moved_lines[i > at ? i + delta : i] = lines[i]
	}
	if !leak do moved_lines[at + 1] = lines[at]
	return out, raw_data(moved_lines)
}
