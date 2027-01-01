#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "../opt"

// For the lab, in a compiler that's built with -define:LAB_SAVE=true: each module that a writer is given is saved in the folder LAB_SAVE names, with how the
// writer was called and what it wrote. Then `lab` (opt/lab/tool) can have any writer or the optimizer go over it again, without the compiler.
//
// A module is called after the first of its objects: DIR/program.lab, and then DIR/program-2.lab and so on. What a release is linked with is in DIR/files, by
// what's in it, so each is there once however many programs are linked with it.
lab_save :: proc(module: ^Lab_ABI_Module, entry: string, objects: []string, linked := false, runtime := "", others: []string = nil) -> (problem: string) {
	when #config(LAB_SAVE, false) {
		folder := os.get_env("LAB_SAVE", context.allocator)
		if folder == "" do return ""
		if why, wrong := lab_save_in(folder, module, entry, objects, linked, runtime, others).?; wrong do return fmt.aprintf("LAB_SAVE: %s", why)
	}
	return ""
}

@(private = "file")
lab_save_in :: proc(folder: string, module: ^Lab_ABI_Module, entry: string, objects: []string, linked: bool, runtime: string, others: []string) -> opt.Problem {
	_ = os.make_directory_all(fmt.aprintf("%s/files", folder))
	called := opt.Called{entry = entry, target = lab_target.triple, linked = linked, objects = make([]opt.Written, len(objects)), others = make([]string, len(others))}
	called.folder, _ = os.get_working_directory(context.allocator)
	for path, i in objects {
		bytes := lab_save_read(path) or_return
		called.objects[i] = {filepath.base(path), u64(len(bytes)), opt.hash_of(bytes)}
	}
	if runtime != "" do called.runtime = lab_save_file(folder, runtime) or_return
	for path, i in others do called.others[i] = lab_save_file(folder, path) or_return
	return opt.save_module(module, called, lab_save_path(folder, filepath.stem(objects[0])) or_return)
}

@(private = "file")
lab_save_read :: proc(path: string) -> (bytes: []u8, problem: opt.Problem) {
	err: os.Error
	bytes, err = os.read_entire_file(path, context.allocator)
	if err != nil do return nil, fmt.aprintf("%s: %s", path, os.error_string(err))
	return bytes, nil
}

// A copy of a file in DIR/files, by its path from DIR.
@(private = "file")
lab_save_file :: proc(folder, path: string) -> (name: string, problem: opt.Problem) {
	bytes := lab_save_read(path) or_return
	name = fmt.aprintf("files/%016x-%s", opt.hash_of(bytes), filepath.base(path))
	whole := fmt.aprintf("%s/%s", folder, name)
	if os.exists(whole) do return name, nil
	// Another build can be saving the same one.
	made := fmt.aprintf("%s.%d", whole, os.get_pid())
	err := os.write_entire_file(made, bytes)
	if err == nil do err = os.rename(made, whole)
	if err != nil do return "", fmt.aprintf("%s: %s", whole, os.error_string(err))
	return name, nil
}

// A path that nothing has, taken: other threads and processes save here too.
@(private = "file")
lab_save_path :: proc(folder, name: string) -> (path: string, problem: opt.Problem) {
	for n in 1 ..< 100_000 {
		path = n == 1 ? fmt.aprintf("%s/%s.lab", folder, name) : fmt.aprintf("%s/%s-%d.lab", folder, name, n)
		file, err := os.open(path, {.Write, .Create, .Excl})
		if err == nil {
			_ = os.close(file)
			return path, nil
		}
		if err != .Exist do return "", fmt.aprintf("%s: %s", path, os.error_string(err))
	}
	return "", fmt.aprintf("%s has too many of %s", folder, name)
}
