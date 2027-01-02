#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sys/posix"

// The runtime of a kit, which kit/build.sh has the compiler make, for this machine or for a target. It's a directory with what programs are linked with, and
// how:
//
//   runtime.o            the runtime, whole in one object, which kit/prepare makes out of its Odin: a link leaves out what the program doesn't use
//   runtime-release.o    the same for a release, and runtime-release.bc, its bitcode, which the LLVM writer inlines from as it writes a program
//   link.txt             the linker and its arguments, each on a line, with @OBJECTS@ and @OUTPUT@ for those. link-static.txt is for `--static`, where this
//                        machine's C library has libc.a
//   libpg_query.a        what std/pgparse links
//   runtime.id           what it was made from (lab_runtime_id)
//   artifacts.sha256     the SHA-256 of every other file, so its own stands for the whole runtime
//
// A target's has the target's C library too, as zig builds it, and cflags.txt, what C is compiled for the target with. Nothing else ever runs zig.
//
// sim/ has all of it again with the simulation, for a `sim test`, and asan/, tsan/, asan-sim/ and tsan-sim/ have it with a sanitizer (lab_kit_variant). Where
// one of these has the same file as the runtime above it, it has a link to that one, as a kit that's carried to other machines is large enough.

KIT_RUNTIME_COMMAND :: "__kit-runtime"

@(private = "file")
Kit_Making :: struct {
	out, objects:  string, // the runtime's directory, and the one in it where kit/prepare puts what it makes
	clang:         string,
	llvm, lld:     string, // the kit's own LLVM writer and linker, or "" where it has none
	portable:      bool, // it's for other machines than this one: see backend_kit_link.odin
	pg_query:      string, // the archive with libpg_query
	target:        Kit_Target, // or none, for this machine
	zig:           string,
	libs, gooey:   string, // the libraries built for the target by kit/libs.sh and kit/gooey.sh, or ""
	libc:          []string, // the files of the target's C library, as zig has them
	libc_names:    string, // what those define
	target_cflags: string,
}

// A runtime as it's made, with the SHA-256 of each of its files.
@(private = "file")
Kit_Runtime :: struct {
	dir:   string,
	files: map[string]string,
	above: ^Kit_Runtime, // the one it's a variant of
}

// `sloppy __kit-runtime COMPILER_DIR OUT`, with what it's for: see kit/build.sh. OUT is a directory that isn't there yet.
run_kit_runtime :: proc(args: []string) -> int {
	m: Kit_Making
	triple, compiler: string
	sanitizers := false
	options := []struct {
		name:  string,
		value: ^string,
	}{{"--llvm", &m.llvm}, {"--lld", &m.lld}, {"--pg-query", &m.pg_query}, {"--target", &triple}, {"--zig", &m.zig}, {"--target-libs", &m.libs}, {"--gooey-libs", &m.gooey}}
	read: for i := 0; i < len(args); i += 1 {
		for option in options do if args[i] == option.name && i + 1 < len(args) {
			i += 1
			option.value^ = args[i]
			continue read
		}
		switch {
		case args[i] == "--sanitizers": sanitizers = true
		case args[i] == "--portable": m.portable = true
		case strings.has_prefix(args[i], "-"): kit_stop("%s: unknown or unfinished option %s", KIT_RUNTIME_COMMAND, args[i])
		case compiler == "": compiler = args[i]
		case: m.out = args[i]
		}
	}
	if m.out == "" do kit_stop("usage: sloppy %s COMPILER_DIR OUT [OPTION...]", KIT_RUNTIME_COMMAND)
	if changed := kit_sources_changed(compiler); changed != "" do kit_stop("%s isn't as this compiler has it. Build the compiler again, and then the kit.", changed)
	m.portable ||= m.lld != ""
	m.objects = fmt.aprintf("%s/objects", m.out)
	if err := make_directories(m.objects); err != nil do kit_stop("can't make %s: %s", m.objects, os.error_string(err))
	// Only this machine's runtime has it. A target's comes with the target's libraries, and the compiler may have none for this machine then.
	if m.pg_query == "" && triple == "" do m.pg_query = fmt.aprintf("%s/sql/lib/libpg_query_runtime.a", compiler)
	for path in ([]^string{&compiler, &m.out, &m.objects, &m.pg_query, &m.llvm, &m.lld, &m.libs, &m.gooey}) do if path^ != "" {
		whole, err := absolute_path(path^)
		if err != nil do kit_stop("can't find %s: %s", path^, os.error_string(err))
		path^ = whole
	}
	// Alpine's clang has a configuration file, with -fstack-clash-protection for everything. The runtime is compiled as it says itself, and nothing else.
	posix.setenv("CLANG_NO_DEFAULT_CONFIG", "1", true)
	m.clang = kit_find_program("clang")
	if m.clang == "" do kit_stop("preparing the runtime takes clang, and there's none on the PATH")
	if triple != "" {
		for target in KIT_TARGETS do if target.triple == triple do m.target = target
		if m.target.triple == "" do kit_stop("a kit can't hold a runtime for %s, only for %s", triple, kit_targets_said())
		lab_target = {triple = triple, arch = m.target.arch}
		kit_take_target(&m)
	}

	variants := make([dynamic]string)
	if sanitizers do append(&variants, "asan", "tsan")
	// A `sim test` runs here, so of the targets, only one that this machine can run as it is has the simulation: see kit_own_target.
	if triple == "" || m.target.arch == LAB_HOST_ARCH && m.target.loader == "" do append(&variants, "sim")
	if sanitizers do append(&variants, "asan-sim", "tsan-sim")
	kit_make_objects(&m, compiler, variants[:])
	runtime := Kit_Runtime{dir = m.out}
	kit_make_runtime(&m, &runtime, "")
	for name in variants {
		variant := Kit_Runtime{dir = fmt.aprintf("%s/%s", m.out, name), above = &runtime}
		if err := make_directories(variant.dir); err != nil do kit_stop("can't make %s: %s", variant.dir, os.error_string(err))
		kit_make_runtime(&m, &variant, name)
		kit_seal(&variant)
		runtime.files[fmt.aprintf("%s/artifacts.sha256", name)] = variant.files["artifacts.sha256"]
	}
	kit_seal(&runtime)
	os.remove_all(m.objects)
	return 0
}

// What kit/prepare calls the runtime of a variant, and its release. A sanitized program is linked with the same runtime with `--release`.
@(private = "file")
kit_ways :: proc(variant: string) -> (way, release: string) {
	switch variant {
	case "": return "plain", "release"
	case "sim": return "sim", "sim-release"
	}
	return variant, ""
}

@(private = "file")
kit_make_objects :: proc(m: ^Kit_Making, compiler: string, variants: []string) {
	// The triple that the LLVM writer writes for where it isn't told of another: kit/llvm.cpp's HOST_TRIPLE.
	triple := m.target.triple
	if triple == "" do triple = fmt.aprintf("%s-%s-linux-%s", LAB_HOST_ARCH == .AArch64 ? "aarch64" : "x86_64", LAB_HOST_ARCH == .X86_64 && !lab_host_musl() ? "pc" : "unknown", lab_host_musl() ? "musl" : "gnu")
	odin := os.get_env("ODIN", context.allocator)
	program := fmt.aprintf("%s/prepare", m.objects)
	kit_run_tool(odin != "" ? odin : "odin", "build", fmt.aprintf("%s/kit/prepare", compiler), "-o:minimal", fmt.aprintf("-out:%s", program))
	command := make([dynamic]string)
	append(&command, program, fmt.aprintf("%s/rt", compiler), m.objects, triple, "--clang", m.clang)
	if m.llvm != "" do append(&command, "--writer", m.llvm)
	way, release := kit_ways("")
	append(&command, way, release)
	for variant in variants {
		way, release = kit_ways(variant)
		append(&command, way)
		if release != "" do append(&command, release)
	}
	kit_run_tool(..command[:])
}

@(private = "file")
kit_make_runtime :: proc(m: ^Kit_Making, r: ^Kit_Runtime, variant: string) {
	way, release := kit_ways(variant)
	kit_put_file(r, "runtime.o", fmt.tprintf("%s/%s.o", m.objects, way))
	if release != "" {
		kit_put_file(r, "runtime-release.o", fmt.tprintf("%s/%s.o", m.objects, release))
		if m.llvm != "" do kit_put_file(r, "runtime-release.bc", fmt.tprintf("%s/%s.bc", m.objects, release))
	}
	if strings.has_prefix(variant, "tsan") {
		// Without it, TSan looks into OpenSSL, whose locks it can't see, and now and then reports a race there.
		says := false
		kit_each_name(fmt.tprintf("%s/runtime.o", r.dir), &says, proc(says: ^bool, name: string, defined: bool) -> bool {
			says^ ||= defined && name == "__tsan_default_suppressions"
			return says^
		})
		if !says do kit_stop("the runtime for --tsan has no __tsan_default_suppressions: see kit/prepare/mend.odin")
	}
	kit_put(r, "runtime.id", lab_runtime_id())
	if m.target.triple != "" {
		kit_add_target(m, r)
		return
	}
	kit_put(r, "link.txt", kit_link_recipe(m, r, variant))
	if variant == "" && strings.has_prefix(string(kit_run_tool(m.clang, "-print-file-name=libc.a").stdout), "/") do kit_put(r, "link-static.txt", kit_link_recipe(m, r, variant, static = true))
	kit_put_file(r, "libpg_query.a", m.pg_query)
}

// How clang links a program on this machine, with the runtime standing in for the program's objects.
@(private = "file")
kit_link_recipe :: proc(m: ^Kit_Making, r: ^Kit_Runtime, variant: string, static := false) -> string {
	object, program := fmt.tprintf("%s/runtime.o", r.dir), fmt.tprintf("%s/program", r.dir)
	command := make([dynamic]string)
	append(&command, m.clang, "-###")
	if m.lld != "" || kit_find_program("ld.lld") != "" do append(&command, "-fuse-ld=lld")
	if m.lld != "" do append(&command, fmt.aprintf("--ld-path=%s", m.lld))
	if strings.has_prefix(variant, "asan") do append(&command, "-fsanitize=address,undefined")
	if strings.has_prefix(variant, "tsan") do append(&command, "-fsanitize=thread")
	if static do append(&command, "-static-pie")
	append(&command, "-o", program, object, "-lm")
	said := string(kit_run_tool(..command[:]).stderr)
	link: []string
	for line in strings.split_lines(said) do if strings.has_prefix(strings.trim_space(line), "\"") {
		if link != nil do kit_stop("clang links a program with more than one command:\n%s", said)
		link = kit_quoted_words(line)
	}
	if link == nil do kit_stop("clang doesn't say how it links a program:\n%s", said)
	linker := strings.has_prefix(link[0], "/") ? link[0] : kit_find_program(link[0])
	if name := filepath.base(linker); name != "ld.lld" && name != "ld" do kit_stop("a program is linked with ld.lld or ld, and clang links with %s here", link[0])
	link[0] = m.lld != "" ? "@LLD@" : m.portable ? "@LD@" : linker
	recipe, from_clang, unknown := kit_recipe_of(link, object, program, m.portable)
	if unknown != "" do kit_stop("a program is linked with %s, and a kit for other machines can't name that", unknown)
	for path in from_clang do kit_put_file(r, filepath.base(path), path)
	return fmt.aprintf("%s\n", strings.join(recipe, "\n"))
}

// A link's arguments as link.txt has them. The sanitizers' runtimes, which come with clang, are in the kit, and `from_clang` has where they are now. A recipe for
// other machines names nothing of this one's but the program's loader, which is the same on each: see kit_link_lines. Where it would have to, that's `unknown`.
kit_recipe_of :: proc(link: []string, object, program: string, portable: bool) -> (recipe, from_clang: []string, unknown: string) {
	out, copied := make([dynamic]string), make([dynamic]string)
	for arg, i in link {
		option, equals, path := strings.partition(arg, "=")
		if !strings.has_prefix(arg, "--") || equals == "" do option, equals, path = "", "", arg
		name := filepath.base(path)
		switch {
		case arg == object: append(&out, "@OBJECTS@")
		case arg == program: append(&out, "@OUTPUT@")
		case strings.has_prefix(path, "/") && strings.has_prefix(name, "libclang_rt."):
			append(&copied, path)
			append(&out, fmt.aprintf("%s%s@RUNTIME@/%s", option, equals, name))
		case portable && strings.has_prefix(arg, "-L"): add_once(&out, "@LIBDIRS@")
		case !portable, !strings.has_prefix(arg, "/"), i > 0 && link[i - 1] == "-dynamic-linker": append(&out, arg)
		case strings.has_suffix(name, "crt1.o"), name == "crti.o", name == "crtn.o": append(&out, fmt.aprintf("@LIBC@/%s", name))
		case strings.has_prefix(name, "crtbegin"), strings.has_prefix(name, "crtend"): append(&out, fmt.aprintf("@GCC@/%s", name))
		case: return nil, nil, arg
		}
	}
	return out[:], copied[:], ""
}

// The arguments of a command as clang prints it: each in quotes, with a backslash before a quote, a backslash or a dollar sign.
kit_quoted_words :: proc(line: string) -> []string {
	words := make([dynamic]string)
	word := strings.builder_make()
	inside := false
	for i := 0; i < len(line); i += 1 {
		switch {
		case line[i] == '"':
			if inside do append(&words, strings.clone(strings.to_string(word)))
			strings.builder_reset(&word)
			inside = !inside
		case inside:
			if line[i] == '\\' && i + 1 < len(line) do i += 1
			strings.write_byte(&word, line[i])
		}
	}
	return words[:]
}

// What every runtime for the target has of zig's, and what goes beside them: the C library's headers and the libraries', in include/, which C is compiled
// against, and their licenses, in licenses/.
@(private = "file")
kit_take_target :: proc(m: ^Kit_Making) {
	if m.zig == "" do kit_stop("--target needs --zig, for the target's C library")
	_, _, said := strings.partition(string(kit_run_tool(m.zig, "env").stdout), "lib_dir") // `.lib_dir = "/…"`, or `"lib_dir": "/…"` before zig 0.14
	zig, _, _ := strings.partition(strings.trim_left(said, "\" \t:="), "\"")
	include, licenses := fmt.aprintf("%s/include", filepath.dir(m.out)), fmt.aprintf("%s/licenses", filepath.dir(m.out))
	os.remove_all(include)
	os.remove_all(licenses)
	flags := strings.builder_make()
	fmt.sbprintfln(&flags, "--target=%s\n-nostdlibinc", m.target.triple)
	for name in m.target.headers {
		kit_copy_all(fmt.tprintf("%s/libc/include/%s", zig, name), fmt.tprintf("%s/%s", include, name))
		fmt.sbprintfln(&flags, "-isystem@INCLUDE@/%s", name)
	}
	zig_target := m.target.triple
	if m.target.loader != "" {
		zig_target = fmt.aprintf("%s.%s", m.target.triple, KIT_GLIBC)
		fmt.sbprintfln(&flags, "-D__GLIBC_MINOR__=%s", KIT_GLIBC[len("2."):])
	} else {
		if err := make_directories(licenses); err != nil do kit_stop("can't make %s: %s", licenses, os.error_string(err))
		if err := os.copy_file(fmt.tprintf("%s/musl.txt", licenses), fmt.tprintf("%s/libc/musl/COPYRIGHT", zig)); err != nil do kit_stop("zig has no license for musl: %s", os.error_string(err))
	}
	for held in ([][2]string{{m.libs, "libs"}, {m.gooey, "gooey"}}) do if held[0] != "" {
		kit_copy_all(fmt.tprintf("%s/licenses", held[0]), licenses)
		kit_copy_all(fmt.tprintf("%s/include", held[0]), fmt.tprintf("%s/%s", include, held[1]))
		fmt.sbprintfln(&flags, "-isystem@INCLUDE@/%s", held[1])
	}
	m.target_cflags = strings.to_string(flags)

	// zig builds the C library's files as it links a program with them, and says where they are.
	work, made := kit_temporary_dir()
	if !made do kit_stop("can't make a temporary directory")
	defer os.remove_all(work)
	source, program := fmt.aprintf("%s/c.c", work), fmt.aprintf("%s/c", work)
	if err := os.write_entire_file(source, "int main(void) { return 0; }\n"); err != nil do kit_stop("can't write %s: %s", source, os.error_string(err))
	linked := string(kit_run_tool(m.zig, "build-exe", "-lc", "-target", zig_target, "-OReleaseSmall", "--verbose-link", "--cache-dir", work, fmt.aprintf("-femit-bin=%s", program), source).stderr)
	m.libc = kit_linked_libc(linked, program, work, m.target.loader)
	if len(m.libc) < 3 || filepath.base(m.libc[0]) != "crt1.o" do kit_stop("zig doesn't say what it links a program for %s with:\n%s", zig_target, linked)
	names := make(map[string]bool)
	for path in m.libc[1:] do if !kit_each_name(path, &names, proc(names: ^map[string]bool, name: string, defined: bool) -> bool {
		if defined && name not_in names do names[strings.clone(name)] = true
		return false
	}) {
		kit_stop("can't read %s", path)
	}
	defined, _ := slice.map_keys(names)
	slice.sort(defined)
	m.libc_names = fmt.aprintf("%s\n", strings.join(defined, "\n"))
}

// The C library's files that zig linked `program` with, crt1.o first, from what it prints of its links. With an empty cache, zig links crt1.o and glibc's
// libraries before that, so only the program's own line counts.
kit_linked_libc :: proc(said, program, work, loader: string) -> []string {
	files := make([dynamic]string)
	for line in strings.split_lines(said) {
		words := strings.fields(line)
		if !strings.contains(line, "ld.lld") || !slice.contains(words, program) do continue
		for word in words {
			if !strings.has_prefix(word, "/") || strings.has_prefix(word, work) || word == loader do continue
			name := filepath.base(word)
			if name == "crt1.o" || strings.has_suffix(name, ".a") || strings.contains(name, ".so") do append(&files, word)
		}
		break
	}
	return files[:]
}

// What a runtime for the target has besides the runtime itself: the C library, and the target's libraries where it was given them.
@(private = "file")
kit_add_target :: proc(m: ^Kit_Making, r: ^Kit_Runtime) {
	archives, shared := make([dynamic]string), make([dynamic]string)
	for path in m.libc {
		name := filepath.base(path)
		kit_put_file(r, name, path)
		if strings.has_suffix(name, ".a") do append(&archives, fmt.aprintf("@RUNTIME@/%s", name))
		if strings.contains(name, ".so") do append(&shared, fmt.aprintf("@RUNTIME@/%s", name))
	}
	// What `-lm` and the like find. glibc's are zig's by the names they have there, as links: the compiler reads what a library has (kit_each_name), and can't
	// read a linker script. With musl they're all in libc.a.
	for lib in ([]string{"m", "pthread", "dl", "rt"}) {
		found := ""
		for path in m.libc do if strings.has_prefix(filepath.base(path), fmt.tprintf("lib%s.so.", lib)) do found = filepath.base(path)
		if found == "" {
			kit_put(r, fmt.aprintf("lib%s.a", lib), "!<arch>\n")
			continue
		}
		name := fmt.aprintf("lib%s.so", lib)
		r.files[name] = r.files[found]
		if err := os.symlink(found, fmt.tprintf("%s/%s", r.dir, name)); err != nil do kit_stop("can't write %s/%s: %s", r.dir, name, os.error_string(err))
	}
	for held in ([]string{m.libs, m.gooey}) do if held != "" {
		inside, err := os.read_all_directory_by_path(fmt.tprintf("%s/lib", held), context.allocator)
		if err != nil do kit_stop("can't read %s/lib: %s", held, os.error_string(err))
		for file in inside do kit_put_file(r, file.name, file.fullpath)
	}
	kit_put(r, "libc.names", m.libc_names)
	kit_put(r, "cflags.txt", m.target_cflags)

	linker := m.lld != "" ? "@LLD@" : kit_find_program("ld.lld")
	if linker == "" do kit_stop("a program for another target is linked with ld.lld, and there's none on the PATH")
	recipe := make([dynamic]string)
	append(&recipe, linker, "-m", m.target.arch == .AArch64 ? "aarch64linux" : "elf_x86_64", "--build-id", "--eh-frame-hdr", "-z", "now")
	if m.target.loader != "" do append(&recipe, "-dynamic-linker", m.target.loader)
	else do append(&recipe, "-static")
	append(&recipe, "-o", "@OUTPUT@", "@RUNTIME@/crt1.o", "@OBJECTS@", "-L@RUNTIME@")
	if len(shared) > 0 {
		append(&recipe, "--as-needed")
		append(&recipe, ..shared[:])
		append(&recipe, "--no-as-needed")
	}
	append(&recipe, "--start-group")
	append(&recipe, ..archives[:])
	append(&recipe, "--end-group")
	kit_put(r, "link.txt", fmt.tprintf("%s\n", strings.join(recipe[:], "\n")))
}

// Puts a file in a runtime, or a link to the same one in the runtime above it.
@(private = "file")
kit_put :: proc(r: ^Kit_Runtime, name, text: string) {
	path := fmt.tprintf("%s/%s", r.dir, name)
	digest := sha256_hex(transmute([]u8)text)
	r.files[strings.clone(name)] = digest
	err: os.Error
	if r.above != nil && r.above.files[name] == digest do err = os.symlink(fmt.tprintf("../%s", name), path)
	else do err = os.write_entire_file(path, text)
	if err != nil do kit_stop("can't write %s: %s", path, os.error_string(err))
}

@(private = "file")
kit_put_file :: proc(r: ^Kit_Runtime, name, from: string) {
	data, err := os.read_entire_file(from, context.allocator)
	if err != nil do kit_stop("can't read %s: %s", from, os.error_string(err))
	kit_put(r, name, string(data))
}

// The last file of a runtime, with what each of the others has.
@(private = "file")
kit_seal :: proc(r: ^Kit_Runtime) {
	names, _ := slice.map_keys(r.files)
	slice.sort(names)
	text := strings.builder_make()
	for name in names do fmt.sbprintfln(&text, "%s %s", name, r.files[name])
	kit_put(r, "artifacts.sha256", strings.to_string(text))
}

@(private = "file")
kit_copy_all :: proc(from, to: string) {
	if err := os.copy_directory_all(to, from); err != nil do kit_stop("can't copy %s to %s: %s", from, to, os.error_string(err))
}

@(private = "file")
kit_run_tool :: proc(command: ..string) -> Child_Run {
	run := run_child(command, capture = true)
	if run.cant_start != "" do kit_stop("can't run %s: %s", command[0], run.cant_start)
	if run.code != 0 do kit_stop("%s failed:\n%s%s", strings.join(command, " "), string(run.stdout), string(run.stderr))
	return run
}

@(private = "file")
kit_stop :: proc(format: string, args: ..any) -> ! {
	fmt.eprintfln("sloppy: %s", fmt.tprintf(format, ..args))
	os.exit(1)
}
