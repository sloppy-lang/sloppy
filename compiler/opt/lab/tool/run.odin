package main

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:strings"
import opt "../../"

run :: proc(args: []string) {
	how := opt.Optimize{threads = 4}
	only_main, from_link, out := false, false, ""
	given: [dynamic]string
	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "--runtime": how.runtime = true
		case "--check": how.checked = true
		case "--main": only_main = true
		case "--link": from_link = true
		case "--threads": how.threads = number_after(args, &i)
		case "--out": out = after(args, &i)
		case: append(&given, args[i])
		}
	}
	if len(given) < 2 do fail("run PASSES [--runtime] [--main] [--link] [--check] [--threads N] [--out DIR] MODULE...")
	passes, unknown := opt.passes_named(given[0])
	if why, wrong := unknown.?; wrong do fail("%s", why)
	how.passes = passes
	if only_main do how.needed = proc(data: rawptr, name: cstring) -> bool {return name == "main"}
	if out != "" do _ = os.make_directory_all(out)

	// Each module's memory goes before the next one.
	memory: virtual.Arena
	if virtual.arena_init_growing(&memory) != nil do fail("out of memory")
	for path in given[1:] {
		context.allocator = virtual.arena_allocator(&memory)
		defer virtual.arena_free_all(&memory)
		hash, problem := run_one(path, how, from_link, out)
		if why, wrong := problem.?; wrong do fmt.printfln("%s: %s", filepath.base(path), why)
		else do fmt.printfln("%016x %s", hash, filepath.base(path))
	}
}

@(private = "file")
run_one :: proc(path: string, how: opt.Optimize, from_link: bool, out: string) -> (hash: u64, problem: opt.Problem) {
	file: opt.Module_File
	opt.load_module(path, &file) or_return
	defer opt.arena_clear(&file.arena)
	without_lines(&file.module)
	how := how
	how.arm64 = strings.has_prefix(file.called.target, "aarch64")
	linked: ^opt.Linked
	if from_link {
		others := make([]string, len(file.called.others))
		for other, i in file.called.others do others[i] = beside(path, other)
		linked = opt.read_linked(others, how.threads) or_return
		how.needed, how.needed_data, how.data = opt.linked_needs, linked, opt.linked_data(linked)
	}
	defer if linked != nil do opt.linked_clear(linked)
	made: opt.Optimized
	defer opt.optimized_clear(&made)
	opt.optimize(&file.module, how, &made) or_return
	if out != "" do opt.save_module(&made.module, {}, fmt.aprintf("%s/%s", out, filepath.base(path))) or_return
	return opt.hash_of(opt.pack_module(&made.module, {})), nil
}

// A path that a module names, which is from where the module is.
beside :: proc(module, path: string) -> string {
	if path == "" || filepath.is_abs(path) do return path
	return fmt.aprintf("%s/%s", filepath.dir(module), path)
}
