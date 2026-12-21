package sloppy

import "core:hash"
import "core:os"
import "core:strconv"
import "core:strings"

// What lowering one function in a strict pass would add to what every function shares, kept aside until the function is published. The
// pass lowers a function (`gf.lowering`), then publishes its log (`lab_log_publish`), in the order functions are taken from the worklist,
// so the program's tables, the worklist and the order of bodies and literals are as when each was added at once. A function's lowering
// then writes nothing the next one reads, apart from:
// - what's worked out once and kept, the same whoever asks first (types, layouts and the memos `LAB_MEMO_FIELDS` lists), which threads
//   would share as concurrent tables;
// - what goes through a door (`Lab_Door`): the checker, and analysis that lowering comes to;
// - what's numbered in the order it's made, where the number ends up in the function's own code (`Lab_Taint`).
//
// SLOPPY_LAB_STATE_CHECK=1 checks it: the program's tables `LAB_PUBLISHED_FIELDS` names are as they were until the log is published.
Lab_Fn_Log :: struct {
	gen:        ^Gen,
	instances:  [dynamic]Lab_Logged_Instance, // made, or found and remembered, in the order asked: see `find_instance`
	needs:      [dynamic]Lab_Logged_Need, // what it reaches, for the order lets start in: see `needs`
	published:  [dynamic]Lab_Logged_Publish, // what adds to the program's literals, in order
	lambdas:    map[string]Lab_IR_Lambda, // by name: see `lab_ir_lambda`
	lambdas_in: map[u64]int, // how many of each lambda's words it's named, counted on from the program's
	said:       [dynamic]^Specialization, // templates made for its types whose checking is reported: see `specialized`
	// What's added to a table worked out once and kept before it's finished, as what it's made of can ask for it: taken back if the function
	// lowered ahead is stopped before it's published (`lab_log_discard`), as it might be stopped before it's finished.
	undo:       [dynamic]Lab_Undo,
	taint:      Lab_Taints, // what it numbered that a function lowered ahead couldn't have
	stale:      bool, // something it named was taken by then, which only a function lowered ahead can find
}

// A body lowered and ready, in the order bodies were lowered: lambdas', and then the function's own, whose literals are numbered as it's
// published. Or a literal a constant or a converter names (`lab_data_symbol`), which is added in its place among them.
Lab_Logged_Publish :: struct {
	body: ^Lab_Lowering,
	text: string,
}

// What a function's lowering numbers by how many came before, where the number ends up in its own code or the order reaches the
// output. Lowering one function at a time, the log so far is published first, so the number is what it always was. A function lowered
// ahead, beside others, can't know it: it's tainted, and lowered again in order when it's published.
Lab_Taint :: enum u8 {
	Constant, // `lab_ir_const_add`: `lab_const_data_N`, by how many constants there are
	Data,     // `lab_data_id` while lowering, rather than as a body is published or by its name (`lab_data_symbol`)
	Unit,     // `lab_ir_const_unit`: the program's units, in order
	Let,      // `started_let`: a new top-level let, named by `stable_id` and started in the order it's come to
}
Lab_Taints :: bit_set[Lab_Taint; u8]

// The log of the function being lowered, or nil when nothing's being lowered: what's made outside a function's lowering is added at once.
lab_logging :: #force_inline proc() -> ^Lab_Fn_Log {
	if gf == nil || !gf.lowering do return nil
	return gf.log
}

// Something numbered while lowering: the log so far is published first, so it's numbered as it always was, and the function is tainted.
lab_log_taint :: proc(why: Lab_Taint) {
	log := lab_logging()
	if log == nil do return
	if gf.ahead do lab_abandon(.Taint)
	log.taint += {why}
	lab_log_publish(log)
	if gf.check != nil do lab_state_republished(gf.check, log.gen)
}

// Adds what the log holds to the program, in the order it was made, and empties it.
lab_log_publish :: proc(log: ^Lab_Fn_Log) {
	was, publishing := gf.lowering, gf.publishing
	gf.lowering, gf.publishing = false, true
	defer gf.lowering, gf.publishing = was, publishing
	clear(&log.undo)
	lab_log_publish_instances(log)
	for made in log.said do specialization_say(made)
	clear(&log.said)
	// A map is walked and cleared through all it can hold, so only one that has something in it.
	p := log.gen.ir_only
	if len(log.lambdas) > 0 {
		for name, spec in log.lambdas do p.lambdas[name] = spec
		clear(&log.lambdas)
	}
	if len(log.lambdas_in) > 0 {
		for h, n in log.lambdas_in do p.lambdas_in[h] = n
		clear(&log.lambdas_in)
	}
	for x in log.published {
		if x.body == nil {
			lab_data_id(log.gen, x.text)
			continue
		}
		lab_ir_publish_commit(x.body)
		x.body.logged = false
		lab_lowering_done(x.body)
	}
	clear(&log.published)
}

// A body's lowering, from the worker's own (`Lab_Worker.lowerings`), empty. It's given back by `lab_lowering_done` once it's lowered, or,
// if it's waiting in a log, once that's published: so a lowering handed to the log isn't copied, and its storage is used again.
lab_lowering_take :: proc() -> ^Lab_Lowering {
	free := &gf.worker.lowerings
	if len(free) == 0 do return new(Lab_Lowering)
	l := pop(free)
	l^ = {}
	return l
}

lab_lowering_done :: proc(l: ^Lab_Lowering) {
	if l.logged do return
	lab_recycle(l, &gf.worker.scratch)
	append(&gf.worker.lowerings, l)
}

// Ready for the next function.
lab_log_reset :: proc(log: ^Lab_Fn_Log) {
	log.taint, log.stale = {}, false
}

// Why a function lowered ahead (`Gen_Fn.ahead`) is stopped, its log thrown away and the function lowered again in its turn, as one
// lowered at a time is: what only the pass's own thread can do, in order.
Lab_Redo :: enum u8 {
	Checker, // the checker's door: a template made, a body checked, source the compiler writes (`Lab_Door.Checker`)
	Borrows, // what a function lends, worked out when lowering first asks (`Lab_Door.Borrows`)
	Taint,   // something numbered in order that reaches its code (`Lab_Taint`)
	Stale,   // a name it took was taken by another published before it (`Lab_Fn_Log.stale`)
	Forced,  // SLOPPY_LAB_REDO=sample, to try the way back
}

// SLOPPY_LAB_REDO: `all` lowers every function ahead first, as a worker would, and lowers again in order each that has to be; `sample:PCT`
// or `sample:PCT:SEED` also stops about PCT% of them at a body chosen by their name, whether they have to be or not. With one thread, the
// output is the same either way, as a function stopped has written nothing the next one reads but what's worked out once and kept.
Lab_Redo_Mode :: struct {
	ahead:   bool,
	percent: u64,
	seed:    u64,
}

lab_redo_mode :: proc() -> (mode: Lab_Redo_Mode) {
	asked := os.get_env("SLOPPY_LAB_REDO", context.temp_allocator)
	if asked == "" do return
	when !LAB_AHEAD_JUMPS do return
	mode.ahead = true
	if strings.has_prefix(asked, "sample:") {
		parts := strings.split(asked[len("sample:"):], ":", context.temp_allocator)
		n, _ := strconv.parse_u64(parts[0])
		mode.percent = min(n, 100)
		if len(parts) > 1 do mode.seed, _ = strconv.parse_u64(parts[1])
	}
	return
}

// How many bodies into its lowering a function chosen by `mode` is stopped (1 is the first lowered), or 0 if it isn't.
lab_redo_forced :: proc(mode: Lab_Redo_Mode, name: string) -> int {
	if mode.percent == 0 do return 0
	h := hash.fnv64a(transmute([]u8)name) ~ (mode.seed * 0x9E3779B97F4A7C15)
	h ~= h >> 29
	h *= 0xBF58476D1CE4E5B9
	h ~= h >> 32
	if h % 100 >= mode.percent do return 0
	return 1 + int((h >> 8) % 3)
}

// Stopping, where a function lowered ahead can't go on: back to `lab_lower_ahead`, which says so. Not where there's no `setjmp` (WASI).
LAB_AHEAD_JUMPS :: ODIN_OS == .Linux || ODIN_OS == .Darwin || ODIN_OS == .FreeBSD

// The C library's, bound here as `core:c/libc` doesn't build for WASI. Larger than any of their `jmp_buf`s.
Lab_Jump :: struct #align (16) {
	words: [64]u64,
}

when LAB_AHEAD_JUMPS {
	foreign import lab_jumps "system:c"
	@(default_calling_convention = "c")
	foreign lab_jumps {
		@(link_name = "_setjmp")
		lab_setjmp :: proc(env: ^Lab_Jump) -> i32 ---
		@(link_name = "longjmp")
		lab_longjmp :: proc(env: ^Lab_Jump, val: i32) -> ! ---
	}
}

lab_abandon :: proc(why: Lab_Redo) -> ! {
	if gf.check != nil do gf.check.redos[why] += 1
	when LAB_AHEAD_JUMPS {
		lab_longjmp((^Lab_Jump)(gf.abandon), 1)
	} else {
		panic("lowering ahead stopped with no way back")
	}
}

// Lowers `inst` ahead: false if it was stopped (`lab_abandon`), its log then holding what it made before that, to be thrown away. Nothing
// after `setjmp` here is kept in a register, as `longjmp` comes back to it.
@(optimization_mode = "none")
lab_lower_ahead :: proc(g: ^Gen, inst: ^Instance, gap: ^Lab_Gap, lowered: ^bool) -> bool {
	when LAB_AHEAD_JUMPS {
		jump: Lab_Jump
		gf.abandon = &jump
		if lab_setjmp(&jump) != 0 {
			gf.abandon = nil
			return false
		}
		_, lowered^ = lab_lower(g, inst, "", gap = gap)
		gf.abandon = nil
		return true
	} else {
		_, lowered^ = lab_lower(g, inst, "", gap = gap)
		return true
	}
}

// A body lowered ahead, of a function stopped on the way (`lab_ir_lowered`).
lab_redo_body_done :: #force_inline proc() {
	if !gf.ahead || gf.forced == 0 do return
	gf.forced -= 1
	if gf.forced == 0 do lab_abandon(.Forced)
}

Lab_Undo :: struct {
	take_back: proc(a, b: rawptr),
	a, b:      rawptr,
}

// `take_back(a, b)` undoes something added to a table before it's finished, if the function being lowered ahead is stopped.
lab_log_undo :: proc(take_back: proc(a, b: rawptr), a, b: rawptr) {
	if gf == nil || !gf.ahead || !gf.lowering do return
	append(&gf.log.undo, Lab_Undo{take_back, a, b})
}

// Throws away what a function stopped on the way logged, but for the instances it made, which are published: what's worked out once and
// kept can name them (an order's comparison, a table's entries), and lowering it again comes to the same ones first, in the same order.
lab_log_discard :: proc(log: ^Lab_Fn_Log) {
	#reverse for x in log.undo do x.take_back(x.a, x.b)
	clear(&log.undo)
	clear(&log.needs)
	{
		was, publishing := gf.lowering, gf.publishing
		gf.lowering, gf.publishing = false, true
		defer gf.lowering, gf.publishing = was, publishing
		lab_log_publish_instances(log)
	}
	clear(&log.said)
	if len(log.lambdas) > 0 do clear(&log.lambdas)
	if len(log.lambdas_in) > 0 do clear(&log.lambdas_in)
	for x in log.published {
		if x.body == nil do continue
		x.body.logged = false
		lab_lowering_done(x.body)
	}
	clear(&log.published)
	lab_log_reset(log)
}

// What `find_instance` would have found in its tables had the instances in the log been added to them.
lab_log_find_instance :: proc(log: ^Lab_Fn_Log, f: ^Fn_Info, plain := false, quick := Instance_Key{}, key := "") -> ^Instance {
	for &x in log.instances {
		if x.inst.f != f do continue
		switch {
		case plain: if x.plain && x.inst.f == f do return x.inst
		case key != "": if !x.fill && x.key == key do return x.inst
		case: if x.remembered && !x.plain && x.quick == quick do return x.inst
		}
	}
	return nil
}

// Whether a new instance in the log took this name, and the other half of its hash.
lab_log_instance_id :: proc(log: ^Lab_Fn_Log, name: u64) -> (u64, bool) {
	for &x in log.instances do if !x.fill && x.id[0] == name do return x.id[1], true
	return 0, false
}
