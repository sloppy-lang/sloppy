package sloppy

import base_runtime "base:runtime"
import "core:fmt"
import "core:hash"
import "core:hash/xxhash"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"

// `pub let shop = openapi.client("shop.json")`: a top-level name that's a package, made when the program is built by a function that gives
// a `build.PackageSource`, which is Sloppy source. The function is ordinary, `pub fn client(path: string): Result<build.PackageSource, Error>`, in a library or
// another of the project's packages, and what says a `let` is one of these is only that what it's given is a `build.PackageSource`.
//
// `shop` is then what a package's name is: `shop.Api` is a type and `shop.find(...)` a function. It's the whole package's, as any top-level
// name is, and with `pub` another package's too, as `import api { shop }`.
//
// The call runs in a program of its own that the compiler writes, builds and runs with `--limited`, from the directory of the file it's
// written in, so a path in it is from there. What it gave is kept in the cache as a package's one file, under a hash of the call, its
// directory and what made it. A change to a file the call names replaces that file in the cache. A mistake in the generated source is
// shown in the file that was made, which can be opened.
//
// A file the function reads that the call doesn't name, as a second document a first one points to, is told by the program as it runs:
// each path it looks at or reads goes in the file MAPPER_READS_VARIABLE names, with what `stat` said of it then. That list is kept beside
// what was made, with a hash of each file as it was, or that it wasn't there, and what was made is used again only while every one of them
// is the same. A check reads those files and nothing else. A file that changed while the function ran, a program it started and didn't
// read, and a path it couldn't note are each kept as never the same: see `reads_as_they_are`.
//
// The compiler as WebAssembly can't run a program, so it leaves this to whatever runs it, as it leaves a rule's questions: in the directory
// SLOPPY_RULES_DIR names it looks for `KEY/NAME/NAME.slop`, the package as made, or `KEY.failed`, why it couldn't be, and where there's
// neither it leaves `KEY.make.slop`, the program that prints the package's source, `KEY.make.from`, the directory to run it in, and
// `KEY.make.name`, the package's name, and says it can't make it. The key is of the call, what made it and each file the call names. The compiler that can run a program writes
// what it made there too if the directory is named, which is how the two are held to say the same. No list of what was read is kept there:
// a page's makers are the library's, which read only the file the call names.
MAPPER_DIR :: "/sloppy/mapper/"
// How long the function has to run, once it's built, before it's stopped: see `sloppy run --limited`.
LIMITED_SECONDS :: 10
MAPPER_ROOT_VARIABLE :: "SLOPPY_MAPPER_ROOT"
MAPPER_READS_VARIABLE :: "SLOPPY_MAPPER_READS"

// Whether a function gives a `build.PackageSource`, or a `Result` of one.
@(private = "file")
gives_package :: proc(f: ^Fn_Info) -> (yes: bool, fallible: bool) {
	if f == nil || f.ret == nil do return false, false
	t := prune(f.ret)
	if t.kind == .Named && t.info == result_info && len(t.args) == 2 {
		t = prune(t.args[0])
		fallible = true
	}
	return t.kind == .Named && t.info.name == "PackageSource" && t.info.pkg != nil && t.info.pkg.lib != nil && t.info.pkg.lib.name == "build", fallible
}

// Each top-level `let` of the package that's given a `build.PackageSource` by a function of a package it imports becomes the package that's made,
// under the `let`'s name, and is no longer a value.
mapped_spaces :: proc(pkg: ^Package) {
	if pkg.ast == nil || pkg.lib != nil do return
	kept := make([dynamic]^Const_Decl, 0, len(pkg.ast.consts))
	for d in pkg.ast.consts {
		// `build.files("web/dist")` stays a value, made of the files: see embedded.odin.
		if embedded_files(pkg, d) {
			append(&kept, d)
			continue
		}
		space, is_space := mapped_space(pkg, d)
		if !is_space {
			append(&kept, d)
			continue
		}
		if space == nil {
			// One mistake, one error: it still answers to that name, but says nothing about what it has.
			space = new_package(new(Source_File), d.name)
			space.failed = true
		}
		if pkg.spaces == nil do pkg.spaces, pkg.pub_spaces = make(map[string]^Package), make(map[string]bool)
		pkg.spaces[d.name] = space
		if d.is_pub do pkg.pub_spaces[d.name] = true
		for &imports in pkg.imports do append(&imports.qualified, Qualifier{d.name, space})
	}
	if len(kept) != len(pkg.ast.consts) {
		clear(&pkg.ast.consts)
		append(&pkg.ast.consts, ..kept[:])
	}
}

@(private = "file")
mapped_space :: proc(pkg: ^Package, d: ^Const_Decl) -> (space: ^Package, is_space: bool) {
	if d.value == nil || d.owner != "" do return nil, false
	call, is_call := d.value.v.(Call)
	if !is_call do return nil, false
	callee, is_member := call.callee.v.(Field_Expr)
	if !is_member do return nil, false
	qualifier, is_name := callee.base.v.(Ident)
	if !is_name do return nil, false
	maker: ^Package
	for known in pkg.imports[part_index(pkg.file, d.pos.offset)].qualified {
		if known.name == qualifier.name do maker = known.pkg
	}
	if maker == nil || maker.failed do return nil, false
	f := maker.fns[callee.name]
	gives, fallible := gives_package(f)
	if !gives do return nil, false

	failed :: proc(pkg: ^Package, d: ^Const_Decl, why: string, help := "") -> (^Package, bool) {
		report(pkg.file, d.pos, d.value.end, fmt.tprintf("`%s` can't be made: %s", d.name, why), help)
		return nil, true
	}
	// What it's given has to be written out, as it's read when the program is built. A file one of them names is part of what it's made from.
	asked_in := path_at(pkg.file, d.pos.offset)
	here := path_is_dir(asked_in) ? asked_in : filepath.dir(asked_in)
	parts := make([dynamic]string, context.temp_allocator)
	for arg, i in call.args {
		#partial switch v in arg.value.v {
		case Int_Lit, Float_Lit, Bool_Lit:
		case String_Lit:
			if len(v.parts) > 0 || len(v.segments) != 1 do return failed(pkg, d, "what it's given has to be written out, and this is put together", "It's read when the program is built, before anything runs.")
			named, _ := filepath.join({here, v.segments[0]}, context.temp_allocator)
			if path_exists(named) && !path_is_dir(named) {
				note_input(.File, named)
				if i == 0 do d.literal_facts, _ = absolute_path(named, context.allocator)
				// By the name it's written with, so what's made is known by the same key wherever the program is.
				if data, err := os.read_entire_file(named, context.temp_allocator); err == nil do append(&parts, v.segments[0], string(data))
			}
		case:
			report(pkg.file, arg.value.pos, arg.value.end, fmt.tprintf("what `%s` is made from has to be written out, as it's read when the program is built", d.name), "A value that's only known when the program runs can't be passed here.")
			return nil, true
		}
	}
	// The package the function is in, as the file imports it, and the call as it's written.
	bring := ""
	for known in pkg.ast.imports {
		name := known.alias != "" ? known.alias : known.path[strings.last_index_byte(known.path, '/') + 1:]
		if name == qualifier.name do bring = known.alias != "" ? fmt.tprintf("import %s as %s", known.path, known.alias) : fmt.tprintf("import %s", known.path)
	}
	if bring == "" do return nil, false
	written := pkg.file.text[d.value.pos.offset:d.value.end]
	program := fmt.tprintf("%s\n\nfn main(): Result<void, Error> {{\n  let made = %s%s\n  print(made.source)\n  return Ok()\n}}\n", bring, fallible ? "try " : "", written)

	// What made it: the compiler, which has the libraries in it, and for a function of the project's own, the files of that package and of
	// every package of a project's it imports, all the way down. A file the function reads is checked after, from what it said it read.
	file_parts := len(parts)
	append(&parts, program, "\x00", d.name)
	root := ""
	if maker.lib == nil && pkg.project != nil {
		root = pkg.project.root
		for dir in source_packages_from(maker) {
			for path in slop_files_in(dir) {
				if text, err := os.read_entire_file(path, context.temp_allocator); err == nil do append(&parts, path, string(text))
			}
		}
	}
	// What two compilers share, which is everything but which compiler it is.
	shared := os.get_env(RULES_DIR_VARIABLE, context.temp_allocator)
	// The cross-compiler exchange uses source-only keys. A strict build
	// must always load the copy validated against its own read manifest.
	// `emit-ll` is the exception, which builds nothing and is the page's: there it can't run the maker, and is given the package as `emit-c`
	// is, by whatever runs it (site/src/worker.ts), and natively it leaves what it made there as `emit-c` does (compiler/tests/wasm/test.sh).
	if ir_only_build && !lab_ll_emitting do shared = ""
	shared_key := hash.fnv64a(transmute([]u8)strings.concatenate(parts[:], context.temp_allocator))
	said_by := fmt.tprintf("That's what `%s.%s` said.", qualifier.name, callee.name)
	if ir_only_build && program_limited do return failed(pkg, d, "a restricted build can't start another package generator")
	if !CAN_START_PROGRAMS {
		if shared != "" {
			there := fmt.tprintf("%s/%x", shared, shared_key)
			if path_exists(fmt.tprintf("%s/%s/%s.slop", there, d.name, d.name)) do return mapped_load(pkg, d, strings.clone(there))
			if why, err := os.read_entire_file(fmt.tprintf("%s.failed", there), context.temp_allocator); err == nil do return failed(pkg, d, strings.clone(string(why)), said_by)
			try_write_atomic(fmt.tprintf("%s.make.slop", there), program)
			try_write_atomic(fmt.tprintf("%s.make.from", there), here)
			try_write_atomic(fmt.tprintf("%s.make.name", there), d.name)
		}
		return failed(pkg, d, "this compiler can't run the function that makes it", "A package made when a program is built needs a compiler that can run a program, or whatever runs this one to make it.")
	}
	if identity := compiler_identity(); identity != "" do append(&parts, identity)
	if ir_only_build do append(&parts, ir_checker_key())
	// Named inputs still enter shared_key, checked with the read list.
	owner, err := absolute_path(here == "" ? "." : here, context.temp_allocator)
	if err != nil do return failed(pkg, d, "can't find the directory of the maker call")
	append(&parts, "\x00", owner)
	key := hash.fnv64a(transmute([]u8)strings.concatenate(parts[file_parts:], context.temp_allocator))
	cache := cache_dir(context.temp_allocator)
	if cache == "" do return failed(pkg, d, "there's nowhere to keep what it makes, as neither HOME nor XDG_CACHE_HOME is set", "Set XDG_CACHE_HOME to a directory for it.")
	dir := fmt.aprintf("%s%s%x", filepath.dir(cache), MAPPER_DIR, key)
	_ = os.change_times(dir, time.now(), time.now()) // when it was last used, which is what pruning goes by: see cache.odin
	made := fmt.aprintf("%s/%s/%s.slop", dir, d.name, d.name)
	reads := fmt.tprintf("%s/reads", dir)
	remade := false
	// An interrupted writer can leave a different output beside the manifest.
	header := fmt.tprintf("%x:%s\n", shared_key, read_state(made))
	if !path_exists(made) || !reads_unchanged(reads, header) {
		if err := make_directories(fmt.tprintf("%s/%s", dir, d.name)); err != nil do return failed(pkg, d, fmt.tprintf("can't make `%s`", dir))
		write_atomic(fmt.tprintf("%s/make.slop", dir), program)
		self, self_err := os.get_executable_path(context.temp_allocator)
		if self_err != nil do self = os.args[0]
		// From where the `let` is written, so a path in it means what it would there.
		was_root := os.get_env(MAPPER_ROOT_VARIABLE, context.temp_allocator)
		was_reads := os.get_env(MAPPER_READS_VARIABLE, context.temp_allocator)
		was_here, _ := os.get_working_directory(context.temp_allocator)
		// Its own, as another build making the same package at once would remove this one's or add to it.
		told := private_name(fmt.tprintf("%s/reads.told", dir))
		_ = os.remove(told)
		os.set_env(MAPPER_ROOT_VARIABLE, root)
		os.set_env(MAPPER_READS_VARIABLE, told)
		os.set_working_directory(here)
		source := fmt.tprintf("%s/make.slop", dir)
		run: Child_Run
		if ir_only_build {
			runner := private_name(fmt.tprintf("%s/make", dir))
			defer os.remove(runner)
			run = build_checker(self, source, runner)
			if run.code == 0 && run.cant_start == "" {
				run = run_child({runner}, capture = true, timeout_seconds = LIMITED_SECONDS)
			}
		} else {
			run = run_child({self, "run", "--limited", source}, capture = true)
		}
		exit_if_told_to_stop()
		os.set_working_directory(was_here)
		os.set_env(MAPPER_READS_VARIABLE, was_reads)
		os.set_env(MAPPER_ROOT_VARIABLE, was_root)
		if run.cant_start != "" do return failed(pkg, d, fmt.tprintf("the compiler couldn't run itself: %s", run.cant_start))
		if run.code != 0 {
			said := said_shortly(strings.trim_prefix(strings.trim_space(string(run.stderr)), "error: "))
			help := said_by
			if run.timed_out || run.code == 128 + 14 { // SIGALRM, on Linux and macOS alike
				said = fmt.tprintf("`%s.%s` didn't finish in %d seconds", qualifier.name, callee.name, LIMITED_SECONDS)
				help = "It's run when the program is built, and stopped if it takes longer, so a check can't hang on it."
			} else if said == "" {
				said = fmt.tprintf("`%s.%s` ended with %d and said nothing", qualifier.name, callee.name, run.code)
				help = ""
			}
			_ = os.remove(told)
			if shared != "" do try_write_atomic(fmt.tprintf("%s/%x.failed", shared, shared_key), said)
			return failed(pkg, d, said, help)
		}
		// What it made first, so that one without its list is made again.
		write_atomic(made, string(run.stdout))
		manifest, untracked := reads_as_they_are(told)
		write_atomic(reads, fmt.tprintf("%x:%x\n", shared_key, hash.fnv64a(run.stdout)), manifest)
		_ = os.remove(told)
		say_untracked(pkg, d, fmt.tprintf("%s.%s", qualifier.name, callee.name), untracked)
		remade = true
	}
	if shared != "" {
		copy := fmt.tprintf("%s/%x/%s", shared, shared_key, d.name)
		if (remade || !path_exists(fmt.tprintf("%s/%s.slop", copy, d.name))) && make_directories(copy) == nil {
			if text, err := os.read_entire_file(made, context.temp_allocator); err == nil do try_write_atomic(fmt.tprintf("%s/%s.slop", copy, d.name), string(text))
		}
		// Read from there too, as the other compiler does: a place in the package is then the same file to both, in an error and in
		// what a panic says of where it was.
		if path_exists(fmt.tprintf("%s/%s.slop", copy, d.name)) do return mapped_load(pkg, d, fmt.aprintf("%s/%x", shared, shared_key))
	}
	return mapped_load(pkg, d, dir)
}

// The directories of `from` and of each package of a project's that it imports, all the way down, sorted. A library's are in the compiler.
source_packages_from :: proc(from: ^Package) -> []string {
	seen := make(map[^Package]bool, context.temp_allocator)
	dirs := make([dynamic]string, context.temp_allocator)
	next := make([dynamic]^Package, context.temp_allocator)
	append(&next, from)
	seen[from] = true
	for len(next) > 0 {
		at := pop(&next)
		append(&dirs, at.dir)
		for &imports in at.imports {
			found := make([dynamic]^Package, context.temp_allocator)
			for q in imports.qualified do append(&found, q.pkg)
			for q in imports.listed do append(&found, q.pkg)
			append(&found, ..imports.stars[:])
			for p in found {
				if p == nil || p.lib != nil || p.dir == "" || p in seen do continue
				seen[p] = true
				append(&next, p)
			}
		}
	}
	slice.sort(dirs[:])
	return dirs[:]
}

// What's at a path the function looked at: a hash of the file, `d` and a hash of the names in a directory, or `-` where there's nothing.
// A link's has `>` and a hash of where it points after that: two files it could point to can be the same, as two time zones' often are,
// and what read it can say which, as `time.local()` names the zone /etc/localtime points to.
@(private = "file")
read_state :: proc(path: string) -> string {
	there :: proc(path: string) -> string {
		if path_is_dir(path) {
			entries, err := read_directory(path, context.temp_allocator)
			if err != nil do return "-"
			names := make([dynamic]string, context.temp_allocator)
			for e in entries do append(&names, e.name)
			slice.sort(names[:])
			return fmt.tprintf("d%x", hash.fnv64a(transmute([]u8)strings.join(names[:], "/", context.temp_allocator)))
		}
		data, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil do return "-"
		return fmt.tprintf("%x", hash.fnv64a(data))
	}
	if to, is_link := read_link(path); is_link do return fmt.tprintf("%s>%x", there(path), hash.fnv64a(transmute([]u8)to))
	return there(path)
}

// A line of a list that's never as it was, so what has it is made again each time: `?` is no state `read_state` gives.
UNSTABLE :: "?"

// The list that's kept: each path the program said it looked at, once, with what's there now.
//
// The program said what `stat` said of each path as it was about to read it, and that's compared with what `stat` says once it's hashed
// here. Where they differ, or a path read twice said two things, the file changed while the program ran, so what it made came from some
// of what was there before, and the hash is of what's there now: the line is UNSTABLE instead, and what was made is used this once and made
// again next time. The program said `?` itself for a file that kept changing as it was about to read it: see `LIMITED_READS`.
//
// What it read that couldn't be followed is said in `untracked`, and adds an UNSTABLE line: a path too long for the list or with a line
// break in it, or a program it started that it didn't also read. A program it did read is in the list, so a new one makes it again, and what
// it says is taken to follow from that and from what it's given.
reads_as_they_are :: proc(told: string) -> (manifest: string, untracked: string) {
	cleaned :: proc(path: string) -> string {
		clean, _ := filepath.clean(path, context.temp_allocator)
		return clean
	}
	data, _ := os.read_entire_file(told, context.temp_allocator)
	read := make(map[string]bool, context.temp_allocator)
	said := make(map[string]string, context.temp_allocator)
	order := make([dynamic]string, context.temp_allocator)
	started := make([dynamic]string, context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		if line == "" do continue
		tab := strings.index_byte(line, '\t')
		identity, path := line[:max(tab, 0)], line[tab+1:]
		switch {
		case line == "!start":
			untracked = "it started a program it looked for on PATH, which can't be followed"
			continue
		case identity == "!start":
			append(&started, path)
			continue
		case tab < 0:
			untracked = "it read a path too long to keep, or with a line break in it"
			continue
		}
		read[cleaned(path)] = true
		if was, again := said[path]; again {
			if was != identity do said[path] = UNSTABLE
			continue
		}
		said[path] = identity
		append(&order, path)
	}
	for path in order {
		state := UNSTABLE
		// Hashed first, then compared: a change after it is one to what was hashed, which the next build sees.
		if said[path] != UNSTABLE {
			state = read_state(path)
			if read_identity(path) != said[path] do state = UNSTABLE
		}
		fmt.sbprintf(&b, "%s\t%s\n", state, path)
	}
	for program in started {
		if cleaned(program) in read do continue
		untracked = fmt.tprintf("it started `%s` and didn't read it", program)
	}
	if untracked != "" do fmt.sbprintf(&b, "%s\t\n", UNSTABLE)
	return strings.to_string(b), untracked
}

// Says, where the `let` is, that what made it read what can't be followed, so it's made again on every build.
@(private = "file")
say_untracked :: proc(pkg: ^Package, d: ^Const_Decl, maker, why: string) {
	if why == "" do return
	help := "Have it read each program it starts, as `fs.readAt(path, 0, 1)` does, and start it by a path with a `/` in it, so a new version of the program makes it again."
	if !strings.has_prefix(why, "it started") do help = "A path in the list of what it read is a line of up to 4000 bytes."
	fmt.eprintfln("%s:%d:%d: warning: `%s` is made again on every build, as `%s` can't be followed: %s\n  help: %s", pkg.file.path, d.pos.line, d.pos.col, d.name, maker, why, help)
}

// Whether every path in the list is as it was. A list that isn't there is a package made before there were lists, or one not finished.
reads_unchanged :: proc(reads: string, header := "") -> bool {
	data, err := os.read_entire_file(reads, context.temp_allocator)
	if err != nil || !strings.has_prefix(string(data), header) do return false
	return validate_manifest(string(data[len(header):]))
}

validate_manifest :: proc(manifest: string) -> bool {
	text := manifest
	for line in strings.split_lines_iterator(&text) {
		tab := strings.index_byte(line, '\t')
		if tab < 0 do return false
		if line[tab + 1:] != "" do note_input(.File, line[tab + 1:])
		if line[:tab] == UNSTABLE || read_state(line[tab + 1:]) != line[:tab] do return false
	}
	return true
}

// XXH3 requires a non-nil input even for the empty file.
mapper_hash :: proc(data: []u8) -> u64 {
	return len(data) == 0 ? 0x2d06800538d394c2 : xxhash.XXH3_64(data)
}

// A writer or prepared runtime may be replaced in place between builds.
// The manifest identifies the whole object set, including the link recipe. By what they hold, not where, so a kit moved elsewhere is the same
// kit. Kept for the process, past the program it was asked for.
@(private = "file")
ir_checker_identity: string

ir_checker_key :: proc() -> string {
	if ir_checker_identity == "" {
		plugin := os.get_env("SLOPPY_LAB_PLUGIN", context.temp_allocator)
		runtime := os.get_env("SLOPPY_LAB_IR_ONLY", context.temp_allocator)
		// Chosen by `--backend`: the kit's.
		if backend != .Default do plugin, runtime = kit_writer, kit_runtime
		ir_checker_identity = fmt.aprintf("ir-2:%t:%s:%s:%s", ir_only_release, read_state(plugin), read_state(fmt.tprintf("%s/artifacts.sha256", runtime)),
		                                 read_state(fmt.tprintf("%s/rules.id", runtime)), allocator = base_runtime.heap_allocator())
	}
	return ir_checker_identity
}

// A batch changes the checker's input, not its program.
build_checker :: proc(self, source, runner: string) -> (run: Child_Run) {
	if ir_only_build {
		if ir_only_release do return run_child({self, "build", "--limited", "--release", "-o", runner, source}, capture = true)
		return run_child({self, "build", "--limited", "-o", runner, source}, capture = true)
	}
	if path_exists(runner) do return
	_ = make_directories(filepath.dir(runner))
	tmp := private_name(runner)
	run = run_child({self, "build", "--limited", "-o", tmp, source}, capture = true)
	if run.code == 0 && run.cant_start == "" do publish(tmp, runner)
	return
}

// The package that's in `dir`, as the one file `NAME/NAME.slop`.
@(private = "file")
mapped_load :: proc(pkg: ^Package, d: ^Const_Decl, dir: string) -> (^Package, bool) {
	made := fmt.aprintf("%s/%s/%s.slop", dir, d.name, d.name)
	// A project of its own, as it's nobody's source: its one package is what the `let` names.
	project := c.projects[dir] or_else nil
	if project == nil {
		project = new(Project)
		project.root, project.source, project.marker, project.name, project.made = dir, dir, made, "made", true
		append(&project.exports, d.name)
		c.projects[dir] = project
	}
	loaded := load_package(pkg, Import_Decl{path = d.name, pos = d.pos, end = d.value.end, path_end = d.value.end, stop = d.value.end}, fmt.tprintf("%s/%s", dir, d.name), project, d.name)
	c.pkg, c.file = pkg, pkg.file
	// Its file is in the cache, where nobody wrote it, so each error in it points back to the `let` too: those said while loading it, and those to come.
	if loaded != nil && loaded.file != nil && loaded.file.made_by.label == "" {
		loaded.literal_facts = d.literal_facts
		loaded.file.made_by = Related{d.pos, d.value.end, fmt.aprintf("`%s` was made by this when the program was built", d.name), pkg.file}
		for &said in loaded.file.diagnostics do append(&said.related, loaded.file.made_by)
	}
	return loaded, true
}
