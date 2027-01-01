package sloppy

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

// The runtime, the libraries and the prelude are built into the compiler, so changing one does nothing until the compiler is rebuilt, and a program built meanwhile
// silently gets the old one. A debug build, the one being worked on, compares what it has with what's on disk and warns. A release build doesn't check.
when ODIN_DEBUG {
	@(private = "file")
	BUILT_IN := [?][]runtime.Load_Directory_File{#load_directory("../runtime"), #load_directory("../lib"), #load_directory(".")}
	@(private = "file")
	BUILT_IN_FROM := [?]string{"runtime", "lib", "src"}
}

// What's changed since this compiler was built, as paths from the compiler's directory; empty in a release build or when the sources aren't there to compare.
changed_since_built :: proc(allocator := context.temp_allocator) -> []string {
	changed := make([dynamic]string, allocator)
	when ODIN_DEBUG {
		root := filepath.dir(strings.trim_suffix(#directory, "/")) // #directory ends with one
		note :: proc(changed: ^[dynamic]string, root, from: string, files: []runtime.Load_Directory_File) {
			for file in files {
				path, _ := filepath.join({root, from, file.name}, context.temp_allocator)
				now, err := os.read_entire_file(path, context.temp_allocator)
				// A file that's gone or can't be read is skipped: this is only about edits.
				if err != nil do continue
				if string(now) != string(file.data) do append(changed, fmt.aprintf("%s/%s", from, file.name, allocator = changed.allocator))
			}
		}
		for files, i in BUILT_IN do note(&changed, root, BUILT_IN_FROM[i], files)
		for each in RUNTIME_PACKAGES do note(&changed, root, each.name, each.files)
	}
	return changed[:]
}

warn_if_stale :: proc() {
	// A test run built this compiler before it started; an edit made while it runs is for the next run, not a reason for this run's output to change.
	if os.get_env("SLOPPY_TEST_MARK", context.temp_allocator) != "" do return
	changed := changed_since_built()
	if len(changed) == 0 do return
	more := len(changed) > 1 ? fmt.tprintf(" and %d more", len(changed) - 1) : ""
	fmt.eprintfln("sloppy: %s%s changed after this compiler was built, and it has the old one built in. Build it again, in compiler/: odin build src -out:build/sloppy -debug", changed[0], more)
}
