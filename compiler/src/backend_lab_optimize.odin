#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:slice"
import "core:sys/posix"
import "../opt"

// The lab can run the optimizer before a writer that takes packed modules.
// Native release runs its own passes and takes SSA directly.

// What the lab asks for, by these variables:
//
//	LAB_OPT=read              every function is read and written back before it's written as machine code
//	LAB_OPT=simplify,inline   and these passes of opt/passes.odin go over it in between, in this order. `read` can come first here too
//	LAB_OPT_CHECK=1           `check` goes over it after each of those, and what's written is read once more. What's wrong fails the build
//	LAB_OPT_LINES=drop        a module that has lines for a debugger goes through it too, without them. Otherwise it's left as it is
Lab_Optimize :: struct {
	passes:     string, // "" for nothing at all
	checked:    bool,
	drop_lines: bool,
}

lab_optimize_asked :: proc(release_writer: posix.Symbol_Table = nil) -> Lab_Optimize {
	passes := os.get_env("LAB_OPT", context.temp_allocator)
	if passes == "" do return {}
	when LAB_HOST {
		if release_writer != nil && posix.dlsym(release_writer, "lab_release_passes") != nil do return {}
	}
	checked := os.get_env("LAB_OPT_CHECK", context.temp_allocator)
	return {
		passes     = passes,
		checked    = checked != "" && checked != "0",
		drop_lines = os.get_env("LAB_OPT_LINES", context.temp_allocator) == "drop",
	}
}

// What the optimizer made of a module. It's there until `lab_optimize_end`, as the module points to it.
Lab_Optimized :: struct {
	any:    bool, // whether it went over it at all
	made:   opt.Optimized,
	linked: ^opt.Linked,
	narrow: []cstring, // the functions of the module that had an operation on a number narrower than a word before: see LabRelease in kit/lab.h
}

// Takes the module through the optimizer, on at most so many threads, and has it be what came of that.
//
// `others` is what it's linked with, for a whole program: then a function that none of them refers to can go, and what never changes in them is known. And
// `runtime` says that the kit's release runtime is among them.
lab_optimize :: proc(o: ^Lab_Optimized, asked: Lab_Optimize, module: ^Lab_ABI_Module, threads: int, others: []string = nil, runtime := false) -> string {
	if asked.passes == "" do return ""
	passes, unknown := opt.passes_named(asked.passes)
	if why, wrong := unknown.?; wrong do return lab_optimize_problem(why)
	has_lines := false
	for &f in module.functions do has_lines ||= f.file != nil || f.lines != nil || f.names != nil
	if has_lines && !asked.drop_lines do return ""

	given := module^
	if has_lines {
		given.functions = slice.clone(module.functions)
		for &f in given.functions do f.file, f.name, f.lines, f.names, f.name_count = nil, nil, nil, nil, 0
	}
	how := opt.Optimize{passes = passes, checked = asked.checked, arm64 = lab_arm(), runtime = runtime, threads = threads}
	if others != nil {
		linked, unread := opt.read_linked(others, threads, lab_arm() ? 183 : 62)
		if why, wrong := unread.?; wrong do return lab_optimize_problem(why)
		o.linked = linked
		how.needed, how.needed_data, how.data = opt.linked_needs, linked, opt.linked_data(linked)
	}
	o.narrow = opt.narrow_functions(given.functions)
	if why, wrong := opt.optimize(&given, how, &o.made).?; wrong do return lab_optimize_problem(why)
	o.any = true
	module^ = o.made.module
	return ""
}

lab_optimize_end :: proc(o: ^Lab_Optimized) {
	opt.optimized_clear(&o.made)
	if o.linked != nil do opt.linked_clear(o.linked)
	o^ = {}
}

@(private = "file")
lab_optimize_problem :: proc(why: string) -> string {
	return fmt.aprintf("LAB_OPT: %s", why)
}
