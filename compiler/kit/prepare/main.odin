// Makes the runtime that a kit's programs are linked with, out of the Odin in compiler/rt: for each way of building a program, one object, of which the linker
// leaves out what the program doesn't use.
//
//	prepare RT OUT TRIPLE [--clang CLANG] [--writer LLVM_SO] [--text] WAY...
//
// RT is compiler/rt, TRIPLE what clang calls the machine it's for, and each WAY, one of `WAYS`, becomes OUT/WAY.o. With --writer, the kit's LLVM writer makes
// a release way's object, and OUT/WAY.bc beside it, which it inlines small procedures from as it writes a program. With --text, LLVM's text is left as
// OUT/WAY.ll, which says what each procedure takes and gives.
//
// Odin can only make an object with what it says itself, and that isn't all that's needed (see `mend`), so it writes LLVM's text, and clang makes the object.
// The compiler runs this for a kit (src/backend_kit_make.odin), and site/runtime.sh for the page.
package prepare

import "core:dynlib"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:thread"

Sanitizer :: enum {None, Address, Thread}

Way :: struct {
	name:      string,
	release:   bool,
	simulated: bool, // for a test program with a `sim test`
	sanitizer: Sanitizer,
}

WAYS :: []Way {
	{name = "plain"},
	{name = "release", release = true},
	{name = "asan", sanitizer = .Address},
	{name = "tsan", sanitizer = .Thread},
	{name = "sim", simulated = true},
	{name = "sim-release", simulated = true, release = true},
	{name = "asan-sim", simulated = true, sanitizer = .Address},
	{name = "tsan-sim", simulated = true, sanitizer = .Thread},
}

Settings :: struct {
	out, triple, clang: string,
	source, rt:         string, // a copy of RT without its tests, as Odin builds those too, and RT
	assembly:           string, // what of RT is written in this machine's assembly, which goes at the end of LLVM's text
	left_alone:         [Sanitizer][dynamic]string, // the procedures that each sanitizer mustn't see into
	odin:               []string, // what Odin is told of the machine
	wasm:               bool,
	writer:             Writer,
	keeps_text:         bool,
}

// `lab_prepare_runtime` of the kit's LLVM writer.
Writer :: proc "c" (bitcode, promoted, object: cstring, said: [^]u8, room: uint) -> i32

Job :: struct {
	way:      Way,
	settings: ^Settings,
	problem:  string,
}

main :: proc() {
	if len(os.args) < 5 do fail("usage: prepare RT OUT TRIPLE [--clang CLANG] [--writer LLVM_SO] [--text] WAY...")
	s := Settings{out = os.args[2], triple = os.args[3], clang = "clang"}
	jobs: [dynamic]Job
	for i := 4; i < len(os.args); i += 1 {
		switch arg := os.args[i]; arg {
		case "--clang", "--writer":
			i += 1
			if i == len(os.args) do fail("%s needs a path", arg)
			if arg == "--clang" do s.clang = os.args[i]
			else do s.writer = load_writer(os.args[i], s.triple)
		case "--text":
			s.keeps_text = true
		case:
			found := false
			for way in WAYS do if way.name == arg {
				append(&jobs, Job{way = way, settings = &s})
				found = true
			}
			if !found do fail("there's no way to build called %q", arg)
		}
	}
	linux := strings.contains(s.triple, "linux")
	musl := strings.has_suffix(s.triple, "musl") ? "-define:MUSL=true" : "-define:MUSL=false"
	switch {
	case linux && strings.has_prefix(s.triple, "x86_64-"): s.odin = {"-target:linux_amd64", "-microarch:x86-64", "-reloc-mode:pic", musl}
	case linux && strings.has_prefix(s.triple, "aarch64-"): s.odin = {"-target:linux_arm64", "-microarch:generic", "-reloc-mode:pic", musl}
	case strings.has_prefix(s.triple, "wasm32-"): s.odin, s.wasm = {"-target:wasi_wasm32", "-microarch:generic"}, true
	case: fail("the runtime isn't written for %s", s.triple)
	}

	s.rt = os.args[1]
	s.source = fmt.aprintf("%s/rt", s.out)
	_ = os.remove_all(s.source)
	assembly := strings.builder_make()
	copy_sources(s.rt, s.source, "_wasm32.s" if s.wasm else "", &assembly, &s.left_alone)
	for path in ([]^string{&s.rt, &s.source, &s.out}) {
		whole, err := os.get_absolute_path(path^, context.allocator)
		if err != nil do fail("can't find %s: %v", path^, err)
		path^ = whole
	}
	s.assembly = strings.to_string(assembly)
	workers: [dynamic]^thread.Thread
	for &job in jobs do append(&workers, thread.create_and_start_with_poly_data(&job, proc(job: ^Job) {job.problem = make_object(job.settings, job.way)}, init_context = context))
	thread.join_multiple(..workers[:])
	_ = os.remove_all(s.source)
	for job in jobs do if job.problem != "" do fail("%s: %s", job.way.name, job.problem)
}

// One way's object. Gives what went wrong, if something did.
//
// Odin only writes its text, and leaves it to clang to optimize that. When both do, loops are unrolled twice over, which makes hardly anything quicker, and
// hashing a short name, sorting numbers and making a UUID take 10 to 15% more instructions.
//
// clang puts a sanitizer's code in after that, as it does for C. Odin does so first if it's told of the sanitizer, and then every variable of a procedure has a
// place of its own in memory, with what the address sanitizer keeps around each. Made like that, what the runtime does most takes from half as long again to
// five times as long.
make_object :: proc(s: ^Settings, way: Way) -> (problem: string) {
	out := fmt.aprintf("%s/%s", s.out, way.name)
	text_dir, text_path, bitcode := fmt.aprintf("%s.text", out), fmt.aprintf("%s.ll", out), fmt.aprintf("%s.clang.bc", out)
	object, promoted := fmt.aprintf("%s.o", out), fmt.aprintf("%s.bc", out)
	_ = os.remove_all(text_dir)
	if err := os.make_directory_all(text_dir); err != nil do return fmt.aprintf("can't make %s: %v", text_dir, err)

	odin: [dynamic]string
	command := os.get_env("ODIN", context.temp_allocator)
	append(&odin, command != "" ? command : "odin", "build", s.source, "-build-mode:llvm-ir", "-use-single-module", "-no-entry-point", "-default-to-nil-allocator", "-disable-init-fini",
	       "-disable-non-constant-globals", "-source-code-locations:filename", "-o:minimal", fmt.aprintf("-out:%s", text_dir))
	append(&odin, ..s.odin)
	append(&odin, fmt.aprintf("-define:RELEASE=%v", way.release), fmt.aprintf("-define:TRACE=%v", !way.release), fmt.aprintf("-define:SIM=%v", way.simulated))
	switch way.sanitizer {
	case .None: append(&odin, "-no-bounds-check", "-disable-assert")
	case .Address: append(&odin, "-define:ADDRESS_SANITIZER=true", "-debug") // with lines, for its reports
	case .Thread: append(&odin, "-define:THREAD_SANITIZER=true", "-debug")
	}
	if why := run(..odin[:]); why != "" do return why
	text, read_err := os.read_entire_file(fmt.aprintf("%s/.ll", text_dir), context.allocator) // `-out` is its folder, and it has no name of its own
	if read_err != nil do return fmt.aprintf("can't read what Odin wrote: %v", read_err)
	odins := string(text)
	if way.sanitizer != .None do odins, _ = strings.replace_all(odins, s.source, s.rt) // a report names the sources, as the copy is gone by then
	left_alone := s.left_alone[way.sanitizer][:]
	mended, found := mend(odins, way, s.wasm, left_alone)
	marker: string
	if way.release && s.writer == nil && strings.has_prefix(s.triple, "x86_64-") {
		// The allocator's five thread-local variables have the names that the native writer expects.
		marker = "@sl_release_runtime.sloppy = hidden constant i8 1\n"
	}
	if found != len(left_alone) do return fmt.aprintf("the sanitizer has to leave %v alone, and Odin wrote %d procedures by those names", left_alone, found)
	if err := os.write_entire_file(text_path, strings.concatenate({mended, marker, s.assembly})); err != nil do return fmt.aprintf("can't write %s: %v", text_path, err)

	clang: [dynamic]string
	append(&clang, s.clang, fmt.aprintf("--target=%s", s.triple), "-O2", "-ffunction-sections", "-fdata-sections", "-Wno-override-module")
	#partial switch way.sanitizer {
	case .Address: append(&clang, "-fsanitize=address")
	case .Thread: append(&clang, "-fsanitize=thread")
	}
	// By its name from OUT, as a sanitizer puts the name in the object, which is to be the same in every checkout.
	append(&clang, "-c", fmt.aprintf("%s.ll", way.name), "-o")
	if way.release && s.writer != nil {
		append(&clang, bitcode, "-emit-llvm")
		if why := run(..clang[:], from = s.out); why != "" do return why
		said: [1024]u8
		if s.writer(strings.clone_to_cstring(bitcode), strings.clone_to_cstring(promoted), strings.clone_to_cstring(object), raw_data(&said), len(said) - 1) != 0 {
			return strings.clone(string(cstring(raw_data(&said))))
		}
	} else {
		append(&clang, object)
		if !s.wasm do append(&clang, "-fPIE")
		if why := run(..clang[:], from = s.out); why != "" do return why
	}
	_ = os.remove_all(text_dir)
	if !s.keeps_text do _ = os.remove(text_path)
	_ = os.remove(bitcode)
	return ""
}

load_writer :: proc(path, triple: string) -> Writer {
	library, loaded := dynlib.load_library(path)
	if !loaded do fail("can't load %s: %s", path, dynlib.last_error())
	target := cast(proc "c" (triple: cstring, said: [^]u8, room: uint) -> i32)dynlib.symbol_address(library, "lab_target")
	prepare := cast(Writer)dynlib.symbol_address(library, "lab_prepare_runtime")
	if target == nil || prepare == nil do fail("%s doesn't prepare a runtime", path)
	said: [256]u8
	if target(strings.clone_to_cstring(triple), raw_data(&said), len(said) - 1) != 0 do fail("the writer can't write for %s: %s", triple, cstring(raw_data(&said)))
	return prepare
}

// The runtime's packages, but for its tests, which would bring what Odin's testing package runs at start, and programs of their own beside it. And what files
// that end in `ours` have, for the text.
copy_sources :: proc(from, to, ours: string, assembly: ^strings.Builder, left_alone: ^[Sanitizer][dynamic]string) {
	entries, err := os.read_all_directory_by_path(from, context.allocator)
	if err != nil do fail("can't read %s: %v", from, err)
	if err = os.make_directory_all(to); err != nil do fail("can't make %s: %v", to, err)
	for entry in entries {
		at := fmt.aprintf("%s/%s", to, entry.name)
		if entry.type == .Directory {
			if entry.name != "check" do copy_sources(entry.fullpath, at, ours, assembly, left_alone)
		} else if strings.has_suffix(entry.name, ".odin") && !strings.has_suffix(entry.name, "_test.odin") {
			source, read_err := os.read_entire_file(entry.fullpath, context.allocator)
			if read_err != nil do fail("can't read %s: %v", entry.fullpath, read_err)
			note_left_alone(string(source), left_alone)
			if err = os.write_entire_file(at, source); err != nil do fail("can't copy %s: %v", entry.fullpath, err)
		} else if ours != "" && strings.has_suffix(entry.name, ours) {
			said, read_err := os.read_entire_file(entry.fullpath, context.allocator)
			if read_err != nil do fail("can't read %s: %v", entry.fullpath, read_err)
			put_assembly(assembly, string(said))
		}
	}
}

run :: proc(command: ..string, from := "") -> (problem: string) {
	state, stdout, stderr, err := os.process_exec({command = command, working_dir = from}, context.allocator)
	if err != nil do return fmt.aprintf("can't run %s: %v", command[0], err)
	if state.exited && state.exit_code == 0 do return ""
	return fmt.aprintf("%s\n%s%s", strings.join(command, " "), stdout, stderr)
}

fail :: proc(format: string, args: ..any) -> ! {
	fmt.eprint("prepare: ")
	fmt.eprintfln(format, ..args)
	os.exit(1)
}
