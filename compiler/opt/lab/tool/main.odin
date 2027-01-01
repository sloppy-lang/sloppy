// What to do with a module that a build saved: src/backend_lab_save.odin says how one does.
//
//	lab run PASSES [--runtime] [--main] [--link] [--check] [--threads N] [--out DIR] MODULE...
//		What the optimizer makes of each with these passes (opt/passes.odin), or with `read` and no more: the hash of that, which is the same for the same
//		thing, or what's wrong. With --out it's saved there too. --runtime says that it's linked with the kit's release runtime, and --main that only
//		`main` is called from outside, so what it doesn't come to can go. With --link both that and the data that never changes are read from what the
//		build linked the module with.
//	lab write MODULE WRITER OUT.o [--release] [--target TRIPLE]
//		Has a writer make one object of the whole module: by lab_emit, or with --release by lab_emit_release.
//	lab again MODULE WRITER [DIR]
//		Calls a writer as the build did, for as many objects and with what it was linked with, and says whether each is the same, byte for byte, as the
//		build's. They're left in DIR if it's given. Exits with 1 if one isn't the same.
//	lab show MODULE [FUNCTION...]
//		Prints the lab IR. A name can be a part of one if none is the whole, and without any it's all of them.
//	lab module TEXT MODULE
//		Saves the functions of a text as a module. lab_text.odin says how they're written, which is how `show` prints them.
//	lab list MODULE
//		Each function's size and name.
//	lab count MODULE...
//		How many functions, instructions, calls, slots and loops there are, and of what size the functions are.
//	lab time [--opt PASS,...] [--runtime] [--seconds N] MODULE...
//		What the optimizer takes for each module on one thread, with these passes or none: for reading, each pass with the tidying after it, and writing. It goes
//		over the module until that doesn't get faster, for N seconds (20) at most. The time is CPU time, and depends on what else runs. The instructions don't, so
//		go by those to compare.
//	lab pairs [--opt PASS,...] [--then] [--random FROM-TO] [--rows N] [--all] MODULE...
//		Which operation's value goes to which other one (pairs.odin) often in these modules and hardly ever in the random ones that lab-random makes of these
//		seeds, most first. What's listed is what it finds no mistakes in, so make.odin should make it. With --opt it's about what the optimizer makes of all of
//		them with these passes: run it for each new pass, as inlining for one leaves pairs that no compiler makes. --then tells them apart by what the second
//		one's value goes to too, and --all lists what random ones have often as well.
//	lab quick MODULE PROGRAM.odin
//		Saves a module of functions that have a quick way through one of the runtime's in them, and a program that compares what they do with the runtime's C:
//		opt/lab/quick_run says how to build it.
//
// WRITER is a writer, or a kit, whose llvm.so it then is for a release and its native.so otherwise. A writer reads the same variables as in a build.
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import opt "../../"
import lab "../"

COMMANDS :: []struct {
	name: string,
	run:  proc(args: []string),
} {
	{"run", run}, {"write", write}, {"again", again}, {"show", show}, {"module", module},
	{"list", list}, {"count", count}, {"time", time}, {"pairs", pairs}, {"quick", quick},
}

main :: proc() {
	opt.effects_elsewhere = lab.effects_by_name
	if len(os.args) > 1 do for command in COMMANDS do if command.name == os.args[1] {
		command.run(os.args[2:])
		return
	}
	fail("run, write, again, show, module, list, count, time, pairs or quick: the start of opt/lab/tool/main.odin says how")
}

// Ends it over what it was asked for, or the machine.
fail :: proc(format: string, args: ..any) -> ! {
	fmt.eprint("lab: ")
	fmt.eprintfln(format, ..args)
	os.exit(2)
}

read_module :: proc(path: string, file: ^opt.Module_File) {
	if why, wrong := opt.load_module(path, file).?; wrong do fail("%s", why)
}

// What comes after an option.
after :: proc(args: []string, at: ^int) -> string {
	if at^ + 1 >= len(args) do fail("%s takes something more", args[at^])
	at^ += 1
	return args[at^]
}

number_after :: proc(args: []string, at: ^int) -> int {
	option := args[at^]
	text := after(args, at)
	n, fine := strconv.parse_int(text, 10)
	if !fine || n < 0 do fail("%s %s: that can't be", option, text)
	return n
}

passes_after :: proc(args: []string, at: ^int) -> []^opt.Pass {
	passes, problem := opt.passes_named(after(args, at))
	if why, wrong := problem.?; wrong do fail("%s", why)
	return passes
}

// The optimizer doesn't take the lines for a debugger.
without_lines :: proc(module: ^opt.Lab_Module) {
	for &f in module.functions do f.file, f.name, f.lines, f.names, f.name_count = nil, nil, nil, nil, 0
}
