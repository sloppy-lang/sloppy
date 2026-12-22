package sloppy

import "core:os"
import "core:path/filepath"
import "core:strings"

// Every file `#include "NAME"` reaches from `text`, the C of the file at `path`, and from what those reach in turn. NAME is looked for beside the
// file that includes it, then in each of `dirs`, as clang looks beside it and then in each `-I`. Every place counts, not only the first that has it,
// so a file that appears earlier in that order is noticed too, and so is one that isn't there yet, since that name would find it if it ever is.
// A NAME that's a whole path is that file alone. `#if` isn't read, so what's included only sometimes counts always, and `#include <NAME>` is the
// system's. Each file is listed once, which also ends a cycle. The watcher goes by this. Reading a 3.7 MB header for its includes takes about a millisecond.
c_includes :: proc(path, text: string, dirs: []string, seen: ^map[string]bool, out: ^[dynamic]string) {
	beside := filepath.dir(path)
	i := 0
	for i < len(text) {
		next := strings.index_byte(text[i:], '#')
		if next < 0 do break
		at := i + next
		i = at + 1
		// Only a `#` with nothing but spaces before it on its line.
		start := at
		for start > 0 && (text[start - 1] == ' ' || text[start - 1] == '\t') do start -= 1
		if start > 0 && text[start - 1] != '\n' do continue
		directive := strings.trim_left(text[i:], " \t")
		if !strings.has_prefix(directive, "include") do continue
		directive = strings.trim_left(directive[len("include"):], " \t")
		if !strings.has_prefix(directive, "\"") do continue
		end := strings.index_any(directive[1:], "\"\n")
		if end <= 0 || directive[1 + end] != '"' do continue
		name := directive[1:][:end]
		if filepath.is_abs(name) {
			whole, _ := filepath.clean(name, context.temp_allocator)
			c_include_file(whole, dirs, seen, out)
			continue
		}
		there, _ := filepath.join({beside, name}, context.temp_allocator)
		c_include_file(there, dirs, seen, out)
		for dir in dirs {
			there, _ = filepath.join({dir, name}, context.temp_allocator)
			c_include_file(there, dirs, seen, out)
		}
	}
}

@(private = "file")
c_include_file :: proc(path: string, dirs: []string, seen: ^map[string]bool, out: ^[dynamic]string) {
	if path in seen do return
	kept := strings.clone(path)
	seen[kept] = true
	append(out, kept)
	if data, err := os.read_entire_file(kept, context.allocator); err == nil do c_includes(kept, string(data), dirs, seen, out)
}

// The directory of the program's own package, which a build names with `-I`, and where its `extern` headers are found.
root_package_dir :: proc() -> string {
	if c.root.dir != "" do return c.root.dir
	whole, err := absolute_path(c.root.file.path, context.temp_allocator)
	return err == nil ? filepath.dir(whole) : "."
}
