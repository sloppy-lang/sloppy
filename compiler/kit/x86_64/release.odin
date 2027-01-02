package x86_64

import "core:c/libc"
import "core:os"
import "../../opt"

// The optimizer's passes before the code of a release is selected.
PASSES :: "inline,lower"

release_parts :: proc(module: ^opt.Lab_Module, paths: []cstring, release: ^opt.Lab_Release) -> opt.Problem {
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
		linked = opt.read_linked(others, min(threads, len(others)), EM_X86_64) or_return
		// Without bitcode, the kit's runtime object itself promises the
		// allocator names (kit/prepare/main.odin).
		marker := linked.data["sl_release_runtime.sloppy"]
		has_runtime ||= string(marker.bytes) == "\x01"
	} else if release != nil && release.other_count != 0 {
		return "missing link inputs"
	}
	passes := opt.passes_named(PASSES) or_return
	how := opt.Optimize{passes = passes, runtime = has_runtime, threads = threads, checked = opts.check}
	if linked != nil do how.needed, how.needed_data, how.data = opt.linked_needs, linked, opt.linked_data(linked)
	Output :: struct {paths: []cstring, threads: int, opts: Options}
	output := Output{paths, threads, opts}
	return opt.optimize_for(module, how, &output, proc(out: ^Output, program: ^opt.Program) -> opt.Problem {
		return write_parts(program.functions[:], out.paths, out.threads, out.opts)
	})
}
