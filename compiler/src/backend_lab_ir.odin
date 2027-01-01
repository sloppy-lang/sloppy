#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"

lab_runtime_id :: proc() -> string {
	// The optional debug cut library has its own stamp.
	return aprintf("%s:%s:%s:%s:%s:%s", lab_runtime_prefix(), sha256_hex(transmute([]u8)RUNTIME_PARTS[0]),
	               sha256_hex(transmute([]u8)RUNTIME_H), sha256_hex(transmute([]u8)RUNTIME_VECTOR_H),
	               sha256_hex(transmute([]u8)UNICODE_LIB.c), sha256_hex(transmute([]u8)UNICODE_LIB.h))
}

// Starts writing the program's bodies, once every call in them is named. The writer has the literals as they are now: a helper can add
// more, which are checked on their own once all are made. It packs the bodies once it's told nothing else reads their code: see
// lab_ir_helpers.
lab_ir_write_early :: proc(p: ^Lab_IR_Program, w: ^Lab_Writing, object: string) {
	w.module = p.module
	w.module.data = slice.clone(p.gen.lab_data[:])
	w.wait = true
	lab_write(w, object, true, true)
}

lab_ir_ask :: proc(file: ^Source_File, runtime, plugin: string, release: bool, checking := false) -> string {
	base := os.get_env("TMPDIR", context.temp_allocator)
	if base == "" do base = "/tmp"
	template := strings.clone_to_cstring(aprintf("%s/sloppy-eval-XXXXXX", base))
	if posix.mkdtemp(([^]u8)(rawptr(template))) == nil do return "can't create evaluator directory"
	defer os.remove_all(string(template))
	names, staged := rule_root_names, lab_stage_on
	defer rule_root_names, lab_stage_on = names, staged
	// A check goes on with the program as it was: see `ask_instance_rules`.
	kept: Kept_Gen
	if checking do kept = keep_gen()
	defer if kept.g != nil do restore_gen(kept)
	lab_stage_on = false
	runner := Lab_IR_Runner{runtime = runtime, plugin = plugin, release = release, binary = aprintf("%s/ask", string(template)), checking = checking}
	run_pending_rules(file, &runner)
	return runner.problem
}

// Discovery usually reaches the state the last build's final pass started
// from. Start there, while a copy of this process makes the passes before it
// from scratch. The pass counts only if it is stable and the copy reaches
// exactly that state, without a question or a diagnostic on the way. Then it
// is the pass a walk from scratch ends with. Otherwise it is dropped.
// A stable pass is used at once, and `copy` says where the copy will answer:
// lab_ir_confirm reads that answer before anything is linked.
lab_ir_ahead :: proc(file: ^Source_File, p: ^Lab_IR_Program, copy: ^Lab_IR_Copy) -> (problem: string, taken: bool) {
	data, err := os.read_entire_file(lab_ir_passes_path, context.temp_allocator)
	if err != nil do return
	remembered := string(data)
	rest := remembered
	start := Lab_IR_Start{once = true}
	marks: [dynamic]string
	first := strings.split_lines_iterator(&rest) or_return
	switch first {
	case "tasks true": start.tasks = true
	case "tasks false":
	case: return
	}
	for line in strings.split_lines_iterator(&rest) {
		if !strings.has_prefix(line, "mark ") do return
		append(&marks, line[len("mark "):])
	}
	start.marks = marks[:]
	if len(pending_rules) != 0 || len(comptime_uses) != 0 || program_has_errors(file) do return
	// What the pass analyzes it writes all over memory. Done before the fork, the child's copy and ours still share those pages, rather than
	// each being copied as the pass writes it. A build that doesn't fork analyzes each function as the pass reaches it, while it's at hand.
	lab_ir_analyze_walked(file)
	lab_stage("analyze")
	ends: [2]posix.FD
	if posix.pipe(&ends) != .OK do return
	pid := posix.fork()
	if pid == 0 {
		posix.close(ends[0])
		if quiet := posix.open("/dev/null", {.WRONLY}); quiet >= 0 {
			posix.dup2(quiet, 1)
			posix.dup2(quiet, 2)
		}
		lab_stage_on = false
		walk := Lab_IR_Start{until = remembered}
		// The walk the build made without the codecs, made with them, as a build that didn't remember would have made it, and which must say
		// nothing and ask nothing. Its passes then start from the walk's marks, as that build's would, and get to where the build's pass started
		// once they know whether the program has tasks: whether that pass came to each mark is the build's to say (see below).
		if lab_ir_walk_cheap {
			walk_concrete(file, program = true, tests = false, codecs = true)
			if program_has_errors(file) || len(pending_rules) != 0 || len(comptime_uses) != 0 do posix._exit(0)
			walk.walked = true
		}
		copy := Lab_IR_Program{imports = p.imports, facts = p.facts}
		lab_ir_program(file, &copy, nil, &walk)
		if walk.reached {
			// And whether what the walk reached takes zstd's encoder at every level, as `lab_ir_zstd_all_levels` reads it.
			answer := lab_ir_walk_cheap && lab_ir_zstd_all_levels() ? strings.concatenate({remembered, LAB_IR_WALKED_ZSTD}) : remembered
			posix.write(ends[1], raw_data(answer), len(answer))
		}
		posix._exit(0)
	}
	posix.close(ends[1])
	if pid < 0 {
		posix.close(ends[0])
		return
	}
	posix.fcntl(ends[0], .SETFD, posix.FD_CLOEXEC)
	problem = lab_ir_program(file, p, nil, &start)
	taken = start.stable && start.state == remembered && len(pending_rules) == 0 && len(comptime_uses) == 0 && !program_has_errors(file)
	// The copy's passes started from the walk's marks, so this pass, which is the last, has to come to each, as a build's from the walk's marks does.
	if lab_ir_walk_cheap do for key in start.marks do if key not_in g.marks do taken = false
	if taken {
		copy^ = {pid = pid, answer = ends[0], remembered = remembered}
		return
	}
	posix.kill(pid, .SIGKILL)
	for posix.waitpid(pid, nil, {}) < 0 && posix.errno() == .EINTR {}
	posix.close(ends[0])
	// Diagnostics from the dropped pass come again from scratch.
	// A question it raised stays and is asked as usual.
	for source in files_with_errors(file) do resize(&source.diagnostics, 0)
	lab_stage("dropped")
	return "", false
}

// Set for a build that walks without the codecs, and leaves the walk with them to its copy: see `lab_ir_walks_cheaply`.
lab_ir_walk_cheap: bool

// What the copy's walk said of zstd's levels, for such a build, which the program links by.
lab_ir_walked_zstd: bool

// The copy's answer ends with this where what its walk reached takes zstd's encoder at every level.
@(private = "file")
LAB_IR_WALKED_ZSTD :: "walked zstd\n"

/*
Whether this build can walk without the codecs (`walk_concrete`), and leave the walk with them to the copy of itself that makes sure of where
its passes start (`lab_ir_ahead`): a build of a program whose last build remembered where its passes started. Following the codecs finds the
marks a codec's body holds, for the passes to start from, and these start from the remembered state instead; on a large program it's 60 ms of the
walk's 108, as its only mark is in a codec and the walk then goes again.

What the walk with them says is still what's said. The copy walks with them, as a build that remembered nothing would, and the build counts
only if that walk says nothing and asks nothing, and its passes, from the walk's marks, come to where the build's pass started, which comes to
each of them. A build that's stopped before its copy has walked, by what the walk without them said or anything after it, is built again from
scratch (`lab_ir_start_over`), which walks with them. Only where the last build's last pass came to every mark it started from, as otherwise
this one's wouldn't either, and it would be built again each time. Not a test program, whose walk goes through its tests, nor a watched build,
which hears what's read as the walk reads it.
*/
lab_ir_walks_cheaply :: proc(command: string) -> bool {
	if command != "build" && command != "run" && command != "debug" do return false
	if watch_inputs_fd >= 0 || test_since do return false
	return lab_ir_passes_path != "" && os.get_env(LAB_IR_FROM_SCRATCH, context.temp_allocator) != "1" && path_exists(lab_ir_passes_path) &&
	       path_exists(lab_ir_whole_path())
}

// The copy of this process walking from scratch, whose answer is still to come.
Lab_IR_Copy :: struct {
	pid:        posix.pid_t,
	answer:     posix.FD,
	remembered: string,
}

// Whether the copy reached the state the pass was made from. Until it
// says so, nothing made from that pass is linked or reported.
lab_ir_confirm :: proc(copy: ^Lab_IR_Copy) -> bool {
	if copy.pid <= 0 do return true
	reached := make([dynamic]u8, context.temp_allocator)
	buffer: [4096]u8
	for {
		n := posix.read(copy.answer, &buffer[0], len(buffer))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 do break
		append(&reached, ..buffer[:n])
	}
	for posix.waitpid(copy.pid, nil, {}) < 0 && posix.errno() == .EINTR {}
	posix.close(copy.answer)
	copy.pid = 0
	answer := string(reached[:])
	if lab_ir_walk_cheap && answer == strings.concatenate({copy.remembered, LAB_IR_WALKED_ZSTD}, context.temp_allocator) {
		lab_ir_walked_zstd, answer = true, copy.remembered
	}
	if answer == copy.remembered {
		posix.utimes(strings.clone_to_cstring(lab_ir_passes_path, context.temp_allocator), nil)
		if lab_ir_walk_cheap do posix.utimes(strings.clone_to_cstring(lab_ir_whole_path(), context.temp_allocator), nil)
		lab_stage("confirmed")
		return true
	}
	lab_stage("dropped")
	return false
}

// The copy didn't reach the state this build started from, after the build
// went on as if it would. What was made from it is thrown away by building
// again in a fresh process that walks from scratch, as a build that drops
// the guess at once does; it remembers the state it ends with.
lab_ir_start_over :: proc(dir: string) -> string {
	if dir != "" do os.remove_all(dir)
	argv := make([]cstring, len(os.args) + 1)
	for arg, i in os.args do argv[i] = strings.clone_to_cstring(arg)
	posix.setenv(LAB_IR_FROM_SCRATCH, "1", true)
	// What a watcher hears the build on is for this process and so for its next image, which `--watch-inputs` names again: it's closed on
	// exec only for the runs of itself that a project's packages start.
	if watch_inputs_fd >= 0 do posix.fcntl(watch_inputs_fd, .SETFD, 0)
	posix.execv("/proc/self/exe", raw_data(argv))
	return "can't build again from scratch"
}

// Set only for the process lab_ir_start_over starts.
@(private = "file")
LAB_IR_FROM_SCRATCH :: "SLOPPY_LAB_FROM_SCRATCH"

// Keeps the state the final pass started from, for the next build, and beside it whether that pass came to every mark it started from, which
// a build that walks without the codecs needs of it (`lab_ir_walks_cheaply`).
lab_ir_remember :: proc(state: string, whole: bool) {
	// A build that remembers nothing (a `test --since`, say) has no path, and the mark beside it would land in the working directory.
	if lab_ir_passes_path == "" do return
	if state == "tasks false\n" {
		os.remove(lab_ir_passes_path)
		os.remove(lab_ir_whole_path())
		return
	}
	if make_directories(filepath.dir(lab_ir_passes_path)) == nil do try_write_atomic(lab_ir_passes_path, state)
	if whole do try_write_atomic(lab_ir_whole_path(), "")
	else do os.remove(lab_ir_whole_path())
}

@(private = "file")
lab_ir_whole_path :: proc() -> string {return aprintf("%s-whole", lab_ir_passes_path)}

// Where a linked evaluator is kept, or nothing without a cache. The key
// covers the compiler, the linker, each argument, and the contents of each
// object and archive it reads: what the writer wrote, and what of the kit's
// runtime and prepared C it links, but not the rest of the kit.
lab_ir_kept_link :: proc(command: []string, dir, output, linker: string, kit: ^Lab_Kit) -> string {
	runtime := kit.runtime
	base, compiler := cache_dir(context.temp_allocator), compiler_identity()
	if base == "" || compiler == "" do return ""
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "strict-link-2\x00")
	strings.write_string(&b, compiler)
	info, err := os.stat(linker, context.temp_allocator)
	if err != nil do return ""
	fmt.sbprintf(&b, "\x00%d:%v", info.size, info.modification_time)
	// A kit's own ld.lld is a small program, and lld itself is in llvm.so beside it: see backend_kit_link.odin. It's known by those two, wherever the kit is.
	own_linker := false
	if slash := strings.last_index_byte(linker, '/'); slash >= 0 {
		if lld, lld_err := os.stat(tprintf("%s/llvm.so", linker[:slash]), context.temp_allocator); lld_err == nil {
			fmt.sbprintf(&b, "\x00%d:%v", lld.size, lld.modification_time)
			own_linker = true
		}
	}
	for arg in command {
		strings.write_byte(&b, 0)
		if arg == output || own_linker && arg == linker {
			strings.write_string(&b, arg == output ? "@OUTPUT@" : "@LINKER@")
			continue
		}
		// The objects of this build are in a directory with a new name each time, and the kit is known by what's in it, wherever it is.
		in_kit := strings.has_prefix(arg, runtime) && len(arg) > len(runtime) && arg[len(runtime)] == '/'
		strings.write_string(&b, strings.has_prefix(arg, dir) ? arg[len(dir):] : in_kit ? tprintf("@KIT@%s", arg[len(runtime):]) : arg)
		digest: string
		if in_kit {
			// Checked against the manifest earlier in this build, or a package's own C prepared into the kit, against its own.
			digest = kit.manifest[arg[len(runtime)+1:]]
			if digest == "" do digest, _ = lab_kit_file_digest(kit, arg)
		} else if strings.has_prefix(arg, dir) {
			data, read_err := os.read_entire_file(arg, context.temp_allocator)
			if read_err != nil do return ""
			digest = sha256_hex(data)
		} else if strings.has_prefix(arg, "/") && (strings.has_suffix(arg, ".o") || strings.has_suffix(arg, ".a")) {
			// A package's prepared archive, checked earlier in this build, or the system's startup files.
			found, ok := lab_kit_file_digest(kit, arg)
			if !ok do return ""
			digest = found
		} else do continue
		if digest == "" do return ""
		strings.write_byte(&b, ':')
		strings.write_string(&b, digest)
	}
	return fmt.aprintf("%s/rule-runner/strict-%s", base, sha256_hex(transmute([]u8)strings.to_string(b))[:32])
}

// Copies an executable, through a name of its own so a reader never sees
// part of one.
lab_ir_copy :: proc(from, to: string) -> bool {
	data, err := os.read_entire_file(from, context.temp_allocator)
	if err != nil do return false
	if make_directories(filepath.dir(to)) != nil do return false
	unfinished := private_name(to)
	if os.write_entire_file(unfinished, data) != nil do return false
	if posix.chmod(strings.clone_to_cstring(unfinished, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP, .IROTH, .IXOTH}) != .OK || os.rename(unfinished, to) != nil {
		os.remove(unfinished)
		return false
	}
	posix.utimes(strings.clone_to_cstring(from, context.temp_allocator), nil)
	return true
}

lab_ir_build :: proc(file: ^Source_File, runtime, plugin, output: string, show_time, release: bool, roots: []Rule_Root = nil) -> (problem: string) {
	// A build-time evaluator a test program asks for is a program of its own.
	testing, tests := lab_testing, lab_test_roots
	if len(roots) > 0 do lab_testing, lab_test_roots = false, nil
	defer lab_testing, lab_test_roots = testing, tests
	// An evaluator is built plain, with the plain runtime's packages, whatever the program is built with.
	sanitizer, sim := lab_sanitizer, lab_sim
	if len(roots) > 0 do lab_sanitizer, lab_sim = "", false
	defer lab_sanitizer, lab_sim = sanitizer, sim
	// And for this machine, with its runtime, whatever the program is built for: it runs here, while the program builds.
	target, static := lab_target, lab_static
	// Where this machine can't link one of its own, with the kit's C library: see kit_own_target.
	runtime := runtime
	if len(roots) > 0 {
		lab_target, lab_static = LAB_THIS_MACHINE, false
		if own := kit_own_target(filepath.dir(runtime)); own.triple != "" do lab_target, runtime = own, aprintf("%s/runtime", own.dir)
	}
	defer lab_target, lab_static = target, static
	ask_runtime, ask_plugin := runtime, plugin
	if lab_target.triple != "" do ask_runtime, ask_plugin = lab_target.host_runtime, lab_target.host_plugin
	from_scratch := false
	if len(roots) == 0 && os.get_env(LAB_IR_FROM_SCRATCH, context.temp_allocator) == "1" {
		from_scratch = true
		posix.unsetenv(LAB_IR_FROM_SCRATCH)
	}
	// A build that walked without the codecs (`lab_ir_walk_cheap`) says nothing of its own before its copy has walked with them, as a build
	// that walked with them might have stopped at what that walk said: what would stop it is built again from scratch, which walks with them.
	copied := false
	defer if lab_ir_walk_cheap && len(roots) == 0 && problem != "" && !copied do problem = lab_ir_start_over("")
	// Until the copy that walks from scratch agrees, a problem found since
	// may be one a walk from scratch wouldn't have.
	copy: Lab_IR_Copy
	defer if copy.pid > 0 && !lab_ir_confirm(&copy) do problem = lab_ir_start_over("")
	if len(roots) == 0 && (len(pending_rules) > 0 || len(comptime_uses) > 0) {
		if why := lab_ir_ask(file, ask_runtime, ask_plugin, release); why != "" do return why
		if lab_ir_walk_cheap && program_has_errors(file) do return lab_ir_start_over("")
		stop_on_errors(file)
		lab_stage("ask")
	}
	if len(pending_rules) != 0 do return aprintf("unsupported: compile-time evaluations need IR: rule of `%s`", pending_rules[0].info.name)
	if len(comptime_uses) != 0 do return aprintf("unsupported: compile-time evaluations need IR: inline for in `%s`", comptime_uses[0].f.name)
	if !strings.has_prefix(runtime, "/") do return "SLOPPY_LAB_IR_ONLY must name an absolute runtime directory"
	// A sanitized build reads the kit's sanitized runtime and writes through LLVM; what it asks of an evaluator is built plain.
	plugin := plugin
	sanitized := lab_sanitizer != ""
	if lab_kit_variant() != "" {
		variant, writer, why := lab_sanitized_kit(runtime, plugin)
		if why != "" do return why
		runtime, plugin = variant, writer
	}
	// Source stamps identify the compiler's runtime. The manifest catches
	// a partial deployment or a recipe or object from another preparation.
	// What this compiler checked of the kit before is taken on trust: see backend_lab_kit.odin.
	kit := lab_kit_open(runtime)
	defer lab_kit_keep(kit)
	if id, known := lab_kit_stamp(kit, "runtime.id"); !known && !lab_kit_stamp_right(kit, "runtime.id", id, lab_runtime_id()) {
		return "missing or stale runtime; run prepare29.py for this compiler"
	}
	if kit.problem != "" do return kit.problem
	if !path_exists(plugin) do return aprintf("missing writer %s; set SLOPPY_LAB_PLUGIN to the kit's %s", plugin, release ? "llvm.so" : "native.so")
	artifacts := kit.manifest
	// `--static` links this machine's runtime as link-static.txt says.
	recipe := lab_static ? "link-static.txt" : "link.txt"
	text, read_err := os.read_entire_file(aprintf("%s/%s", runtime, recipe), context.temp_allocator)
	if read_err != nil do return aprintf("missing %s; run prepare29.py", recipe)
	if sha256_hex(text) != artifacts[recipe] do return aprintf("stale %s; run prepare29.py", recipe)
	lines := strings.split_lines(strings.trim_space(string(text)))
	// A kit carried from another machine names this one's linker inputs by words a build replaces: see backend_kit_link.odin.
	found_lines, link_why := kit_link_lines(lines, plugin)
	if link_why != "" do return link_why
	lines = found_lines
	if len(lines) == 0 || !strings.has_prefix(lines[0], "/") ||
	   !(strings.has_suffix(lines[0], "/ld.lld") || strings.has_suffix(lines[0], "/ld")) {return "expected an absolute linker in link.txt"}
	imports, archives, prepared, err := lab_ir_imports(runtime, kit)
	if err != "" do return strings.has_prefix(err, LAB_IR_WRONG) ? err : aprintf("unsupported: %s", err)
	// A test program's results depend on all it links, which `--since` keeps its records by and a watcher watches.
	if lab_testing {
		since_kit = lab_kit_identity(kit, plugin, prepared)
		note_kit_inputs(lab_kit_watched(kit, plugin, prepared))
	}
	facts := len(prepared) > 0 ? prepared[0].read : nil
	p := Lab_IR_Program{imports = imports, facts = facts}
	if len(roots) > 0 || program_limited {
		if stamp, known := lab_kit_stamp(kit, "rules.id"); !known {
			expected := aprintf("%s:%s:%s:%s", sha256_hex(transmute([]u8)RUNTIME_H), sha256_hex(transmute([]u8)RULES_LIMITS),
			                    sha256_hex(#load("../runtime/sl_rules_ir.c")), sha256_hex(transmute([]u8)LIMITED_READS))
			if !lab_kit_stamp_right(kit, "rules.id", stamp, expected) do return "missing or stale rules runtime; run prepare29.py"
		}
	}
	// Instantiating a template can make another, now concrete rule
	// question. Answer it and rediscover from the checked instances:
	// a proved construction no longer needs a runtime predicate. Do
	// not recursively evaluate an evaluator or repeat a question.
	asked: map[^Expr]bool
	lab_stage("stamps")
	ahead := len(roots) == 0 && lab_ir_passes_path != "" && !from_scratch
	for {
		why: string
		taken := false
		if ahead {
			ahead = false
			why, taken = lab_ir_ahead(file, &p, &copy)
			copied = copy.pid > 0
			if !taken && lab_ir_walk_cheap do return lab_ir_start_over("")
			if !taken do p = {imports = imports, facts = facts}
		}
		start := Lab_IR_Start{walked = len(roots) == 0}
		if !taken do why = lab_ir_program(file, &p, roots, &start)
		if len(pending_rules) == 0 && len(comptime_uses) == 0 {
			// Said where it stopped, but through the lab's variables, whose tools read the refusal as it was.
			if why != "" && len(roots) == 0 && p.stopped.message != "" && (kit_beside || backend != .Default) do return lab_ir_say_stopped(p.stopped)
			if why != "" do return aprintf("unsupported: %s", why)
			if len(roots) == 0 && !taken do lab_ir_remember(start.state, start.whole)
			break
		}
		if len(roots) != 0 do return "unsupported: nested build-time evaluator"
		site := len(pending_rules) > 0 ? pending_rules[0].expr : comptime_uses[0].e
		if site in asked do return "unsupported: repeated build-time evaluation"
		asked[site] = true
		lab_stage("discover")
		if problem := lab_ir_ask(file, ask_runtime, ask_plugin, release); problem != "" do return problem
		stop_on_errors(file)
		lab_stage("ask")
		p = {imports = imports, facts = facts}
	}
	stop_on_errors(file)
	lab_stage("discover")
	// The copy's walk is short, and done by now: what it reached says which of zstd's parts are linked, before anything's chosen to link.
	if lab_ir_walk_cheap && copy.pid > 0 && !lab_ir_confirm(&copy) do return lab_ir_start_over("")
	// SLOPPY_LAB_DEBUG_PARTS=1 makes a debug build in parts too, with a writer
	// that has lab_emit_debug_parts (LLVM unoptimized), to measure it.
	debug_parts := !release && (ir_only_symbols || backend == .LLVM || os.get_env("SLOPPY_LAB_DEBUG_PARTS", context.temp_allocator) != "") &&
	               lab_release_parts_entry(plugin, "lab_emit_debug_parts")
	if ir_only_symbols && !debug_parts && !sanitized do return "`-g` needs a writer with lab_emit_debug_parts"
	parts := release && lab_release_parts_entry(plugin) || debug_parts || sanitized
	part_count := release && !sanitized ? LAB_RELEASE_PARTS : LAB_DEBUG_PARTS
	early: Lab_Early_Verify
	if !parts do lab_verify_early_start(&early, p.module)
	defer lab_verify_early_end(&early)
	entries: [dynamic]Lab_Function
	p.release = release
	// program.o is written from the moment its calls are named: see lab_ir_resolve. Its writer verifies and packs on threads and writes on
	// one, while this thread builds the helpers and then writes entries.o. Nothing reads the bodies' instructions after their calls are
	// named, so packing may write over them.
	dir := ""
	base := os.get_env("TMPDIR", context.temp_allocator)
	if base == "" do base = "/tmp"
	template := strings.clone_to_cstring(aprintf("%s/sloppy-ir-XXXXXX", base))
	made_dir := posix.mkdtemp(([^]u8)(rawptr(template))) != nil
	if made_dir do dir = string(template)
	defer if made_dir do os.remove_all(dir)
	w := Lab_Writing{plugin = plugin, show_time = show_time, release = release, consume_code = true, early = &early}
	defer lab_write_stop(&w)
	early_data := len(p.gen.lab_data) // literals the writer has, if it starts early
	helpers: [dynamic][]Lab_Function
	if why := lab_ir_resolve(&p, &entries, !parts && made_dir ? &w : nil, aprintf("%s/program.o", dir), &helpers); why != "" do return aprintf("unsupported: %s", why)
	if w.worker != nil do early_data = len(w.module.data)
	lab_ir_name_order(&entries, helpers[:])
	lab_ir_by_name(p.traces[:], proc(a: Lab_IR_Trace) -> string {return a.drop})
	lab_ir_by_name(p.shares[:], proc(a: Lab_Share_Row) -> string {return a.drop})
	// A sanitizer's report, a frame and a debugger name the function there was. For the lab, SLOPPY_LAB_SAME=0 leaves them all.
	if release && parts && !sanitized && !ir_only_symbols && !lab_line_tables && !lab_testing && os.get_env("SLOPPY_LAB_SAME", context.temp_allocator) != "0" do lab_ir_same(&p, &entries)
	lab_stage("resolve", aprintf("%d helpers, %d off the main thread, %d of those again", p.helpers[0], p.helpers[1], p.helpers[2]))
	if lab_testing {
		lab_cover_finish(&p, entries[:])
		// The child `--since` starts for what each function is needs nothing written.
		if since_identities_out != "" do since_write_found(file, since_identities_out)
	}
	sqlite_driver := aprintf("sqlite%s%s", p.gen.tasks ? "-tasks" : "", c.libraries_imported["notify"] ? "-notify" : "")
	// Entry construction can discover additional imports such as drops.
	// Validate the complete set before either object reaches the writer.
	if parts {
		if why := lab_ir_stamps(&p, kit, sqlite_driver); why != "" do return why
	}
	// The entry for main may have interned error type and variant names.
	p.module.data = p.gen.lab_data[:]
	// For the lab, built with -define:LAB_IR_DUMP=true: the module as the writers are given it, into SLOPPY_LAB_IR_DUMP, to compare what
	// one target's build gives them with another's.
	when #config(LAB_IR_DUMP, false) do if path := os.get_env("SLOPPY_LAB_IR_DUMP", context.temp_allocator); path != "" && len(roots) == 0 {
		_ = os.write_entire_file(path, transmute([]u8)lab_json(p.module))
	}
	if w.wait do sync.one_shot_event_signal(&w.ready)

	if !made_dir {
		if !parts {
			if why := lab_ir_stamps(&p, kit, sqlite_driver); why != "" do return why
		}
		return "can't create a directory for IR objects"
	}
	if parts do lab_stage("bundles")
	objects: [dynamic]string
	if parts {
		// The program and the functions made from layouts go together, in
		// parts that the writer makes on threads and may keep between builds.
		// They're written once the rest of the link is known: see below.
		for i in 0 ..< part_count do append(&objects, aprintf("%s/part-%02d.o", dir, i))
	} else {
		append(&objects, aprintf("%s/program.o", dir), aprintf("%s/entries.o", dir))
		if w.worker == nil {
			w.module = p.module
			lab_write(&w, objects[0], true, true)
		}
		// The literals helpers added since the writer started, checked as the writer checks its own.
		literals := lab_verify_literals(p.module.data, early_data)
		// What's checked next doesn't read the module or the entries, so it's
		// done on threads of its own while both are written. Its mistakes
		// still come first, in the order they did on one thread.
		checks := Lab_IR_Checks{p = &p, runtime = runtime, kit = kit, prepared = prepared, sqlite_driver = sqlite_driver,
		                        release = release, evaluator = len(roots) > 0}
		lab_ir_checks_start(&checks)
		entries_err := lab_emit_memory(entries[:], plugin, objects[1], release)
		lab_stage("entries.o")
		later := lab_ir_data_objects(&p, dir, &objects)
		lab_stage("data")
		stamps := lab_ir_checks_end(&checks, &later, &objects)
		lab_stage("hash")
		thread.join(w.worker)
		thread.destroy(w.worker)
		w.worker = nil
		lab_stage("program.o")
		if stamps != "" do return stamps
		if literals != "" do return literals
		if w.err != "" do return w.err
		if entries_err != "" do return entries_err
		if later != "" do return later
	}
	if parts {
		if why := lab_ir_data_objects(&p, dir, &objects); why != "" do return why
		lab_stage("data")
		if why := lab_ir_runtime_objects(&p, runtime, kit, prepared, sqlite_driver, release, len(roots) > 0, &objects); why != "" do return why
		lab_stage("hash")
	}
	// What the program links that's built already: objects and archives by path, libraries by name. Where to look for the libraries goes
	// before the recipe's own places, as clang's driver puts it. A release build keeps a library only if something calls it, as
	// `--as-needed` does.
	searched := make([dynamic]string)
	libraries := false
	for arg in archives {
		if strings.has_prefix(arg, "-L") do append(&searched, arg)
		else if strings.has_prefix(arg, "-l") do libraries = true
	}
	// GNU ld looks through an archive once, for what's wanted by then, so two that each need the other fail whichever comes first. In a group it goes
	// round them until nothing more is wanted. lld does anyway.
	if release && libraries do append(&objects, "--as-needed")
	first_library := len(objects)
	for arg in archives do if !strings.has_prefix(arg, "-L") do append(&objects, arg)
	if len(objects) - first_library > 1 {
		inject_at(&objects, first_library, "--start-group")
		append(&objects, "--end-group")
	}
	if release && libraries do append(&objects, "--no-as-needed")
	if lab_static do lab_ir_static_libraries(&objects)
	if lab_target.triple != "" && slice.contains(objects[:], "-lpq") do append(&objects, ..KIT_PQ_NEEDS)
	if parts {
		// The runtime as bitcode, when it was prepared so, lets an optimizing
		// writer inline its small functions; the rest of the link says what
		// must stay visible outside the part that defines it.
		bitcode := ""
		if digest, found := artifacts["runtime-release.bc"]; found && release && !sanitized {
			bitcode = aprintf("%s/runtime-release.bc", runtime)
			if found, ok := lab_kit_file_digest(kit, bitcode); !ok || found != digest do return "missing or stale runtime-release.bc; run prepare29.py"
		}
		others: [dynamic]string
		for path in objects[part_count:] do if !strings.has_prefix(path, "-") do append(&others, path)
		if ir_only_symbols {
			if why := lab_ir_debug_script(&p, dir, &objects); why != "" do return why
		}
		kept := ""
		if base := cache_dir(context.temp_allocator); base != "" do kept = aprintf("%s/strict-objects", base)
		// `sloppy loops` reads what LLVM says as it optimizes each part, so none is kept from before, and what the lines do, before packing
		// writes over it.
		if loops_dir != "" {
			kept = ""
			loops_ir_text = loops_text_of_ir(p.module.functions, entries[:])
		}
		if err := lab_write_release_parts(p.module, entries[:], plugin, kept, objects[:part_count], show_time,
		                                  sanitized ? lab_sanitized_entry() : release ? "lab_emit_release_parts" : "lab_emit_debug_parts", bitcode, others[:]); err != "" do return err
		lab_stage("objects")
	}
	command: [dynamic]string
	input, out := false, false
	for line, i in lines {
		switch line {
		case "@OBJECTS@":
			if input do return "duplicate @OBJECTS@ in link.txt"
			append(&command, ..objects[:])
			input = true
		case "@OUTPUT@":
			if out || lines[i-1] != "-o" do return "invalid @OUTPUT@ in link.txt"
			append(&command, strings.has_prefix(output, "/") ? output : aprintf("./%s", output))
			out = true
		case:
			arg, ok := lab_link_argument(line, runtime)
			if line == "" || !ok || strings.has_prefix(arg, "@") do return "invalid linker argument"
			// libm only where something is used from it, as with `--as-needed`.
			if release && arg == "-lm" {
				append(&command, "--as-needed", arg, "--no-as-needed")
				continue
			}
			if strings.has_prefix(arg, "-L") {
				append(&command, ..searched[:])
				clear(&searched)
			}
			append(&command, arg)
		}
	}
	if !input || !out do return "missing @OBJECTS@ or @OUTPUT@ in link.txt"
	append(&command, ..searched[:])
	// What nothing uses goes, as every program is given the whole runtime. It takes `ld.lld` no time that shows.
	append(&command, "--gc-sections")
	// A release build without `-g` or a sanitizer is stripped: every library nothing is used from goes, and the symbols with it.
	stripped := release && !lab_line_tables
	if stripped do append(&command, "--strip-all")
	// Pack relative relocations when lld links against a glibc that has
	// GLIBC_ABI_DT_RELR, which lld then makes the program need, so an older glibc refuses to start it rather than run it wrong.
	// One with `-g` or a sanitizer isn't packed, nor with `--no-packed-relocs`.
	// Not for another target.
	if stripped && !lab_unpacked && lab_target.triple == "" && strings.has_suffix(lines[0], "/ld.lld") && lab_libc_packs(lines) do append(&command, "-z", "pack-relative-relocs")
	if !lab_ir_confirm(&copy) do return lab_ir_start_over(dir)
	// A build-time evaluator is linked again on every build, though it
	// rarely changes. Keep the linked evaluator under a hash of everything
	// the link reads. It still runs on every build.
	kept := len(roots) > 0 ? lab_ir_kept_link(command[:], dir, output, lines[0], kit) : ""
	if kept == "" || !lab_ir_copy(kept, output) {
		if said, linked := lab_ir_link(command[:]); !linked do return said
		if kept != "" do lab_ir_copy(output, kept)
	}
	lab_stage("link")
	// The watcher hands listening sockets to programs that reached HTTP,
	// even though no C walk ran to record their library dependencies.
	for key in p.bundles do p.gen.libraries_reached[key] = true
	return ""
}

// Whether the prepared runtime has what this program's bundles need, as it was prepared from this compiler's sources.
@(private = "file")
lab_ir_stamps :: proc(p: ^Lab_IR_Program, kit: ^Lab_Kit, sqlite_driver: string) -> string {
	runtime, artifacts := kit.runtime, kit.manifest
	// What every part's stamp starts with: the runtime's and the scheduler's sources. Like each stamp, worked out only for one this compiler
	// hasn't found right before.
	tasks_stamp :: proc() -> string {
		return aprintf("%s:%s:%s:%s:%s", sha256_hex(transmute([]u8)RUNTIME_PARTS[0]),
		               sha256_hex(transmute([]u8)RUNTIME_H), sha256_hex(transmute([]u8)RUNTIME_VECTOR_H),
		               sha256_hex(transmute([]u8)TASKS_LIB.c), sha256_hex(transmute([]u8)TASKS_LIB.h))
	}
	if p.gen.tasks || len(p.bundles) != 0 {
		if p.gen.tasks {
			if stamp, known := lab_kit_stamp(kit, "tasks.id"); !known && !lab_kit_stamp_right(kit, "tasks.id", stamp, tasks_stamp()) {
				return "missing or stale tasks runtime; run prepare29.py"
			}
		}
		for key, signatures in p.bundles {
			abi := key
			if key == "gooey" && !path_exists(aprintf("%s/gooey.abi", runtime)) do return aprintf("%s%s", LAB_IR_WRONG, kit_lacks_gooey())
			// A target's kit leaves out what needs one of this machine's libraries.
			if lab_target.triple != "" && key != "prelude" && !path_exists(aprintf("%s/%s.abi", runtime, key)) do return aprintf("%s%s", LAB_IR_WRONG, lab_target_lacks(strings.has_prefix(key, "sqlite") ? "A program with an SQLite database" : strings.has_prefix(key, "pg") && key != "pgparse" ? "A program with a PostgreSQL database" : aprintf("`import std/%s`", key)))
			if key == "sqlite" {
				stamp := key
				notify := c.libraries_imported["notify"]
				if notify do stamp, abi = "sqlite-notify", sqlite_driver
				name := aprintf("%s.id", stamp)
				if found, known := lab_kit_stamp(kit, name); !known {
					wanted := aprintf("%s:%s:%s:%s:%s:%s:%s", tasks_stamp(), sha256_hex(transmute([]u8)RUNTIME_SQLITE_H),
					                  sha256_hex(transmute([]u8)RUNTIME_DB_H), sha256_hex(transmute([]u8)PRELUDE_SQL),
					                  sha256_hex(transmute([]u8)PRELUDE_ENGINE), sha256_hex(transmute([]u8)PRELUDE_SQLITE),
					                  sha256_hex(transmute([]u8)SQLITE_DECIMAL_C))
					if notify {
						lib := find_library("notify")
						wanted = aprintf("%s:%s:%s:%s", wanted, sha256_hex(transmute([]u8)PRELUDE_SQLITE_NOTIFY),
						                 sha256_hex(transmute([]u8)lib.slop), sha256_hex(transmute([]u8)lib.sqlite))
					}
					if !lab_kit_stamp_right(kit, name, found, wanted) do return aprintf("missing or stale %s runtime; run prepare29.py", stamp)
				}
			} else if key == "pg" || key == "pg-sqlite" {
				stamp := key
				notify := key == "pg" && c.libraries_imported["notify"]
				// Its listening connection is only in the driver built with tasks and notify.
				if notify do stamp, abi = "pg-notify", "pg-tasks-notify"
				name := aprintf("%s.id", stamp)
				if found, known := lab_kit_stamp(kit, name); !known {
					wanted := lab_ir_sql_stamp(key, tasks_stamp())
					if notify {
						lib := find_library("notify")
						wanted = aprintf("%s:%s:%s", wanted, sha256_hex(transmute([]u8)lib.slop), sha256_hex(transmute([]u8)lib.postgres))
					}
					if !lab_kit_stamp_right(kit, name, found, wanted) do return aprintf("missing or stale %s runtime; run prepare29.py", stamp)
				}
			} else if key != "prelude" {
				lib, stamp := find_library(key), key
				pg := key == "dynamicsql" && lab_ir_dynamic_engine() == "postgres"
				if pg do stamp = "dynamicsql-postgres"
				name := aprintf("%s.id", stamp)
				found, known := lab_kit_stamp(kit, name)
				if key == "pgparse" && known {
					// The parser's archive is embedded in the compiler, and its digest is the last part of a stamp found right. A target's is
					// its own, which the kit was given.
					digest := found[strings.last_index_byte(found, ':') + 1:]
					if artifacts["libpg_query_runtime.a"] != digest do return "missing or stale libpg_query_runtime.a; run prepare29.py"
				}
				if !known {
					wanted := aprintf("%s:%s:%s:%s", tasks_stamp(), sha256_hex(transmute([]u8)lib.slop),
					                  sha256_hex(transmute([]u8)lib.c), sha256_hex(transmute([]u8)lib.h))
					if key == "crypto" || key == "http" || key == "fetch" do wanted = aprintf("%s:%s", wanted, sha256_hex(transmute([]u8)SHA1_H))
					if key == "crypto" do wanted = aprintf("%s:%s:%s", wanted, sha256_hex(transmute([]u8)CRYPTO_OPENSSL_LIB.c), sha256_hex(transmute([]u8)CRYPTO_ARGON2_LIB.c))
					if key == "http" || key == "fetch" do wanted = aprintf("%s:%s", wanted, sha256_hex(transmute([]u8)WEBSOCKET_H))
					if key == "fetch" || key == "net" do wanted = aprintf("%s:%s", wanted, sha256_hex(transmute([]u8)DIAL_H))
					if key == "http" || key == "fetch" {
						endpoint := key == "http" ? HTTP_H2_LIB.c : FETCH_H2_C
						for part in ([]string{H2_C, H2_H, HPACK_C, HPACK_H, endpoint}) do wanted = aprintf("%s:%s", wanted, sha256_hex(transmute([]u8)part))
					}
					if key == "http" || key == "fetch" || key == "net" {
						tls := key == "http" ? TLS_LIB.c : key == "fetch" ? FETCH_TLS_LIB.c : NET_TLS_LIB.c
						header := key == "http" ? KTLS_H : TLS_CLIENT_H
						wanted = aprintf("%s:%s:%s", wanted, sha256_hex(transmute([]u8)tls), sha256_hex(transmute([]u8)header))
					}
					if key == "binary" || key == "gzip" do wanted = aprintf("%s:%s", wanted, sha256_hex(transmute([]u8)CRC32_H))
					if key == "zstd" do wanted = aprintf("%s:%s", wanted, zstd_sources_digest())
					if key == "brotli" do wanted = aprintf("%s:%s", wanted, brotli_sources_digest())
					if key == "gooey" do wanted = aprintf("%s:%s", wanted, lab_gooey_sources_digest())
					if key == "dynamicsql" {
						wanted = aprintf("%s:%s:%s:%s", wanted, sha256_hex(transmute([]u8)(pg ? lib.postgres : lib.sqlite)),
						                 sha256_hex(transmute([]u8)(pg ? lib.postgres_c : lib.sqlite_c)), sha256_hex(transmute([]u8)(pg ? RUNTIME_PG_H : RUNTIME_SQLITE_H)))
					}
					if key == "pgparse" {
						digest := lab_target.triple != "" ? artifacts["libpg_query_runtime.a"] : sha256_hex(transmute([]u8)PG_QUERY_A)
						if artifacts["libpg_query_runtime.a"] != digest do return "missing or stale libpg_query_runtime.a; run prepare29.py"
						wanted = aprintf("%s:%s", wanted, digest)
					}
					if !lab_kit_stamp_right(kit, name, found, wanted) do return aprintf("missing or stale %s runtime; run prepare29.py", stamp)
				}
			}
			facts, read_err := os.read_entire_file(aprintf("%s/%s.abi", runtime, abi), context.temp_allocator)
			if read_err != nil do return aprintf("missing %s.abi; run prepare29.py", abi)
			prototypes: map[string]string
			for line in strings.split_lines(string(facts)) {
				if line == "" do continue
				at := strings.index_byte(line, ' ')
				if at <= 0 || line[:at] in prototypes do return aprintf("invalid %s.abi; run prepare29.py", abi)
				prototypes[line[:at]] = line[at+1:]
			}
			for name, sig in signatures {
				// Argon2id isn't in a kit made with an OpenSSL older than 3.2, as kit/prepare.py has it. A target's kit has it with the rest, or none.
				if lab_target.triple == "" && name not_in prototypes && strings.has_prefix(name, CRYPTO_ARGON2_PREFIX) do return aprintf("%s%s", LAB_IR_WRONG, kit_lacks_argon2())
				// What OpenSSL does in crypto isn't in a target's kit, as kit/prepare.py has it.
				if lab_target.triple != "" && name not_in prototypes && strings.has_prefix(name, CRYPTO_OPENSSL_PREFIX) do return aprintf("%s%s", LAB_IR_WRONG, lab_target_lacks("What `import std/crypto` does with OpenSSL"))
				if lab_target.triple != "" && name not_in prototypes && strings.contains(name, "_tls_") do return aprintf("%s%s", LAB_IR_WRONG, lab_target_lacks("TLS, with OpenSSL,"))
				if prototypes[name] != sig do return aprintf("%s.abi: expected `%s` to have type `%s`, got `%s`", abi, name, sig, prototypes[name])
			}
		}
	}
	if p.gen.cut_used {
		if stamp, known := lab_kit_stamp(kit, "cut.id"); !known {
			expected := aprintf("%s:%s:%s", sha256_hex(transmute([]u8)RUNTIME_H), sha256_hex(transmute([]u8)CUT_C),
			                    sha256_hex(transmute([]u8)RUNTIME_PARTS[2]))
			if !lab_kit_stamp_right(kit, "cut.id", stamp, expected) do return "missing or stale cut runtime; run prepare29.py"
		}
	}
	if p.gen.uses_decimal {
		if stamp, known := lab_kit_stamp(kit, "decimal.id"); !known {
			expected := aprintf("%s:%s:%s", sha256_hex(transmute([]u8)RUNTIME_H), sha256_hex(transmute([]u8)RUNTIME_DECIMAL_H),
			                    sha256_hex(#load("../runtime/sl_decimal_ir.c")))
			if !lab_kit_stamp_right(kit, "decimal.id", stamp, expected) do return "missing or stale decimal runtime; run prepare29.py"
		}
	}
	return ""
}

// Whether the prepared runtime has what the program needs, and which of its
// objects it links, each checked on a thread of its own: both hash what they
// read, which for a program with gooey or pgparse is megabytes.
@(private = "file")
Lab_IR_Checks :: struct {
	p: ^Lab_IR_Program,
	runtime: string,
	kit: ^Lab_Kit,
	prepared: []Lab_IR_Prepared,
	sqlite_driver: string,
	release, evaluator: bool,
	stamps, linked: string, // what each found wrong
	objects: [dynamic]string,
	arenas: [2]Bump,
	workers: [2]^thread.Thread,
}

@(private = "file")
lab_ir_checks_start :: proc(k: ^Lab_IR_Checks) {
	k.workers[0] = start_thread(k, proc(k: ^Lab_IR_Checks) {
		context.allocator = bump_allocator(&k.arenas[0])
		context.temp_allocator = context.allocator
		k.stamps = lab_ir_stamps(k.p, k.kit, k.sqlite_driver)
	})
	k.workers[1] = start_thread(k, proc(k: ^Lab_IR_Checks) {
		context.allocator = bump_allocator(&k.arenas[1])
		context.temp_allocator = context.allocator
		k.linked = lab_ir_runtime_objects(k.p, k.runtime, k.kit, k.prepared, k.sqlite_driver, k.release, k.evaluator, &k.objects)
	})
}

// The stamps' mistake, if any. Otherwise, unless `later` has one already, the
// runtime's objects follow `objects`, or their mistake is `later`.
@(private = "file")
lab_ir_checks_end :: proc(k: ^Lab_IR_Checks, later: ^string, objects: ^[dynamic]string) -> string {
	for worker in k.workers {
		thread.join(worker)
		thread.destroy(worker)
	}
	if k.stamps != "" do return k.stamps
	if later^ == "" {
		if k.linked != "" do later^ = k.linked
		else do append(objects, ..k.objects[:])
	}
	return ""
}

// literals.o and globals.o, in the order they're linked.
@(private = "file")
lab_ir_data_objects :: proc(p: ^Lab_IR_Program, dir: string, objects: ^[dynamic]string) -> string {
	lab_ir_unasked_settle(p)
	if len(p.module.data) != 0 || len(p.gen.lab_units) != 0 || len(p.shares) != 0 {
		data := aprintf("%s/literals.o", dir)
		if os.write_entire_file(data, lab_adapter_object(p.module.data, p.gen.lab_units[:], p.shares[:])) != nil do return "can't write literal data"
		append(objects, data)
	}
	if len(p.starts) != 0 || len(p.traces) != 0 || len(p.const_data) != 0 {
		data := aprintf("%s/globals.o", dir)
		slots: [dynamic]Lab_Datum
		for binding in p.starts do append(&slots, Lab_Datum{name = p.gen.lets[binding], bytes = make([]u8, 8)})
		for item in p.const_data do append(&slots, item)
		lab_ir_trace_data(p.traces[:], &slots)
		if os.write_entire_file(data, lab_data_object(slots[:])) != nil do return "can't write global data"
		append(objects, data)
	}
	return ""
}

// Round 46's prototype: with SLOPPY_LAB_LL=DIR and SLOPPY_LAB_LL_WASM, the same data for wasm32 as DIR/data.wasm32.ll.
LAB_GDB_SCRIPT :: #load("../runtime/sloppy_gdb.py", string)

// For a `-g` build, the types of its names (`lab_debug_types`), and the gdb script that shows them as the language writes them, with what
// it needs to know of this program's: what kind of thing each type is and what the source calls it, and what each function is called.
@(private = "file")
lab_ir_debug_script :: proc(p: ^Lab_IR_Program, dir: string, objects: ^[dynamic]string) -> string {
	d := lab_debug_types(p.gen, p.module.functions)
	p.module.debug = d
	b := strings.builder_make()
	strings.write_string(&b, "sloppy-gdb.py\n")
	strings.write_string(&b, LAB_GDB_SCRIPT)
	strings.write_string(&b, "\nsloppy_load({\n")
	strings.write_string(&b, strings.to_string(d.script))
	strings.write_string(&b, "}, {\n")
	shown := make(map[string]string, context.temp_allocator)
	for f in p.module.functions do if f.display != "" {
		fmt.sbprintf(&b, "'%s':'%s',\n", f.name, f.display)
		shown[f.name] = f.display
	}
	// A closure's `fn` is the entry its maker gives it, which calls the function its code was lowered into.
	for e in lab_ir_names(p.gen.ir_only.lambdas) do if display, ok := shown[e.value.body]; ok do fmt.sbprintf(&b, "'%s':'%s',\n", e.key, display)
	// The frames that only pass a call on: an adapter from a closure's convention to its function's, and the call through a closure.
	strings.write_string(&b, "}, ('lambda_ir_', 'lab_call_fn_indirect_'))\n")
	path := aprintf("%s/gdb.o", dir)
	if os.write_entire_file(path, lab_gdb_script_object(strings.to_string(b))) != nil do return "can't write the gdb script"
	append(objects, path)
	return ""
}

// The prepared runtime's objects and libraries this program links, each checked against the manifest, then the program's own prepared C.
@(private = "file")
lab_ir_runtime_objects :: proc(p: ^Lab_IR_Program, runtime: string, kit: ^Lab_Kit, prepared: []Lab_IR_Prepared, sqlite_driver: string,
                               release, evaluator: bool, objects: ^[dynamic]string) -> string {
	artifacts := kit.manifest
	first_runtime := len(objects^)
	append(objects, aprintf("%s/%s", runtime, release ? "runtime-release.o" : "runtime.o"))
	// With `-g` or a sanitizer, a panic names the functions it went through, which the runtime has SL_TRACE for.
	if release && lab_line_tables {
		if "trace.o" not_in artifacts do return "missing trace.o; run prepare29.py"
		append(objects, aprintf("%s/trace.o", runtime))
	}
	if evaluator || program_limited do append(objects, aprintf("%s/rules.o", runtime))
	if p.unicode do append(objects, aprintf("%s/unicode.o", runtime))
	if p.gen.cut_used do append(objects, aprintf("%s/cut.o", runtime))
	if p.gen.uses_decimal do append(objects, aprintf("%s/decimal.o", runtime))
	if "sqlite" in p.bundles {
		append(objects, aprintf("%s/%s%s.o", runtime, sqlite_driver, c.sqlite_decimal ? "-decimal" : ""))
		if c.sqlite_decimal do append(objects, aprintf("%s/sqlite-extension.o", runtime))
	}
	for key in ([]string{"pg", "pg-sqlite"}) do if key in p.bundles do append(objects, ..lab_ir_sql_objects(key, runtime, p.gen.tasks))
	dyn_engine := lab_ir_dynamic_engine()
	if "dynamicsql" in p.bundles do append(objects, aprintf("%s/dynamicsql-%s.o", runtime, dyn_engine), dyn_engine == "postgres" ? "-lpq" : "-lsqlite3")
	if "sqlite" in p.bundles do append(objects, "-lsqlite3")
	// Only checked, reached bundles enter the link, in library order.
	// math is the system libm already in the link recipe, with no object of its own.
	for lib in LIBRARIES {
		if !(lib.name in p.bundles) || lib.name == "math" do continue
		if lib.name != "zstd" {
			append(objects, aprintf("%s/%s.o", runtime, lib.name))
			continue
		}
		// zstd's is an archive, so a program that only decodes links none of its encoder. And its
		// level-dependent parts are another, for every level or without the match finders above 4: see lab_ir_zstd_all_levels. Each needs
		// the other, which `ld` only looks for within a group, and `ld.lld` anyway.
		levels := (lab_ir_walk_cheap && !evaluator ? lab_ir_walked_zstd : lab_ir_zstd_all_levels()) ? "all" : "low"
		append(objects, "--start-group", aprintf("%s/zstd.a", runtime), aprintf("%s/zstd-%s.a", runtime, levels), "--end-group")
	}
	if "pgparse" in p.bundles do append(objects, aprintf("%s/libpg_query_runtime.a", runtime))
	if "gooey" in p.bundles {
		libs, why := lab_ir_gooey_libs(runtime, artifacts)
		if why != "" do return why
		append(objects, ..libs)
	}
	// TLS clients in fetch negotiate HTTP/2 even without an explicit
	// plain HTTP/2 request. Both endpoints share the frame codecs.
	server := p.bundles["http"]
	server_tls := TLS_ENTRY in server || "sl_http_tls_error" in server
	client_tls := FETCH_TLS_ENTRY in p.bundles["fetch"]
	net_tls := NET_TLS_ENTRY in p.bundles["net"]
	server_h2 := false
	for symbol in server {
		if strings.has_prefix(symbol, "sl_http_h2_") && symbol != "sl_http_h2_offer" do server_h2 = true
	}
	client_h2 := client_tls || FETCH_H2_ENTRY in p.bundles["fetch"]
	if server_h2 do append(objects, aprintf("%s/http_h2.o", runtime))
	if client_h2 do append(objects, aprintf("%s/fetch_h2.o", runtime))
	if server_h2 || client_h2 do append(objects, aprintf("%s/h2.o", runtime), aprintf("%s/hpack.o", runtime))
	if server_tls do append(objects, aprintf("%s/http_tls.o", runtime))
	if client_tls do append(objects, aprintf("%s/fetch_tls.o", runtime))
	if net_tls do append(objects, aprintf("%s/sl_net_tls.o", runtime))
	crypto := p.bundles["crypto"]
	openssl, argon2 := false, false
	for symbol in crypto {
		if strings.has_prefix(symbol, CRYPTO_ARGON2_PREFIX) do argon2 = true
		else if strings.has_prefix(symbol, CRYPTO_OPENSSL_PREFIX) do openssl = true
	}
	if openssl do append(objects, aprintf("%s/sl_crypto_openssl.o", runtime))
	if argon2 do append(objects, aprintf("%s/sl_crypto_argon2.o", runtime))
	openssl ||= argon2
	tls := server_tls || client_tls || net_tls
	// A target's kit has no OpenSSL, which is this machine's.
	if lab_target.triple != "" && (tls || openssl) && "libssl.a" not_in artifacts do return aprintf("%s%s", LAB_IR_WRONG, lab_target_lacks(tls ? "TLS, with OpenSSL," : "What `import std/crypto` does with OpenSSL"))
	if tls do append(objects, "-lssl")
	if tls || openssl do append(objects, "-lcrypto")
	// C the program links that asks `sl_cancelled` is answered by tasks.c built with SL_BLOCKING_C, or a false one without tasks.
	asks := lab_ir_prepared_asks_cancelled(prepared)
	if p.gen.tasks do append(objects, aprintf("%s/%s", runtime, asks ? "tasks-blocking.o" : "tasks.o"))
	else if asks do append(objects, aprintf("%s/cancelled.o", runtime))
	if p.gen.tasks || "log" in p.bundles do append(objects, "-lpthread")
	if why := lab_ir_test_objects(p, kit, objects); why != "" do return why
	for path in objects^[first_runtime:] {
		if strings.has_prefix(path, "-") do continue
		name := path[len(runtime)+1:]
		if digest, ok := lab_kit_file_digest(kit, path); !ok || digest != artifacts[name] do return aprintf("missing or stale %s; run prepare29.py", name)
	}
	own, why := lab_ir_prepared_archives(prepared, p.gen.tasks)
	if why != "" do return aprintf("unsupported: %s", why)
	append(objects, ..own)
	return ""
}

// What the system's libraries among `objects` take besides when they're archives, for `--static`, as pkg-config says it:
// a shared libpq names OpenSSL itself, and libpq.a leaves it to who links it.
@(private = "file")
lab_ir_static_libraries :: proc(objects: ^[dynamic]string) {
	names := make([dynamic]string, context.temp_allocator)
	for library in ([][2]string{{"-lpq", "libpq"}, {"-lsqlite3", "sqlite3"}, {"-lssl", "libssl"}, {"-lcrypto", "libcrypto"}}) {
		if slice.contains(objects[:], library[0]) do append(&names, library[1])
	}
	for name in names {
		// SQLite and OpenSSL link without what it says where they were built plainly, and libpq never does.
		if name != "libpq" && !on_path("pkg-config") do continue
		for arg in pkg_config({name}, pkg_config_needs(name)) {
			if strings.has_prefix(arg, "-l") || strings.has_prefix(arg, "-L") do append(objects, arg)
			else if arg == "-pthread" do append(objects, "-lpthread")
		}
	}
}

// Whether the libc.so.6 the link finds first on its -L paths has the version that packed relative relocations need.
lab_libc_packs :: proc(lines: []string) -> bool {
	for line in lines {
		if !strings.has_prefix(line, "-L") do continue
		data, err := os.read_entire_file(aprintf("%s/libc.so.6", line[2:]), context.temp_allocator)
		if err == nil do return strings.contains(string(data), "GLIBC_ABI_DT_RELR\x00")
	}
	return false
}

// Links, as `exec` runs a command, and says why a link failed where that's the program's, in the compiler's words: C of the program's that
// calls `sl_cancelled` from a library linked as it was built, an archive, which no C this build reads names, so nothing answers it. A
// build links what answers it where the C it compiles has its name. And what a header defines, that
// a linked file defines again: see explain_strict_link. What the linker says is shown as it said it, after that.
@(private = "file")
lab_ir_link :: proc(command: []string) -> (said: string, linked: bool) {
	run := run_child(command, capture = true)
	exit_if_told_to_stop()
	if run.cant_start != "" {
		fmt.eprintfln("sloppy: can't run %s: %s", command[0], run.cant_start)
		return "link failed", false
	}
	if run.code == 0 do return "", true
	told := string(run.stderr)
	if undefined := undefined_symbols(told); len(undefined) == 1 && undefined[0] == "sl_cancelled" {
		return strings.concatenate({LAB_IR_WRONG, "C calls `sl_cancelled`, and nothing of the C this build reads has its name, so nothing answers it.\n",
		                            "  A library that's linked as it was built, a `.a` or one pkg-config names, isn't read. Declare `bool sl_cancelled(void);` in the header its `extern` block names."}), false
	}
	if why := explain_strict_link(told); why != "" do fmt.eprint(why)
	fmt.eprintfln("sloppy: %s failed:\n%s", command[0], told)
	return "link failed", false
}
