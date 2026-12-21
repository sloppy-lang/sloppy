package sloppy

// The generator's state, `g`, and each thread's `gf`, with what reads, keeps and starts them again, and the options a build gives it:
// what the strict lowering and the C generator both work through, apart from codegen.odin so it outlives the C generator.

import "base:runtime"
import "core:slice"
import "core:thread"

// Whether positions go in strings of their own, so a line added above a function leaves its C unchanged. That's for a debug build, whose
// files are recompiled only when they change. A release build keeps them inline: it's one file, and its bytes are what ship.
positions_apart: bool

// What the last program generated has to be linked with for its `$embed`s: see embedded.odin.
program_embeds: map[string]string

// Whether the C says which line of which `.slop` file each statement came from, as `#line`, for a debugger: `-g`. Without it, a line added
// above a function leaves its C unchanged, which keeps a debug build's objects, so it's only on when a build asks.
debug_lines: bool

g: Gen

// The state of the function being generated or lowered: `g.fn_state`, or a strict pass's own for each function. Never left pointing at one
// that's gone. It's the one package-level variable each thread has its own of, as each thread that lowers works on a function of its
// own (see `Lab_Worker`), while what they share is in `g`. The main thread starts with `g.fn_state`, and a thread the compiler starts
// (`start_thread`) with what the thread that started it had. A thread that lowers sets its own (`lab_worker_start`).
//
// A plain variable where that isn't so: WebAssembly has one thread, and `odin test` runs each test on a thread of its own that nothing
// here starts. Tests run one at a time on the one `g`, so they share `gf` as they share `g`.
GF_PER_THREAD :: ODIN_OS != .WASI && !ODIN_TEST
when GF_PER_THREAD {
	@(thread_local = "localexec") gf: ^Gen_Fn

	@(init, private = "file")
	gf_start :: proc "contextless" () {gf = &g.fn_state}
} else {
	gf: ^Gen_Fn = &g.fn_state
}

// Starts `fn` with `data` on a thread of its own, which reaches the generator's state through the `gf` of the thread that starts it.
start_thread :: proc(data: ^$T, fn: proc(data: ^T)) -> ^thread.Thread {
	return thread.create_and_start_with_poly_data3(data, fn, gf, proc(data: ^T, fn: proc(data: ^T), started_by: ^Gen_Fn) {
		when GF_PER_THREAD do gf = started_by
		fn(data)
	})
}

// The caches of the thread that's working out types: its worker's, or the main thread's before any worker is set up.
type_caches :: #force_inline proc() -> ^Type_Caches {
	if gf != nil && gf.worker != nil do return &gf.worker.types
	return &g.worker.types
}

// Makes the calling thread `w`: `gf` is its state.
lab_worker_start :: proc(w: ^Lab_Worker) {
	gf = w.state
}

// The context a worker on a thread of its own runs with, which allocates from its arena.
lab_worker_context :: proc(w: ^Lab_Worker) -> runtime.Context {
	ctx := context
	ctx.allocator = bump_allocator(&w.arena)
	ctx.temp_allocator = ctx.allocator
	return ctx
}

keep_gen :: proc() -> Kept_Gen {return {new_clone(g), gf}}
restore_gen :: proc(kept: Kept_Gen) {
	g = kept.g^
	free(kept.g)
	gf = kept.fn
}
walk_gen_fresh :: proc(file: ^Source_File) {
	g = Gen{}
	gen_fn_start(file)
}

// After `g` is made again: what the pass's own `gf` starts from.
gen_fn_start :: proc(file: ^Source_File) {
	g.worker.state = &g.fn_state
	g.fn_state = {file = file, worker = &g.worker}
	lab_worker_start(&g.worker)
}
walk_gen_in :: proc(fc: ^Fn_Ctx, emitting: ^Instance, file: ^Source_File) {gf.fc, gf.emitting, gf.file = fc, emitting, file}

lab_strict_build :: proc() -> bool {return g.ir_only != nil} // a strict build, which has no C of its own to fall back to

gen_error :: proc(message: string) {
	at := Gen_Error{file = gf.file, pos = Pos{0, 1, 1}, end = 1, message = message}
	if gf.at != nil && is_users(gf.file) {
		at.pos, at.end = gf.at.pos, gf.at.end
	} else {
		at.file, at.pos, at.end = nearest_users_place()
	}
	// Said once the program's made, when what was being made is gone, so where the type took the default is kept now.
	at.taker = default_taker()
	append(&g.errors, at)
}

// What `gen_error` kept, said once what was being made is done.
say_gen_errors :: proc() {
	for e in g.errors {
		d := report(e.file, e.pos, e.end, e.message)
		if e.taker.label != "" do relate_taker(d, e.file, e.taker)
	}
	clear(&g.errors)
}

// Whether the standard libraries' functions say where they're from too, as for `sloppy loops --std`, which reports their loops by their own lines.
lines_in_libraries: bool

// What the pass before found to be marked, which a pass takes `$marked` to say: see `generate_c`.
marks_known: map[string]bool

program_uses_tasks :: proc() -> bool {return g.tasks}

// Whether the program has a library's C: only if something it reaches calls it, or calls another library whose C does. So importing a library
// for a type or a function that's all Sloppy costs a program nothing it's built from or linked with.
program_reaches_library :: proc(lib: ^Library) -> bool {
	if lib.on_tasks && !g.tasks do return false
	if lib.c_name == "" || g.libraries_reached[lib.name] do return true
	for name in g.libraries_reached {
		if other := find_library(name); other != nil && slice.contains(other.c_needs, lib.name) do return true
	}
	return false
}

// A strict build's walk over graphemes, whose ends are sl_unicode.c's.
program_needs_unicode :: proc() {g.needs_unicode = true}

// Whether the encoder needs every level: a level that isn't written out from 1 to 4, or passed on from a parameter that isn't one of those functions' own.
program_zstd_all_levels :: proc() -> bool {
	if g.zstd_all_levels do return true
	next: for b in g.zstd_levels_passed_on {
		for f in g.zstd_level_takers {
			i := zstd_level_param(f)
			if i < len(f.bindings) && f.bindings[i] == b do continue next
		}
		return true
	}
	return false
}
