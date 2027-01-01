package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import lab "../"
import opt "../../"

// By its path, or by that of a kit it's in.
@(private = "file")
open :: proc(named: string, release: bool, target: string) -> lab.Writer {
	path := os.is_dir(named) ? fmt.aprintf("%s/%s", named, release ? "llvm.so" : "native.so") : named
	writer, problem := lab.open_writer(absolute(path), target)
	if why, wrong := problem.?; wrong do fail("%s", why)
	return writer
}

// Only the debug information needs the compilation directory. A release
// can be replayed after the source tree has gone away.
@(private = "file")
go_to_build :: proc(file: ^opt.Module_File) {
	folder := file.called.folder
	if folder == "" do return
	for &f in file.module.functions {
		if f.file == nil || f.lines == nil && f.name == nil do continue
		if os.set_working_directory(folder) != nil do fail("the build was in %s, and its line tables say so. It has to be there, or an empty folder in its place", folder)
		return
	}
}

// From the root, also where there's nothing yet.
@(private = "file")
absolute :: proc(path: string) -> string {
	if filepath.is_abs(path) do return path
	here, wrong := os.get_working_directory(context.allocator)
	if wrong != nil do fail("where is this? %s", os.error_string(wrong))
	return fmt.aprintf("%s/%s", here, path)
}

write :: proc(args: []string) {
	given: [dynamic]string
	release, target := false, Maybe(string)(nil)
	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "--release": release = true
		case "--target": target = after(args, &i)
		case: append(&given, args[i])
		}
	}
	if len(given) != 3 do fail("write MODULE WRITER OUT.o [--release] [--target TRIPLE]")
	file: opt.Module_File
	read_module(given[0], &file)
	writer, out := open(given[1], release, target.? or_else file.called.target), absolute(given[2])
	go_to_build(&file)
	if why, wrong := lab.write_module(writer, release ? "lab_emit_release" : "lab_emit", &file.module, {out}).?; wrong do fail("%s", why)
}

again :: proc(args: []string) {
	if len(args) != 2 && len(args) != 3 do fail("again MODULE WRITER [DIR]")
	file: opt.Module_File
	read_module(args[0], &file)
	called := file.called
	if len(called.objects) == 0 do fail("%s doesn't say how a build wrote it", args[0])
	writer := open(args[1], called.entry != "lab_emit", called.target)

	module := absolute(args[0])
	into: string
	if len(args) == 3 {
		into = absolute(args[2])
		if wrong := os.make_directory_all(into); wrong != nil && !os.is_dir(into) do fail("%s: %s", into, os.error_string(wrong))
	} else {
		made, wrong := os.make_directory_temp("", "lab-again-*", context.allocator)
		if wrong != nil do fail("no folder to write in: %s", os.error_string(wrong))
		into = made
	}
	paths, others := make([]string, len(called.objects)), make([]cstring, len(called.others))
	for object, i in called.objects do paths[i] = fmt.aprintf("%s/%s", into, object.name)
	for other, i in called.others do others[i] = strings.clone_to_cstring(beside(module, other))
	release := lab.Release{others = raw_data(others), other_count = uintptr(len(others))}
	if called.runtime != "" do release.runtime = strings.clone_to_cstring(beside(module, called.runtime))
	if narrow, optimized := called.narrow.?; optimized {
		release.optimized, release.narrow, release.narrow_count = true, raw_data(narrow), uintptr(len(narrow))
	}

	go_to_build(&file)
	if why, wrong := lab.write_module(writer, called.entry, &file.module, paths, release).?; wrong do fail("%s", why)

	same := 0
	for path, i in paths {
		bytes, wrong := os.read_entire_file(path, context.allocator)
		if wrong != nil do fail("%s: %s", path, os.error_string(wrong))
		if u64(len(bytes)) == called.objects[i].size && opt.hash_of(bytes) == called.objects[i].hash do same += 1
		else do fmt.printfln("%s is not the build's", called.objects[i].name)
		delete(bytes)
	}
	if len(args) == 2 do _ = os.remove_all(into)
	fmt.printfln("%s of %s: %d of %d objects are the build's, byte for byte", called.entry, args[0], same, len(paths))
	if same != len(paths) do os.exit(1)
}
