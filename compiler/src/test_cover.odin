package sloppy

import "core:hash"
import "core:path/filepath"
import "core:slice"
import "core:strings"

// What the compiler writes into a test program built for a watcher that skips the tests an edit can't have changed. test_select.odin is the watcher's side,
// and explains how it works.

COVER_SLOTS :: 65536

// Whether this build is for a watcher to choose tests from, as set by `SLOPPY_TEST_SELECT`, which names the directory its records are kept in.
test_cover: bool

// What a build made of them: see backend_lab_cover_hashes.odin.
test_cover_hashes: []u64

// Whether this build is for `sloppy test --since`, which needs to know what each byte's function is: see test_since.odin. Each function has a byte of
// its own then, and those someone wrote are kept in `cover_places`.
test_since: bool

// The pass for `--since` that makes every function someone wrote, called or not, for what it is at a commit and as it is now.
since_everything: bool

Cover_Place :: struct {
	file: string,
	line: int,
	what: string, // as `fn Order.cancel`, `step "a customer"` or `closure in fn refund`
}

// Each function someone wrote, by its C name, in a build for `--since`.
cover_places: map[string]Cover_Place

// What the last build for `--since` made: a number for each function that changes if it does, and which function has each byte.
since_hashes: map[string]u64
since_slot_names: map[int]string

// For each function someone wrote, a number for the text of its head, as what its defaults are is in the calls to it and not in its own C.
since_headers: map[string]u64

// Generic functions someone wrote, which only have C for the types they're made for: those nothing made are compared by their text.
since_generics: [dynamic]^Fn_Info

// The repository the program is in, as it's named here and as its real path, which `--since` takes out of what it compares, as the copy at a commit is
// somewhere else. Empty outside a build for `--since`.
since_top_dir, since_top_real: string

// What a `--since` report calls a function, if someone wrote it, and otherwise nothing. What the compiler brings, as the SQL prelude, is in a file
// named `<...>`, and nobody wrote that.
since_shown :: proc(f: ^Fn_Info) -> string {
	if f.decl.body == nil || f.decl.is_generated || f.decl.written_at != nil || f.library != "" || (f.pkg != nil && f.pkg.lib != nil) do return ""
	if f.pkg != nil && f.pkg.file != nil && strings.has_prefix(path_at(f.pkg.file, f.decl.pos.offset), "<") do return ""
	if f.decl.shown_as != "" do return f.decl.shown_as
	if f.decl.is_fixture || f.decl.fixture_host do return strings.concatenate({"fixture ", f.name})
	if f.owner != nil do return strings.concatenate({"fn ", f.owner.name, ".", f.name})
	// An interface's default, which is one function however many types take it.
	if f.default_of != nil do return strings.concatenate({"fn ", f.default_of.name, ".", f.name})
	return strings.concatenate({"fn ", f.name})
}

// Whether a function is made by the compiler for code someone wrote, as a query's function is.
since_made_for_users :: proc(f: ^Fn_Info) -> bool {
	if !f.decl.is_generated && f.decl.written_at == nil do return false
	if f.library != "" || f.pkg == nil || f.pkg.lib != nil || f.pkg.file == nil do return false
	return !strings.has_prefix(path_at(f.pkg.file, f.decl.pos.offset), "<")
}

// A package's path as it goes into names in C. One outside a project is named by its directory, and the package being built by its directory's name,
// which for the copy at a commit is somewhere else, so `--since` names both from the repository's top. Without `--since`, it's as it is.
since_package_id :: proc(pkg: ^Package) -> string {
	if !test_since do return pkg.path
	from_top :: proc(path: string) -> (string, bool) {
		for top in ([]string{since_top_dir, since_top_real}) {
			if top != "" && strings.has_prefix(path, top) && len(path) > len(top) && path[len(top)] == '/' do return path[len(top) + 1:], true
			if top != "" && path == top do return ".", true
		}
		return path, false
	}
	// Only where nothing imports it by a path of its own: a program with no project, or a project's source directory, named for the project's.
	if pkg == c.root && pkg.file != nil && (c.project == nil || pkg.path == filepath.base(c.project_root)) {
		if whole, err := absolute_path(pkg.file.path, context.temp_allocator); err == nil {
			if inside, ok := from_top(whole); ok do return strings.clone(inside)
		}
	}
	path, _ := from_top(pkg.path)
	return path
}

// C with where the repository is taken out, as a fixture's key has it.
since_without_top :: proc(text: string) -> string {
	out := text
	for top in ([]string{since_top_dir, since_top_real}) do if len(top) > 1 && strings.contains(out, top) do out, _ = strings.replace_all(out, top, "<top>")
	return out
}

// A number for the tokens of a function's text, without where they are: its head, up to its body, or with `whole`, all of it.
since_text_hash :: proc(f: ^Fn_Info, whole: bool) -> u64 {
	if f.pkg == nil || f.pkg.file == nil || f.decl.body == nil do return 0
	text := f.pkg.file.text
	start := f.decl.pos.offset
	end := whole ? f.decl.body.close.offset + 1 : f.decl.body.pos.offset
	if start < 0 || end > len(text) || start >= end do return 0
	scratch := new(Source_File)
	scratch.path = "<since>"
	sum: u64 = 0xcbf29ce484222325
	for token in tokenize(scratch, text[start:end]) do sum = (sum ~ hash.fnv64a(transmute([]u8)token.text)) * 0x100000001b3
	return sum
}

since_header_hash :: proc(f: ^Fn_Info) -> u64 {
	return since_text_hash(f, false)
}

// Asks for every function someone wrote that has one form, as if a test called it, so a function no test reaches is there to compare too. A generic one
// is kept, to be compared by its text if nothing makes it.
since_roots :: proc() {
	fns := make([dynamic]^Fn_Info, context.temp_allocator)
	for pkg in c.packages {
		if pkg.lib != nil || pkg.ast == nil do continue
		for _, f in pkg.fns do append(&fns, f)
		for _, info in pkg.types do for _, method in info.methods do append(&fns, method)
	}
	// In the order they're written, as what's generated first can decide what's numbered after it, such as two pieces of the same text.
	slice.sort_by(fns[:], proc(a, b: ^Fn_Info) -> bool {
		if a.pkg != b.pkg do return (a.pkg != nil ? since_package_id(a.pkg) : "") < (b.pkg != nil ? since_package_id(b.pkg) : "")
		return a.decl.pos.offset < b.decl.pos.offset
	})
	clear(&since_generics)
	for f in fns {
		if since_shown(f) == "" || f.decl.fixture_run do continue
		if len(f.tparams) > 0 || len(f.owner_params) > 0 || f.decl.reads_types {
			append(&since_generics, f)
			continue
		}
		if f.ret == nil do continue
		since_instance(f)
	}
}

// The first byte is for a test that can't be skipped, whatever its functions are.
cover_slot :: proc(name: string) -> int {
	return 1 + int(hash.fnv32a(transmute([]u8)name) % (COVER_SLOTS - 1))
}
