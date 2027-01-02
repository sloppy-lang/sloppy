#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/posix"

// What of a kit the compiler makes: the C that std's packages link and the headers they declare from, prepared as a build prepares a program's
// (backend_kit_prepare.odin). A build makes a program's the first time it's linked. Std's is the same for everyone, and a machine without a C compiler has it
// too, so it comes with the kit, in `std/` in each of its runtimes: this machine's, one for each sanitizer and for a `sim test`, and each target's.
//
// What's kept names std's files as the compiler has them, `<std>/sl_random.c` (std_files.odin), and no other file of this machine's, so a kit can be taken to
// another. `std/id` says which of the compiler's files it was made from (lab_std_id), and a build holds that to its own.

KIT_COMMAND :: "__kit"
KIT_C_COMMAND :: "__kit-c"

// Which clang made what's in `std/`, beside it.
@(private = "file")
KIT_STD_CLANG :: "clang"

// `sloppy __kit KIT COMPILER_DIR`, which kit/build.sh runs once KIT has its runtimes, made from the sources in COMPILER_DIR. What's there already and is still
// right is kept, so after a change to one C file, only what's made of it is made again.
run_kit :: proc(args: []string) -> int {
	if len(args) != 2 {
		fmt.eprintfln("usage: sloppy %s KIT COMPILER_DIR", KIT_COMMAND)
		return 2
	}
	kit, err := absolute_path(args[0])
	if err != nil do return kit_failed("there's no kit at %s", args[0])
	runtimes := kit_runtimes(kit)
	if len(runtimes) == 0 do return kit_failed("the kit at %s has no runtime", kit)
	if changed := kit_sources_changed(args[1]); changed != "" do return kit_failed("%s isn't as this compiler has it. Build the compiler again, and then the kit.", changed)
	// The kit's own clang, where it carries one, with the flags a preparation has and no others.
	posix.setenv("SLOPPY_KIT", strings.clone_to_cstring(kit), true)
	posix.setenv("CLANG_NO_DEFAULT_CONFIG", "1", true)
	posix.unsetenv("SLOPPY_CC")
	clang, no_clang := kit_clang()
	if clang == "" do return kit_failed("preparing std's C takes clang, and %s", no_clang)
	said := run_child({clang, "--version"}, capture = true)
	if said.cant_start != "" || said.code != 0 do return kit_failed("can't run %s", clang)
	version, _, _ := strings.partition(string(said.stdout), "\n")
	id := lab_std_id()
	for at in runtimes {
		std := fmt.tprintf("%s/%s/%s", kit, at, LAB_IR_STD)
		if kit_says(std, KIT_STD_CLANG) != version do os.remove_all(std)
		// Without it until the rest is there, as no build takes what's half made.
		if kit_says(std, LAB_IR_STD_ID) != id do os.remove(fmt.tprintf("%s/%s", std, LAB_IR_STD_ID))
		if problem := make_directories(std); problem != nil do return kit_failed("can't make %s: %s", std, os.error_string(problem))
		write_atomic(fmt.tprintf("%s/%s", std, KIT_STD_CLANG), version)
	}
	work, made := kit_temporary_dir()
	if !made do return kit_failed("can't make a temporary directory")
	defer os.remove_all(work)
	if !kit_write_std(work) do return kit_failed("can't write std's files to %s", work)
	// Those who prepare it find it here, as the directory they name it by.
	if posix.chdir(strings.clone_to_cstring(work)) != .OK do return kit_failed("can't work in %s", work)

	// A program for a runtime at a time, each by this compiler started again, as what it's built for is set once for a run.
	programs := kit_std_programs()
	commands := make([dynamic][]string)
	for at in runtimes do for program in programs {
		command := make([]string, 5)
		command[0], command[1], command[2], command[3], command[4] = string(self_binary()), KIT_C_COMMAND, kit, at, program.text
		append(&commands, command)
	}
	runs := run_children(commands[:], capture = true, at_most = os.get_processor_core_count())
	wrong := false
	used := make(map[string]bool)
	left_out := make([dynamic]string)
	for run, i in runs {
		at, name := commands[i][3], programs[i % len(programs)].name
		if run.cant_start != "" || run.code != 0 {
			wrong = true
			why := run.cant_start != "" ? run.cant_start : strings.trim_space(string(run.stderr))
			fmt.eprintfln("sloppy: %s for %s: %s", name, at, why != "" ? why : fmt.tprintf("ended with %d", run.code))
			continue
		}
		for line in strings.split_lines(strings.trim_space(string(run.stdout))) {
			key, _, lacks := strings.partition(line, "\t")
			used[fmt.aprintf("%s/%s", at, key)] = true
			// A variant's the same as the runtime it's one of.
			if lacks != "" && strings.has_suffix(at, "runtime") do add_once(&left_out, fmt.aprintf("%s: %s", at, lacks))
		}
	}
	if wrong do return 1
	for said in left_out do fmt.eprintfln("sloppy: %s. A program that needs it is refused.", said)
	for at in runtimes do kit_tidy(kit, at, used)
	for at in runtimes do if above, _, variant := strings.partition(at, "runtime/"); variant != "" do kit_share(kit, fmt.tprintf("%sruntime", above), variant)
	for at in runtimes do write_atomic(fmt.tprintf("%s/%s/%s/%s", kit, at, LAB_IR_STD, LAB_IR_STD_ID), id)
	return 0
}

// `sloppy __kit-c KIT RUNTIME PROGRAM`: prepares what the packages of PROGRAM, which is its text, link of std's C, for the runtime at RUNTIME in KIT, holds what
// they declare to the headers, as a build does, and prints the name of each preparation, with why after a tab where a file can't be compiled. run_kit starts it,
// where std's files are written out.
run_kit_c :: proc(args: []string) -> int {
	if len(args) != 3 do return 2
	kit, at := args[0], args[1]
	kit_beside, kit_dir = true, kit
	kit_build_for(kit, at)
	prepared, ok := kit_prepare_std(fmt.aprintf("%s/%s", kit, at), args[2])
	if !ok do return 1
	for &p in prepared do fmt.printfln("%s\t%s", filepath.base(p.dir), p.lacks == {} ? "" : lab_ir_lacks_said(&p))
	return 0
}

// Prepares what the packages of a program link of std's C, for a runtime, in a directory where kit_write_std put std's files. Says what's wrong where it can't.
kit_prepare_std :: proc(runtime, program: string) -> (prepared: []Lab_IR_Prepared, ok: bool) {
	kit_makes_std = true
	file := new(Source_File)
	file.path, file.text = "std.slop", program
	check_program(file)
	if kit_said_errors(file) do return nil, false
	why: string
	_, _, prepared, why = lab_ir_imports(runtime)
	if kit_said_errors(file) do return nil, false
	if why != "" {
		fmt.eprintln(strings.trim_prefix(why, LAB_IR_WRONG))
		return nil, false
	}
	return prepared, true
}

@(private = "file")
kit_failed :: proc(format: string, args: ..any) -> int {
	fmt.eprintfln("sloppy: %s", fmt.tprintf(format, ..args))
	return 1
}

@(private = "file")
kit_said_errors :: proc(file: ^Source_File) -> bool {
	wrong := files_with_errors(file)
	for source in wrong do fmt.eprint(format_diagnostics(source))
	return len(wrong) > 0
}

// What a small file of a runtime's `std/` says, or "" where there's none.
@(private = "file")
kit_says :: proc(std, name: string) -> string {
	text, err := os.read_entire_file(fmt.tprintf("%s/%s", std, name), context.temp_allocator)
	return err == nil ? string(text) : ""
}

// The runtimes a kit has, by their paths in it, a variant's after the one it's a variant of: `runtime`, `runtime/asan`, `aarch64-linux-musl/runtime`.
@(private = "file")
kit_runtimes :: proc(kit: string) -> []string {
	tops := make([dynamic]string, context.temp_allocator)
	append(&tops, "runtime")
	for target in KIT_TARGETS do append(&tops, fmt.tprintf("%s/runtime", target.triple))
	found := make([dynamic]string)
	for top in tops do for variant in ([]string{"", "/sim", "/asan", "/asan-sim", "/tsan", "/tsan-sim"}) {
		at := fmt.aprintf("%s%s", top, variant)
		if path_exists(fmt.tprintf("%s/%s/runtime.id", kit, at)) do append(&found, at)
	}
	return found[:]
}

// What a build that reads that runtime sets of itself by its options.
@(private = "file")
kit_build_for :: proc(kit, at: string) {
	above, _, below := strings.partition(at, "runtime")
	for target in KIT_TARGETS do if above == fmt.tprintf("%s/", target.triple) {
		lab_target = {triple = target.triple, arch = target.arch, dir = fmt.aprintf("%s/%s", kit, target.triple)}
	}
	variant := strings.trim_prefix(below, "/")
	lab_sim = strings.has_suffix(variant, "sim")
	if strings.has_prefix(variant, "asan") do lab_sanitizer = "address"
	if strings.has_prefix(variant, "tsan") do lab_sanitizer = "thread"
}

// A program that links some of std's C, and what it's called where something's wrong with it.
@(private = "file")
Kit_Program :: struct {
	name, text: string,
}

// Programs that have all of it between them: one for each database engine, and for each library that links C or declares it, with what's in it only beside another
// library, as what a client of `http` has for `grpc`. What a library has for an engine, as `notify` does, takes one with a database on that.
@(private = "file")
kit_std_programs :: proc() -> []Kit_Program {
	has_c :: proc(text: string) -> bool {
		source := Source_File{path = "<std>", text = text, internal = true}
		ast := parse_file(&source)
		return len(ast.links) > 0 || len(ast.includes) > 0
	}
	found := make([dynamic]Kit_Program)
	for engine in KIT_ENGINES do append(&found, Kit_Program{engine, kit_schema(engine)})
	for lib in LIBRARIES {
		name := fmt.aprintf("%s%s", STD, lib.name)
		if has_c(all_with(lib, context.temp_allocator)) {
			imports := strings.builder_make()
			fmt.sbprintfln(&imports, "import %s", name)
			for with in lib.with do fmt.sbprintfln(&imports, "import %s%s", STD, with.library)
			append(&found, Kit_Program{name, strings.to_string(imports)})
		}
		for engine in KIT_ENGINES do if has_c(engine == "sqlite" ? lib.sqlite : lib.postgres) {
			append(&found, Kit_Program{fmt.aprintf("%s with %s", name, engine), fmt.aprintf("import %s\n%s", name, kit_schema(engine))})
		}
	}
	return found[:]
}

@(private = "file", rodata)
KIT_ENGINES := []string{"postgres", "sqlite"}

// What gives a program an engine's driver, with decimals on SQLite, which have C of their own.
kit_schema :: proc(engine: string) -> string {
	return engine == "sqlite" ? "schema sqlite { create table amounts (amount text collate decimal); }\n" : "schema {}\n"
}

// A file that a kit is made of, the runtime's or std's C, and that isn't on disk in the compiler's directory as this compiler has it, by its path there. Or ""
// if each is.
kit_sources_changed :: proc(compiler_dir: string) -> string {
	Look :: struct {
		dir, changed: string,
	}
	look := Look{dir = compiler_dir}
	each :: proc(look: ^Look, path, text: string) {
		if look.changed != "" do return
		now, err := os.read_entire_file(fmt.tprintf("%s/%s", look.dir, path), context.temp_allocator)
		if err != nil || string(now) != text do look.changed = strings.clone(path)
	}
	each(&look, "runtime/sloppy.h", RUNTIME_H)
	each(&look, "runtime/tasks.h", TASKS_H)
	each_std_file(&look, proc(look: ^Look, path, text: string) {each(look, fmt.tprintf("lib/%s", path), text)})
	for from in RUNTIME_PACKAGES {
		count := 0
		for file in from.files do if lab_runtime_source(file.name) {
			each(&look, fmt.tprintf("%s/%s", from.name, file.name), string(file.data))
			count += 1
		}
		// A file that's new has nothing here to compare it with.
		now, _ := os.read_all_directory_by_path(fmt.tprintf("%s/%s", compiler_dir, from.name), context.temp_allocator)
		for file in now do if lab_runtime_source(file.name) do count -= 1
		if look.changed == "" && count != 0 do look.changed = from.name
	}
	return look.changed
}

// A directory of this run's own, by its real path.
kit_temporary_dir :: proc() -> (dir: string, ok: bool) {
	base := os.get_env("TMPDIR", context.temp_allocator)
	if base == "" do base = "/tmp"
	template := strings.clone_to_cstring(fmt.tprintf("%s/sloppy-kit-XXXXXX", base))
	if posix.mkdtemp(([^]u8)(rawptr(template))) == nil do return "", false
	return kit_realpath(string(template)), true
}

// Std's files, in `work` by the paths they have in a preparation.
kit_write_std :: proc(work: string) -> bool {
	To :: struct {
		dir:    string,
		failed: bool,
	}
	to := To{dir = fmt.aprintf("%s/%s", work, STD_DIR)}
	each_std_file(&to, proc(to: ^To, path, text: string) {
		at := fmt.tprintf("%s/%s", to.dir, path)
		to.failed ||= make_directories(filepath.dir(at)) != nil || os.write_entire_file(at, transmute([]u8)text) != nil
	})
	return !to.failed
}

// Takes what no library links any more out of a runtime's `std/`, and what preparing it left there: its locks, and the headers it read.
@(private = "file")
kit_tidy :: proc(kit, at: string, used: map[string]bool) {
	runtime := fmt.tprintf("%s/%s", kit, at)
	inside, _ := os.read_all_directory_by_path(runtime, context.temp_allocator)
	for entry in inside do if strings.has_prefix(entry.name, ".headers-") do os.remove_all(entry.fullpath)
	kept, _ := os.read_all_directory_by_path(fmt.tprintf("%s/%s", runtime, LAB_IR_STD), context.temp_allocator)
	for entry in kept {
		switch {
		case entry.name == KIT_STD_CLANG, entry.name == LAB_IR_STD_ID:
		case fmt.tprintf("%s/%s", at, entry.name) in used: os.remove(fmt.tprintf("%s/%s", entry.fullpath, CACHE_LOCK))
		case: os.remove_all(entry.fullpath)
		}
	}
}

// What a variant has the same as the runtime it's a variant of is a link to that one's, as the rest of it is (backend_kit_make.odin): a kit is carried, so it
// holds each once.
@(private = "file")
kit_share :: proc(kit, plain, variant: string) {
	Prepared_File :: struct {
		key, name, path, digest: string,
	}
	files_in :: proc(std: string) -> []Prepared_File {
		found := make([dynamic]Prepared_File, context.temp_allocator)
		keys, _ := os.read_all_directory_by_path(std, context.temp_allocator)
		for key in keys do if key.type == .Directory {
			files, _ := os.read_all_directory_by_path(key.fullpath, context.temp_allocator)
			for file in files do if file.type == .Regular {
				text, err := os.read_entire_file(file.fullpath, context.temp_allocator)
				if err == nil do append(&found, Prepared_File{key.name, file.name, file.fullpath, sha256_hex(text)})
			}
		}
		return found[:]
	}
	has := make(map[string]Prepared_File, context.temp_allocator)
	for file in files_in(fmt.tprintf("%s/%s/%s", kit, plain, LAB_IR_STD)) do has[file.digest] = file
	for file in files_in(fmt.tprintf("%s/%s/%s/%s", kit, plain, variant, LAB_IR_STD)) {
		shared := has[file.digest] or_continue
		link := private_name(file.path)
		if os.symlink(fmt.tprintf("../../../%s/%s/%s", LAB_IR_STD, shared.key, shared.name), link) == nil do publish(link, file.path)
	}
}
