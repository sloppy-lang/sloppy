package sloppy

import "base:runtime"
import "core:fmt"
import "core:hash/xxhash"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

// `let page = build.files("web/dist")`: every file under a directory, in the program itself. The directory is read here, before the package
// is checked, and the call is given what it's made of, as `Call.made`: a list of the files, each `$embed("/the/whole/path", "<hash>")`, as
// `build.Files.of([build.File { name: "index.html", bytes: $embed(...), tag: "\"<hash>\"" }, ...])`, written where the call is. The checker
// checks that, and the code generator makes it in place of the call, which stays as it's written for the editor to find its names in.
//
// The code generator makes each `$embed` an immortal `Bytes` defined in a C file of its own, whose bytes are C23's `#embed` of the file (see
// `embeds_c_text`). So a few MB cost clang about as much as reading them, where escaped literals would be a parse of four times as much text, and
// the program's start nothing. The hash is of the file's bytes: what's defined is named by it, so the same file twice is in the program once, and
// that C file's text, which its object is kept by, changes when a file does. `--watch` is told about every file under the directory.
EMBEDDED_LIMIT :: 1 << 30 // what a program can take in, so a directory given by mistake, such as `/`, doesn't fill the disk with a build

// A file as it was when it was last hashed, so an editor checking on each keystroke reads each file once.
@(private = "file")
Hashed :: struct {
	size:     i64,
	modified: i64,
	hash:     u64,
}

@(private = "file")
hashed: map[string]Hashed

// What a call of `build.files` is given, from its `let`. Returns false if `d` isn't one.
embedded_files :: proc(pkg: ^Package, d: ^Const_Decl) -> bool {
	if d.value == nil || d.owner != "" do return false
	call, is_call := &d.value.v.(Call)
	if !is_call do return false
	callee, is_member := call.callee.v.(Field_Expr)
	if !is_member || callee.name != "files" do return false
	qualifier, is_name := callee.base.v.(Ident)
	if !is_name do return false
	maker: ^Package
	for known in pkg.imports[part_index(pkg.file, d.pos.offset)].qualified {
		if known.name == qualifier.name do maker = known.pkg
	}
	if maker == nil || maker.lib == nil || maker.lib.name != "build" do return false

	// Once it's said what's wrong, it's an empty set of files, so nothing else complains about the same `let`.
	failed :: proc(pkg: ^Package, d: ^Const_Decl, qualifier: string, pos: Pos, end: int, why: string, help: string) -> bool {
		report(pkg.file, pos, end, why, help)
		return failed_quietly(pkg, d, qualifier)
	}
	written := ""
	optional := false
	for arg in call.args {
		switch arg.name {
		case "":
			lit, is_lit := arg.value.v.(String_Lit)
			if !is_lit || len(lit.parts) > 0 || len(lit.segments) != 1 || written != "" {
				return failed(pkg, d, qualifier.name, arg.value.pos, arg.value.end, "the directory `build.files` takes in has to be written out", "Write the directory out, as `build.files(\"web/dist\")`. It's read when the program is built, before anything runs.")
			}
			written = lit.segments[0]
		case "optional":
			lit, is_lit := arg.value.v.(Bool_Lit)
			if !is_lit do return failed(pkg, d, qualifier.name, arg.value.pos, arg.value.end, "`optional` has to be written out as `true` or `false`", "It's read when the program is built, before anything runs.")
			optional = lit.value
		case:
			return failed(pkg, d, qualifier.name, arg.pos, arg.value.end, fmt.tprintf("`build.files` has no parameter called `%s`", arg.name), "It takes the directory, and `optional: true` to build without it.")
		}
	}
	if written == "" do return failed(pkg, d, qualifier.name, d.value.pos, d.value.end, "`build.files` needs the directory to take in", "As in `build.files(\"web/dist\")`.")

	// From the directory of the file that names it, as C's `#embed` and Go's `embed` are, and as a made package's files are, so it means the same
	// wherever the program is built from. `config.load` is the one that's from the project's root, as it names a file the program reads when it runs.
	asked_in := path_at(pkg.file, d.pos.offset)
	base := path_is_dir(asked_in) ? asked_in : filepath.dir(asked_in)
	dir, _ := filepath.join({base, written})
	if !filepath.is_abs(dir) {
		cwd, _ := os.get_working_directory(context.temp_allocator)
		dir, _ = filepath.join({cwd, dir})
	}
	// Every file under it, whether it's there now or not, so making it, or anything in it, builds again.
	note_input(.Matches, fmt.aprintf("%s\t.", dir))
	if !path_is_dir(dir) {
		if optional do return failed_quietly(pkg, d, qualifier.name)
		if path_exists(dir) do return failed(pkg, d, qualifier.name, d.value.pos, d.value.end, fmt.tprintf("`%s` is a file, and `build.files` takes in a directory", written), "Name the directory it's in.")
		return failed(pkg, d, qualifier.name, d.value.pos, d.value.end, fmt.tprintf("`%s` isn't there, so `%s` can't be made", written, d.name), fmt.tprintf("If another build makes it, such as `vite build`, run that first, or write `optional: true` to build without it. A path in `build.files` starts in this file's directory, so this is `%s`.", shown_path(dir)))
	}

	// A link is followed to a file in the directory, as `.static` would send it, and to nothing else, so a directory can't take in what it only points at.
	found := make([dynamic]os.File_Info, context.temp_allocator)
	walk :: proc(dir, root: string, found: ^[dynamic]os.File_Info) {
		entries, err := read_directory(dir, context.temp_allocator)
		if err != nil do return
		for e in entries {
			if strings.has_prefix(e.name, ".") do continue
			e := e
			when ODIN_OS != .WASI {
				if e.type == .Symlink {
					real, real_err := absolute_path(e.fullpath, context.temp_allocator)
					if real_err != nil || !strings.has_prefix(real, root) do continue
					followed, stat_err := os.stat(real, context.temp_allocator)
					if stat_err != nil || followed.type != .Regular do continue
					e.type, e.size, e.modification_time = .Regular, followed.size, followed.modification_time
				}
			}
			if e.type == .Directory do walk(e.fullpath, root, found)
			else if e.type == .Regular do append(found, e)
		}
	}
	// The directory itself can be a link, which is followed, as it's what was named. What's in it is listed from where it really is, which is
	// where a link in it has to point too, and what each file's name is taken from.
	root, root_err := absolute_path(dir, context.temp_allocator)
	if root_err != nil do return failed(pkg, d, qualifier.name, d.value.pos, d.value.end, fmt.tprintf("`%s` can't be read: %s", written, os.error_string(root_err)), "")
	walk(root, fmt.tprintf("%s/", root), &found)
	slice.sort_by(found[:], proc(a, b: os.File_Info) -> bool {return a.fullpath < b.fullpath})

	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%s.Files.of([", qualifier.name)
	total: i64
	for f, i in found {
		if !strings.has_prefix(f.fullpath, root) || len(f.fullpath) <= len(root) + 1 do continue
		name := f.fullpath[len(root) + 1:]
		if strings.contains_any(f.fullpath, "\"\\\n\r") {
			return failed(pkg, d, qualifier.name, d.value.pos, d.value.end, fmt.tprintf("`%s` can't be taken in, as its path has a quote, a backslash or a line break in it", name), "C's `#embed` can't name it. Rename it, or move it out of the directory.")
		}
		total += f.size
		if total > EMBEDDED_LIMIT do return failed(pkg, d, qualifier.name, d.value.pos, d.value.end, fmt.tprintf("`%s` holds more than 1 GiB", written), "A program can take in at most that much. Is it the right directory?")
		modified := f.modification_time._nsec
		known, seen := hashed[f.fullpath]
		if !seen || known.size != f.size || known.modified != modified {
			data, err := os.read_entire_file(f.fullpath, context.temp_allocator)
			if err != nil do return failed(pkg, d, qualifier.name, d.value.pos, d.value.end, fmt.tprintf("`%s/%s` can't be read: %s", written, name, os.error_string(err)), "")
			known = Hashed{f.size, modified, len(data) == 0 ? 0x2d06800538d394c2 : xxhash.XXH3_64(data)}
			// On the heap, as the tests free everything else between programs. WASI has no heap, so there it's WASM's own.
			if hashed == nil do hashed = make(map[string]Hashed, runtime.default_allocator())
			if seen do hashed[f.fullpath] = known
			else do hashed[strings.clone(f.fullpath, runtime.default_allocator())] = known
		}
		fmt.sbprintf(&b, "%s%s.File {{ name: %s, bytes: $embed(%s, \"%016x\"), tag: \"\\\"%016x\\\"\" }}", i > 0 ? ", " : "", qualifier.name, sloppy_quoted(name), sloppy_quoted(f.fullpath), known.hash, known.hash)
	}
	strings.write_string(&b, "])")
	call_set_made(call, parse_generated_expr(pkg.file, strings.clone(strings.to_string(b)), d.value.pos, d.value.end, new(File_AST)))
	return true
}

// An optional directory that isn't there: no files, and nothing to say.
@(private = "file")
failed_quietly :: proc(pkg: ^Package, d: ^Const_Decl, qualifier: string) -> bool {
	call := &d.value.v.(Call)
	call_set_made(call, parse_generated_expr(pkg.file, fmt.tprintf("%s.Files.of([])", qualifier), d.value.pos, d.value.end, new(File_AST)))
	return true
}

// Text as a Sloppy string literal says it.
@(private = "file")
sloppy_quoted :: proc(text: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '"')
	for i in 0 ..< len(text) {
		switch text[i] {
		case '"', '\\', '$': strings.write_byte(&b, '\\'); strings.write_byte(&b, text[i])
		case '\t': strings.write_string(&b, "\\t")
		case: strings.write_byte(&b, text[i])
		}
	}
	strings.write_byte(&b, '"')
	return strings.to_string(b)
}

// The hash of no bytes at all, which is XXH3's, though Odin's won't take nothing. That's an empty `Bytes` with nothing to embed, as an empty `#embed`
// would make an array of no size.
EMPTY_FILE_HASH :: "2d06800538d394c2"
