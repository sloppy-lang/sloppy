package sloppy

// Shared by every build of the compiler, whichever `main` it uses: main.odin's, or wasi_main.odin's for WebAssembly.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/posix"

RUNTIME_C := #load("../runtime/sloppy.c", string)
RUNTIME_H := #load("../runtime/sloppy.h", string)
RUNTIME_PG_H := #load("../runtime/sloppy_pg.h", string)
RUNTIME_SQLITE_H := #load("../runtime/sloppy_sqlite.h", string)
RUNTIME_DB_H := #load("../runtime/sloppy_db.h", string)
RUNTIME_VECTOR_H := #load("../runtime/sloppy_vector.h", string)
RUNTIME_DECIMAL_H := #load("../runtime/sl_decimal.h", string)

VERSION :: "0.1.0"
// The commit this was built from, if the build gave it: `-define:SLOPPY_COMMIT=g$(git rev-parse --short HEAD)`. The `g` is as `git describe` writes it,
// and it's needed because Odin reads an all-digit value as a number.
COMMIT :: #config(SLOPPY_COMMIT, "")

usage :: proc() -> ! {
	fmt.eprintln(USAGE)
	os.exit(2)
}

show_version :: proc() -> ! {
	fmt.println(COMMIT == "" ? "sloppy " + VERSION : "sloppy " + VERSION + " (" + COMMIT + ")")
	os.exit(0)
}

// Help was asked for, so it isn't an error.
show_help :: proc() -> ! {
	fmt.println(USAGE)
	os.exit(0)
}

load_file :: proc(path: string) -> ^Source_File {
	if !path_is_dir(path) {
		file := new(Source_File)
		file.path = path
		file.text = read_source(path)
		return file
	}
	paths := slop_files_in(path)
	if len(paths) == 0 {
		// A library can have all its packages below its source directory, as `examples/events` does, so `sloppy check .` there has nothing to check.
		for dir in package_dirs_under(path) {
			if dir == path || len(slop_files_in(dir)) == 0 do continue
			fmt.eprintfln("sloppy: %s has no .slop files, but packages below it do: name one, as `%s`", path, dir)
			os.exit(1)
		}
		fmt.eprintfln("sloppy: %s has no .slop files", path)
		os.exit(1)
	}
	return load_files(path, paths)
}

// Every file with diagnostics: each package has its own file, and its imports come before it.
files_with_errors :: proc(file: ^Source_File) -> []^Source_File {
	out := make([dynamic]^Source_File)
	root_listed := false
	if c.prelude != nil && len(c.prelude.file.diagnostics) > 0 do append(&out, c.prelude.file)
	for toml in c.root_files do if len(toml.diagnostics) > 0 do append(&out, toml)
	for pkg in c.packages {
		root_listed = root_listed || pkg.file == file
		if len(pkg.file.diagnostics) > 0 do append(&out, pkg.file)
	}
	if !root_listed && len(file.diagnostics) > 0 do append(&out, file)
	return out[:]
}

program_has_errors :: proc(file: ^Source_File) -> bool {
	return len(files_with_errors(file)) > 0
}

// For an editor: one result per line, with tabs between its fields, and nothing at all if all's well. The fields are `error`, file, line, column, length,
// message, help, code and fix; the file is a whole path, so it's unambiguous whatever directory this ran in. The last two can be empty.
// After it come a `related` line for each other place it's about: file, line, column, length and what's there. A reader that only
// looks at `error` lines can leave them. `sloppy test --machine` works the same way, in `emit_test_main` and `run_project_tests`.
machine: bool

// Tabs and line breaks would be read as field and result separators, so they're escaped with a backslash.
machine_text :: proc(text: string) -> string {
	b := strings.builder_make()
	for i in 0 ..< len(text) {
		switch text[i] {
		case '\t': strings.write_string(&b, "\\t")
		case '\n': strings.write_string(&b, "\\n")
		case '\r': strings.write_string(&b, "\\r")
		case '\\': strings.write_string(&b, "\\\\")
		case: strings.write_byte(&b, text[i])
		}
	}
	return strings.to_string(b)
}

@(private = "file")
print_machine :: proc(file: ^Source_File) {
	for source in files_with_errors(file) do print_machine_diagnostics(source)
}

// A `sloppy lint` finding is a `lint` line, with the rule's name where an error has its code.
print_machine_diagnostics :: proc(source: ^Source_File) {
	format_diagnostics(source) // which sorts them
	for d in source.diagnostics {
		path := path_at(source, d.pos.offset)
		whole, err := absolute_path(path, context.allocator)
		fmt.printfln("%s\t%s\t%d\t%d\t%d\t%s\t%s\t%s\t%s\t%s", d.lint != "" ? "lint" : "error", machine_text(err == nil ? whole : path), d.pos.line, d.pos.col, machine_length(source, d), machine_text(d.message), machine_text(d.help), d.lint != "" ? d.lint : error_code(d.message, d.help), machine_text(machine_fix(source, d)), machine_text(d.rename.has ? d.rename.text : ""))
		for r in d.related {
			in_file := related_file(source, r)
			at := path_at(in_file, r.pos.offset)
			whole_at, at_err := absolute_path(at, context.allocator)
			fmt.printfln("related\t%s\t%d\t%d\t%d\t%s", machine_text(at_err == nil ? whole_at : at), r.pos.line, r.pos.col, machine_length(in_file, Diagnostic{pos = r.pos, end = r.end}), machine_text(r.label))
		}
	}
}

stop_on_errors :: proc(file: ^Source_File) {
	sources := files_with_errors(file)
	if len(sources) == 0 do return
	if machine {
		print_machine(file)
		os.exit(1)
	}
	count := 0
	for source in sources {
		fmt.eprint(format_diagnostics(source))
		count += shown_count(source)
	}
	fmt.eprintfln("%d error%s", count, count == 1 ? "" : "s")
	os.exit(1)
}

exec :: proc(command: []string) -> bool {
	run := run_child(command, capture = true)
	exit_if_told_to_stop()
	if run.cant_start != "" {
		fmt.eprintfln("sloppy: can't run %s: %s", command[0], run.cant_start)
		return false
	}
	if run.code != 0 {
		fmt.eprintfln("sloppy: %s failed:\n%s", command[0], string(run.stderr))
		return false
	}
	return true
}

// `sloppy run NAME`, for an entry in the `run` table of the nearest `sloppy.scoop`: its path, with its `args` before what was typed. It runs in the
// project's root, as a package manager's scripts do, so its paths are the project's, and SLOPPY_FROM says where it was typed. A word that could be a
// path is one: anything with a `/`, ending in `.slop`, or `.`. An entry wins over a file or directory of the same name, which `./NAME` still reaches.
run_entry :: proc(word: string, typed: []string) -> (path: string, args: []string) {
	if word == "." || word == ".." || strings.contains(word, "/") || strings.has_suffix(word, ".slop") do return word, typed
	root, manifest, ok := project_test_section(".", loudly = true)
	if !ok && root != "" do os.exit(1)
	for entry in manifest.entries {
		if entry.name != word do continue
		file := project_marker(root)
		if missing_entry(file, root, entry) {
			say_errors(file)
			os.exit(1)
		}
		here, _ := os.get_working_directory(context.allocator)
		if posix.chdir(strings.clone_to_cstring(root)) != .OK {
			fmt.eprintfln("sloppy: can't go to %s, the project's root, to run `%s`: %s", root, word, posix.strerror(posix.errno()))
			os.exit(1)
		}
		posix.setenv("SLOPPY_FROM", strings.clone_to_cstring(here), true)
		all := make([dynamic]string, 0, len(entry.args) + len(typed))
		append(&all, ..entry.args)
		append(&all, ..typed)
		return entry.path.text, all[:]
	}
	if path_exists(word) do return word, typed
	marker, _ := filepath.join({root, "sloppy.scoop"}, context.temp_allocator)
	if root == "" {
		fmt.eprintfln("sloppy: there's no `%s` here, and no `sloppy.scoop` above with a `%s` table to name it.", word, RUN_KEY)
	} else if len(manifest.entries) == 0 {
		fmt.eprintfln("sloppy: there's no `%s` here, and %s has no `%s` table to name it.", word, shown_path(marker), RUN_KEY)
	} else {
		names := make([dynamic]string, context.temp_allocator)
		for entry in manifest.entries do append(&names, entry.name)
		fmt.eprintfln("sloppy: there's no `%s` here, or in the `%s` table of %s, which has `%s`.", word, RUN_KEY, shown_path(marker), strings.join(names[:], "`, `", context.temp_allocator))
	}
	os.exit(1)
}

// `sloppy run` with no path, in a project with entries: what each runs. False if there are none, for the usual answer.
list_run_entries :: proc() -> bool {
	root, manifest, ok := project_test_section(".", loudly = true)
	if !ok && root != "" do os.exit(1)
	if len(manifest.entries) == 0 do return false
	width := 0
	for entry in manifest.entries do width = max(width, len(entry.name))
	fmt.printfln("`sloppy run NAME` runs these, in %s:", shown_path(root))
	for entry in manifest.entries {
		fmt.printf("  %s%*s  %s", entry.name, width - len(entry.name), "", entry.path.text)
		for arg in entry.args do fmt.printf(" %s", arg)
		fmt.println()
	}
	return true
}

// `sloppy run .` in a project runs the program in its source directory, which is `src` unless its `sloppy.scoop` says otherwise.
program_path :: proc(path: string) -> string {
	marker, _ := filepath.join({path, "sloppy.scoop"}, context.allocator)
	if !path_is_dir(path) || !path_exists(marker) do return path
	whole, err := absolute_path(path, context.allocator)
	if err != nil do return path
	source := project_source(whole)
	if !path_is_dir(source) do return path
	rel, rel_err := filepath.rel(whole, source, context.allocator)
	if rel_err != nil do return path
	joined, _ := filepath.join({path, rel}, context.allocator)
	return joined
}

// A path in full. WASI has no working directory and no way to ask for a path's real name, so there it's the path below the directory wasi_main.odin
// was told it's in, or below `/`, and links aren't followed. The rest of the compiler calls this and the three below, never `os`.
absolute_path :: proc(path: string, allocator := context.allocator) -> (string, os.Error) {
	when ODIN_OS == .WASI {
		if !path_exists(path) do return "", .Not_Exist
		if filepath.is_abs(path) do return filepath.clean(path, allocator)
		here, _ := os.get_working_directory(allocator)
		return filepath.join({here, path}, allocator)
	} else {
		return os.get_absolute_path(path, allocator)
	}
}

// Where the compiler keeps what it makes: `$XDG_CACHE_HOME/sloppy`, or `~/.cache/sloppy`. Empty when neither variable is set, as under WebAssembly, where
// `/.cache` would be in whatever directory it was given to work in; whatever runs it can say where instead. See cache.odin for what's in it.
cache_dir :: proc(allocator := context.allocator) -> string {
	base := os.get_env("XDG_CACHE_HOME", context.temp_allocator)
	when ODIN_OS == .WASI {
		if base == "" do return ""
	}
	if base == "" {
		home := os.get_env("HOME", context.temp_allocator)
		if home == "" do return ""
		base = fmt.tprintf("%s/.cache", home)
	}
	return fmt.aprintf("%s/sloppy", base, allocator = allocator)
}

// Which build of the compiler this is, for what it keeps that another build would make differently: its file's size and time.
compiler_identity :: proc() -> string {
	self, err := os.get_executable_path(context.temp_allocator)
	if err != nil do return ""
	info, stat_err := os.stat(self, context.temp_allocator)
	if stat_err != nil do return ""
	return fmt.tprintf("%d %v", info.size, info.modification_time)
}

// A directory's entries, unordered. This and the next two use Odin's own everywhere but WASI, where wasi_files.odin explains what's wrong with those.
read_directory :: proc(path: string, allocator := context.allocator) -> ([]os.File_Info, os.Error) {
	when ODIN_OS == .WASI {
		return wasi_read_directory(path, allocator)
	} else {
		return os.read_all_directory_by_path(path, allocator)
	}
}

path_exists :: proc(path: string) -> bool {
	when ODIN_OS == .WASI {
		exists, _ := wasi_path_kind(path)
		return exists
	} else {
		return os.exists(path)
	}
}

path_is_dir :: proc(path: string) -> bool {
	when ODIN_OS == .WASI {
		_, is_dir := wasi_path_kind(path)
		return is_dir
	} else {
		return os.is_dir(path)
	}
}

// Makes a directory and any missing ones above it. Odin's own checks each directory above in turn; on WASI that reaches the directory it was given by
// exactly that name, where it fails with an index out of range, so there only what's missing is made.
make_directories :: proc(path: string) -> os.Error {
	when ODIN_OS == .WASI {
		if path_is_dir(path) do return nil
		above := filepath.dir(path)
		if above != path do make_directories(above) or_return
		return os.make_directory(path)
	} else {
		// Odin's own gives up with `.Exist` when another compiler makes one of them between its look and its try, and leaves the rest unmade, which
		// a cache several compilers fill at once runs into. So it's asked again until the directory is there.
		for _ in 0 ..< 16 {
			err := os.make_directory_all(path)
			if err != .Exist do return err
			if path_is_dir(path) do return nil
		}
		return .Exist
	}
}
