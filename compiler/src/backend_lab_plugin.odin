#+build !wasi
package sloppy

import base_runtime "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

// The first part runs here. The first error in module order is the answer.
lab_verify_parts :: proc(module: Lab_Module, cuts: []int, workspace, live_words: [LAB_PARTS]int) -> string {
	Job :: struct {
		module: Lab_Module,
		workspace, live_words: int,
		arena: Bump,
		worker: ^thread.Thread,
		err: string,
	}
	check :: proc(job: ^Job) {
		context.allocator = bump_allocator(&job.arena)
		context.temp_allocator = context.allocator
		job.err = lab_verify_range(job.module, job.workspace, job.live_words)
	}
	jobs: [LAB_PARTS]Job
	for &job, i in jobs[:len(cuts)+1] {
		job.module, job.workspace, job.live_words = module, workspace[i], live_words[i]
		job.module.functions = lab_part(module.functions, cuts, i)
		if i > 0 do job.worker = start_thread(&job, check)
	}
	err := lab_verify_range(jobs[0].module, workspace[0], live_words[0])
	for &job in jobs[1:len(cuts)+1] {
		thread.join(job.worker)
		thread.destroy(job.worker)
		if err == "" do err = job.err
	}
	return err
}

// The call and getter tables of each part on a thread. True only if every
// part passes and they agree; otherwise lab_verify checks them in order.
lab_verify_tables_parts :: proc(functions: []Lab_Function, definitions: map[string]^Lab_Function, cuts: []int) -> bool {
	Job :: struct {
		functions: []Lab_Function,
		definitions: map[string]^Lab_Function,
		tables: Lab_Tables,
		failed: bool,
		arena: Bump,
		worker: ^thread.Thread,
	}
	check :: proc(job: ^Job) {
		_, err := lab_verify_tables_in(job.functions, job.definitions, &job.tables)
		job.failed = err != ""
	}
	jobs: [LAB_PARTS]Job
	for &job, i in jobs[:len(cuts)+1] {
		job.functions, job.definitions = lab_part(functions, cuts, i), definitions
		if i > 0 {
			job.worker = start_thread(&job, proc(job: ^Job) {
				context.allocator = bump_allocator(&job.arena)
				context.temp_allocator = context.allocator
				check(job)
			})
		}
	}
	check(&jobs[0])
	parts: [LAB_PARTS]Lab_Tables
	agreed := true
	for &job, i in jobs[:len(cuts)+1] {
		if i > 0 {
			thread.join(job.worker)
			thread.destroy(job.worker)
		}
		agreed = agreed && !job.failed
		parts[i] = job.tables
	}
	return agreed && lab_tables_agree(parts[:len(cuts)+1])
}

// Cut the functions into parts with about as many instructions each.
lab_cuts :: proc(functions: []Lab_Function, buf: []int) -> []int {
	instructions := 0
	for &f in functions do instructions += len(f.code)
	if len(functions) < 256 || instructions < 64_000 do return nil
	done, n := 0, 0
	for &f, i in functions {
		done += len(f.code)
		if n < len(buf) && i+1 < len(functions) && done * (len(buf)+1) >= instructions * (n+1) {
			buf[n] = i+1
			n += 1
		}
	}
	return buf[:n]
}

Lab_Emit :: proc "c" (module: ^Lab_ABI_Module, path: cstring, error: [^]u8, capacity: uintptr) -> i32

@(private = "file")
Lab_Emit_Job :: struct {
	src: []Lab_Function,
	dst: []Lab_ABI_Fn,
	literals: []cstring,
	direct: ^map[string]Lab_Direct,
	emit: Lab_Emit,
	object: string,
	arena: Bump,
	worker: ^thread.Thread,
	problem: string,
}

// Has a writer write a module as one object, once our optimizer has gone over it where the lab asks for that.
@(private = "file")
lab_emit_one :: proc(emit: Lab_Emit, module: ^Lab_ABI_Module, object: string, release := false, threads := 1) -> (problem: string) {
	optimized: Lab_Optimized
	defer lab_optimize_end(&optimized)
	written := module^
	if why := lab_optimize(&optimized, lab_optimize_asked(), &written, threads); why != "" do return why
	message: [1024]u8
	if emit(&written, strings.clone_to_cstring(object), raw_data(message[:]), len(message) - 1) != 0 do return strings.clone(string(cstring(raw_data(message[:]))))
	return lab_save(module, release ? "lab_emit_release" : "lab_emit", {object})
}

// Each part becomes an object of its own, so a thread can go on from packing
// its instructions to writing them. The writer keeps nothing between calls,
// and a call from one part to another is like any other call out of an object.
@(private = "file")
lab_emit_parts :: proc(m: Lab_Module, cuts: []int, emit: Lab_Emit, objects: []string) -> (message: string) {
	run :: proc(job: ^Lab_Emit_Job) {
		context.allocator = bump_allocator(&job.arena)
		context.temp_allocator = context.allocator
		lab_pack_range(job.src, job.dst, job.literals, true, job.direct)
		view := Lab_ABI_Module{LAB_ABI, size_of(Lab_ABI_Inst), job.dst, nil}
		job.problem = lab_emit_one(job.emit, &view, job.object)
	}
	functions := make([]Lab_ABI_Fn, len(m.functions))
	literals := make([]cstring, len(m.data))
	for d, i in m.data do literals[i] = strings.clone_to_cstring(d.symbol)
	jobs := make([]Lab_Emit_Job, len(cuts)+1)
	for &job, i in jobs {
		job.src, job.dst, job.literals, job.direct = lab_part(m.functions, cuts, i), lab_part(functions, cuts, i), literals, m.direct
		job.emit, job.object = emit, objects[i]
		if i > 0 do job.worker = start_thread(&job, run)
	}
	run(&jobs[0])
	for &job in jobs[1:] {
		thread.join(job.worker)
		thread.destroy(job.worker)
	}
	for job in jobs do if job.problem != "" do return job.problem
	return ""
}

// The native object being written. What's to link is known from the start.
Lab_Writing :: struct {
	module: Lab_Module,
	plugin: string,
	show_time, consume_code: bool,
	release: bool,
	early: ^Lab_Early_Verify, // bodies being verified already, if any
	// With `wait`, what the bodies read in place isn't all known when writing starts: it's packed once `ready` is signalled.
	wait: bool,
	ready: sync.One_Shot_Event,
	buf: [LAB_PARTS-1]int,
	cuts: int,
	objects: []string,
	err: string,
	arena: Bump,
	worker: ^thread.Thread,
}

// Writes the module as `object`, and what's worth writing on more threads as
// objects beside it too. With `beside`, returns at once. The caller mustn't
// look at the module's instructions until it links.
lab_write :: proc(w: ^Lab_Writing, object: string, one_object, beside: bool) {
	if w.consume_code && context.allocator.procedure == bump_allocator(nil).procedure {
		if cores := os.get_processor_core_count(); cores >= 3 do w.cuts = len(lab_cuts(w.module.functions, w.buf[:min(cores, LAB_PARTS)-1]))
	}
	w.objects = make([]string, one_object ? 1 : w.cuts+1)
	w.objects[0] = object
	for &path, i in w.objects[1:] do path = fmt.aprintf("%s-%d.o", strings.trim_suffix(object, ".o"), i+2)
	if !beside {
		w.err = lab_emit_object(w)
		return
	}
	w.worker = start_thread(w, proc(w: ^Lab_Writing) {
		context.allocator = bump_allocator(&w.arena)
		context.temp_allocator = context.allocator
		w.err = lab_emit_object(w)
	})
}

// Lets a writer that waits go on, and waits for it, for when what it writes won't be used.
lab_write_stop :: proc(w: ^Lab_Writing) {
	if w.worker == nil do return
	if w.wait do sync.one_shot_event_signal(&w.ready)
	thread.join(w.worker)
	thread.destroy(w.worker)
	w.worker = nil
}

@(private = "file")
lab_emit_object :: proc(w: ^Lab_Writing) -> (err: string) {
	when LAB_HOST {
		module, plugin, objects, cuts := w.module, w.plugin, w.objects, w.buf[:w.cuts]
		start := time.tick_now()
		if err = lab_verify_module(module, lab_verify_early_end(w.early), cuts); err != "" do return
		verified := time.tick_now()
		handle := posix.dlopen(strings.clone_to_cstring(plugin), {.NOW})
		if handle == nil do return lab_dlopen_problem()
		defer posix.dlclose(handle)
		if why := lab_writer_target(posix.dlsym(handle, "lab_target")); why != "" do return why
		emit := lab_writer_entry(handle, w.release)
		if emit == nil && w.release do return "this writer does not implement lab_emit_release"
		// The loader owns the message; even dlclose can invalidate it.
		if emit == nil do return strings.clone(string(posix.dlerror()))
		loaded := time.tick_now()
		packed := loaded
		if w.wait do sync.one_shot_event_wait(&w.ready)
		if len(objects) > 1 {
			if message := lab_emit_parts(module, cuts, emit, objects); message != "" do return fmt.aprintf("%s failed: %s", plugin, message)
		} else {
			view := lab_pack(module, w.consume_code, ..cuts)
			packed = time.tick_now()
			if why := lab_emit_one(emit, &view, objects[0], w.release, os.get_processor_core_count()); why != "" do return fmt.aprintf("%s failed: %s", plugin, why)
		}
		done := time.tick_now()
		if w.show_time {
			fmt.eprintfln("backend lab: skipped=0 verify_ns=%d pack_ns=%d load_ns=%d emit_ns=%d",
				i64(time.tick_diff(start, verified)), i64(time.tick_diff(loaded, packed)),
				i64(time.tick_diff(verified, loaded)), i64(time.tick_diff(packed, done)))
		}
		return
	} else {
		return "unsupported platform"
	}
}

// An optimized build must never silently use the debug entry point.
lab_writer_entry :: proc(handle: posix.Symbol_Table, release: bool) -> Lab_Emit {
	when LAB_HOST {
		if release do return Lab_Emit(posix.dlsym(handle, "lab_emit_release"))
		if os.get_env("SLOPPY_LAB_LL", context.temp_allocator) != "" do return lab_ll_emit
		return Lab_Emit(posix.dlsym(handle, "lab_emit"))
	} else {
		return nil
	}
}

// Why a writer didn't load, with the package that has what it lacks where that's LLVM's shared library: Alpine's kit is built against it.
@(private = "file")
lab_dlopen_problem :: proc() -> string {
	said := string(posix.dlerror())
	at := strings.index(said, "libLLVM.so.")
	if at < 0 || !lab_host_musl() do return strings.clone(said)
	version := said[at + len("libLLVM.so."):]
	if dot := strings.index_any(version, ".: "); dot >= 0 do version = version[:dot]
	return fmt.aprintf("%s. It comes with `llvm%s-libs` on Alpine.", said, version)
}

lab_emit_memory :: proc(functions: []Lab_Function, plugin, object: string, release: bool) -> string {
	packed, err := lab_pack_memory_all(functions)
	if err != "" do return err
	when LAB_HOST {
		handle := posix.dlopen(strings.clone_to_cstring(plugin), {.NOW})
		if handle == nil do return lab_dlopen_problem()
		defer posix.dlclose(handle)
		if why := lab_writer_target(posix.dlsym(handle, "lab_target")); why != "" do return why
		emit := lab_writer_entry(handle, release)
		if emit == nil do return strings.clone(string(posix.dlerror()))
		view := Lab_ABI_Module{LAB_ABI, size_of(Lab_ABI_Inst), packed, nil}
		if why := lab_emit_one(emit, &view, object, release); why != "" do return fmt.aprintf("%s failed: %s", plugin, why)
	}
	return ""
}

// How many objects an optimized build writes. Which object a function
// goes in depends only on its name and this, never on the machine. An edit
// writes again the part its function is in, on one thread, so the smaller the
// parts, the sooner it's done: 96 halves that against 48, and the parts still
// take no more time altogether.
LAB_RELEASE_PARTS :: 96
// How many an unoptimized build in parts writes (SLOPPY_LAB_DEBUG_PARTS).
LAB_DEBUG_PARTS :: 48

Lab_Emit_Parts :: proc "c" (module: ^Lab_ABI_Module, paths: [^]cstring, count: uintptr, cache: cstring, error: [^]u8, capacity: uintptr) -> i32

// What else goes in the link, for a writer with lab_emit_release_parts_with, and what our own optimizer did: see lab.h.
Lab_ABI_Release :: struct {
	runtime: cstring,
	others: [^]cstring,
	other_count: uintptr,
	optimized: b32,
	narrow: [^]cstring,
	narrow_count: uintptr,
}
Lab_Emit_Parts_With :: proc "c" (module: ^Lab_ABI_Module, paths: [^]cstring, count: uintptr, cache: cstring, release: ^Lab_ABI_Release, error: [^]u8, capacity: uintptr) -> i32

// Whether the writer can make an optimized build in parts, or with `entry`
// lab_emit_debug_parts, an unoptimized one.
lab_release_parts_entry :: proc(plugin: string, entry: cstring = "lab_emit_release_parts") -> bool {
	when LAB_HOST {
		handle := posix.dlopen(strings.clone_to_cstring(plugin, context.temp_allocator), {.NOW})
		if handle == nil do return false
		defer posix.dlclose(handle)
		return posix.dlsym(handle, entry) != nil
	} else {
		return false
	}
}

// An optimized build of the program and the functions made from layouts
// together, as the objects given, that the writer makes on threads, so
// small functions can be inlined wherever they're called. With `cache`, the
// writer keeps each object there under a hash of what it was made from.
// `runtime` is "" or the prepared runtime's bitcode, which a writer whose
// `entry` has a `_with` form may inline from, and `others` the rest of what's
// linked.
lab_write_release_parts :: proc(program: Lab_Module, entries: []Lab_Function, plugin, cache: string, objects: []string, show_time: bool,
                                entry: cstring = "lab_emit_release_parts", runtime := "", others: []string = nil) -> string {
	Job :: struct {
		entry: cstring,
		program: Lab_Module,
		entries: []Lab_Function,
		plugin, cache, runtime: string,
		objects, others: []string,
		show_time: bool,
		err: string,
		arena: Bump,
	}
	job := Job{program = program, entries = entries, plugin = plugin, cache = cache, objects = objects, show_time = show_time, entry = entry, runtime = runtime, others = others}
	worker := start_thread(&job, proc(job: ^Job) {
		context.allocator = bump_allocator(&job.arena)
		context.temp_allocator = context.allocator
		job.err = lab_emit_release_parts(job.program, job.entries, job.plugin, job.cache, job.objects, job.show_time, job.entry, job.runtime, job.others)
	})
	thread.join(worker)
	thread.destroy(worker)
	return strings.clone(job.err)
}

@(private = "file")
lab_emit_release_parts :: proc(module: Lab_Module, entries: []Lab_Function, plugin, cache: string, objects: []string, show_time: bool, entry: cstring, runtime: string, others: []string) -> string {
	when LAB_HOST {
		start := time.tick_now()
		buf: [LAB_PARTS-1]int
		cuts: []int
		if cores := os.get_processor_core_count(); cores >= 3 do cuts = lab_cuts(module.functions, buf[:min(cores, LAB_PARTS)-1])
		if err := lab_verify(module, ..cuts); err != "" do return err
		made, err := lab_pack_memory_all(entries)
		if err != "" do return err
		handle := posix.dlopen(strings.clone_to_cstring(plugin), {.NOW})
		if handle == nil do return lab_dlopen_problem()
		defer posix.dlclose(handle)
		if why := lab_writer_target(posix.dlsym(handle, "lab_target")); why != "" do return why
		emit := Lab_Emit_Parts(posix.dlsym(handle, entry))
		if emit == nil do return fmt.aprintf("this writer does not implement %s", entry)
		emit_with := Lab_Emit_Parts_With(posix.dlsym(handle, strings.clone_to_cstring(fmt.tprintf("%s_with", entry))))
		view := lab_pack(module, true, ..cuts)
		all := make([]Lab_ABI_Fn, len(view.functions) + len(made))
		copy(all, view.functions)
		copy(all[len(view.functions):], made)
		view.functions = all
		packed := time.tick_now()
		// What else goes in the link is only told to a writer that can use it, and then the optimizer goes by it too.
		optimized: Lab_Optimized
		defer lab_optimize_end(&optimized)
		written := view
		if why := lab_optimize(&optimized, lab_optimize_asked(), &written, min(os.get_processor_core_count(), len(objects)), emit_with != nil ? others : nil, runtime != ""); why != "" do return why
		rewritten := time.tick_now()
		paths := make([]cstring, len(objects))
		for path, i in objects do paths[i] = strings.clone_to_cstring(path)
		message: [1024]u8
		kept: cstring = cache == "" ? nil : strings.clone_to_cstring(cache)
		failed: i32
		if emit_with != nil {
			release := Lab_ABI_Release{runtime = runtime == "" ? nil : strings.clone_to_cstring(runtime), other_count = uintptr(len(others)),
			                           optimized = b32(optimized.any), narrow = raw_data(optimized.narrow), narrow_count = uintptr(len(optimized.narrow))}
			named := make([]cstring, len(others))
			for path, i in others do named[i] = strings.clone_to_cstring(path)
			release.others = raw_data(named)
			failed = emit_with(&written, raw_data(paths), uintptr(len(paths)), kept, &release, raw_data(message[:]), len(message) - 1)
		} else {
			failed = emit(&written, raw_data(paths), uintptr(len(paths)), kept, raw_data(message[:]), len(message) - 1)
		}
		if failed != 0 {
			return fmt.aprintf("%s failed: %s", plugin, string(cstring(raw_data(message[:]))))
		}
		if why := lab_save(&view, emit_with != nil ? fmt.tprintf("%s_with", entry) : string(entry), objects, emit_with != nil, runtime, others); why != "" do return why
		if show_time {
			if optimized.any do fmt.eprintfln("backend lab: optimize_ns=%d", i64(time.tick_diff(packed, rewritten)))
			fmt.eprintfln("backend lab: %s parts=%d functions=%d verify_pack_ns=%d emit_ns=%d", entry == "lab_emit_release_parts" ? "release" : "debug", len(objects), len(all),
				i64(time.tick_diff(start, packed)), i64(time.tick_diff(rewritten, time.tick_now())))
		}
		return ""
	} else {
		return "unsupported platform"
	}
}

// The writer a `-g` build uses: LLVM unoptimized, which writes what a debugger reads. That's the plugin itself if it has debug
// parts, or else the kit's llvm.so beside it, as the native writer has lines and unwind tables but not yet locals.
lab_ir_symbols_writer :: proc(plugin: string) -> (writer, why: string) {
	if plugin != "" && lab_release_parts_entry(plugin, "lab_emit_debug_parts") do return plugin, ""
	beside := fmt.aprintf("%s/llvm.so", filepath.dir(plugin))
	if plugin != "" && path_exists(beside) && lab_release_parts_entry(beside, "lab_emit_debug_parts") do return beside, ""
	return "", "`-g` needs the LLVM writer, llvm.so beside SLOPPY_LAB_PLUGIN, with lab_emit_debug_parts"
}

// The lab's `SLOPPY_LAB_LL=DIR`, round 46's prototype: a debug build's objects written as text by backend_lab_ll.odin, kept in DIR as
// OBJECT.ll, and compiled by clang (`SLOPPY_LAB_LL_CC`, or clang on PATH) as llvm.so's lab_emit would write them. Nothing else uses it.
lab_ll_emit :: proc "c" (module: ^Lab_ABI_Module, path: cstring, error: [^]u8, capacity: uintptr) -> i32 {
	context = base_runtime.default_context()
	arena: Bump
	context.allocator = bump_allocator(&arena)
	context.temp_allocator = context.allocator
	fail :: proc(error: [^]u8, capacity: uintptr, message: string) -> i32 {
		n := min(len(message), int(capacity))
		for i in 0 ..< n do error[i] = message[i]
		error[n] = 0
		return 1
	}
	text := lab_ll_module(module, .X86_64)
	dir := os.get_env("SLOPPY_LAB_LL", context.allocator)
	ll := fmt.aprintf("%s/%s.ll", dir, filepath.base(string(path)))
	if os.write_entire_file(ll, transmute([]u8)text) != nil do return fail(error, capacity, "can't write the .ll")
	cc := os.get_env("SLOPPY_LAB_LL_CC", context.allocator)
	if cc == "" do cc = "clang"
	run := run_child({cc, "-c", "-O0", "-fPIC", "-w", ll, "-o", string(path)}, capture = true)
	if run.cant_start != "" do return fail(error, capacity, run.cant_start)
	if run.code != 0 do return fail(error, capacity, fmt.aprintf("clang: %s", string(run.stderr)))
	return 0
}
