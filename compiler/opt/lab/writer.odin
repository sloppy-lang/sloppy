#+build linux
package lab

import "core:fmt"
import "core:strings"
import "core:sys/posix"
import opt ".."

// A writer of machine code, as kit/lab.h says what one has, called from here as the compiler does.
Writer :: struct {
	path:   string,
	handle: posix.Symbol_Table,
}

// LabRelease there: what a writer is told of the rest of a program.
Release :: opt.Lab_Release

// Whether a target is for ARM64, by its name in a build. Where that's empty it's this machine.
for_arm64 :: proc(target: string) -> bool {
	return target == "" ? ODIN_ARCH == .arm64 : strings.has_prefix(target, "aarch64")
}

// Ready to write for this target.
open_writer :: proc(path, target: string) -> (writer: Writer, problem: opt.Problem) {
	writer = {path = path, handle = posix.dlopen(strings.clone_to_cstring(path), {.NOW})}
	if writer.handle == nil do return {}, strings.clone_from_cstring(posix.dlerror())
	handle := writer.handle
	defer if problem != nil do posix.dlclose(handle)
	set_target := (proc "c" (triple: cstring, error: [^]u8, capacity: uintptr) -> i32)(posix.dlsym(writer.handle, "lab_target"))
	if set_target == nil {
		if target != "" && !strings.has_prefix(target, "x86_64") do return {}, fmt.aprintf("%s writes only x86-64, and not %s", path, target)
		return writer, nil
	}
	said: [1024]u8
	if set_target(strings.clone_to_cstring(target), &said[0], len(said) - 1) != 0 do return {}, strings.clone_from_cstring(cstring(&said[0]))
	return writer, nil
}

has_entry :: proc(writer: Writer, name: string) -> bool {
	return posix.dlsym(writer.handle, strings.clone_to_cstring(name)) != nil
}

// How many objects an entry writes: one of its own, or as many as it's asked for.
writes_parts :: proc(entry: string) -> bool {
	return strings.has_suffix(entry, "_parts") || strings.has_suffix(entry, "_parts_with")
}

// Has it write a module by one of its entries. `release` is for one that ends in `_with`.
write_module :: proc(writer: Writer, entry: string, module: ^opt.Lab_Module, objects: []string, release := Release{}) -> opt.Problem {
	Emit :: proc "c" (module: ^opt.Lab_Module, path: cstring, error: [^]u8, capacity: uintptr) -> i32
	Emit_Parts :: proc "c" (module: ^opt.Lab_Module, paths: [^]cstring, count: uintptr, cache: cstring, error: [^]u8, capacity: uintptr) -> i32
	Emit_Parts_With :: proc "c" (module: ^opt.Lab_Module, paths: [^]cstring, count: uintptr, cache: cstring, release: ^Release, error: [^]u8, capacity: uintptr) -> i32

	emit := posix.dlsym(writer.handle, strings.clone_to_cstring(entry))
	if emit == nil do return fmt.aprintf("%s has no %s", writer.path, entry)
	paths := make([]cstring, len(objects))
	for object, i in objects do paths[i] = strings.clone_to_cstring(object)
	said: [1024]u8
	failed: i32
	if strings.has_suffix(entry, "_with") {
		told := release
		failed = Emit_Parts_With(emit)(module, raw_data(paths), uintptr(len(paths)), nil, &told, &said[0], len(said) - 1)
	} else if writes_parts(entry) {
		failed = Emit_Parts(emit)(module, raw_data(paths), uintptr(len(paths)), nil, &said[0], len(said) - 1)
	} else {
		failed = Emit(emit)(module, paths[0], &said[0], len(said) - 1)
	}
	return failed != 0 ? opt.Problem(strings.clone_from_cstring(cstring(&said[0]))) : nil
}
