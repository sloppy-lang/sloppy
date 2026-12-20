package sloppy

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:hash/xxhash"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:thread"
import "core:time"

/*
Generates C, one function per set of concrete type arguments, from what the checker recorded.

Ownership: a parameter is owned by the callee, unless the function only reads it, and every expression produces an owned value. Reading a local
retains a copy, unless this is its last use: then it moves and the variable is zeroed. That lets `list.add(x)` find a list nothing else holds and
update it in place. Releasing zero is harmless, so scopes release all their variables at the end, moved or not.

Parameters that are only read are lent: see `Borrowing` below.
*/

C_Type :: struct {
	key:     string,
	name:    string, // the C type
	type:    ^Type,
	rc:      bool, // holds a reference, so it needs retains and releases
	heap:    bool, // a pointer to an object with a header
	zero:    string,
	id:      int,
	lab_id:  string, // T<id> when the lab needs the numeric layout key
	eq, hash, show, cmp: bool, // which generated helpers exist
	khash:   bool, // its `khash_` helper exists: a map's once its runs grow long
	clone:   bool,
	drop:    string, // for a closure on the stack, which isn't freed: what releases what it captured
	drop_fn: string, // for an object: the function in its header, which is what the runtime knows its kind by. See `define_drop`
	root:    bool, // a mutable object that could be on a cycle, so it's registered while alive: see "Cycles"
	visits:  bool, // its `trv_` helper exists
	shares:  bool, // its `shv_` helper exists
	held:    string, // for a value that isn't an object: the box it goes in as a value of an interface's type, once made: see `held_box`
	held_drop: string, // and that box's drop, if what it holds is counted
}

// What's needed to mark something as shared with another thread: see `share_text`.
Share_Field :: struct {
	ct:    ^C_Type,
	value: string, // C, in terms of `x`
	when_: string, // C that says whether it's there, or nothing
}

Share_Def :: struct {
	drop, struct_name: string,
	fields: []Share_Field,
	each:   bool, // once for each of its `f_length`, with `i`
	ring:   bool, // once for each thing in a `Channel`'s buffer, with `i`
	forget: bool, // it's on this thread's list of cycle-collector roots, and is about to stop being this thread's alone
	refuse: string, // diagnostic name, before C quoting, for a thread-local type
	table:  bool, // a map or set: up to its `used`, stepping over holes
	names:  []string, // as in `Drop_Def`
	layout: string,
	plain_header: int, // bytes before a flat sequence of fields, or zero for other layouts
	shape:  Lab_Mem_Shape,
}

Local :: struct {
	name: string,
	ct:   ^C_Type,
}

Frame :: struct {
	locals: [dynamic]Local,
	temps:  [dynamic]Local,
	defers: [dynamic]^Expr,
	scope:   string, // the handle of a `scope` whose block this frame surrounds
	on_exit: string, // C to run first when leaving this frame
	late:     string, // for the `scope` a fixture provides from: C to run if its tasks don't end in time, after which they're cancelled
	panicked: string, // and C to run if one of them panicked, at any time
}

// How long a fixture's scope has to end in once its test is over: past the 5 s a server's requests get to drain by default, and under the 10 s the broker gives a
// host for the whole run to end, which leaves its `defer`s the rest.
FIXTURE_SCOPE_END_NS: i64 : 8_000_000_000 // an `i64`, as the compiler built for wasm has a 32-bit `int`

Fn_Ctx :: struct {
	lab_text: ^Lab_C_Text, // only the enclosing instance, not nested closure or adapter bodies
	using facts: Body_Facts, // what this body's checked walk decided, for the native lowering
	lab_discard, lab_tail: ^Expr, // direct statement; only callbacks set a terminal expression
	lab_child: ^Expr, // current invocation-only literal, independent of caller lowering
	lab_releases, lab_end_check: bool, // publish helpers only if this instance stays in C
	b:       strings.Builder,
	from:    []^Type,
	to:      []^Type,
	ret:     ^Type,
	in_test: bool,
	in_fixture: bool,
	run_host: bool,
	frames:  [dynamic]Frame,
	loop_frame: int, // the frame of the loop `break` and `continue` leave
	names:   map[^Binding]string,
	parent:  ^Fn_Ctx,
	name:    string, // the C function's, which what's only its own is named after
	lab_top: string, // in a strict build's lambda, the name of the instance it's in, which names it: see `lab_ir_lambda`
	next_local: int, // its own numbering, so its C doesn't depend on what came before it
	wheres:  map[string]string, // where it can panic, by the text, in a debug build: see `where_text`
	debug:   bool, // written by someone, in a build for a debugger, so its C says which line each statement came from: see `mark_line`
	line:    int, // the line the C being written is said to be from, and in which file
	line_file: string,
	named:   [dynamic]Named_Local, // its locals that have names in the source, for `name_locals`
	parts:   ^[dynamic]Assert_Part, // while an assert's condition is written, what it's made of, to show if it fails: see `note_part`
	parts_depth: int, // the frame the assert's checks are in, since a deeper frame is gone before they run
	moved:   [dynamic]string, // the locals an assert's condition has moved out of, which are empty from then on
	written: map[^Expr]bool, // the assert condition's parts as written in it, not a default or a constant from elsewhere
	written_from, written_to: int, // and where it is in this file
	loops:   [dynamic]Test_Loop, // in a test's own body, the `for`s around what's being written, outermost first: see `emit_assert`
	failed:  string, // in a test with an assert in a `for`, the local that says one failed, so the test can go on to the next item
	in_range: [dynamic]In_Range, // positions the `for`s around what's being written go through, which `xs[i]` needs no check for: see `loop_in_range`
	read_once: [dynamic]Read_Once, // lists whose length and items a `for` around what's being written read before it: see `read_lists_once`
	callers_place: bool, // a function whose panics name the line that called it, which it keeps in `sl_at`: see `keeps_callers_place`
	returning: string, // C: while a `return`'s `defer`s run, what releases the value it's returning, should one of them unwind instead: see `emit_return`
	shown:   string, // in a build for `--since`, what its report calls this function, as `fn Order.cancel`, if someone wrote it: see test_since.odin
	since_part: bool, // and whether it's made for a function someone wrote, as a query's is, so it's part of what that function is
	fn_info: ^Fn_Info, // the function this is, for `callerName`; a closure has its `parent`'s
	test_name: string, // or the test this is, as it's written, which is what `callerName` is in it
	// In a function made without parameters its calls leave out (`without_params`), each of those, as the type it would have had. It's
	// `None`, written where it's read (`local_place`), and a `let ... else` or `if let` on it is only what it is then.
	dropped: map[^Binding]^Type,
	cut:     bool, // a `let ... else` on one of `dropped` was only its `else`, so nothing after it in its block runs
}

// A loop's counter that only goes through positions of a list, or of guarded immutable bytes.
In_Range :: struct {
	list, index: ^Binding,
}

// A list a loop indexes, with the C locals that hold its length and where its items are.
Read_Once :: struct {
	list:          ^Binding,
	length, items: string,
}

// A `for` in a test's own body, and the frame its `continue` leaves.
Test_Loop :: struct {
	s:     ^Stmt,
	frame: int,
	lab:   rawptr, // the strict lowering it's in: see lab_test_loop_push
}

// A piece of an assert's condition, and where its value is until the end of the statement.
Assert_Part :: struct {
	e:     ^Expr,
	value: string,
	type:  ^Type,
	place: bool, // read where it is, rather than a temporary of its own
}

Instance :: struct {
	f:       ^Fn_Info,
	from:    []^Type,
	to:      []^Type,
	name:    string, // takes everything owned, for what calls through a pointer
	lent_name: string, // the function itself, if any parameter is only read
	lab_simple: [2]bool, // `lab_simple_instance` said yes: for a call, and for lowering the body
	prototype: [2]int, // owned signature in g.protos, immediately followed by the lent one if any
	lab_entry: ^Lab_Entry,
	lab_signature: u64, // what `lab_kept_calls` made of it, once it's been asked
	params:  []^Type, // including self
	ret:     ^Type,
	// What first asked for it, so a template's error reached through generic functions is reported at the program's own call.
	asked_in:  ^Source_File,
	asked_at:  Pos,
	asked_end: int,
	asked_by:  ^Instance, // the instance whose body asked, if it was one
	// Which of its parameters something may give a value: every one, unless all that asks for it is calls that leave one out, or that pass on a
	// parameter of their own that's a constant (`passed`). `folds` is those whose default is a constant, or that every call passes on so, which
	// the function's first lines set to that constant (`is`) when `given` says nothing gave it anything else: see `emit_unasked`.
	given:     u64,
	folds:     u64,
	sets:      u64, // those of `folds` its first lines set
	says:      u64, // those of `folds` whose `NAME_givenN` the C reads, which is all that's declared
	is:        [dynamic]Unasked,
	passed:    [dynamic]Passed_On,
	let_of:    ^Binding, // a top-level `let` whose value this is, worked out at start
}

// What a parameter `emit_unasked` folds is when nothing gives it anything else: a C constant, as `false`, `((sl_T5){.tag = 1})` for `None`,
// or the address of a `static const` immortal object for text or an empty `List`, whose fields the C compiler reads through. A call that
// leaves out a `List`'s `[]` made a list of its own, which `fresh` says the function releases if it owns it.
Unasked :: struct {
	index: int,
	kind:  Unasked_Kind,
	text:  string, // `None`'s C
	ct:    ^C_Type,
}

Unasked_Kind :: enum u8 {
	None,
	Text, // `""`
	Empty, // `[]`
}

// A call that gives parameter `index` the parameter `from_index` of the function it's in, which that folds, as it is: given only if that is.
Passed_On :: struct {
	index:      int,
	from:       ^Instance,
	from_index: int,
	value:      Unasked,
}

// What generating one function reads and writes of its own, as against the program's tables in `Gen`. It's reached through `gf`. A strict pass
// lowers each function with a fresh one (see `lab_ir_pass`), so nothing one function leaves here reaches the next. The C path and the work
// between functions use the one in `g.fn_state`, which lasts the pass.
Gen_Fn :: struct {
	fc:       ^Fn_Ctx,
	emitting: ^Instance, // what's being generated, if it's a function: it asks for the instances it calls
	file:     ^Source_File, // the file it's in, which a strict pass starts each function from before it knows it
	at:       ^Expr, // what's being generated, for saying where something went wrong
	node:     string, // what's being generated, by its C name
	written_at: ^Pos, // what's being generated was made from this, as it has no file of its own
	in_decoder: bool, // generating a type's `$unmarshal`
	sees_cycle: bool, // `sees` met a function it's still working out, so what it found may not be all yet
	worker:   ^Lab_Worker, // the thread lowering it, with the storage a lowering takes and gives back empty, for the next to reuse
	log:      ^Lab_Fn_Log, // what its lowering adds to what every function shares, until it's published: see `Lab_Fn_Log`
	// The function's body is being lowered, which only reads the checker's tree: see `lab_tree_write`. `check` is the strict state check's,
	// with SLOPPY_LAB_STATE_CHECK=1.
	lowering: bool,
	publishing: bool, // publishing a log: in order, on the pass's thread, where what lowering may not write can be (`lab_log_publish`)
	// Lowered ahead: what only the pass's thread can do in order stops it (`lab_abandon`), back to `abandon`, a `jmp_buf`. `forced` is
	// how many more bodies before it's stopped anyway, with SLOPPY_LAB_REDO=sample.
	ahead:    bool,
	abandon:  rawptr,
	forced:   int,
	check:    ^Lab_State_Check,
	doors:    int, // how many `lab_door`s are open
	// What `analyze_fn` keeps while it walks a body: how deep in lambdas it is, what's still needed after a `break` and at the top of the
	// next iteration after a `continue`, and whether it's reading a `defer`, whose locals are still needed when the scope ends.
	current_depth: int,
	current_loop:  struct {
		after, head: Live,
	},
	reading_defer: bool,
	// While a test's body is read: its loops outside closures, innermost last. A failed assert directly inside such a `for` shows what
	// each `for` is on, so those are still needed then. `asserted` says the test has one.
	test_loops:    struct {
		analyzing, asserted: bool,
		around: [dynamic]^Stmt,
	},
}

Gen :: struct {
	fn_state: Gen_Fn, // what `gf` points at outside a strict pass's functions
	ir_only: ^Lab_IR_Program,
	lab: [dynamic]Lab_Function,
	worker: Lab_Worker, // the main thread, as it lowers and generates: see `Lab_Worker`
	lab_data: [dynamic]Lab_Data,
	lab_ids: map[string]int,
	lab_shapes: map[string]Lab_Shape,
	lab_dispatches: map[string]Lab_Dispatch,
	lab_externs: map[string]Lab_Extern,
	lab_handle_owners: map[^Type]bool,
	lab_globals: map[string]string,
	lab_iface_globals: map[string]string,
	lab_same_panics: map[string]string,
	lab_formats: map[string]string,
	lab_option_abis: map[string]^Instance,
	lab_forwards: Lab_Forwards,
	lab_lists: map[string]Lab_List,
	lab_list_layouts: map[string]Lab_List_Layout,
	lab_renamed: map[string]string, // what bodies call by another name than its IR has
	lab_table_rooms: map[string]bool, // whether each has a place on the collector's list
	lab_builtins: [dynamic]Lab_Builtin,
	lab_helpers: [dynamic]Lab_Pending_Helper,
	lab_lifetimes: [dynamic]Lab_Lifetime,
	lab_drops: [dynamic]Lab_Pending_Drop,
	lab_mem_unions: map[^C_Type]Lab_Mem_Union,
	lab_mem_layouts: map[^C_Type]Lab_Mem_Layout,
	lab_mem_traces, lab_mem_drops: [dynamic]Lab_Mem_Pending,
	lab_con_later: [dynamic]Lab_Con_Again,
	lab_mem_shapes: map[string]Lab_Mem_Shape, // by the struct's name
	lab_mem_helpers: [dynamic][2]int, // the `trv_` functions in g.traces, for traces still in C
	lab_memory: [dynamic]Lab_Function,
	lab_constants: [dynamic]Lab_Const_Def,
	lab_table_parts: [dynamic]Lab_Table_Part,
	lab_table_uses: map[int]bit_set[Lab_Table_Op],
	lab_indices: [dynamic]string,
	lab_ref_lists: bool,
	lab_ref_envs: bool,
	lab_ref_releases: bool,
	lab_ref_unwind: bool,
	lab_math: map[string]string,
	lab_sums: map[string]Lab_Sum,
	lab_shown: map[string]^Type, // of lab_formats
	lab_fixtures: [dynamic]^Instance, // a strict test program's fixtures for a test, whose bodies are lowered as `lab_NAME_setup`
	lab_hosts: [dynamic]^Instance, // and the functions that host one for the whole run, with `--fixture KEY`
	lab_written: map[string]^Instance, // those that have C, by its name
	lab_float_ops: map[string]string,
	lab_unions: map[string]Lab_Union,
	lab_closures: map[string]Lab_Closure,
	lab_makers: [dynamic]Lab_Maker,
	lab_updates: [dynamic]Lab_Update,
	lab_tags: [dynamic]Lab_Tag_Load,
	lab_floats: [dynamic]Lab_Float_Const,
	lab_stores: [dynamic]Lab_Store_Entry,
	lab_blocking: map[^Fn_Info]string, // what calls one on the pool, where that's IR
	lab_main: struct {inst: ^Instance, reached: [2]int}, // the program's `main`, and what C's reached
	lab_indirects: [dynamic]string,
	lab_callbacks: [dynamic]Lab_Callback_Entry,
	lab_pending_callbacks: [dynamic]Lab_Pending_Callback,
	lab_propagations: [dynamic]Lab_Callback_Entry,
	lab_ref_runtime: enum {Undecided, Inline, Shared},
	lab_boxes: map[string]Lab_Box,
	lab_slots: map[[2]string]Lab_Field_Slot,
	lab_word_unions: map[^C_Type]bool,
	lab_inline_sizes: map[^C_Type]int, // aligned, one-word payload sets and held unions
	lab_pointer_sets: map[^C_Type]bool, // every member retains a direct object pointer
	lab_set_injections: map[string]int, // exact converter to member, no inner conversion
	lab_share_tags: map[^C_Type]int, // bit i: variant i shares its one object pointer
	lab_share_arms: map[^C_Type][2]int, // two-level held values, by active arm
	lab_walks: [dynamic]Lab_Walk,
	lab_loads: [dynamic]Lab_Field_Load,
	lab_variant_slots: map[^C_Type][][]Slot,
	lab_variant_refs: [dynamic]Lab_Variant_Ref,
	lab_units: [dynamic]Lab_Unit,
	lab_unit_ids: map[string]int,
	lab_results: map[string]Lab_Result,
	lab_proofs: [dynamic][2]string, // checks of a layout native code relies on, each a unit with a name
	lab_fallbacks: [dynamic]Lab_Fallback,
	lab_plan: Lab_Plan,
	lab_total, lab_skipped, lab_cleanups, lab_startups: int,
	lab_lambda_total, lab_lambda_bodies, lab_lambda_direct: int,
	lab_bytes, lab_replaced, lab_wrappers: int,
	lab_split_size, lab_deferred: int,
	lab_in_bridges: bool,
	lab_keeping: ^Lab_Keeping,
	lab_saving:  ^Lab_Saving,
	shifted_ids: u64, // which numbers had to go to the next free one, added up: see `lab_saving_stands`
	grew_said: bool, // a function asked for at a type too deep to make has been reported, once
	types:     strings.Builder,
	protos:    strings.Builder,
	funcs:     strings.Builder,
	ctypes:    map[string]^C_Type,
	instances: map[string]^Instance,
	interned:  [dynamic]^Type, // the one copy of each concrete type, by `canon_id`: see `intern`
	intern_slots: map[u64]u32, // which of those has a shape with this hash, or the next hash along on a collision
	temp_names: [256]string, // the same short sequence of sl_t names starts again in each function
	local_names: [128]string, // and sl_v for its bindings, including during discovery
	interned_keys: [dynamic]string, // by `canon_id`: its `type_key`, once it's been asked for
	ctype_of:  [dynamic]^C_Type, // by `canon_id`: what `ctype` found for it
	lab_ir_ids: [dynamic]Lab_IR_Id, // by `canon_id`: what `lab_ir_type_id` and `lab_ir_layout` found for it, in a strict pass
	plain_instances: map[^Fn_Info]^Instance, // no type arguments: the declaration alone identifies it
	instance_of: map[Instance_Key]^Instance, // what `instance` found, by the numbers of its concrete types
	made_of:   map[Instance_Key]^Specialization, // what `specialize` found, the same way: see `specialized_for`
	work:      [dynamic]^Instance,
	literals:  map[string]string,
	changes_nothing_of: map[^Fn_Info]bool, // what `changes_nothing` found
	sees_of:   map[^Fn_Info]Seen_Of, // what `sees` found
	shows_apart: map[string]string, // the functions that show a type holding a variant its methods are made for, by its key: see `need_show`
	cut_shows: map[string]string, // the functions `debug` with limits shows each type with, by its key: see `need_cut`
	as_it_was: map[^Fn_Info]^Fn_Info, // `debug` without its limits and `spawn` without `on:`: see `as_it_was`
	droppable_of: map[^Fn_Info]u64, // what `droppable_params` found
	drop_facts: map[^Fn_Info]Drop_Facts, // and what it found it from
	called_ways: map[string]Called_Ways, // which parameters each function's calls leave out, by `ways_key`: see `Called_Ways`
	without:   map[Without_Key]^Fn_Info, // each function made without some parameters, by what it was made from: see `without_params`
	made_without: map[^Fn_Info]Without_Key, // and what each was made from
	cut_used:  bool, // `debug` was given a limit, so the program has runtime/cut.c
	embeds:    map[string]string, // what `$embed`s reached define, by their C names, from the paths of their files: see embedded.odin
	convs:     map[string]string,
	marks:     map[string]bool, // each `$mark<Tag, T>()` this pass reached, by its types: see `marks_known`
	vtables:   map[string]string,
	tables_of: map[string][dynamic]Table_Made, // each table made, by its interface's `type_key`, in the order made: see `dispatch`
	dispatches: [dynamic]^Dispatch, // each in the order first called
	dispatch_of: map[string]^Dispatch, // by interface, method and types
	both_said:  map[[2]^Named_Info]bool, // whether any type says both interfaces: see `could_be_both`
	thunks:    map[string]string,
	boxes:     map[string]string,
	box_roots: map[string]bool, // by box: whether it's registered, as in `Cycles`
	box_drops: map[string]string, // by box: its drop
	drops_made: map[string]bool, // each drop, `trace_` and `share_` written, by name, so one that kinds share is written once: see "Drops"
	traces_made: map[string]bool,
	closures_made: map[string]bool, // each closure's struct written, and its function when they're merged, by name: see "Closures"
	lab_env_ids: map[int]Taken_Id, // sharing C layouts must not claim numbers used by the lab module
	units:     map[string]string,
	unasked_objects: map[string]string, // the `static const` objects `emit_unasked` sets a parameter to, by what they hold
	asked_of:  map[^Fn_Info]u64, // what `asked_params` found
	next_id:   int,
	lambda_scratch: ^Fn_Ctx, // one idle context per nesting level, linked through parent
	free_locals: [dynamic][dynamic]Local, // storage from fully exited frames only
	errors:    [dynamic]Gen_Error,
	cmps:     map[string]string, // comparison functions that aren't just a type's own `cmp_`
	constants: map[^Binding]string, // literal data, laid out once
	// Top-level `let`s worked out at start: see `start_lets`.
	lets:      map[^Binding]string, // each that's reached, and its static
	let_of:    map[string]^Binding, // the other way around
	let_work:  [dynamic]^Binding, // what's still to be given the function that fills it
	lets_reached: [dynamic]^Binding, // in the order first reached, so the output doesn't depend on a map's order
	entry:     string, // the program's own main, for placing its debug C
	needs:     map[string][dynamic]string, // what each of those calls, uses and reads
	node_names: map[string]string, // the program's own functions, by their C names, for saying what a circle goes through
	reuse_field: string, // where the next call's receiver came from, when it's about to be assigned back there
	reuse_when: string, // C: and that it's only to be taken if this is true
	with_into: string, // where the next `with` is about to be assigned, when that's what it starts from
	reuse_text: bool, // the next string being built starts with a variable that's about to be replaced with it
	tasks:     bool, // generating for the scheduler: panics unwind, so whatever can fail is followed by a check
	testing:   bool, // generating a test program, which always has tasks
	needs_tasks: bool, // something reached needs the scheduler
	stopped_for_tasks: bool, // and this pass, without them, stopped there
	retry_known: bool, // a new mark or a mixed argument already requires another pass
	test_skips:   bool, // a test says `skip`
	fixture_runtime: bool, // FIXTURE_RUNTIME is written
	cover_taken: map[int]string, // in a build for `--since`, which function has each coverage byte, so no two share one: see `write_function`
	lab_cover: map[string]Lab_Cover_Fn, // in a strict build that records what tests enter, each function that has a byte, by its instance: see backend_lab_cover.odin
	lab_cover_keys: map[string]string, // and which instance has each name, so two with the same are told apart
	lab_cover_lambdas: map[string]int, // how many lambdas each of those has had lowered
	test_includes: bool, // a test has a timeout or a fixture for the whole run, which need these
	in_snapshot: bool, // the call to `snapshot` being written is the one its check is around
	any_used:  bool, // something reached calls `any`, so the test program has runtime/any.c, and its `sim test`s shrink what fails
	let_named: struct {value: ^Expr, name: string}, // the `let` whose value is being written, which names what `any` makes
	benched:   bool, // the test being written calls `bench`, which `sloppy test --bench` runs it for
	no_text:  bool, // `check`, or the rest of a pass that's being retried: visit the same instances, types, conversions and defers without keeping C
	asked_in_a_build: bool, // this is the program a build asks rules of, which `$askedInABuild` says
	libraries_reached: map[string]bool, // the libraries whose C something reached calls, by name: see `program_reaches_library`
	checks_reached: [dynamic]^Fn_Info, // each `checked` declaration of the compiler's own that something reached calls: see `extern_checks`
	checks_noted: map[^Fn_Decl]bool,
	needs_tls:   bool, // something reached needs OpenSSL
	needs_fetch_tls: bool, // something reached needs OpenSSL, for `import std/fetch`
	needs_net_tls: bool, // and for `import std/net`
	needs_http_h2: bool, // something reached serves HTTP/2
	needs_fetch_h2: bool, // something reached speaks HTTP/2 without TLS, for `import std/fetch`
	needs_openssl_crypto: bool, // something reached is in `import std/crypto`'s part that needs OpenSSL
	needs_argon2: bool, // something reached is `crypto`'s Argon2id, which needs OpenSSL 3.2
	needs_atomic_or_temp: bool, // `fs.writeText` or a temporary file was reached, whose C a release build otherwise leaves out of the runtime
	needs_unicode: bool, // Unicode's case, `trim`, normalization, graphemes or `Char` questions were reached, which are in sl_unicode.c
	needs_zstd_encoder: bool, // something reached compresses zstd
	// The levels zstd is asked for, which decide how much of its encoder is built: see `note_zstd_level`.
	zstd_all_levels: bool,
	zstd_level_takers: [dynamic]^Fn_Info,
	zstd_levels_passed_on: [dynamic]^Binding,
	uses_decimal: bool, // a `Decimal` was reached, so `sl_decimal.h` is included
	// `Age(n).expect("why")`, made with its rule asked in place, and the words its panic starts with. See `gen_expected`.
	expected:     ^Expr,
	expected_why: string,
	locals_declared: bool, // what a `TaskLocal` uses when there are no tasks
	shown_declared:  bool, // what `$shownDepth` uses when there are no tasks
	absent_declared: bool, // the tree's `Null` that stands for a field that wasn't there
	folded:    [dynamic]^Instance, // those with `folds`, in the order they were made
	on_cycle:  map[string]bool, // see "Cycles"
	reachable: map[string]map[string]^Type,
	traces:    strings.Builder, // what the cycle collector needs, written out only if something could close a cycle
	trace_protos: strings.Builder,
	cycle_types: strings.Builder,
	has_roots: bool,
	shares:    [dynamic]Share_Def, // only written out if something reached goes to another core
	needs_shares: bool,
	cuts:      [dynamic]Cut, // where each definition in `funcs` ends, so the C can be cut into files there: see split_c
	reached:   [dynamic]u32, // the `canon_id` of each expression's type, in the order they were generated: see `needs_of`
	reached_from: int, // where the work item being generated started in it
	ids_taken: map[int]Taken_Id, // by `stable_id`, what each number was given to
	contents:  map[u64]bool, // by `content_id`, hashes of what's been named
	instance_ids: map[u64]u64, // by `instance_id`, the hashes that name instances, each with the other half of its instance's hash
	laid_out:  map[^Fn_Info]string, // what a function returns as constant data, as `returned_data` lays it out once
	constants_laid_out: map[string]string, // each literal the checker made as a constant, as an `@` path, laid out once, by its type and contents: see `gen_record`
	sharing_data: bool, // laying one out, whose objects are shared with any the same: see `constant_data`
	data_shared: map[string]string, // those objects, by their C
	refusals:  map[^Named_Info]string, // the `Refusal` each ruled type's make fails with, laid out once: see `rule_refusal`
	interfaces_laid_out: map[string]string, // `interfacesOf`'s lists, by the names in them
	// For a debugger, in a build that's for one: what each C type and function is in the source, as entries of the Python dicts `sloppy_load` takes,
	// and the typedefs that give a type of one value a name of its own in C, by the type's key. See `write_debug_script`.
	debug_types: strings.Builder,
	debug_functions: strings.Builder,
	debug_typedefs: strings.Builder,
	debug_distinct: map[string]string,
	specializations_said: map[^Specialization]bool, // what checking each template's instance said, reported once per pass: see `specialized`
}

// Where in the C a work item's definitions end, and their names, which decide which file they go in.
Cut :: struct {
	end:  int,
	name: string,
	// Only this function, which split_c leaves out if nothing names it: an owned entry or a C entry to a lab function. In one file clang would drop it
	// as `static` and unused, and functions in separate files aren't `static`.
	only_function: string,
	lab_entry: ^Lab_Entry,
	memory: ^Lab_Function, // the same as IR: if the C is split, it's written instead
	kept: bool, // `only_function` is called from IR, where nothing is looked up
	// Where in `g.reached` the types of what was worked out for it are, and then their C names: see `needs_of`.
	reached: [2]int,
	needs: []string,
}

// Whether positions go in strings of their own, so a line added above a function leaves its C unchanged. That's for a debug build, whose
// files are recompiled only when they change. A release build keeps them inline: it's one file, and its bytes are what ship.
positions_apart: bool

// What the last program generated has to be linked with for its `$embed`s: see embedded.odin.
program_embeds: map[string]string

// Whether the C says which line of which `.slop` file each statement came from, as `#line`, for a debugger: `-g`. Without it, a line added
// above a function leaves its C unchanged, which keeps a debug build's objects, so it's only on when a build asks.
debug_lines: bool

// Whether closures whose C is the same are one function: in a build that keeps no names, where nothing could tell which one ran. See "Closures".
merge_closures: bool

@(private = "file")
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

// What a thread that lowers functions works with, set up once on it by `lab_worker_start`: the state `gf` points at when it's between
// functions (`state`), the storage its lowerings take and give back empty, for the next to reuse (`scratch`), and, on a thread of its own,
// the arena it allocates from (`arena`). A strict pass's main thread is `g.worker`, and each function's `Gen_Fn` points at the worker
// lowering it. Resolve's helper threads are workers too (`Lab_IR_Worker`), for their arenas: they lower no function, and keep the `gf`
// they're started with.
Lab_Worker :: struct {
	state:   ^Gen_Fn,
	scratch: Lab_Scratch,
	arena:   Bump,
	log:     Lab_Fn_Log, // the log of the function it's lowering, emptied as it's published
	lowerings: [dynamic]^Lab_Lowering, // bodies' lowerings given back, for the next to use: see `lab_lowering_take`
	types:   Type_Caches, // what it found interned lately, for finding it again without a lookup in the shared table
}

// The interned copies of types `canon_in` and `intern` found last, by a hash of their shape: each a guess, checked before it's used, so
// one thread's are its own and any thread's would do. They're a pass's, like the types (`g.interned`), and start empty with it.
Type_Caches :: struct {
	prim_types: [Prim]^Type,
	named_leaves: [256]^Type,
	named_single: [256]^Type, // as above, with one interned type argument
	recent_shapes: [512]^Type, // other concrete shapes, checked in full before reuse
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

// The generator's state, kept and put back by what uses it on the way to something else: `walk_concrete`, for the types it interns and the
// substitution `mono` reads while it walks an instance (see check_instances.odin), and a check that asks the rules strictly.
Kept_Gen :: struct {
	g:  ^Gen,
	fn: ^Gen_Fn,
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

lab_module :: proc() -> (Lab_Module, int, int) {
	// Generation may restart with task support. Publish only the final walk.
	for gap in g.lab_fallbacks do lab_report_gap(gap)
	// Count lambdas separately. Outlined defers belong to the enclosing body, and a top-level let has none of its own.
	return {version = 2, tasks = program_uses_tasks(), functions = g.lab[:], data = g.lab_data[:]}, len(g.lab) - g.lab_cleanups - g.lab_startups - g.lab_lambda_bodies, g.lab_total
}

lab_lambda_counts :: proc() -> (int, int, int) {
	return g.lab_lambda_bodies, g.lab_lambda_total, g.lab_lambda_direct
}

lab_body_bytes :: proc() -> (replaced, total, wrappers: int) {
	return g.lab_replaced, g.lab_bytes, g.lab_wrappers
}

lab_skipped :: proc() -> int {return g.lab_skipped}
lab_reused_bodies :: proc() -> int {return g.lab_saving == nil ? 0 : g.lab_saving.reused}
lab_makers :: proc() -> []Lab_Maker {return g.lab_makers[:]}
lab_updates :: proc() -> []Lab_Update {return g.lab_updates[:]}
lab_variant_refs :: proc() -> []Lab_Variant_Ref {return g.lab_variant_refs[:]}
lab_tags :: proc() -> []Lab_Tag_Load {return g.lab_tags[:]}
lab_floats :: proc() -> []Lab_Float_Const {return g.lab_floats[:]}
lab_stores :: proc() -> []Lab_Store_Entry {return g.lab_stores[:]}
lab_walks :: proc() -> []Lab_Walk {return g.lab_walks[:]}
lab_memory :: proc() -> []Lab_Function {return g.lab_memory[:]}
lab_layout_claims :: proc() -> string {return lab_mem_claims(&g)}
lab_indirects :: proc() -> []string {return g.lab_indirects[:]}
lab_indices :: proc() -> []string {return g.lab_indices[:]}
lab_callbacks :: proc() -> []Lab_Callback_Entry {return g.lab_callbacks[:]}

// Only a literal lent to a known, directly invoking parameter. A reference
// read by a nested lambda, passed on or used as a value disqualifies it.
// Uncounted C environments rely on this proof.
lab_call_only :: proc(f: ^Fn_Info, i: int, slot: ^Expr, t: ^Type) -> bool {
	if _, ok := slot.v.(Lambda); !ok do return false
	if f.owner != nil || f.taken != nil || f.default_of != nil || f.specialization != nil ||
	   f.decl.body == nil || f.decl.is_extern || f.decl.is_blocking || f.decl.is_fixture ||
	   f.decl.fixture_host || f.decl.fixture_run || i >= len(f.bindings) || f.has_self ||
	   t.kind != .Fn {
		return false
	}
	b := f.bindings[i]
	// A mutable fn can write through its captures. That doesn't change
	// the lifetime of the environment. The parameter itself must be fixed.
	return b != nil && b.fn_use == .Invoked && !b.is_var && !b.boxed && b.type.kind == .Fn && param_borrowed(f, i)
}
lab_propagations :: proc() -> []Lab_Callback_Entry {return g.lab_propagations[:]}
lab_renamed :: proc() -> map[string]string {return g.lab_renamed}
lab_forwards :: proc() -> []Lab_Forward {return g.lab_forwards.wrappers[:]}
lab_shared_refs :: proc() -> bool {return g.lab_ref_runtime == .Shared}
lab_strict_build :: proc() -> bool {return g.ir_only != nil} // a strict build, which has no C of its own to fall back to

// define_by_value_union writes a byte tag, then a union of structs. If
// each nonempty variant holds one word, the payload starts at 8 and the
// whole field takes 16 bytes. Only step past these, never load one.
lab_word_union :: proc(slots: [][]Slot) -> bool {
	payload := false
	for s in slots {
		if len(s) == 0 do continue
		if len(s) != 1 || !lab_slot_word(s[0].ct) do return false
		payload = true
	}
	return payload
}

// Only a real eight-byte-aligned arm puts the payload at +24. A smaller
// sibling fits in the same space but cannot establish that alignment.
@(private = "file")
lab_union_size :: proc(ct: ^C_Type, slots: [][]Slot) {
	if len(slots) != 2 do return
	width := 0
	for s in slots {
		if len(s) == 0 do continue
		if len(s) != 1 || s[0].name != "sl_p0" do return
		f := s[0].ct
		if lab_slot_word(f) {
			width = max(width, 8)
		} else if size := g.lab_inline_sizes[f]; size != 0 {
			width = max(width, size)
		} else if f.name != "bool" && f.name != "SlUnit" && f.name != "int32_t" && f.name != "uint32_t" && f.name != "float" {
			return
		}
	}
	if width != 0 do g.lab_inline_sizes[ct] = 8 + width
}

when ODIN_OS != .WASI {

// Has the bodies read and write memory themselves where there'd be a stub that
// does nothing else, and leaves those stubs out. Once everything is generated.
lab_use_direct :: proc() -> (direct: map[string]Lab_Direct) {
	direct = make(map[string]Lab_Direct, 2*(len(g.lab_loads) + len(g.lab_variant_refs)))
	for l in g.lab_loads do direct[l.symbol] = {kind = l.exchange ? .Exchange : .Read, width = l.boolean ? 1 : 8, value = i64(l.offset)}
	clear(&g.lab_loads)
	kept := 0
	for ref in g.lab_variant_refs {
		if ref.optional || ref.nullable_base {
			g.lab_variant_refs[kept] = ref
			kept += 1
		} else do direct[ref.symbol] = {kind = ref.raw ? .Read : .Read_Kept, width = 8, value = i64(ref.offset)}
	}
	resize(&g.lab_variant_refs, kept)
	for t in g.lab_tags do direct[t.symbol] = {kind = .Read, width = 4, value = i64(t.offset)} // never negative
	clear(&g.lab_tags)
	for f in g.lab_floats do direct[f.symbol] = {kind = .Const, value = transmute(i64)f.bits}
	clear(&g.lab_floats)
	for name in g.lab_indirects do direct[name] = {kind = .Indirect}
	clear(&g.lab_indirects)
	for symbol, name in g.lab_renamed do direct[symbol] = {kind = .Renamed, symbol = strings.clone_to_cstring(name)}
	for &u in g.lab_units do if u.entry != "" {
		direct[u.entry] = {kind = .Symbol, symbol = strings.clone_to_cstring(u.name)}
		u.entry = ""
	}
	return
}

} // the native plugin

lab_field_object :: proc() -> []u8 {
	when ODIN_OS == .Linux && ODIN_ARCH == .amd64 {
		if len(g.lab_loads) + len(g.lab_variant_refs) > 0 do return lab_fields_elf(g.lab_loads[:], g.lab_variant_refs[:])
	}
	return nil
}

lab_callers_name :: proc() -> string {return callers_name()}

lab_ordinary_fn :: proc(f: ^Fn_Info) -> bool {
	return f.library == "" && f.owner == nil && !f.has_self && lab_ordinary_body(f)
}

lab_ordinary_body :: proc(f: ^Fn_Info, concrete := false) -> bool {
	if f.specialization != nil {
		// One made for its `comptime` arguments' values too has them unrolled already, which a strict build lowers as written.
		if !concrete || len(f.specialization.said) != 0 || f.specialization.values != nil && !ir_only_build do return false
	} else if f.decl.reads_types do return false
	if f.taken != nil || !concrete && (f.default_of != nil || f.default_self != nil) ||
	   f.state != .Done || !concrete && f.check_moves ||
	   f.decl.body == nil || f.decl.is_generated && (!concrete || !lab_generated_body(f)) || f.decl.written_at != nil ||
	   (f.decl.is_fixture || f.decl.fixture_host) && !lab_testing || f.decl.is_extern || builtin_panics(f) && !(concrete && (keeps_callers_place(f) || lab_scope_checked(f) || lab_shared_checked(f))) {
		return false
	}
	return true
}

// Early discovery needs a monomorphic function with no parameter folding.
// Its checked signature already says exactly what finish_call will ask for.
lab_plain_fn :: proc(f: ^Fn_Info) -> bool {
	if len(f.tparams) != 0 || !lab_ordinary_fn(f) do return false
	for arg in f.decl.args do if arg.default != nil do return false
	return true
}

// Try the small IR-only path first, then plan the discovery that the
// concrete lowering normally gets from generating C.
lab_try_direct :: proc(inst: ^Instance, ret_name: string) -> (strings.Builder, bool) {
	if wrapper, ok := lab_try_leaf(inst, ret_name); ok do return wrapper, true
	f := inst.f
	// A checked specialization can have an ordinary body too. Still keep
	// move diagnostics, default methods and caller locations on the C walk.
	if g.grew_said || !lab_ordinary_body(f, concrete = true) || f.check_moves || f.default_of != nil ||
	   f.default_self != nil || f in g.made_without || keeps_callers_place(f) || builtin_panics(f) ||
	   len(inst.params) != len(f.bindings) + (f.has_self ? 1 : 0) {return {}, false}
	for arg in f.decl.args do if arg.default != nil do return {}, false
	for b in f.bindings do if b == nil || b.boxed do return {}, false
	if f.has_self && (f.self_binding == nil || f.self_binding.boxed) do return {}, false

	// Only queue unconditional requests. A rejected prefix must not change
	// the work stack, the first caller's location, or the literal order.
	clear(&g.lab_plan)
	if !lab_plan_block(&g.lab_plan, f.decl.body) do return {}, false
	edges, reached, at := len(g.needs[gf.node]), len(g.reached), gf.at
	lowered := false
	defer if !lowered {
		// The requests so far are unconditional and interned. Rebuild
		// the per-body lists once in the ordinary walk.
		gf.at = at
		resize(&g.reached, reached)
		if len(g.needs[gf.node]) > edges do resize(&g.needs[gf.node], edges)
		clear(&gf.fc.lab_calls)
		clear(&gf.fc.lab_lent)
		clear(&gf.fc.lab_moves)
	}
	for step in g.lab_plan {
		e := step.expr
		switch step.op {
		case .Read:
			gf.at = e
			reach(e)
		case .Borrow: reach(e)
		case .At: gf.at = e
		case .Place: where_text(e.pos)
		case .Literal: string_literal(e.v.(String_Lit).segments[0])
		case .Layout: _ = ctype(mono(e.type))
		case .Clone:
			t := mono(e.type)
			ct := ctype(t)
			if !ct.clone do clone_fn(ct, t)
		case .Move:
			if ctype(mono(e.res.(Res_Local).binding.type)).rc do gf.fc.lab_moves[e] = true
		case .Lend: gf.fc.lab_lent[e] = true
		case .Equal: need_eq(ctype(mono(e.type)))
		case .Unit: _ = gen_unit(e)
		case .Constant: _ = constant_value(e.res.(Res_Const).binding)
		case .Call:
			res := e.res.(Res_Call)
			gf.at = e
			target := instance_called(res.f, res.from, concrete_all(res.to))
			offset := res.f.has_self ? 1 : 0
			// Check the actual interned instance, which can share a
			// variant layout. Bail out before arguments needing adapters.
			if g.grew_said || len(target.params) != offset + len(res.slots) do return {}, false
			if offset == 1 && !types_equal(mono(res.receiver.type), target.params[0]) do return {}, false
			for slot, i in res.slots {
				want := target.params[i + offset]
				if !lab_plan_same(mono(slot.type), want) do return {}, false
				note_given(target, i, slot, want)
			}
			if lab_call_target(res.f, target) do gf.fc.lab_calls[e] = target
		}
	}
	wrapper: strings.Builder
	wrapper, lowered = lab_lower(&g, inst, ret_name)
	return wrapper, lowered
}

lab_plan_field_target :: proc(v: Assign_Stmt, field: Field_Expr) -> ^Type {
	if field_optional(field) || replaces_receiver(v) do return nil
	base := canon(mono(field.base.type))
	if base.kind != .Named || base.info.kind != .Record do return nil
	f, found := find_field(base, field.name)
	return found ? mono(f.type) : nil
}

lab_plan_ret :: proc() -> ^Type {return gf.fc.ret}
lab_plan_type :: proc(t: ^Type) -> ^Type {return mono(t)}

lab_plan_same :: proc(t, want: ^Type) -> bool {
	// A variant already has the layout of its parent union.
	return types_equal(t, want) || t.kind == .Variant && parent_of(t) == want
}

lab_plan_update :: proc(t: ^Type) -> bool {
	return lab_heap_record(t) && !t.info.is_prelude && !t.info.is_mutable && len(t.args) == 0 &&
	       c_struct_of(t) == nil && rule_of(t.info) == nil
}

lab_plan_try :: proc(t: ^Type) -> bool {
	ret := gf.fc.ret
	return t.info == result_info && ret.info == result_info && types_equal(t.args[1], ret.args[1])
}

// Restrict the plan to calls for which gen_fn_call goes straight to
// finish_call, and finish_call uses the checked function and all its slots.
lab_plan_named :: proc(res: Res_Call, caller_site := false) -> bool {
	f := res.f
	if f == nil || f.decl == nil || f.decl.is_extern || f.decl.reads_types || f.default_of != nil ||
	   f.has_self != (res.receiver != nil) || g.ir_only == nil && (f.taken != nil || res.asks != 0) || len(res.slots) != len(f.params) ||
	   f.owner != nil && f.owner.kind == .Interface || goes_to_another_core(f, res.slots) ||
	   builtin_panics(f) && !(caller_site && about_caller(f)) || zstd_level_param(f) >= 0 && g.ir_only == nil || len(res.from) != len(res.to) {
		return false
	}
	if f.library == "prelude" || f.pkg == c.prelude || f.owner != nil && f.owner.is_prelude {
		if f.owner == nil {
			// Ordinary checked prelude functions use finish_call too. Keep
			// test hooks and compiler intrinsics on their own paths.
			if f.name == "any" || f.name == "snapshot" do return false
			if f.decl.body == nil && f.name != "print" && f.name != "yield" do return false
		} else if !(g.ir_only != nil && f.library == "json" && f.owner.name == "Value") &&
		          !is_list(f.owner) && f.owner != option_info && f.owner != result_info &&
		          f.owner.kind != .Prim {return false}
	}
	if f.decl.body == nil && f.library != "prelude" do return false
	for arg, i in f.decl.args {
		if arg.default == nil do continue
		if g.ir_only == nil || i >= len(res.slots) do return false
		if res.slots[i] != nil do continue
		// lab_literal_default checks the concrete type in the caller.
		if _, unit := arg.default.res.(Res_Unit); unit do continue
		// The checker also inserts Some for an implicitly lifted literal.
		// lab_literal_default checks the payload against the concrete type.
		if variant, made := arg.default.res.(Res_Variant_Call); made {
			if variant.info != option_info do continue
			if len(variant.slots) != 1 || variant.slots[0] == nil do return false
			#partial switch payload in variant.slots[0].v {
			case Int_Lit, Bool_Lit, Char_Lit, Float_Lit: continue
			case String_Lit: if len(payload.parts) == 0 do continue
			}
			return false
		}
		if fn, ok := arg.default.res.(Res_Lambda); ok && len(fn.captures) == 0 do continue
		if _, named := arg.default.res.(Res_Fn); named do continue
		if ref, ok := arg.default.res.(Res_Const); ok && lab_result_closed(ref.binding.type) do continue
		if call, ok := arg.default.res.(Res_Call); ok &&
		   (lab_duration_location(call.f) || call.f.pkg == c.prelude && call.f.owner == nil && call.f.name == "callerName") {continue}
		if lab_default_factory(arg.default) || lab_empty_wrapper_default(arg.default) do continue
		if lab_literal_conversion(arg.default) || lab_empty_collection_default(arg.default) || lab_empty_atom_default(arg.default) do continue
		#partial switch v in arg.default.v {
		case Record_Lit:
			// lab_literal_default checks each field under the actual
			// parameter type, including any nested duration defaults.
			if v.asks || !lab_result_closed(arg.default.type) do return false
		case Binary:
			// Fixed, non-overflowing size defaults such as 1 << 30.
			if v.op != .Shl do return false
			if _, left := v.left.v.(Int_Lit); !left do return false
			if _, right := v.right.v.(Int_Lit); !right do return false
			n, ok := lab_default_int_expr(arg.default)
			base, _ := lab_default_int_expr(v.left)
			shift, _ := lab_default_int_expr(v.right)
			if !ok || n < 0 || n >> uint(shift) != base do return false
		case List_Lit: if len(v.items) != 0 && !lab_written_list_default(arg.default) do return false
		case Int_Lit, Bool_Lit, Char_Lit, Float_Lit:
		case String_Lit: if len(v.parts) != 0 && !lab_closed_text_default(arg.default) do return false
		case Unary:
			if v.op != .Neg do return false
			if _, real := v.value.v.(Float_Lit); real do continue
			if _, literal := v.value.v.(Int_Lit); !literal do return false
		case: return false
		}
	}
	return true
}

@(private = "file")
lab_try_leaf :: proc(inst: ^Instance, ret_name: string) -> (strings.Builder, bool) {
	f := inst.f
	if len(inst.from) == 0 {
		// The map-free lowering cannot account for a last read through
		// a loop, or requests such as an index's panic site and a string
		// comparison's equality helper. Only use it for closed numeric
		// computations or atomic returns.
		if !lab_plain_fn(f) do return {}, false
		if lab_scalar_type(inst.ret) && lab_scalar_block(f.decl.body) {
			for t in inst.params do if !lab_scalar_type(t) do return {}, false
			return lab_lower(&g, inst, ret_name, early = true)
		}
		if len(f.decl.body.stmts) != 1 do return {}, false
		ret, ok := f.decl.body.stmts[0].v.(Return_Stmt)
		if !ok || ret.value == nil || !lab_simple_type(inst.ret) do return {}, false
		#partial switch v in ret.value.v {
		case Int_Lit, Bool_Lit:
		case String_Lit: if len(v.parts) != 0 do return {}, false
		case Ident: if ret.value.moves do return {}, false
		case: return {}, false
		}
		return lab_lower(&g, inst, ret_name, early = true)
	}
	if len(f.params) != 0 || len(f.decl.body.stmts) != 1 || f.check_moves || f.decl.is_generated ||
	   f.default_of != nil || f.default_self != nil || f in g.made_without || keeps_callers_place(f) {
		return {}, false
	}
	ret, ok := f.decl.body.stmts[0].v.(Return_Stmt)
	if !ok || ret.value == nil do return {}, false
	e := ret.value
	if !f.has_self {
		// `match type` can have specialized to just a boolean literal.
		_, literal := e.v.(Bool_Lit)
		unit, none := e.res.(Res_Unit)
		if !(literal && types_equal(inst.ret, t_bool)) &&
		   !(none && unit.info == option_info && unit.index == 1 && f.library == "prelude" && f.name == "$none") {
			return {}, false
		}
	} else {
		// These prelude predicates only borrow self and never bind a payload.
		if f.library != "prelude" || f.owner == nil || !types_equal(inst.ret, t_bool) || !param_borrowed(f, 0) do return {}, false
		if !(is_list(f.owner) && f.name == "isEmpty") &&
		   !(f.owner == option_info && (f.name == "isSome" || f.name == "isNone")) &&
		   !(f.owner == result_info && (f.name == "isOk" || f.name == "isErr")) {
			return {}, false
		}
	}
	return lab_lower(&g, inst, ret_name, leaf = e)
}

// Commit only after the entire body fits. Keep finish_call's discovery
// order (receiver, instance, arguments), not the final IR's execution order:
// g.work is a stack, and the first request supplies the diagnostic location.
lab_discover :: proc(l: ^Lab_Lowering, leaf: ^Expr) {
	reach_type(gf.fc.ret)
	for t in gf.emitting.params do reach_type(t)
	if leaf != nil {
		gf.at = leaf // value_as leaves the return expression here
		// emit_match records a location even for an exhaustive tag test.
		if _, match := leaf.v.(Match_Expr); match do where_text(leaf.pos)
		return
	}
	for item in l.discovery {
		e := item.expr
		gf.at = e
		if lit, ok := e.v.(String_Lit); ok {
			string_literal(lit.segments[0])
			continue
		}
		res := e.res.(Res_Call)
		inst := instance_called(res.f, res.from, res.to)
		offset := res.f.has_self ? 1 : 0
		for slot, i in res.slots do note_given(inst, i, slot, inst.params[i + offset])
		if item.call < 0 do continue // prelude intrinsic
		site := &l.fn.calls[item.call]
		site.instance = inst.name
		site.symbol = inst.lent_name != "" ? inst.lent_name : inst.name
	}
}

// An enum and its individual variants share one immortal-object layout.
lab_enum :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && (t.kind == .Named || t.kind == .Variant) &&
	       (!t.info.is_prelude || t.info.name == "RoundingMode" || t.info.name == "program.StopSignal" || t.info.name == "fs.Kind" || t.info.name == "NormalForm") &&
	       (len(t.args) == 0 || t.kind == .Variant || len(t.args) == len(t.info.params) && lab_result_closed(t)) && is_enum(t.info)
}

lab_ir_type_id :: proc(t: ^Type) -> int {
	t := canon(t)
	known := lab_ir_known(&g, t)
	if known != nil && known.id != 0 do return known.id - 1
	// The second word of an interface selects a table of typed slots.
	// Maker<fn(int)> and Maker<fn(int): string> need different tables.
	id := lab_interface(t) && has_a_fn_type(t) ? lab_ir_helper_id(t) : stable_id(tprintf("type %s", type_key(t)))
	if known != nil && lab_ir_keeps() do known.id = id + 1
	return id
}

// What a strict pass found for one interned type: its number and the key
// and layout that number spells. The number of a type's identity doesn't
// change once given, so asking `stable_id` again would give the same.
Lab_IR_Id :: struct {
	id:     int, // plus one, or 0 for not yet asked
	key:    string,
	layout: ^C_Type,
}

lab_ir_gen :: #force_inline proc() -> ^Gen {return &g}

lab_ir_known :: #force_inline proc(gen: ^Gen, t: ^Type) -> ^Lab_IR_Id {
	if gen.ir_only == nil || gen.lab_saving != nil || !is_interned(t) do return nil
	return &gen.lab_ir_ids[t.canon_id - 1]
}

// `lab_layout_id(lab_ir_type_id(t))`, spelled once for each type.
lab_ir_layout_key :: proc(t: ^Type) -> string {
	t := canon(t)
	known := lab_ir_known(&g, t)
	if known != nil && known.key != "" do return known.key
	key := lab_layout_id(lab_ir_type_id(t))
	if known != nil && lab_ir_keeps() do known.key = key
	return key
}

// A borrowed method can share the same representation for a union and
// a variant. Keep the variant in sort and display decisions, not the ABI.
lab_ir_helper_id :: proc(t: ^Type, iface: ^Type = nil) -> int {
	t := canon(t)
	if t.kind == .Variant do t = parent_of(t)
	return stable_id(tprintf("type %s%s", key_apart(t, iface), held_part(t)))
}

lab_ir_alias :: proc(t: ^Type) -> bool {
	return t != nil && t.kind == .Named && t.info.kind == .Distinct &&
	       (lab_heap_wrapper(t) || lab_decimal_type(t) || lab_wrapped_option(t) != nil ||
	        lab_held_wrapper(t) && (lab_interface(lab_wrapper_leaf(t)) || lab_ref_option(lab_wrapper_leaf(t))))
}

// The memory builders share these layout descriptors with the mixed
// backend. Populate them directly, without defining a C type or a helper.
lab_ir_layout :: proc(g: ^Gen, t: ^Type) -> ^C_Type {
	t := canon(t)
	// Only this proc writes `layouts`, and never over a key it has
	// written, so a type's layout is the same each time it's asked.
	asked := g == lab_ir_gen() ? lab_ir_known(g, t) : nil
	if asked != nil && asked.layout != nil do return asked.layout
	ct := lab_ir_layout_of(g, t)
	if asked != nil && lab_ir_keeps() do asked.layout = ct
	return ct
}

@(private = "file")
lab_ir_layout_of :: proc(g: ^Gen, t: ^Type) -> ^C_Type {
	t := t
	if t.kind == .Variant do t = parent_of(t)
	if lab_ir_alias(t) {
		if base := lab_wrapper_base(t); base != nil {
			ct := lab_ir_layout(g, base)
			if lab_ir_keeps() do g.ir_only.layouts[lab_ir_layout_key(t)] = ct
			return ct
		}
	}
	id := lab_ir_type_id(t)
	key := lab_ir_layout_key(t)
	if ct, known := g.ir_only.layouts[key]; known do return ct
	ct := new(C_Type)
	ct.type, ct.id, ct.lab_id = t, id, key
	if t.kind == .Prim {
		ct.name = PRIM_NAMES[t.prim]
		ct.heap, ct.rc = t.prim == .String, t.prim == .String
	} else if t.kind == .Void || t.kind == .Never do ct.name = "SlUnit"
	else if lab_float_word(t) do ct.name = PRIM_NAMES[.Float]
	else if lab_f32_type(t) do ct.name = PRIM_NAMES[.F32]
	else if lab_nominal_int(t) {
		base := lab_nominal_int_base(t)
		if base != nil do ct.name = PRIM_NAMES[base.prim]
		else if lab_duration(t) do ct.name = "int64_t"
	} else if t.kind == .Named && (t.info == error_info || t.info == bytes_info) do ct.heap, ct.rc = true, true
	// Off the main thread a layout is never made: the helper that asks is built again in order, and this one is only its own.
	if lab_ir_may_write() do g.ir_only.layouts[key] = ct
	return ct
}

lab_record_key :: proc(t: ^Type) -> string {
	if g.ir_only != nil {
		if lab_ir_alias(t) {
			if base := lab_wrapper_base(t); base != nil do return lab_record_key(base)
		}
		return lab_ir_layout_key(t)
	}
	return lab_layout_key(t, ctype(t))
}

// Reuse the borrowed comparator discovered by cmp_fn. Its identity can
// distinguish generic arguments that have the same heap layout.
lab_order_name :: proc(t: ^Type) -> string {
	t := canon(t)
	if g.ir_only != nil do return lab_ir_order(&g, t)
	if t.kind != .Named || !lab_heap_record(t) && !lab_union(t) do return ""
	return g.cmps[tprintf("%s%s", type_key(t), held_part(t))]
}

// Small bridges for the lab lowering, which keeps its C helpers in other files.
lab_stable_id :: proc(identity: string) -> int {return stable_id(identity)}
lab_type_name :: proc(info: ^Named_Info) -> string {return unique_type_name(info)}
lab_canon :: proc(t: ^Type) -> ^Type {return canon(t)}

// What a kept body's lowering asked for, asked again: see `backend_lab_saved.odin`.
lab_asked_box :: proc(t: ^Type) -> ^C_Type {
	ct := ctype(t)
	held_box(ct)
	return ct
}
lab_asked_where :: proc(text: string) -> string {return position_string(text)}
lab_asked_conversion :: proc(from, to: ^Type) -> string {return conversion(from, to)}
lab_asked_need :: proc(name: string) {needs(name)}

// How much has been written so far, by which a body that writes something nobody accounts for is told.
lab_sizes :: proc(g: ^Gen) -> [5]int {
	return {strings.builder_len(g.types), strings.builder_len(g.protos), strings.builder_len(g.funcs), len(g.reached), len(g.ids_taken)}
}
// For `sloppy loops`, once a strict build is written: `ctype` as the C path's, which `type_layout` reads, as a strict build lays out its values
// as C does, with the text it writes as it goes, as which objects are roots for the cycle collector is only worked out then. Nothing is
// built after it.
c_layouts_after_a_strict_build :: proc() {g.ir_only, g.no_text = nil, false}

lab_box_ctype :: proc(t: ^Type) -> ^C_Type {
	if g.ir_only != nil do return lab_ir_layout(&g, t)
	return ctype(t)
}
lab_find_instance :: proc(f: ^Fn_Info, from, to: []^Type) -> ^Instance {return find_instance(f, from, to)}
lab_box_retain :: proc(ct: ^C_Type, value: string) -> string {return retain_of(ct, value)}
lab_box_release :: proc(ct: ^C_Type, value: string) -> string {return release_of(ct, value)}
lab_box_details :: proc(t: ^Type) -> (name, drop: string, root: bool, ct: ^C_Type) {
	if g.ir_only != nil do return
	ct = ctype(t)
	name = box_type(ct)
	drop = g.box_drops[name]
	root = g.box_roots[name]
	return
}

// Only reuse a conversion the ordinary walk made. As in conversion, a
// distinct type keeps its own identity and a generic table can distinguish
// variants or function signatures even when the C layouts are identical.
lab_interface_conversion :: proc(from, to: ^Type) -> string {
	from, to := canon(from), canon(to)
	if from.kind == .Variant do from = parent_of(from)
	if g.ir_only != nil do return lab_ir_conversion(&g, from, to)
	return g.convs[tprintf("%s>%s", key_apart(from, to), type_key(to))]
}

lab_defer_key :: proc() -> string {return lab_layout_id(stable_id("lab:deferred bool"))}
lab_watch_key :: proc() -> string {return lab_layout_id(stable_id("lab:pool watch"))}
lab_assert_key :: proc() -> string {return lab_layout_id(stable_id("lab:assert builder"))}

lab_assert_formatter_id :: proc(t: ^Type) -> int {
	return stable_id(tprintf("lab:assert show %s%s", key_apart(t, nil, show_method(t, true)), held_part(t)))
}

// gen_comparison_sides borrows a place, not a snapshot. A right operand
// that changes the place can affect both the comparison and its display.
lab_assert_late_read :: proc(l: ^Lab_Lowering, v: Binary) -> bool {
	if is_simple(v.right) || l.gen.ir_only != nil && lab_changes_nothing(v.right, chains = true) do return false
	e := v.left
	for {
		field, ok := e.v.(Field_Expr)
		if !ok {
			local, bound := e.res.(Res_Local)
			if !bound || !local.binding.is_var do return false
			// Strictly, a var that nothing outside this function can reach is changed in the right only where the right names it, as a
			// block inside it can, so one the right doesn't name is read the same before it as after.
			if l.gen.ir_only != nil && !local.binding.boxed do return lab_names_word(gf.file.text[v.right.pos.offset:v.right.end], local.binding.name)
			return true
		}
		if field.base.type == nil do return false
		t := prune(lab_body_type(l, field.base))
		if t != nil && (t.kind == .Named || t.kind == .Variant) && (t.info.is_mutable || field_can_change(t, field.name)) do return true
		e = field.base
	}
}

// Whether working out `e` runs nothing that could change a place: literals, locals, fields, and variants made of those, as `Some("a")`.
lab_changes_nothing :: proc(e: ^Expr, depth := 0, chains := false) -> bool {
	#partial switch v in e.v {
	case Int_Lit, Char_Lit, Float_Lit, Bool_Lit, Dot_Name:
		return true
	case Ident:
		#partial switch res in e.res {
		case Res_Local, Res_Unit: return true
		case Res_Const: return lab_let_changes_nothing(res.binding, depth, chains)
		}
	case String_Lit:
		for part in v.parts {
			t := canon(mono(part.type))
			if t.kind != .Prim || !lab_changes_nothing(part, depth, chains) do return false
		}
		return true
	case List_Lit:
		for item in v.items do if !lab_changes_nothing(item, depth, chains) do return false
		return true
	case Field_Expr:
		// A field of what's held, as borrows_in_place has it, of anything else that changes nothing.
		// `a?.b` only reads as well, which is all the right of a comparison is asked (`lab_assert_late_read`). What an assertion shows still leaves it out.
		if !chains && (field_optional(v) || chain_is_optional(e)) do return false
		#partial switch res in e.res {
		case Res_Unit: return true // `Kind.Parted`
		case Res_Const: return lab_let_changes_nothing(res.binding, depth, chains) // `pkg.NAME`
		case Res_Fn: return false
		}
		return lab_changes_nothing(v.base, depth, chains)
	case Binary:
		// Not one a function of the program's works out.
		if _, called := e.res.(Res_Call); called do return false
		return lab_changes_nothing(v.left, depth, chains) && lab_changes_nothing(v.right, depth, chains)
	case Unary:
		if _, called := e.res.(Res_Call); called do return false
		return lab_changes_nothing(v.value, depth, chains)
	case Index_Expr:
		// Reading an item can panic, and then nothing after it is shown.
		return lab_changes_nothing(v.base, depth, chains) && lab_changes_nothing(v.index, depth, chains)
	case Record_Lit:
		// Not one with a rule, which is asked.
		t := canon(mono(e.type))
		if t.kind != .Named || (t.info.type_decl == nil ? !t.info.is_tuple : t.info.type_decl.rule != nil) do return false
		for f in v.fields do if f.value != nil && !lab_changes_nothing(f.value, depth, chains) do return false
		return true
	case With_Expr:
		// Not one that asks its rule.
		if v.asks || !lab_changes_nothing(v.base, depth, chains) do return false
		for f in v.fields do if f.value != nil && !lab_changes_nothing(f.value, depth, chains) do return false
		return true
	case Lambda:
		// Made, not called: what it does is asked where it's called. One written as an expression only, as `m => m[0] == "x"`.
		_, block := v.body.v.(Block_Expr)
		return v.body != nil && !block && lab_changes_nothing(v.body, depth, chains)
	case Call:
		#partial switch res in e.res {
		case Res_Variant_Call:
			for arg in v.args do if !lab_changes_nothing(arg.value, depth, chains) do return false
			return true
		case Res_Call:
			// A function that only works out its result from what it's given: as only_reads has it, or one that only returns such a value.
			if res.receiver != nil && !lab_changes_nothing(res.receiver, depth, chains) do return false
			for slot in res.slots do if slot == nil || !lab_changes_nothing(slot, depth, chains) do return false
			if changes_nothing(res.f) do return true
			f := res.f
			// A walk of a list that only asks what's given, as `got.headers.any(m => m[0] == "x-head")`, whose function changes nothing.
			if f.pkg == c.prelude && f.owner == list_info && f.has_self {
				switch f.name {
				case "any", "all", "find", "contains", "count", "indexOf": return true
				}
			}
			if depth >= 4 || f.decl == nil || f.decl.body == nil || f.decl.is_extern || len(f.decl.body.stmts) != 1 do return false
			ret, returns := f.decl.body.stmts[0].v.(Return_Stmt)
			return returns && !ret.is_skip && !ret.is_provide && ret.value != nil && lab_changes_nothing(ret.value, depth + 1, chains)
		}
	}
	return false
}

// A top-level `let`: one worked out at start is read, and any other is its value written out where it's used.
lab_let_changes_nothing :: proc(b: ^Binding, depth: int, chains: bool) -> bool {
	if b.at_start != nil do return true
	return b.const_value != nil && (is_literal_data(b.const_value) || depth < 4 && lab_changes_nothing(b.const_value, depth + 1, chains))
}

// Whether `word` is in `text` as a word of its own.
lab_names_word :: proc(text, word: string) -> bool {
	is_word :: proc(c: u8) -> bool {return c == '_' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9'}
	from := 0
	for {
		at := strings.index(text[from:], word)
		if at < 0 do return false
		at += from
		end := at + len(word)
		if (at == 0 || !is_word(text[at-1])) && (end == len(text) || !is_word(text[end])) do return true
		from = at + 1
	}
}

lab_set_conversion :: proc(from, to: ^Type) -> string {
	if g.ir_only != nil do return lab_ir_conversion(&g, from, to)
	if to.kind == .Set && from.kind == .Named && from.info.kind == .Distinct {
		return g.convs[tprintf("%s>%s", type_key(canon(from)), ctype(to).key)]
	}
	return g.convs[tprintf("%s>%s", ctype(from).key, ctype(to).key)]
}

// An unboxed var can't be redirected while the other arguments run.
// The same built-ins as gen_with_in_place are safe between take and put.
lab_update_receiver :: proc(v: Assign_Stmt) -> (call: ^Expr, field: string) {
	if v.op != .Set do return
	if r, ok := v.value.res.(Res_Call); ok && makes_a_changed_copy(r) && same_place(v.target, r.receiver) {
		return v.value, ""
	}
	if w, ok := v.value.v.(With_Expr); ok && !w.asks && same_place(v.target, w.base) && changes_one_of_its_fields(w) {
		t := canon(mono(w.base.type))
		if t.kind == .Named && t.info.kind == .Record && !t.info.is_mutable && !t.info.is_opaque &&
		   t.info.type_decl != nil && t.info.type_decl.rule == nil {
			if g.ir_only != nil {
				if !lab_heap_record(t) || !lab_ir_require(&g, t) do return
				if ct := lab_ir_layout(&g, t); !ct.clone {
					lab_door(.Layout_Memo, ct)
					defer lab_door_close()
					ct.clone = true
				}
			} else if !ctype(t).clone do return
			return w.fields[0].value, w.fields[0].name
		}
	}
	return
}

lab_equal_layout :: proc(a, b: ^Type) -> bool {
	if g.ir_only != nil {
		if lab_ir_layout(&g, a) != lab_ir_layout(&g, b) do return false
		return lab_interface(a) && types_equal(a, b) || lab_ref_option(a) && lab_ref_option(b) || lab_result_abi(a) && lab_result_abi(b) ||
		       lab_kind(a) == .Obj && lab_kind(b) == .Obj
	}
	ct := ctype(a)
	if !ct.eq || ctype(b) != ct do return false
	if lab_ref_option(a) do return lab_ref_option(b)
	if lab_result_abi(a) do return lab_result_abi(b)
	if lab_interface(a) do return types_equal(a, b)
	return ct.heap && ct.rc && lab_kind(b) == .Obj
}

lab_member :: proc(name: string) -> string {return c_field(name)}

lab_option_c_type :: proc(t: ^Type) -> string {return ctype(t).name}

// The IR returned the outer presence bit. Copy only the selected arm of
// the lent Result, including an inner None, and give the caller its owner.
lab_result_project :: proc(out: ^strings.Builder, inst: ^Instance) {
	ct := ctype(inst.ret)
	arm := inst.f.name == "ok" ? "Ok" : "Err"
	sbprintf(out, "  %s value = {{.tag = !r}}; if (r) value.as.v_f_Some.sl_p0 = sl_a0.as.v_f_%s.sl_p0; ", ct.name, arm)
	lab_retain_held(out, ct, "value")
	strings.write_string(out, "return value;\n")
}

// Borrow an already evaluated value in its real C layout, including the
// tag of an empty option. Both interpolation and assertions use it.
lab_format_input :: proc(t: ^Type) -> string {
	value := "sl_a0"
	if lab_float_word(t) {
		return "double v; memcpy(&v, &sl_a0, sizeof v);"
	} else if lab_f32_type(t) {
		return "uint32_t bits = (uint32_t)sl_a0; float v; memcpy(&v, &bits, sizeof v);"
	} else if lab_result_type(t) || lab_sql_errors(t) || lab_reply_set(t) || lab_boxed_number(t) || lab_interface(t) || lab_nested_option(t) || lab_held_wrapper(t) {
		value = tprintf("((%s *)sl_a0)->v", lab_result_box(t).held)
	} else if lab_ref_option(t) {
		value = tprintf("(%s){{.tag = sl_a0 == NULL, .as.v_f_Some.sl_p0 = sl_a0}}", ctype(t).name)
	} else if lab_kind(t) == .Optional {
		value = tprintf("(%s){{.tag = !sl_a0, .as.v_f_Some.sl_p0 = sl_a1}}", ctype(t).name)
	}
	return tprintf("%s v = %s;", ctype(t).name, value)
}

lab_format_bridge :: proc(t: ^Type) -> string {
	return aprintf("SlBuilder b; sl_b_init(&b); %s %s return sl_b_finish(&b); }}\n",
	               lab_format_input(t), interpolate_call(t, "&b", "v"))
}

// A debug method can itself panic. The ordinary assertion still prints the
// partial buffer, skipping later methods, before raising its own panic. Park
// that first unwind across the IR call guards and resume it before each show.
lab_assert_format_bridge :: proc(t: ^Type) -> string {
	at := lab_option_type(t) ? 2 : 1
	return aprintf("LabAssert *a = sl_a%d; %s sl_b_string(&a->text, sl_a%d); %s %s sl_b_text(&a->text, \"\\n\"); %s return 0; }}\n",
	               at, g.tasks ? "if (a->pending.unwinding) sl_defer_end(a->pending);" : "", at + 1,
	               lab_format_input(t), show_call(t, "&a->text", "v"),
	               g.tasks ? "if (sl_unwinding) a->pending = sl_defer_begin();" : "")
}

// An inferred literal can survive inside a generic receiver, tuple result
// or callback signature. Use the same defaults as finish_call.
lab_call_type :: proc(t: ^Type) -> ^Type {
	if t != nil && (t.kind == .Fn || t.kind == .Var || t.kind == .Named && len(t.args) != 0) && lab_result_closed(t) do return canon(t)
	return t
}

// A last release is observable even through a record or a Result. Cache
// whole walks only: a recursive field may lead back to its enclosing type.
lab_handle_owner :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || t.kind != .Named && t.kind != .Variant && t.kind != .Set do return false
	if t.kind == .Named && t.info.kind == .Foreign do return lab_extern_handle(t)
	t = canon(t)
	if held, ok := g.lab_handle_owners[t]; ok do return held
	seen := make(map[^Named_Info]bool, context.temp_allocator)
	held := holds_type(t, &seen, lab_extern_handle)
	g.lab_handle_owners[t] = held
	return held
}

// Marshal one extern from already evaluated IR arguments. The adapter has
// its own cleanup frame: extern_call may create a handle, a copied string or
// a tuple, but never owns the lent arguments or the enclosing function's
// locals. A soft failure returns zero to lab_invoke's guard.
lab_extern_abi :: proc(f: ^Fn_Info, pos: Pos, nullable_handle := false, deferred := false) -> string {
	outer := gf.fc
	ctx := Fn_Ctx{name = outer.name, wheres = outer.wheres, ret = t_int, b = strings.builder_make()}
	gf.fc = &ctx
	defer gf.fc = outer
	push_frame()
	args := make([]string, len(f.params), context.temp_allocator)
	for p, i in f.params {
		t := prune(p.type)
		args[i] = tprintf("sl_a%d", i)
		switch {
		case lab_narrow_int(t), lab_u64_type(t):
			// A macro or variadic function sees the original C type.
			args[i] = tprintf("(%s)sl_a%d", ctype(t).name, i)
		case lab_float_word(t):
			args[i] = local_name("t")
			w("double %s; memcpy(&%s, &sl_a%d, sizeof(double));", args[i], args[i], i)
		case lab_f32_type(t):
			args[i] = local_name("t")
			bits := tprintf("%s%d", "b", i)
			w("uint32_t %s = (uint32_t)sl_a%d; float %s; memcpy(&%s, &%s, sizeof(float));", bits, i, args[i], args[i], bits)
		case lab_ref_option(t):
			args[i] = local_name("t")
			w("%s %s = {{.tag = sl_a%d == NULL, .as.v_f_Some.sl_p0 = sl_a%d}};", ctype(t).name, args[i], i, i)
		case lab_extern_handle(t), lab_extern_struct(t), lab_bytes(t), lab_mut_bytes(t), lab_db_handle(t):
			args[i] = local_name("h")
			w("%s %s = sl_a%d;", ctype(t).name, args[i], i)
		case lab_raw_pointer(t):
			args[i] = local_name("p")
			w("%s %s = (%s)(uintptr_t)sl_a%d;", ctype(t).name, args[i], ctype(t).name, i)
		}
	}
	value := ""
	if deferred && g.tasks do w("SlDefer saved = sl_defer_begin();")
	if closes_handle(f) {
		value = extern_close(f, args[0], pos)
	} else do value = take(extern_call(f, args, pos))
	if deferred && g.tasks do w("sl_defer_end(saved);")
	pop_frame()
	if deferred do return strings.to_string(ctx.b)
	if lab_float_word(f.ret) || lab_u64_type(f.ret) {
		w("int64_t sl_b0; memcpy(&sl_b0, &%s, sizeof sl_b0); return sl_b0;", value)
	} else if lab_f32_type(f.ret) {
		w("uint32_t sl_b0; memcpy(&sl_b0, &%s, sizeof sl_b0); return (int64_t)sl_b0;", value)
	} else if r := prune(f.ret); r.kind == .Named && r.info == option_info && len(r.args) == 1 && lab_option_word(r.args[0]) {
		if lab_raw_pointer(r.args[0]) {
			w("return (LabOptional){{ %s.tag, %s.tag == 0 ? (int64_t)(uintptr_t)%s.as.v_f_Some.sl_p0 : 0 }};", value, value, value)
		} else {
			w("return (LabOptional){{ %s.tag, %s.tag == 0 ? (int64_t)%s.as.v_f_Some.sl_p0 : 0 }};", value, value, value)
		}
	} else if nullable_handle || lab_ref_option(f.ret) {
		w("return %s.tag == 0 ? %s.as.v_f_Some.sl_p0 : NULL;", value, value)
	} else if lab_raw_pointer(f.ret) {
		w("return (int64_t)(uintptr_t)%s;", value)
	} else do w("return %s;", value)
	return strings.to_string(ctx.b)
}

// A closure consumes a fresh payload reference. Its caller keeps the
// box alive across the call, including for indirect Decimal parameters.
lab_callback_args :: proc(out: ^strings.Builder, t: ^Type) {
	lab_copy_result_args(out, t.params)
	lab_unpack_arguments(out, t.params, 1)
}

lab_callback_call :: proc(out: ^strings.Builder, t: ^Type, by_slot := false) {
	by_pointer := closure_takes_pointer(t.params)
	sbprintf(out, "((%s (*)(SlClosure *", ctype(t.ret).name)
	for p, i in t.params do sbprintf(out, by_pointer[i] ? ", const %s *" : ", %s", ctype(p).name)
	strings.write_string(out, "))f->fn)(f")
	if by_slot {
		strings.write_string(out, ", item)")
		return
	}
	lab_option_arguments(out, t.params, by_pointer = by_pointer)
	strings.write_string(out, ")")
}

// The concrete push signature must already have requested this layout.
lab_item_type :: proc(t: ^Type) -> ^C_Type {
	t := canon(t)
	if t.kind == .Variant do t = parent_of(t)
	if g.ir_only != nil {
		if !lab_ir_require(&g, t) do return nil
		return lab_ir_layout(&g, t)
	}
	return g.ctypes[type_key(t)]
}

lab_prepare_item :: proc(ct: ^C_Type) {
	assert(!ct.heap)
	held_box(ct)
}

lab_push_held :: proc(out: ^strings.Builder, name: string, item: ^Type) {
	ct := ctype(item)
	sbprintf(out, "%s v = ((%s *)sl_a1)->v; %s return %s(sl_a0, v); ", ct.name, ct.held, retain_of(ct, "v"), name)
}

lab_callback_bridge :: proc(out: ^strings.Builder, closure: Lab_Closure) {
	t, list, boxed := closure.signature, closure.list, closure.boxed
	strings.write_string(out, "SlClosure *f = sl_a0; ")
	if list != "" {
		// The IR loop owns the immutable holder and proved the index.
		// The entry consumes a separate copy, including on unwind.
		ct := ctype(t.params[0])
		sbprintf(out, "%s item = ((sl_%s *)sl_a1)->items[sl_a2]; %s ", ct.name, list, retain_of(ct, "item"))
	} else do lab_callback_args(out, t)
	pair, ref := lab_option_type(t.ret), lab_ref_option(t.ret)
	if prune(t.ret).kind == .Void {
		lab_callback_call(out, t, list != "")
		strings.write_string(out, "; return 0; }\n")
		return
	}
	if pair || ref || boxed != nil || lab_float_word(t.ret) || lab_f32_type(t.ret) {
		sbprintf(out, "%s r = ", ctype(t.ret).name)
	} else do strings.write_string(out, "return ")
	lab_callback_call(out, t, list != "")
	strings.write_string(out, "; ")
	if boxed != nil {
		sbprintf(out, "%s *b = sl_alloc(sizeof(*b), %s); b->v = r; return b; ", boxed.held, boxed.rc ? boxed.held_drop : "NULL")
	} else if lab_float_word(t.ret) do strings.write_string(out, "int64_t bits; memcpy(&bits, &r, sizeof bits); return bits; ")
	else if lab_f32_type(t.ret) do strings.write_string(out, "uint32_t bits; memcpy(&bits, &r, sizeof bits); return bits; ")
	else do lab_option_result(out, pair, ref)
	strings.write_string(out, "}\n")
}

// Request the box and its ordinary drop/share/trace functions only after
// the complete IR body succeeds, before emitting the application's tail.
lab_result_box :: proc(t: ^Type) -> ^C_Type {
	if g.ir_only != nil do return lab_ir_layout(&g, t)
	ct := ctype(t)
	assert((lab_held_union(t) || lab_reply_set(t) || lab_task_held(t) || lab_json_box(t) || lab_held_wrapper(t) || lab_decimal_type(t)) && !ct.heap)
	held_box(ct)
	return ct
}

lab_retain_held :: proc(out: ^strings.Builder, ct: ^C_Type, value: string) {
	if ct.rc do sbprintf(out, "%s ", retain_of(ct, value))
}

// The IR proved Some. Copy its payload independently of the borrowed box.
lab_copy_decoded :: proc(out: ^strings.Builder, t: ^Type, dst: string, arg: int) {
	box := lab_result_box(option_of(t))
	sbprintf(out, "%s = ((%s *)sl_a%d)->v.as.v_f_Some.sl_p0; ", dst, box.held, arg)
	lab_retain_held(out, ctype(t), dst)
}

lab_result_members :: proc(t: ^Type) -> []^Type {return type_members(canon(t))}

lab_prepare_result :: proc(part: ^Lab_Result) {
	lab_result_box(part.type)
	if part.op == .Ok || part.op == .Value || part.op == .Err || part.op == .Err_Unit || part.op == .Error {
		item := lab_result_item(part.type, part.op, part.member)
		if lab_result_inner(item) do lab_result_box(item)
	}
	if part.op == .Call {
		for t, i in part.instance.params do if lab_box_param(part.instance, i) do lab_result_box(t)
	}
	if part.from == nil || part.op == .Convert do return
	lab_result_box(part.from)
	if part.op == .Propagate {
		part.convert = conversion(part.from.args[1], part.type.args[1])
	} else {
		part.convert = conversion(part.from, part.type)
	}
}

lab_variant :: proc(name: string) -> string {return c_variant(name)}

lab_union_alloc :: proc(t: ^Type) -> string {
	ct := ctype(t)
	return object_alloc(ct, tprintf("sl_alloc(sizeof(%s), %s)", strings.trim_suffix(ct.name, " *"), drop_of(ct)))
}

lab_location :: proc(file: string, line: int) -> string {return c_string(tprintf("%s:%d", file, line))}

lab_decimal_checked :: proc(f: ^Fn_Info) -> bool {return lab_decimal_builtin(f) && builtin_panics(f)}

lab_decimal_bridge :: proc(gen: ^Gen, site: Lab_Decimal) {
	ct := lab_result_box(t_decimal)
	b := strings.builder_make()
	strings.write_string(&b, "({ ")
	for i in 0..<site.operands {
		local := tprintf("%s%d", "x", i)
		sbprintf(&b, "SlDecimal %s = ((%s *)sl_a%d)->v; ", local, ct.held, i)
	}
	expr := site.expr
	switch site.action {
	case .Int: expr = "sl_dec_from_int(sl_a0)"
	case .Uint: expr = "sl_dec_from_uint((uint64_t)sl_a0)"
	case .Neg: expr = "sl_dec_neg(x0)"
	case .Scale: expr = "sl_dec_scale_of(x0)"
	case .Sign: expr = "sl_dec_sign_of(x0)"
	case .Abs, .Normalized, .MovePoint, .Round: unreachable() // IR-only sites
	case .Binary:
		if site.kind == .Bool {
			#partial switch site.op {
			case .Eq: expr = "sl_dec_eq(x0, x1)"
			case .Ne: expr = "!sl_dec_eq(x0, x1)"
			case .Lt: expr = "sl_dec_cmp(x0, x1) < 0"
			case .Le: expr = "sl_dec_cmp(x0, x1) <= 0"
			case .Gt: expr = "sl_dec_cmp(x0, x1) > 0"
			case .Ge: expr = "sl_dec_cmp(x0, x1) >= 0"
			}
		}
	}
	if site.digits != "" do expr = decimal_literal_c(site.digits, site.negative)
	if site.divide {
		expr = aprintf("({{ SlDecimal r = {{0}}; const char *why = sl_dec_divide(&r, x0, x1, sl_a2, sl_a3); if (why) sl_panic(%s, why); r; }})", where_text(site.pos))
	}
	if expr == "" do expr = arithmetic(site.op, "x0", "x1", t_decimal, site.pos)
	if site.kind == .Obj {
		sbprintf(&b, "SlDecimal v = %s; %s *box = sl_alloc(sizeof(*box), %s); box->v = v; box; ", expr, ct.held, ct.held_drop)
	} else do sbprintf(&b, "%s; ", expr)
	strings.write_string(&b, "})")
	gen.lab_math[site.name] = strings.to_string(b)
}

// Only after lowering succeeds: arithmetic can declare a source location
// in the current function. lab_invoke supplies the task unwind guard.
lab_math_bridge :: proc(gen: ^Gen, site: Lab_Math) {
	if gen.ir_only != nil {
		if site.operand != nil && site.operand.kind != .Prim do return
		p := site.operand == nil ? Prim.Int : site.operand.prim
		gen.lab_sums[site.name] = {op = site.op, from = p, to = p, at = lab_sum_at(gen, site.pos)}
		return
	}
	if site.update_defer {
		cell := "((LabDeferInt *)sl_a0)->value"
		gen.lab_math[site.name] = aprintf("%s = %s", cell, arithmetic(site.op, cell, "sl_a1", t_int, site.pos))
		gen.lab_sums[site.name] = {op = site.op, from = .Int, to = .Int, at = lab_sum_at(gen, site.pos)}
		return
	}
	if site.operand != nil {
		name := PRIM_NAMES[site.operand.prim]
		a, b := tprintf("(%s)sl_a0", name), tprintf("(%s)sl_a1", name)
		if site.op == .Shl || site.op == .Shr do b = "sl_a1"
		expr := arithmetic(site.op, a, b, site.operand, site.pos)
		if lab_u64_type(site.operand) do expr = aprintf("({{ uint64_t v = %s; int64_t bits; memcpy(&bits, &v, sizeof bits); bits; }})", expr)
		gen.lab_math[site.name] = expr
		if site.operand.kind == .Prim do gen.lab_sums[site.name] = {op = site.op, from = site.operand.prim, to = site.operand.prim, at = lab_sum_at(gen, site.pos)}
		return
	}
	if site.name in gen.lab_math do return
	gen.lab_math[site.name] = arithmetic(site.op, "sl_a0", "sl_a1", t_int, site.pos)
	gen.lab_sums[site.name] = {op = site.op, from = .Int, to = .Int, at = lab_sum_at(gen, site.pos)}
}

lab_conversion_bridge :: proc(gen: ^Gen, site: Lab_Conversion) {
	// Decode the source before casting. In particular, converting u64 to
	// f32 through a signed word or a double can lose the high bit or round twice.
	target := site.target.prim
	gen.lab_sums[site.name] = {convert = true, from = site.from, to = target, name = site.target.info != nil ? site.target.info.name : "", at = lab_sum_at(gen, site.pos)}
	if gen.ir_only != nil do return
	name, at := PRIM_NAMES[target], where_text(site.pos)
	b := strings.builder_make()
	strings.write_string(&b, "({ ")
	#partial switch site.from {
	case .Float: strings.write_string(&b, "double x; memcpy(&x, &sl_a0, sizeof x); ")
	case .F32: strings.write_string(&b, "uint32_t raw = (uint32_t)sl_a0; float x; memcpy(&x, &raw, sizeof x); ")
	case .Decimal:
		fn := is_float_prim(target) ? "sl_dec_to_double" : "SL_DEC_TO_INT"
		sbprintf(&b, "%s x = %s(((%s *)sl_a0)->v%s); ", is_float_prim(target) ? "double" : "int64_t", fn,
		         lab_result_box(t_decimal).held, is_float_prim(target) ? "" : tprintf(", %s", at))
	case: sbprintf(&b, "%s x = (%s)sl_a0; ", PRIM_NAMES[site.from], PRIM_NAMES[site.from])
	}
	if target == .F32 && site.from == .Float {
		sbprintf(&b, "float v; (void)SL_FLOAT_TO_F32_FAILS(x, &v, %s); ", at)
	} else if is_float_prim(target) {
		sbprintf(&b, "%s v = (%s)x; ", name, name)
	} else if is_float_prim(site.from) {
		lo, hi := float_to_int_range(target)
		sbprintf(&b, "%s v = SL_FLOAT_TO_INT(%s, x, %s, %s, %s, %s); ", name, name, lo, hi, c_string(site.target.info.name), at)
	} else {
		sbprintf(&b, "%s v = SL_CONVERT(%s, x, %s); ", name, name, at)
	}
	if target == .Float || target == .U64 || target == .F32 {
		sbprintf(&b, "%s bits; memcpy(&bits, &v, sizeof bits); (int64_t)bits; ", target == .F32 ? "uint32_t" : "int64_t")
	} else do strings.write_string(&b, "v; ")
	strings.write_string(&b, "})")
	gen.lab_math[site.name] = strings.to_string(b)
}

lab_string_literal :: proc(text: string) {string_literal(text)}
lab_literal_name :: proc(text: string) -> string {
	name := string_literal(text)
	return name[2:len(name)-1]
}
lab_described :: proc(t: ^Type) -> string {return described_name(t)}
lab_held_name :: proc(t: ^Type) -> string {return held_name(t)}
lab_holds_any :: proc(t: ^Type) -> bool {return t.kind == .Named && t.info.kind == .Interface && !is_bound_only(t.info)}
lab_says_text :: proc(t: ^Type) -> bool {return says_failed_as_text(t)}

// Find the rule instance for a concrete value of a generic type. Default
// argument expressions are shared across instantiations, so their site
// map may name a different one than the call being lowered.
lab_rule_instance :: proc(rule: ^Fn_Info, made: ^Type) -> ^Instance {
	if rule == nil || made == nil || made.kind != .Named || len(rule.tparams) != len(made.args) do return nil
	return instance(rule, rule.tparams, made.args)
}

// Both Int_Lit in float context and Float_Lit use the target cast, with
// a leading sign inside that cast only for a negated whole number.
lab_float_literal :: proc(text: string, single: bool, negative := false) -> string {
	if g.ir_only != nil do return negative ? aprintf("-%s", strip_underscores(text)) : strip_underscores(text)
	return aprintf("((%s)%s%s)", single ? "float" : "double", negative ? "-" : "", strip_underscores(text))
}

// Do not define a list during speculative lowering. Its layout must have
// been requested by a prototype or by the ordinary body walk.
// The existing C adapter for one closure signature to another, if the
// ordinary walk generated one. Same-C-signature conversions are identities.
lab_fn_conversion :: proc(from, to: ^Type) -> string {
	if from == nil || to == nil do return ""
	from, to := canon(from), canon(to)
	if from.kind != .Fn || to.kind != .Fn do return ""
	from_ret, to_ret := ctype(from.ret), ctype(to.ret)
	same := from_ret.name == to_ret.name && len(from.params) == len(to.params)
	for p, i in from.params {
		if !same do break
		same = ctype(p).name == ctype(to.params[i]).name
	}
	if same do return ""
	key_b := strings.builder_make(context.temp_allocator)
	sbprintf(&key_b, "adapt %s(", type_key(from.ret))
	for p, i in from.params do sbprintf(&key_b, i > 0 ? ",%s" : "%s", type_key(p))
	sbprintf(&key_b, ") to %s", type_key(to.ret))
	return g.convs[strings.to_string(key_b)]
}

lab_list_key :: proc(t: ^Type) -> (string, bool) {
	if g.ir_only != nil do return lab_ir_list(&g, t)
	if type_key(canon(t)) not_in g.ctypes do return "", false
	return lab_record_key(t), true
}

// Restore the same by-value layout in the cell and in the closure that
// marks its replacement shared. A nullable pointer moves; a box is lent.
lab_inline_store :: proc(out: ^strings.Builder, t: ^Type, dst: string, arg, bit: int) {
	if lab_float_word(t) {
		sbprintf(out, "memcpy(&%s, &sl_a%d, sizeof(double)); ", dst, arg)
	} else if lab_f32_type(t) {
		bits := tprintf("%s%d", "b", arg)
		sbprintf(out, "uint32_t %s = (uint32_t)sl_a%d; memcpy(&%s, &%s, sizeof(float)); ", bits, arg, dst, bits)
	} else if lab_option_type(t) {
		sbprintf(out, "%s.tag = !sl_a%d; if (sl_a%d) %s.as.v_f_Some.sl_p0 = sl_a%d; ", dst, bit, bit, dst, arg)
	} else if lab_ref_option(t) {
		sbprintf(out, "%s.tag = sl_a%d == NULL; if (sl_a%d) %s.as.v_f_Some.sl_p0 = sl_a%d; ", dst, arg, arg, dst, arg)
	} else if w := lab_wrapped_option(t); w != nil {
		sbprintf(out, "%s = (%s){{.tag = sl_a%d == NULL, .as.v_f_Some.sl_p0 = sl_a%d}}; ", dst, ctype(w).name, arg, arg)
	} else {
		assert(lab_aggregate_arg(t))
		lab_result_embed(out, t, dst, arg)
	}
}

// Return a borrowed field or task answer as an independent IR value.
lab_projection :: proc(out: ^strings.Builder, t: ^Type, lift: bool) {
	if lab_interface_option(t) {
		lab_interface_field(out, t)
	} else if lab_result_abi(t) || lab_reply_set(t) || lab_task_held(t) || lab_json_box(t) || lab_held_wrapper(t) {
		lab_result_extract(out, t, "v")
	} else if lab_float_word(t) {
		strings.write_string(out, "int64_t bits; memcpy(&bits, &v, sizeof bits); return bits; ")
	} else if lab_f32_type(t) {
		strings.write_string(out, "uint32_t bits; memcpy(&bits, &v, sizeof bits); return bits; ")
	} else if lab_ref_option(t) {
		strings.write_string(out, "if (v.tag) return NULL; sl_retain(v.as.v_f_Some.sl_p0); return v.as.v_f_Some.sl_p0; ")
	} else if lab_option_type(t) {
		strings.write_string(out, "return (LabOptional){v.tag, v.tag == 0 ? (int64_t)v.as.v_f_Some.sl_p0 : 0}; ")
	} else if lift && !ctype(t).heap {
		strings.write_string(out, "return (LabOptional){0, (int64_t)v}; ")
	} else {
		lab_retain_held(out, ctype(t), "v")
		strings.write_string(out, "return v; ")
	}
}

// Only called for a type the ordinary generator has already reached. Keep
// the runtime's drop function and the canonical unit object out of the IR.
lab_shape_body :: proc(out: ^strings.Builder, shape: Lab_Shape, file: string, call: Lab_Call) {
	ct := ctype(shape.type)
	struct_name := strings.trim_suffix(ct.name, " *")
	switch shape.op {
	case .TaskResult:
		item := shape.type.args[0].args[0]
		zero := lab_option_type(item) ? "(LabOptional){1, 0}" : "0"
		sbprintf(out, "%s xs = sl_a0; if (!xs->f_length || xs->items[0].tag) {{ sl_retain(sl_a2); sl_panic_string((const char *)(uintptr_t)sl_a1, sl_a2); return %s; }} ", ct.name, zero)
		sbprintf(out, "%s v = xs->items[0].as.v_f_Some.sl_p0; ", ctype(item).name)
		lab_projection(out, item, false)
	case .Detach:
		member := c_field(shape.type.info.fields[shape.index].name)
		sbprintf(out, "%s r = sl_a0; void *v = r->%s; if (sl_is_unique(r)) r->%s = NULL; else sl_retain(v); return v; ", ct.name, member, member)
	case .LetGo:
		member := c_field(shape.type.info.fields[shape.index].name)
		sbprintf(out, "%s r = sl_a0; if ((void *)r->%s == (void *)sl_a1) {{ r->%s = NULL; sl_release(sl_a1); }} return 0; ", ct.name, member, member)
	case .Replace:
		member := c_field(shape.type.info.fields[shape.index].name)
		sbprintf(out, "%s r = sl_a0; if (!sl_is_unique(r)) {{ r = clone_%d(r); sl_release(sl_a0); }} ", ct.name, ct.id)
		sbprintf(out, "sl_release(r->%s); r->%s = sl_a1; return r; ", member, member)
	case .Compare:
		sbprintf(out, "return %s(sl_a0, sl_a1); ", lab_order_name(shape.type))
	case .Equal:
		if lab_ref_option(shape.type) {
			// A null payload is None; Some compares the actual contents.
			item := ctype(shape.type.args[0])
			sbprintf(out, "if (!sl_a0 || !sl_a1) return sl_a0 == sl_a1; return eq_%d(sl_a0, sl_a1); ", item.id)
		} else if lab_result_abi(shape.type) || lab_interface(shape.type) {
			sbprintf(out, "return eq_%d(((%s *)sl_a0)->v, ((%s *)sl_a1)->v); ", ct.id, ct.held, ct.held)
		} else {
			sbprintf(out, "return eq_%d(sl_a0, sl_a1); ", ct.id)
		}
	case .InterfaceStatic:
		name := g.lab_iface_globals[call.instance]
		sbprintf(out, "%s *b = sl_alloc(sizeof(*b), %s); b->v = %s; if (b->v.self) sl_retain(b->v.self); return b; ", ct.held, ct.rc ? ct.held_drop : "NULL", name)
	case .Path:
		// Located's only table entry consumes its receiver; lend the box.
		path := ctype(named_type(c.prelude.types["FieldPath"], shape.type.args))
		sbprintf(out, "%s v = ((%s *)sl_a0)->v; sl_retain(v.self); return ((%s (*)(SlObj *))v.vt[0])(v.self); ", ct.name, ct.held, path.name)
	case .JsonHeld:
		t: ^Type
		if shape.type.info == option_info {
			t = shape.type.args[0]
			sbprintf(out, "%s v = ((%s *)sl_a0)->v.as.v_f_Some.sl_p0; ", ctype(t).name, ct.held)
		} else {
			t = subst(shape.type.info.base, shape.type.info.params, shape.type.args)
			if ct.heap do sbprintf(out, "%s v = sl_a0; ", ct.name)
			else do sbprintf(out, "%s v = ((%s *)sl_a0)->v; ", ct.name, ct.held)
		}
		lab_projection(out, t, false)
	case .JsonWrap:
		base := prune(shape.type.info.base)
		bt := ctype(base)
		if shape.index == 1 {
			sbprintf(out, "double x; memcpy(&x, &sl_a0, sizeof x); %s *b = sl_alloc(sizeof(*b), %s); b->v = x; return b; ", ct.held, ct.rc ? ct.held_drop : "NULL")
		} else {
			if lab_ref_option(base) {
				sbprintf(out, "%s v = {{.tag = sl_a0 == NULL}}; if (sl_a0) {{ sl_retain(sl_a0); v.as.v_f_Some.sl_p0 = sl_a0; }} ", bt.name)
			} else {
				sbprintf(out, "%s v = {{.tag = !sl_a0, .as.v_f_Some.sl_p0 = sl_a1}}; ", bt.name)
			}
			sbprintf(out, "%s *b = sl_alloc(sizeof(*b), %s); b->v = v; return b; ", ct.held, ct.rc ? ct.held_drop : "NULL")
		}
	case .JsonNew:
		// As in extern_returned, hold the pointer before the task unwind check.
		name, args := "sl_json_new", ""
		if lab_json_in(shape.type) do name, args = "sl_json_in_new", "sl_a0, sl_a1"
		sbprintf(out, "void *p = %s(%s); ", name, args)
		sbprintf(out, "if (!p) sl_panic(%s, \"%s returned NULL, but its `extern` declaration doesn't say it can be empty\"); ", lab_location(file, shape.index), name)
		sbprintf(out, "SlHandle *h = sl_alloc(sizeof(SlHandle), %s); h->handle = p; return h; ", drop_of(ct))
	case .Channel:
		sbprintf(out, "return sl_chan_new(sl_a0, sizeof(%s), %s); ", ctype(shape.type.args[0]).name, drop_of(ct))
	case .Unit:
		sbprintf(out, "return %s; ", unit_object(ct, shape.index))
	case .Tag:
		sbprintf(out, "return ((%s)sl_a0)->tag; ", ct.name)
	case .FieldTag:
		sbprintf(out, "return ((%s)sl_a0)->%s.tag; ", ct.name, c_field(shape.type.info.fields[shape.index].name))
	case .FloatField:
		field := shape.type.info.fields[shape.index]
		bits := lab_f32_type(field.type) ? "uint32_t" : "int64_t"
		sbprintf(out, "%s bits; memcpy(&bits, &((%s)sl_a0)->%s, sizeof bits); return bits; ", bits, ct.name, c_field(field.name))
	case .RangeLength:
		sbprintf(out, "return SL_RANGE_LENGTH(((%s)sl_a0)->f_from, ((%s)sl_a0)->f_to, ((%s)sl_a0)->f_inclusive, %s); ", ct.name, ct.name, ct.name, lab_location(file, shape.index))
	case .WrappedOptionField:
		f := shape.type.info.fields[shape.index]
		t := subst(f.type, shape.type.info.params, shape.type.args)
		opt := lab_wrapped_option(t)
		item := prune(opt.args[0])
		place := field_place(tprintf("((%s)sl_a0)", ctype(shape.type).name), shape.type, f.name)
		sbprintf(out, "%s v = %s; if (v.tag) return NULL; ", ctype(opt).name, place)
		if lab_interface_option(opt) {
			lab_result_extract(out, item, "v.as.v_f_Some.sl_p0")
			strings.write_string(out, "return box; ")
		} else {
			if r := retain_of(ctype(item), "v.as.v_f_Some.sl_p0"); r != "" do sbprintf(out, "%s ", r)
			strings.write_string(out, "return v.as.v_f_Some.sl_p0; ")
		}
	case .LiftHeld:
		box := lab_result_box(shape.type)
		inner := prune(shape.type.args[0])
		sbprintf(out, "%s *b = (%s *)sl_a0; if (b->v.tag != 0) return (LabOptional){{1, 0}}; ", box.held, box.held)
		sbprintf(out, "%s v = (%s)b->v.as.v_f_Some.sl_p0; return (LabOptional){{0, (int64_t)v}}; ", ctype(inner).name, ctype(inner).name)
	case .UnionField:
		base, t := shape.type, shape.other
		place := field_place(tprintf("((%s)sl_a0)", ctype(base).name), base, shape.field)
		sbprintf(out, "return %s; ", place)
	case .ClosureConvert:
		adapter := lab_fn_conversion(shape.other, shape.type)
		if adapter == "" do strings.write_string(out, "return sl_a0; ")
		else do sbprintf(out, "return %s(sl_a0); ", adapter)
	case .OptionField, .LiftField, .VariantField:
		base := shape.op == .LiftField ? prune(shape.type.args[0]) : shape.type
		if shape.op == .LiftField && base.kind == .Set && lab_reply_set(base) {
			members := lab_result_members(base)
			sbprintf(out, "%s *b = (%s *)sl_a0; if (b->v.tag != 0) return NULL; ", ct.held, ct.held)
			sbprintf(out, "%s s = b->v.as.v_f_Some.sl_p0; switch (s.tag) {{ ", ctype(base).name)
			for m, i in members {
				// As for Set_Field, the dereference below doesn't spell the
				// member type. Its complete layout belongs in this cut.
				if m.canon_id != 0 do append(&g.reached, m.canon_id)
				m := prune(m)
				f := m.info.fields[shape.index]
				ft := subst(f.type, m.info.params, m.args)
				sbprintf(out, "case %d: {{ %s v = s.as.sl_m%d->%s; ", i, ctype(ft).name, i, c_field(f.name))
				if r := retain_of(ctype(ft), "v"); r != "" do sbprintf(out, "%s ", r)
				strings.write_string(out, "return v; } ")
			}
			strings.write_string(out, "} return NULL; ")
			return
		}
		f := shape.op == .VariantField || base.kind == .Variant ? lab_variant_part(base, shape.index) : base.info.fields[shape.index]
		t := subst(f.type, base.info.params, base.args)
		place := field_place(tprintf("((%s)sl_a0)", ctype(base).name), base, f.name)
		if shape.op == .LiftField && (lab_numeric_option(t) || lab_numeric_payload(t)) {
			opt := lab_numeric_option(t) ? t : option_of(t)
			sbprintf(out, "%s v = {{.tag = 1}}; if (sl_a0) {{ ", ctype(opt).name)
			if lab_numeric_option(t) do sbprintf(out, "v = %s; ", place)
			else do sbprintf(out, "v.tag = 0; v.as.v_f_Some.sl_p0 = %s; ", place)
			strings.write_string(out, "} ")
			lab_result_extract(out, opt, "v")
			return
		}
		if shape.op == .LiftField {
			empty := lab_reference(lab_kind(t)) || lab_ref_option(t) ? "NULL" : "(LabOptional){1, 0}"
			sbprintf(out, "if (!sl_a0) return %s; ", empty)
		}
		sbprintf(out, "%s v = %s; ", ctype(t).name, place)
		lab_projection(out, t, shape.op == .LiftField)
	case .Record, .Batch, .ReadRecord, .With, .Defaults:
		start, stop := 0, len(shape.type.info.fields)
		if shape.op == .Batch {
			start = shape.index
			stop, _ = lab_record_batch(shape.type, start)
		}
		if start == 0 {
			alloc := object_alloc(ct, tprintf("sl_alloc(sizeof(%s), %s)", struct_name, drop_of(ct)))
			sbprintf(out, "%s r = %s; ", ct.name, alloc)
			if shape.op == .With && c_struct_of(shape.type) != nil && c_struct_of(shape.type).rest &&
			   call.records[1] == call.records[0] {
				sbprintf(out, "memcpy(&r->%s, &((%s)sl_a0)->%s, sizeof r->%s); ", C_WHOLE, ct.name, C_WHOLE, C_WHOLE)
			}
		} else do sbprintf(out, "%s r = sl_a0; ", ct.name)
		from := ct.name
		if shape.op == .With && call.records[1] != call.records[0] do from = aprintf("sl_%s *", call.records[1])
		i, bit := 0, shape.index
		if shape.op == .Batch {
			if start != 0 do i = 1
			bit = i + stop - start
		} else if shape.op == .With || shape.op == .Defaults {
			if shape.op == .With do i = 1
			bit = i + int(intrinsics.count_ones(uint(shape.index)))
		} else if shape.op == .ReadRecord {
			bit = len(shape.type.info.fields)
		}
		for at := start; at < stop; at += 1 {
			field := shape.type.info.fields[at]
			if shape.op == .With && shape.index & (1 << uint(at)) == 0 {
				key := c_field(field.name)
				sbprintf(out, "r->%s = ((%s)sl_a0)->%s; ", key, from, key)
				strings.write_string(out, retain_of(field_ctype(shape.type, field.type), tprintf("r->%s", key)))
				continue
			}
			ft := subst(field.type, shape.type.info.params, shape.type.args)
			if shape.op == .Defaults && shape.index & (1 << uint(at)) == 0 {
				if types_equal(ft, t_string) {
					sbprintf(out, "r->%s = %s; ", c_field(field.name), g.literals[""])
				} else do sbprintf(out, "r->%s.tag = 1; ", c_field(field.name))
				continue
			}
			if shape.op == .ReadRecord && shape.index & (1 << uint(at)) != 0 ||
			   shape.op == .Batch && shape.held & (1 << uint(at)) != 0 {
				// The IR tested Some. Copy the exact C field, retaining any
				// references independently of the borrowed option's lifetime.
				lab_copy_decoded(out, ft, tprintf("r->%s", c_field(field.name)), i)
			} else if lab_float_word(ft) || lab_f32_type(ft) || lab_option_type(ft) || lab_ref_option(ft) || lab_wrapped_option(ft) != nil || lab_set_option(ft) ||
			          shape.type.info.is_prelude && shape.type.info.name == "$AtomCell" && lab_result_option(ft) {
				lab_inline_store(out, ft, tprintf("r->%s", c_field(field.name)), i, bit)
				if lab_option_type(ft) do bit += 1
			} else if lab_json_wrapper(ft) {
				lab_result_embed(out, ft, tprintf("r->%s", c_field(field.name)), i)
			} else if lab_result_inner(ft) {
				lab_result_embed(out, ft, tprintf("r->%s", c_field(field.name)), i)
			} else if lab_interface_option(ft) {
				lab_interface_unpack(out, ft, i)
				sbprintf(out, "r->%s = sl_t%d; ", c_field(field.name), i)
			} else if lab_field_option(ft) {
				sbprintf(out, "r->%s = (%s){{.tag = sl_a%d}}; ", c_field(field.name), ctype(ft).name, i)
			} else do sbprintf(out, "r->%s = sl_a%d; ", c_field(field.name), i)
			i += 1
		}
		strings.write_string(out, "return r; ")
	case .AtomStore, .PoolTokens:
		t := shape.op == .AtomStore ? shape.type.args[0] : shape.type.info.fields[shape.index].type
		item := ctype(t)
		dst := tprintf("r->%s", c_field(shape.type.info.fields[shape.index].name))
		sbprintf(out, "%s r = sl_a0; ", ct.name)
		if item.rc do sbprintf(out, "%s old = %s; ", item.name, dst)
		lab_inline_store(out, t, dst, 1, 2)
		strings.write_string(out, release_of(item, "old"))
		strings.write_string(out, " return 0; ")
	case .Exchange:
		f := shape.type.info.fields[shape.index]
		field := c_field(f.name)
		ft := subst(f.type, shape.type.info.params, shape.type.args)
		if lab_ref_option(ft) {
			inner := ctype(ft.args[0])
			sbprintf(out, "%s r = sl_a0; %s old = r->%s.tag ? NULL : r->%s.as.v_f_Some.sl_p0; r->%s = (%s){{.tag = sl_a1 == NULL}}; if (sl_a1) r->%s.as.v_f_Some.sl_p0 = (%s)sl_a1; return old; ",
			         ct.name, inner.name, field, field, field, ctype(ft).name, field, inner.name)
		} else if lab_float_word(ft) {
			sbprintf(out, "%s r = sl_a0; int64_t old; memcpy(&old, &r->%s, sizeof old); memcpy(&r->%s, &sl_a1, sizeof old); return old; ", ct.name, field, field)
		} else if w := lab_wrapped_option(ft); w != nil {
			sbprintf(out, "%s r = sl_a0; %s old = r->%s; r->%s = (%s){{.tag = sl_a1 == NULL, .as.v_f_Some.sl_p0 = sl_a1}}; return old.tag ? NULL : old.as.v_f_Some.sl_p0; ", ct.name, ctype(w).name, field, field, ctype(w).name)
		} else {
			sbprintf(out, "%s r = sl_a0; %s old = r->%s; r->%s = sl_a1; return old; ", ct.name, field_ctype(shape.type, f.type).name, field, field)
		}
	case .OptionStoreRef, .OptionStoreInterface:
		f := shape.type.info.fields[shape.index]
		t := subst(f.type, shape.type.info.params, shape.type.args)
		place := field_place(tprintf("((%s)sl_a0)", ctype(shape.type).name), shape.type, f.name)
		sbprintf(out, "%s old = %s; ", ctype(t).name, place)
		if shape.op == .OptionStoreInterface {
			item := t.args[0]
			bx := lab_result_box(item)
			sbprintf(out, "%s = (%s){{.tag = sl_a1 == NULL}}; if (sl_a1) {{ %s *b = (%s *)sl_a1; %s.as.v_f_Some.sl_p0 = b->v; ",
			         place, ctype(t).name, bx.held, bx.held, place)
			lab_retain_held(out, ctype(item), tprintf("%s.as.v_f_Some.sl_p0", place))
			strings.write_string(out, "sl_release(sl_a1); } ")
			strings.write_string(out, release_of(ctype(t), "old"))
			strings.write_string(out, "return 0; ")
		} else {
			sbprintf(out, "%s.tag = sl_a1 == NULL; if (sl_a1) %s.as.v_f_Some.sl_p0 = sl_a1; ", place, place)
			strings.write_string(out, "if (old.tag == 0) sl_release(old.as.v_f_Some.sl_p0); return 0; ")
		}
	case .OptionStoreHeld:
		f := shape.type.info.fields[shape.index]
		t := subst(f.type, shape.type.info.params, shape.type.args)
		place := field_place(tprintf("((%s)sl_a0)", ctype(shape.type).name), shape.type, f.name)
		box := lab_result_box(t)
		sbprintf(out, "%s old = %s; ", ctype(t).name, place)
		sbprintf(out, "%s *b = (%s *)sl_a1; ", box.held, box.held)
		sbprintf(out, "%s = b->v; ", place)
		strings.write_string(out, retain_of(ctype(t), place))
		strings.write_string(out, release_of(ctype(t), "old"))
		strings.write_string(out, "return 0; ")
	case .OptionStorePair:
		f := shape.type.info.fields[shape.index]
		place := field_place(tprintf("((%s)sl_a0)", ctype(shape.type).name), shape.type, f.name)
		sbprintf(out, "%s.tag = !sl_a2; if (sl_a2) %s.as.v_f_Some.sl_p0 = sl_a1; return 0; ", place, place)
	}
}

Gen_Error :: struct {
	file:    ^Source_File,
	pos:     Pos,
	end:     int,
	message: string,
	taker:   Related, // where a type took the default this was found in, made for it: see `default_taker`
}

@(private = "file")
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
@(private = "file")
say_gen_errors :: proc() {
	for e in g.errors {
		d := report(e.file, e.pos, e.end, e.message)
		if e.taker.label != "" do relate_taker(d, e.file, e.taker)
	}
	clear(&g.errors)
}

// What's wrong in code made for one type is said where the code is written, which for an interface's default is the interface's file: the
// same for every type that takes it, and possibly a library's. So an error found while a default is made for a type, or in what that asked
// for, also points at where the type took the default: its declaration, or the interface's list.
note_default_taker :: proc(d: ^Diagnostic, file: ^Source_File) {
	if d == nil do return
	if taker := default_taker(); taker.label != "" do relate_taker(d, file, taker)
}

// Points a diagnostic in `file` at where a type took a default, which `default_taker` found.
relate_taker :: proc(d: ^Diagnostic, file: ^Source_File, taker: Related) {
	if d == nil do return
	for r in d.related do if r.pos.offset == taker.pos.offset && r.label == taker.label do return
	relate(d, taker.pos, taker.end, taker.label, taker.file != file ? taker.file : nil)
}

// Where the type that a default is being made for, or what it asked for, took the default: its declaration, or the interface's list, with
// the file that's in. An empty label when nothing being made is a default.
default_taker :: proc() -> Related {return default_taker_of(gf.emitting)}

// The same for `inst` and what asked for it.
default_taker_of :: proc(inst: ^Instance) -> Related {
	for by := inst; by != nil; by = by.asked_by {
		given := by.f
		if given == nil || given.default_of == nil || len(by.to) == 0 do continue
		taker := prune(by.to[0])
		if taker.kind != .Named && taker.kind != .Prim && taker.kind != .Variant do return {}
		of := given.default_of
		label := fmt.aprintf("made for `%s`, which takes `%s` from `%s` here", type_name(taker), given.name, of.name)
		if of.iface_decl != nil && len(of.listed) == len(of.iface_decl.listed) {
			for listed, i in of.listed {
				if prune(listed).info != taker.info do continue
				at := of.iface_decl.listed[i]
				return Related{at.pos, at.end, label, of.pkg != nil ? of.pkg.file : nil}
			}
		}
		info := taker.info
		if info == nil || info.type_decl == nil || info.pkg == nil || info.pkg.file == nil do return {}
		return Related{info.pos, info.end, label, info.pkg.file}
	}
	return {}
}

// Where in the program's own code what's being generated was asked for: the call that made this instance, or the call that made the one
// that asked for it, and so on, past the prelude and libraries. The start of the file when there's none, as for `main` itself.
nearest_users_place :: proc() -> (file: ^Source_File, pos: Pos, end: int) {return users_place_of(gf.file, gf.at, gf.emitting)}

// The same for `at`, in `file`, in what's being made for `inst`.
users_place_of :: proc(file: ^Source_File, at: ^Expr, inst: ^Instance) -> (^Source_File, Pos, int) {
	if at != nil && is_users(file) do return file, at.pos, at.end
	for by := inst; by != nil; by = by.asked_by {
		if is_users(by.asked_in) && by.asked_end > 0 do return by.asked_in, by.asked_at, by.asked_end
	}
	if inst != nil && inst.f.decl != nil && inst.f.pkg != nil && is_users(inst.f.pkg.file) do return inst.f.pkg.file, inst.f.decl.pos, inst.f.decl.pos.offset + len(inst.f.name)
	return file, Pos{0, 1, 1}, 1
}

// How an object that's never counted or freed starts.
@(private = "file")
IMMORTAL_HEADER :: "{{{1, SL_IMMORTAL}}, NULL}"

// A local's name, such as `sl_t12`: `sl_`, the prefix and then `next_id`, in one allocation and without a format. The `sl_` is so no C library's
// name, as `u32` or `p256`, is ever one of them, where a local would hide it: see GENERATED_NUMBERED. dbui's `check` makes more than 80,000.
@(private = "file")
local_name :: proc(prefix: string) -> string {
	n := next_id()
	if prefix == "t" && n < len(g.temp_names) {
		if g.temp_names[n] == "" do g.temp_names[n] = numbered_local(prefix, n)
		return g.temp_names[n]
	}
	if prefix == "v" && n < len(g.local_names) {
		if g.local_names[n] == "" do g.local_names[n] = numbered_local(prefix, n)
		return g.local_names[n]
	}
	return numbered_local(prefix, n)
}

@(private = "file")
numbered_local :: proc(prefix: string, id: int) -> string {
	n := id
	digits: [20]u8
	i := len(digits)
	for {
		i -= 1
		digits[i] = u8('0' + n % 10)
		n /= 10
		if n == 0 do break
	}
	return strings.concatenate({"sl_", prefix, string(digits[i:])})
}

// A number for a local, counted per function, so a function's C doesn't depend on any other.
@(private = "file")
next_id :: proc() -> int {
	if gf.fc != nil {
		gf.fc.next_local += 1
		return gf.fc.next_local
	}
	g.next_id += 1
	return g.next_id
}

// A number for something the whole program shares, from what it is (its package, declaration and type arguments, or its text) rather than
// from when it was first needed, so an edit elsewhere doesn't rename it and unchanged code gives the same C. On a collision, whichever came
// first keeps the number. `identity` starts with the kind of thing it is, so a type and a literal can't collide. Two are the same only if their
// text is, as closures, drops and the rest are merged by it: two with the same hash and different text would otherwise run each other's code.
@(private = "file")
stable_id :: proc(identity: string) -> int {
	s := g.lab_saving
	if s == nil || !s.on || s.depth != 0 do return stable_id_in(identity, &g.ids_taken)
	was := lab_ask_begin(&g)
	id := stable_id_in(identity, &g.ids_taken)
	lab_ask_end(&g, was)
	lab_ask_id(&g, identity, id)
	return id
}

@(private = "file")
stable_id_in :: proc(identity: string, taken_ids: ^map[int]Taken_Id) -> int {
	whole := hash.fnv64a(transmute([]u8)identity)
	if stable_id_hash_bits < 64 do whole &= (u64(1) << stable_id_hash_bits) - 1
	id := int(whole % 100_000_000)
	for {
		taken, ok := taken_ids^[id]
		if !ok {
			// A helper built off the main thread only finds an id that's taken already: see lab_ir_helpers. One it would take is
			// a number nothing else has; it's built again.
			if !lab_ir_may_write() do return 100_000_000 + id
			taken_ids^[id] = {whole, strings.clone(identity)}
			if id != int(whole % 100_000_000) do g.shifted_ids += (whole ~ u64(id)) * 0x9E3779B97F4A7C15
			return id
		}
		if taken.hash == whole && taken.identity == identity do return id
		id = (id + 1) % 100_000_000
	}
}

// What a number from `stable_id` was given to.
Taken_Id :: struct {
	hash:     u64,
	identity: string,
}

// For a test, which makes it fewer so that things whose text differs have the same hash.
stable_id_hash_bits: uint = 64

// The same for data, from its contents. Identical data seen again gets the next number, as they're separate objects.
@(private = "file")
content_id :: proc(kind, text: string) -> int {
	if g.no_text {
		// Nothing outside the pass uses these names. Repeated data needn't probe for the next free name either.
		g.next_id += 1
		return g.next_id
	}
	for n := 0;; n += 1 {
		identity := tprintf("%s %s #%d", kind, text, n)
		whole := hash.fnv64a(transmute([]u8)identity)
		if whole in g.contents do continue
		g.contents[whole] = true
		return stable_id(identity)
	}
}

// A strict build's name for an instance: `fn_` and a 64-bit hash, in base 62, of what it's made of, as the C names one (see
// `find_instance`), so that an edit elsewhere leaves it, and every call to it, as it was. The pieces are `instance_identity`'s, which
// `--since` keys a function by, and which function types are in each type argument, as `find_instance`'s key has them, which the identity
// leaves out. They're hashed together, with no string made of them, as a build names every instance and only `--since` asks for
// identities. The hash is 128 bits: the low half names it and the high half tells it apart. Two made of the same pieces, as two
// generated in one place are, go in the order they're made. Two that only share the low half, which a program with a few thousand
// instances has about once in 10^12, are told apart by the high half: the second one found takes the next name its own high half gives.
@(private = "file")
instance_id :: proc(f: ^Fn_Info, concrete: []^Type, key: string, log: ^Lab_Fn_Log = nil, id: ^[2]u64 = nil) -> string {
	buf: [256]u8
	pieces := strings.builder_from_bytes(buf[:])
	if f.library == "prelude" {
		strings.write_string(&pieces, "prelude:")
	} else if f.library != "" {
		strings.write_string(&pieces, f.library)
		strings.write_string(&pieces, ":std")
	} else {
		if f.pkg != nil do strings.write_string(&pieces, f.pkg.path)
		strings.write_byte(&pieces, ':')
	}
	strings.write_string(&pieces, f.owner != nil ? f.owner.name : f.default_of != nil ? f.default_of.name : "")
	strings.write_byte(&pieces, '.')
	strings.write_string(&pieces, f.name)
	// `find_instance`'s key after the template's address: each type's key and part, then which function types are in them.
	if len(concrete) > 0 do strings.write_string(&pieces, key[strings.index_any(key, ",;"):])
	if had, apart := grew_params(f); had > 0 && len(f.params) > had do strings.write_string(&pieces, apart)
	strings.write_string(&pieces, given_apart(f, concrete))
	text := strings.to_string(pieces)
	if len(text) == len(buf) {
		// It didn't fit: the same again, on the heap.
		whole := strings.builder_make(context.temp_allocator)
		if f.library == "prelude" {
			strings.write_string(&whole, "prelude:")
		} else if f.library != "" {
			strings.write_string(&whole, f.library)
			strings.write_string(&whole, ":std")
		} else {
			if f.pkg != nil do strings.write_string(&whole, f.pkg.path)
			strings.write_byte(&whole, ':')
		}
		strings.write_string(&whole, f.owner != nil ? f.owner.name : f.default_of != nil ? f.default_of.name : "")
		strings.write_byte(&whole, '.')
		strings.write_string(&whole, f.name)
		if len(concrete) > 0 do strings.write_string(&whole, key[strings.index_any(key, ",;"):])
		if had, apart := grew_params(f); had > 0 && len(f.params) > had do strings.write_string(&whole, apart)
		strings.write_string(&whole, given_apart(f, concrete))
		text = strings.to_string(whole)
	}
	both := xxhash.XXH3_128(transmute([]u8)text)
	name, apart := u64(both), u64(both >> 64)
	if stable_id_hash_bits < 64 do name &= (u64(1) << stable_id_hash_bits) - 1
	for {
		was, taken := g.instance_ids[name]
		// While a function's lowering is logged, the names its new instances took are in the log until it's published.
		if !taken && log != nil do was, taken = lab_log_instance_id(log, name)
		if !taken do break
		// The same pieces again go to the next name; another instance with this name goes to the next its own high half gives.
		name = was == apart ? (name ~ 1) * 0x9E3779B97F4A7C15 : (name ~ apart) * 0x9E3779B97F4A7C15
	}
	if log != nil do id^ = {name, apart}
	else do g.instance_ids[name] = apart
	digits: [11]u8
	return strings.concatenate({"fn_", name_digits(&digits, name)})
}

// `x` in base 62, in `digits`: 11 at most for 64 bits. The digits are letters and numbers only, so a name made of them never has a `_`
// that a fixed name's prefix, as `fn_box_new_`, ends with.
name_digits :: proc(digits: ^[11]u8, x: u64) -> string {
	letters := "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
	x, at := x, len(digits)
	for {
		at -= 1
		digits[at] = letters[x % 62]
		x /= 62
		if x == 0 do break
	}
	return string(digits[at:])
}

@(private = "file")
unsupported :: proc(pos: Pos, end: int, what: string) {
	report(gf.file, pos, end, tprintf("the code generator doesn't support %s yet", what))
}

@(private = "file")
w :: proc(format: string, args: ..any) {
	// `check` generates only for its messages, and nothing reads a function's body back.
	if g.no_text do return
	sbprintf(&gf.fc.b, format, ..args)
	strings.write_byte(&gf.fc.b, '\n')
}

// Late lowering needs the ordinary walk (including moves, lending, defers
// and discovery order), but usually throws away its C. Keep just the
// operands of common lines until we know we need the fallback. Names and
// initializers already live through emit_instance; never keep w's `any`
// arguments or references into the frame stack. Cap scratch per drain so
// one large function can't turn a short line into unbounded extra storage.
@(private = "file")
Lab_C_Text :: struct {
	lines: [dynamic]struct {
		at: int,
		kind: enum u8 {Init, Parts, Call},
		argc: i32,
		type, name, value: string, // for Parts: prefix, operand, suffix
	},
	args: [dynamic]string, // in Call order, independently capped at LAB_TEXT_LIMIT
	bytes: int,
}

@(private = "file")
LAB_TEXT_LIMIT :: 4096

@(private = "file")
write_init :: proc(type, name, value: string) {
	if text := gf.fc.lab_text; text != nil && len(text.lines) < LAB_TEXT_LIMIT {
		append(&text.lines, {strings.builder_len(gf.fc.b), .Init, 0, type, name, value})
		text.bytes += len(type) + len(name) + len(value) + len("  = ;\n")
		return
	}
	w("%s %s = %s;", type, name, value)
}

@(private = "file")
write_parts :: proc(prefix, operand, suffix: string) {
	if g.no_text do return
	if text := gf.fc.lab_text; text != nil && len(text.lines) < LAB_TEXT_LIMIT {
		append(&text.lines, {strings.builder_len(gf.fc.b), .Parts, 0, prefix, operand, suffix})
		text.bytes += len(prefix) + len(operand) + len(suffix)
		return
	}
	strings.write_string(&gf.fc.b, prefix)
	strings.write_string(&gf.fc.b, operand)
	strings.write_string(&gf.fc.b, suffix)
}

@(private = "file")
write_release :: proc(local: Local) {
	ct := local.ct
	if !ct.rc do return
	if ct.heap && ct.drop == "" {
		write_parts("sl_release(", local.name, ");\n")
		return
	}
	if rel := release_of(ct, local.name); rel != "" do w("%s", rel)
}

@(private = "file")
write_zero_return :: proc(ct: ^C_Type) {
	if ct.zero == "{0}" do write_parts("return (", ct.name, "){0};\n")
	else do write_parts("return ", ct.zero, ";\n")
}

// A direct call is often the entire initializer. Copy its operands out of
// finish_call's stack buffer, in order, without building the expression.
@(private = "file")
new_call_temp :: proc(ct: ^C_Type, callee: string, args: []string, discard := false) -> string {
	if discard_temps() do return "temp" // as in new_temp, before making the call text
	text := gf.fc.lab_text
	if text == nil || len(text.lines) >= LAB_TEXT_LIMIT || len(text.args) + len(args) > LAB_TEXT_LIMIT {
		if discard {
			next_id() // preserve the numbering of subsequent lambdas and panic sites
			w("%s;", call_text(callee, args))
			return "0"
		}
		return new_temp(ct, call_text(callee, args))
	}
	name := local_name("t")
	append(&text.lines, {strings.builder_len(gf.fc.b), .Call, i32(len(args)), ct.name, discard ? "" : name, callee})
	append(&text.args, ..args)
	text.bytes += len(callee) + len("();\n") + max(len(args) - 1, 0) * len(", ")
	for arg in args do text.bytes += len(arg)
	if discard do return "0"
	text.bytes += len(ct.name) + len(name) + len("  = ")
	pend(name, ct)
	return name
}

@(private = "file")
call_text :: proc(callee: string, args: []string) -> string {
	call := strings.builder_make(context.temp_allocator)
	sbprintf(&call, "%s(", callee)
	for a, i in args {
		if i > 0 do strings.write_string(&call, ", ")
		strings.write_string(&call, a)
	}
	strings.write_string(&call, ")")
	return strings.to_string(call)
}

@(private = "file")
lab_finish_text :: proc() {
	ctx := gf.fc
	text := ctx.lab_text
	if text == nil || len(text.lines) == 0 do return
	ctx.lab_text = nil
	body := strings.to_string(ctx.b)
	ctx.b = strings.builder_make(0, len(body) + text.bytes)
	start, arg := 0, 0
	for line in text.lines {
		strings.write_string(&ctx.b, body[start:line.at])
		switch line.kind {
		case .Parts:
			write_parts(line.type, line.name, line.value)
		case .Init:
			write_init(line.type, line.name, line.value)
		case .Call:
			end := arg + int(line.argc)
			call := call_text(line.value, text.args[arg:end])
			if line.name == "" do w("%s;", call)
			else do write_init(line.type, line.name, call)
			arg = end
		}
		start = line.at
	}
	strings.write_string(&ctx.b, body[start:])
	assert(arg == len(text.args) && strings.builder_len(ctx.b) == len(body) + text.bytes)
}

// A type with every unknown settled and every generic replaced, ready to name. Returns the one copy `intern` keeps, unless a generic's
// parameter got through, which is a bug `ctype` reports.
canon :: #force_inline proc(t: ^Type) -> ^Type {
	if t != nil && is_interned(t) do return t
	return canon_in(t, nil, nil)
}

// `canon(subst(t, from, to))` in one walk, making nothing new for a type seen before.
canon_in :: proc(t: ^Type, from, to: []^Type) -> ^Type {
	t := prune(t)
	if t == nil do return intern(t_void^)
	if is_interned(t) do return t // which has nothing left to replace
	// These leaves need neither substitutions nor a walk of their shape.
	// Only reuse this pass's interned copy, with the same identity as in
	// same_shape. A collision just goes back through the full table.
	if t.kind == .Prim {
		tc := type_caches()
		if p := tc.prim_types[t.prim]; p != nil && p.info == t.info do return p
		p := intern(t^)
		if lab_ir_keeps() do tc.prim_types[t.prim] = p
		return p
	}
	if t.kind == .Named && len(t.args) == 0 && t.info.database == nil {
		tc := type_caches()
		slot := (uintptr(t.info) >> 4) % len(tc.named_leaves)
		if p := tc.named_leaves[slot]; p != nil && p.info == t.info do return p
		p := intern(t^)
		if lab_ir_keeps() do tc.named_leaves[slot] = p
		return p
	}
	return canon_other(t, from, to)
}

@(private = "file")
canon_other :: #force_no_inline proc(t: ^Type, from, to: []^Type) -> ^Type {
	#partial switch t.kind {
	case .Param:
		for f, i in from {
			if f == t do return canon(to[i])
		}
		return t
	case .Var:
		#partial switch t.literal {
		case .Int: return canon(t_int)
		case .Float: return canon(t_float)
		}
		return intern(t_void^)
	case .Poison, .Never, .Void:
		return intern(t^)
	case .Named, .Variant:
		// `Orders` from `schema Orders "..."` is its engine's `Db`: once checked, that's all a connection is.
		if t.kind == .Named && t.info.database != nil do return intern(Type{kind = .Named, info = t.info.database})
		if len(t.args) == 0 do return intern(t^)
		buf: [8]^Type
		args := len(t.args) <= len(buf) ? buf[:len(t.args)] : make([]^Type, len(t.args), context.temp_allocator)
		all := true
		for a, i in t.args {
			args[i] = canon_in(a, from, to)
			all = all && is_interned(args[i])
		}
		// Defaults in particular reach the same Option<T> many times in
		// both discovery and generation. Compare only after substitution.
		if all && t.kind == .Named && len(args) == 1 {
			tc := type_caches()
			slot := ((uintptr(t.info) >> 4) ~ uintptr(args[0].canon_id)) % len(tc.named_single)
			if p := tc.named_single[slot]; p != nil && p.info == t.info && p.args[0] == args[0] do return p
			shape := t^
			shape.args = args
			p := intern(shape)
			if lab_ir_keeps() do tc.named_single[slot] = p
			return p
		}
		shape := t^
		shape.args = args
		if all do return intern(shape)
		out := type_clone(shape)
		out.args = slice.clone(args)
		return out
	case .Fn:
		buf: [8]^Type
		params := len(t.params) <= len(buf) ? buf[:len(t.params)] : make([]^Type, len(t.params), context.temp_allocator)
		all := true
		for a, i in t.params {
			params[i] = canon_in(a, from, to)
			all = all && is_interned(params[i])
		}
		shape := t^
		shape.params = params
		shape.ret = canon_in(t.ret, from, to)
		if all && is_interned(shape.ret) do return intern(shape)
		out := type_clone(shape)
		out.params = slice.clone(params)
		return out
	case .Set:
		// What a parameter stands for can be a union itself, which `prune` flattens into this one.
		if len(from) > 0 do return canon(subst(t, from, to))
		// `Order.Draft | Order.Paid` is just an `Order` in memory, so members are distinct only by layout.
		// Most sets have only two members. As with arguments above, intern
		// copies the final slice. Keep the first representative of each
		// layout key, including when two different variants share it.
		buf: [8]^Type
		keys: [len(buf)]string
		members := buf[:]
		large := len(type_members(t)) > len(buf)
		seen: map[string]bool
		if large {
			members = make([]^Type, len(type_members(t)), context.temp_allocator)
			seen = make(map[string]bool, context.temp_allocator)
		}
		n := 0
		all := true
		for m in type_members(t) {
			c_m := canon(m)
			if c_m.kind == .Variant do c_m = parent_of(c_m)
			if c_m.kind == .Void do continue // a generic's `E` that nothing ever settled
			k := type_key(c_m)
			if large {
				if k in seen do continue
				seen[k] = true
			} else {
				if slice.contains(keys[:n], k) do continue
				keys[n] = k
			}
			members[n] = c_m
			n += 1
			all = all && is_interned(c_m)
		}
		if n == 0 do return intern(t_void^)
		if n == 1 do return members[0]
		if large {
			slice.sort_by(members[:n], proc(a, b: ^Type) -> bool {return type_key(a) < type_key(b)})
		} else {
			// We already have the keys for these few members.
			for i in 1 ..< n {
				for j := i; j > 0 && keys[j] < keys[j-1]; j -= 1 {
					keys[j], keys[j-1] = keys[j-1], keys[j]
					members[j], members[j-1] = members[j-1], members[j]
				}
			}
		}
		// intern copies the extra and its members only on a miss.
		shape := t^
		extra := Type_Extra{members = members[:n]}
		shape.extra = &extra
		if all do return intern(shape)
		out := type_clone(shape)
		out.extra.members = slice.clone(members[:n])
		return out
	}
	return t
}

// Whether this is the one copy of a concrete type that `intern` keeps. A copy of it isn't, though it has the same number, nor is one kept by an earlier pass.
is_interned :: #force_inline proc(t: ^Type) -> bool {
	id := int(t.canon_id)
	return id != 0 && id <= len(g.interned) && g.interned[id - 1] == t
}

// The one copy of a concrete type of this shape, whose parts are each the one copy of theirs, so a type's key and C type are each worked out
// once. `shape`'s parts can be temporary, as they're copied the first time. Two differ by what `type_key` and their C read: a `fn`'s
// `mutable` counts, and what it captured, which is only for the checker's messages, doesn't. So does whether a variant is meant, which the
// same C type can be either way, as what it's handed to sees its union only when it isn't (see `widen_handed`).
@(private = "file")
intern :: proc(shape: Type) -> ^Type {
	mix :: #force_inline proc(h: u64, v: u64) -> u64 {return (h ~ v) * 0x100000001b3}
	ids :: proc(h: u64, types: []^Type) -> u64 {
		h := mix(h, u64(len(types)))
		for t in types do h = mix(h, u64(t.canon_id))
		return h
	}
	h := mix(0xcbf29ce484222325, u64(shape.kind))
	#partial switch shape.kind {
	case .Prim: h = mix(mix(h, u64(shape.prim)), u64(uintptr(shape.info)))
	case .Named: h = ids(mix(h, u64(uintptr(shape.info))), shape.args)
	case .Variant: h = ids(mix(mix(mix(h, u64(uintptr(shape.info))), u64(shape.variant)), shape.taken_apart ? 1 : 0), shape.args)
	case .Fn: h = mix(ids(mix(h, u64(shape.mutable)), shape.params), u64(shape.ret.canon_id))
	case .Set: h = ids(h, shape.extra.members)
	}
	// Repeated specializations often alternate between a few layouts.
	// Keep only intern's own copies, never the caller's temporary shape.
	tc := type_caches()
	slot := (h ~ (h >> 32)) % len(tc.recent_shapes)
	if p := tc.recent_shapes[slot]; p != nil && same_shape(p, shape) do return p
	for {
		id, taken := g.intern_slots[h]
		if !taken do break
		if p := g.interned[id - 1]; same_shape(p, shape) {
			if lab_ir_keeps() do tc.recent_shapes[slot] = p
			return p
		}
		h += 1
	}
	out := type_clone(shape)
	// A helper built off the main thread interns nothing: what it's given is a copy no one else has, and it's built again in order.
	keep := lab_ir_may_write()
	#partial switch shape.kind {
	case .Named, .Variant: out.args = len(shape.args) > 0 ? slice.clone(shape.args) : nil
	case .Fn: out.params = slice.clone(shape.params)
	case .Set: out.extra.members = slice.clone(shape.extra.members)
	}
	if !keep do return out
	append(&g.interned, out)
	append(&g.interned_keys, "")
	append(&g.ctype_of, nil)
	append(&g.lab_ir_ids, Lab_IR_Id{})
	out.canon_id = u32(len(g.interned))
	g.intern_slots[h] = out.canon_id
	tc.recent_shapes[slot] = out
	return out
}

@(private = "file")
same_shape :: proc(a: ^Type, b: Type) -> bool {
	same :: proc(x, y: []^Type) -> bool {
		if len(x) != len(y) do return false
		for t, i in x {
			if t != y[i] do return false
		}
		return true
	}
	if a.kind != b.kind do return false
	#partial switch a.kind {
	case .Prim: return a.prim == b.prim && a.info == b.info
	case .Named: return a.info == b.info && same(a.args, b.args)
	case .Variant: return a.info == b.info && a.variant == b.variant && a.taken_apart == b.taken_apart && same(a.args, b.args)
	case .Fn: return a.mutable == b.mutable && a.ret == b.ret && same(a.params, b.params)
	case .Set: return same(type_members(a), b.extra.members)
	}
	return true
}

parent_of :: proc(t: ^Type) -> ^Type {
	if is_interned(t) do return intern(Type{kind = .Named, info = t.info, args = t.args})
	out := new(Type)
	out.kind, out.info, out.args = .Named, t.info, t.args
	return out
}

@(private = "file")
mono :: proc(t: ^Type) -> ^Type {
	if gf.fc == nil do return canon(t)
	return canon_in(t, gf.fc.from, gf.fc.to)
}

@(private = "file")
unique_type_name :: proc(info: ^Named_Info) -> string {
	// A prelude type that only a library's import names, as `Html` or `shape`'s `Limit`, goes by that library's key where the program has a type of its own
	// called the same: `std/html`, as a library's package is keyed, and never a package of the program's called `html`, which has a type of that name too.
	if info.is_prelude && c.root != nil && info.name in c.root.types && needs_import(info) do return tprintf("%s%s:%s", STD, prelude_library(info.name), info.name)
	if info.pkg == nil || info.pkg == c.root || info.is_prelude do return info.name
	return tprintf("%s:%s", package_key(info.pkg), info.name)
}

type_key :: proc(t: ^Type) -> string {
	t := prune(t)
	if t == nil do return "void"
	// The one copy of a concrete type keeps its key, as it's asked for often.
	if is_interned(t) {
		if key := g.interned_keys[t.canon_id - 1]; key != "" do return key
		if !lab_ir_keeps() do return type_key_of(t)
		key := strings.clone(type_key_of(t))
		g.interned_keys[t.canon_id - 1] = key
		return key
	}
	return type_key_of(t)
}

@(private = "file")
type_key_of :: proc(t: ^Type) -> string {
	switch t.kind {
	case .Poison, .Never, .Void:
		return "void"
	case .Prim:
		return t.prim == .Decimal ? "decimal.Decimal" : t.info.name // as a program can have a type of its own called `Decimal`
	case .Var:
		#partial switch t.literal {
		case .Int: return "int"
		case .Float: return "float"
		}
		return "void"
	case .Param:
		return tprintf("<%s>", t.name)
	case .Fn:
		return "fn"
	case .Named, .Variant:
		if len(t.args) == 0 do return unique_type_name(t.info)
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, unique_type_name(t.info))
		strings.write_byte(&b, '<')
		for a, i in t.args {
			if i > 0 do strings.write_byte(&b, ',')
			strings.write_string(&b, type_key(a))
		}
		strings.write_byte(&b, '>')
		return strings.to_string(b)
	case .Set:
		b := strings.builder_make(context.temp_allocator)
		for m, i in type_members(t) {
			if i > 0 do strings.write_byte(&b, '|')
			strings.write_string(&b, type_key(m))
		}
		return strings.to_string(b)
	}
	return "?"
}

is_by_value_union :: proc(info: ^Named_Info) -> bool {return info == option_info || info == result_info}

// A union whose variants hold nothing, as `type Color = | Red | Blue`. Each of its values is one immortal object, made once (see `gen_unit`), so
// it's never counted: keeping one, or letting it go, does nothing.
@(private = "file")
is_enum :: proc(info: ^Named_Info) -> bool {
	if info.kind != .Union || is_by_value_union(info) do return false
	for v in info.variants do if len(v.fields) > 0 || len(v.payload) > 0 do return false
	return true
}

is_list :: proc(info: ^Named_Info) -> bool {return info.is_prelude && (info.name == "List" || info.name == "MutList")}

is_table :: proc(info: ^Named_Info) -> bool {return info.is_prelude && (info.name == "Map" || info.name == "MutMap" || info.name == "Set" || info.name == "MutSet")}

// A name as C can have it, after `f_`. Each `_` written starts an escape, so no two names are written alike: `$` is `__`, as in the
// compiler's `$marshal`, a `_` of the name's own is `_u`, and a byte past ASCII is `_` and two hex digits, as `é` is `_c3_a9`. So a
// program's `$x` is `f__u_ux`, never the compiler's `$x`, and its `_c3_a9` is never `é`. `u` isn't a hex digit.
@(private = "file")
c_field :: proc(name: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "f_")
	for i in 0 ..< len(name) {
		ch := name[i]
		if ch == '$' {
			strings.write_string(&b, "__")
		} else if ch == '_' {
			strings.write_string(&b, "_u")
		} else if ch < 0x80 {
			strings.write_byte(&b, ch)
		} else {
			sbprintf(&b, "_%02x", ch)
		}
	}
	return strings.clone(strings.to_string(b))
}

@(private = "file")
PRIM_NAMES := [Prim]string {
	.Int    = "int64_t",
	.I8     = "int8_t",
	.I16    = "int16_t",
	.I32    = "int32_t",
	.I64    = "int64_t",
	.U8     = "uint8_t",
	.U16    = "uint16_t",
	.U32    = "uint32_t",
	.U64    = "uint64_t",
	.Float  = "double",
	.F32    = "float",
	.Bool   = "bool",
	.String = "SlString *",
	.Char   = "uint32_t",
	.Decimal = "SlDecimal",
}

// The C type for a concrete type, defining it on first use.
@(private = "file")
ctype :: proc(t: ^Type, from: []^Type = nil, to: []^Type = nil) -> ^C_Type {
	if g.ir_only != nil {
		// This is a hard boundary. A placeholder layout would let callers
		// continue into the text generator with incomplete type details.
		fmt.eprintln(backend_problem("IR-only build", tprintf("unsupported: operation requires a C layout for %s", type_name(t))))
		os.exit(1)
	}
	// Calls and bindings usually have an instance's concrete type already.
	// A variant still needs its parent, and prune can flatten a set.
	if t != nil && t.kind != .Variant && t.kind != .Set && is_interned(t) {
		if found := g.ctype_of[t.canon_id - 1]; found != nil do return found
	}
	return ctype_of_shape(t, from, to)
}

@(private = "file")
ctype_of_shape :: proc(t: ^Type, from, to: []^Type) -> ^C_Type {
	t := canon_in(t, from, to)
	if t.kind == .Variant do t = parent_of(t)
	interned := is_interned(t)
	if interned {
		if found := g.ctype_of[t.canon_id - 1]; found != nil do return found
	}
	key := type_key(t)
	if existing, ok := g.ctypes[key]; ok {
		if interned do g.ctype_of[t.canon_id - 1] = existing
		return existing
	}

	// Distinct and opaque types are their base in memory.
	if t.kind == .Named && t.info.kind == .Distinct && t.info.base != nil {
		base := ctype(t.info.base, t.info.params, t.args)
		g.ctypes[key] = base
		if interned do g.ctype_of[t.canon_id - 1] = base
		return base
	}

	ct := new(C_Type)
	ct.key = strings.clone(key)
	ct.type = t
	ct.id = stable_id(tprintf("type %s", key))
	ct.zero = "{0}"
	g.ctypes[ct.key] = ct
	if interned do g.ctype_of[t.canon_id - 1] = ct

	if grows_without_end(t) {
		ct.name = "SlUnit"
		ct.zero = "0"
		return ct
	}

	#partial switch t.kind {
	case .Void, .Never, .Poison, .Var:
		ct.name = "SlUnit"
		ct.zero = "0"
	case .Prim:
		ct.name = PRIM_NAMES[t.prim]
		ct.rc = t.prim == .String
		ct.heap = ct.rc
		ct.zero = ct.rc ? "NULL" : (t.prim == .Bool ? "false" : "0")
		if t.prim == .Decimal {
			// Two words, and counted only in its heap form, which `sl_dec_retain` and the rest look for: see `is_decimal_ct`.
			ct.rc = true
			ct.zero = "{0}"
			g.uses_decimal = true
		}
	case .Fn:
		ct.name = "SlClosure *"
		ct.rc, ct.heap = true, true
		ct.zero = "NULL"
	case .Param:
		// Getting here is a bug, and saying where is more use than a crash.
		gen_error(aprintf("the code generator doesn't know what the generic parameter `%s` is here", t.name))
		ct.name = "SlUnit"
		ct.zero = "0"
	case .Set:
		define_set(ct, t)
	case .Named:
		switch t.info.kind {
		case .Prim:
			ct.name = PRIM_NAMES[t.info.self_type.prim]
		case .Interface:
			define_interface(ct, t)
		case .Distinct:
			ct.name = "SlUnit"
			ct.zero = "0"
		case .Foreign:
			ct.name = "void *"
			ct.zero = "NULL"
			if t.info.drops != nil do define_handle(ct, t)
		case .Record, .Union:
			switch {
			case t.info.is_prelude && t.info.name == "Scope": define_scope(ct)
			case t.info.is_prelude && t.info.name == "Channel": define_channel(ct, t)
			case is_by_value_union(t.info): define_by_value_union(ct, t)
			case is_list(t.info): define_list(ct, t)
			case is_table(t.info): define_table(ct, t)
			case t.info.kind == .Union: define_heap_union(ct, t)
			case: define_record(ct, t)
			}
			note_debug_type(ct, t)
		}
	}
	return ct
}

// What a debugger is told a C type is: its kind, what the source calls it, and a union's variants in the order of their tags.
@(private = "file")
note_debug_type :: proc(ct: ^C_Type, t: ^Type) {
	info := t.info
	if !debug_lines || info.is_prelude && (info.name == "Scope" || info.name == "Channel") do return
	kind := "record"
	switch {
	case is_by_value_union(info): kind = "option"
	case is_list(info): kind = "list"
	case is_table(info): kind = len(t.args) > 1 ? "map" : "set"
	case info.kind == .Union: kind = "union"
	}
	sbprintf(&g.debug_types, "'sl_T%d':('%s','%s'", ct.id, kind, type_name(t))
	if info.kind == .Union && !is_list(info) && !is_table(info) {
		strings.write_string(&g.debug_types, ",[")
		for v in info.variants do sbprintf(&g.debug_types, "'%s',", v.name)
		strings.write_string(&g.debug_types, "]")
	}
	strings.write_string(&g.debug_types, "),\n")
}

// The C type to declare something of this type with. In a build for a debugger, a type of one value (that value in memory) gets a typedef of its
// own, so a debugger can tell a `Duration` from an `int`. The typedefs go before every other type, so they can only name what's declared by then:
// C's own types, and a pointer to a struct.
@(private = "file")
declared_ctype :: proc(type: ^Type) -> string {
	ct := ctype(type)
	if !debug_lines do return ct.name
	t := canon(type)
	if t.kind != .Named || t.info.kind != .Distinct || t.info.base == nil do return ct.name
	key := type_key(t)
	if name, ok := g.debug_distinct[key]; ok do return name
	name := ct.name
	if strings.has_prefix(ct.name, "sl_T") {
		tag := strings.trim_suffix(ct.name, " *")
		if tag != ct.name && strings.contains(string(g.types.buf[:]), tprintf("struct %s {{", tag)) {
			name = aprintf("sl_D%d", stable_id(tprintf("distinct %s", key)))
			sbprintf(&g.debug_typedefs, "typedef struct %s %s;\n", tag, tag)
		}
	} else if ct.name != "SlUnit" {
		name = aprintf("sl_D%d", stable_id(tprintf("distinct %s", key)))
	}
	if name != ct.name {
		sbprintf(&g.debug_typedefs, "typedef %s %s; /* %s */\n", ct.name, name, key)
		sbprintf(&g.debug_types, "'%s':('distinct','%s'),\n", name, type_name(t))
	}
	g.debug_distinct[strings.clone(key)] = name
	return name
}

// An `extern` type with `drops` is a counted object around C's pointer. Its last release closes it, unless it's closed already.
@(private = "file")
define_handle :: proc(ct: ^C_Type, t: ^Type) {
	ct.name = "SlHandle *"
	ct.rc, ct.heap = true, true
	note_extern(t.info.drops)
	// One that C keeps safe from any thread holds nothing counted, so it's only marked, and needs no entry.
	ct.drop_fn = define_drop({
		own = tprintf("%d", ct.id),
		struct_name = "SlHandle",
		body = tprintf("\n  SlHandle *x = (SlHandle *)o;\n  if (x->handle) %s(x->handle);\n", c_fn_name(t.info.drops)),
		share = {struct_name = "SlHandle", refuse = is_shared_handle(t.info) ? "" : share_refuses(type_name(t))},
		layout = "handle",
		closes = c_fn_name(t.info.drops),
	})
}

c_fn_name :: proc(f: ^Fn_Info) -> string {
	return f.decl.c_name != "" ? f.decl.c_name : f.name
}

// A new handle around what C gave back, which this program now has to close.
@(private = "file")
new_handle :: proc(ct: ^C_Type, pointer: string) -> string {
	name := new_temp(ct, tprintf("sl_alloc(sizeof(SlHandle), %s)", ct.drop_fn))
	w("%s->handle = %s;", name, pointer)
	return name
}

is_handle :: proc(t: ^Type) -> bool {
	t := canon(t)
	return t.kind == .Named && t.info.kind == .Foreign && t.info.drops != nil
}

@(private = "file")
field_ctype :: proc(owner: ^Type, type: ^Type) -> ^C_Type {
	return ctype(type, owner.info.params, owner.args)
}

// A string being built. It's not an object, but an early exit in the middle of an interpolation still has to free it.
@(private = "file")
builder_ct := C_Type {
	rc = true,
}

// Everything that holds references gets a retain and a release. Pointers just use the runtime's.
@(private = "file")
retain_of :: proc(ct: ^C_Type, value: string) -> string {
	if !ct.rc || g.no_text do return ""
	if ct.heap do return tprintf("sl_retain(%s);", value)
	if is_decimal_ct(ct) do return tprintf("sl_dec_retain(%s);", value)
	return tprintf("ret_%d(%s);", ct.id, value)
}

@(private = "file")
release_of :: proc(ct: ^C_Type, value: string) -> string {
	if !ct.rc || g.no_text do return ""
	if ct == &builder_ct do return tprintf("sl_b_free(&%s);", value)
	if ct.drop != "" do return tprintf("%s((SlObj *)%s);", ct.drop, value)
	if ct.heap do return tprintf("sl_release(%s);", value)
	if is_decimal_ct(ct) do return tprintf("sl_dec_release(%s);", value)
	return tprintf("rel_%d(%s);", ct.id, value)
}

// A `Decimal`, which is a value of two words that's counted only when it's a pointer to its heap form.
@(private = "file")
is_decimal_ct :: proc(ct: ^C_Type) -> bool {return ct.type != nil && ct.type.kind == .Prim && ct.type.prim == .Decimal}

/*
Drops. Each object's header has the function that releases what it holds before it's freed, and that's all the runtime knows of what kind of object it is.
The table of what can go to another core (see `write_shares`) and the cycle collector's (see "Cycles") are both looked up by it, and nothing else in the
runtime asks. So a kind's drop is made here together with its rows in both, and every allocation names it through what this returns: a type's `drop_fn`,
a box's or a closure's.

Many kinds have the same drop: a list of records and a list of strings, or two closures that each hold one object. Two kinds share one only if the runtime
couldn't tell them apart anyway: the same C, once the kind's own struct and field names are taken out, objects laid out the same, and the same rows in
both tables, down to the name a refusal or a report of a cycle says. A record that holds a `MutList` is refused, and one that holds a `List` of the same
items isn't, so they keep a drop each. `share_` and `trace_` are only reached through those rows, so any two with the same C are one function. A build
for a debugger (`-g`) keeps one of each for each kind, as the linker keeps every function there too, so the type a debugger shows in one is the type
it's for.
*/
Drop_Def :: struct {
	closes: string, // the C that a handle's drop calls, for its IR
	// Only unconditionally released fields, in declaration order, starting
	// immediately after the SlObj or SlClosure header.
	plain_header: int,
	plain_fields: []^C_Type,
	own:         string, // what this kind's C names are made from in a build for a debugger: a type's number, or a box's or a closure's name
	struct_name: string, // the C struct an object of this kind is
	body:        string, // C, the function's between its braces, in terms of `o`
	share:       Share_Def, // its row in the table of what crosses to another core, with `drop` left out
	shape:       Lab_Mem_Shape, // how it's laid out, where that's known without C
	trace:       string, // C: what its `trace_` visits, or nothing if it can't be on a cycle
	label:       string, // C: what a report of a cycle calls it
	root:        bool, // registered with the collector while alive
	// What tells kinds apart where their C is the same: the C names that are this kind's own, which `without_names` takes out, and what each place
	// in its struct holds, as far as that decides where everything is and how big.
	names:       []string, // its fields' and variants' C names, in the order they're declared
	layout:      string,
}

@(private = "file")
define_drop :: proc(d: Drop_Def) -> string {
	if g.no_text do return "drop"
	if g.lab_split_size > 0 && d.shape.kind != .Unknown do g.lab_mem_shapes[strings.clone(d.struct_name)] = lab_mem_keep(d.shape)
	name := strings.concatenate({"drop_", d.own})
	if !debug_lines {
		key := strings.builder_make(context.temp_allocator)
		strings.write_string(&key, "drop")
		kind_layout(&key, d.names, d.layout)
		without_names(&key, d.struct_name, d.names, d.body)
		if d.share.refuse != "" {
			strings.write_string(&key, "\x00refused ")
			strings.write_string(&key, c_string(d.share.refuse))
		} else {
			strings.write_string(&key, "\x00shared ")
			without_names(&key, d.share.struct_name, d.names, share_text(d.share, nil, nil))
		}
		if d.trace != "" {
			strings.write_string(&key, "\x00traced ")
			without_names(&key, d.struct_name, d.names, d.trace)
			strings.write_byte(&key, 0)
			strings.write_string(&key, d.label)
			if d.root do strings.write_string(&key, "\x00root")
		}
		name = aprintf("drop_%d", stable_id(strings.to_string(key)))
		if name in g.drops_made do return name
		g.drops_made[name] = true
	}
	sbprintf(&g.protos, "static void %s(SlObj *o);\n", name)
	start := strings.builder_len(g.funcs)
	sbprintf(&g.funcs, "static void %s(SlObj *o) {{%s}}\n\n", name, d.body)
	if d.closes != "" do if made := lab_con_close(&g, name, d.closes); made != nil do lab_con_cut(start, made.name, made)
	if g.lab_split_size > 0 && !g.lab_in_bridges && !d.root && d.plain_header != 0 {
		if walk, ok := lab_drop_walk(&g, name, d.plain_header, d.plain_fields); ok {
			append(&g.lab_drops, Lab_Pending_Drop{walk, "", {start, strings.builder_len(g.funcs)}})
		}
	}
	if g.lab_split_size > 0 && !g.lab_in_bridges && !debug_lines && d.shape.kind != .Unknown {
		append(&g.lab_mem_drops, Lab_Mem_Pending{name, strings.clone(d.struct_name), lab_mem_keep(d.shape), {start, strings.builder_len(g.funcs)}})
	}
	s := d.share
	s.shape = d.shape.kind == .Unknown ? {} : lab_mem_keep(d.shape)
	s.drop, s.struct_name, s.fields = strings.clone(name), strings.clone(s.struct_name), slice.clone(s.fields)
	s.refuse, s.names, s.layout = strings.clone(s.refuse), slice.clone(d.names), strings.clone(d.layout)
	append(&g.shares, s)
	define_trace(name, d)
	return name
}

// What tells apart two kinds whose C is the same once `without_names` has taken their names out, and so has the same machine code as long as their
// objects are laid out the same: how they're laid out, and which of their names are the same as which, as two variants can each have a field of one name.
@(private = "file")
kind_layout :: proc(b: ^strings.Builder, names: []string, layout: string) {
	strings.write_byte(b, 0)
	strings.write_string(b, layout)
	strings.write_byte(b, 0)
	for name, i in names {
		same := i
		for j in 0 ..< i {
			if names[j] == name {
				same = j
				break
			}
		}
		strings.write_int(b, same)
		strings.write_byte(b, ',')
	}
	strings.write_byte(b, 0)
}

// Writes some C with what's a kind's own taken out: its struct's name, and its fields' and variants' names, each as where it's first declared.
@(private = "file")
without_names :: proc(b: ^strings.Builder, struct_name: string, names: []string, c: string) {
	start := 0
	for i := 0; i < len(c); {
		ch := c[i]
		switch {
		case ch == '_' || ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z' || ch >= '0' && ch <= '9':
			from := i
			for i < len(c) && (c[i] == '_' || c[i] >= 'a' && c[i] <= 'z' || c[i] >= 'A' && c[i] <= 'Z' || c[i] >= '0' && c[i] <= '9') do i += 1
			word := c[from:i]
			if word == struct_name {
				strings.write_string(b, c[start:from])
				strings.write_string(b, "@S")
				start = i
				continue
			}
			at := -1
			// A field's C name starts `f_`, a variant's `v_f_`, and a variant's unnamed value is `sl_p0` and on.
			if word[0] == 'f' || word[0] == 'v' || strings.has_prefix(word, "sl_p") {
				for name, j in names {
					if name == word {
						at = j
						break
					}
				}
			}
			if at >= 0 {
				strings.write_string(b, c[start:from])
				strings.write_byte(b, '@')
				strings.write_int(b, at)
				start = i
			}
		case ch == '"' || ch == '\'':
			// As it is: a label in a report is part of what a kind is.
			i += 1
			for i < len(c) && c[i] != ch {
				if c[i] == '\\' do i += 1
				i += 1
			}
			i = min(i + 1, len(c))
		case:
			i += 1
		}
	}
	strings.write_string(b, c[start:])
}

// A name for a `trace_` or a `share_` with this C, which kinds whose C is the same share.
@(private = "file")
same_c_name :: proc(prefix, struct_name: string, names: []string, layout, c: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, prefix)
	kind_layout(&b, names, layout)
	without_names(&b, struct_name, names, c)
	return aprintf("%s_%d", prefix, stable_id(strings.to_string(b)))
}

// What a place in a struct holds, for `Drop_Def.layout`: any pointer to an object is the same.
@(private = "file")
place_of :: proc(ct: ^C_Type) -> string {
	return ct.heap ? "*" : ct.name
}

// The drop that a new object of this type is made with.
@(private = "file")
drop_of :: proc(ct: ^C_Type) -> string {
	if ct.drop_fn == "" && !g.grew_said do gen_error(aprintf("the code generator made a `%s` before it had a drop", ct.key))
	return ct.drop_fn
}

/*
Cycles. An immutable value can only hold what was made before it, so a cycle has to go through something changed after it was made: a `mutable` object, or a
captured `var`'s box, which only a closure can reach. The runtime's collector never looks at a type whose objects can't be on a cycle, and it costs nothing. One that
can gets a `trace_` beside its `drop_`, and an entry in a table the runtime looks them up in by `drop`. The table is only written out if there's a root: a mutable
type, or a box, that could be on a cycle. Roots are registered while alive, as where trial deletion starts.
*/

// What a value of this type holds, directly. What a closure, an interface or an erased value holds is only known at run time.
@(private = "file")
held_types :: proc(t: ^Type) -> []^Type {
	out := make([dynamic]^Type, context.temp_allocator)
	#partial switch t.kind {
	case .Set:
		append(&out, ..type_members(t))
	case .Named:
		info := t.info
		switch {
		case info.is_prelude && (info.name == "Channel" || info.name == "Scope" || info.name == "Weak"):
		// What's queued in a channel isn't traced, so it counts as held from outside, which can only keep something alive. A `Weak` keeps nothing alive.
		case info.kind == .Distinct:
			if info.base != nil do append(&out, subst(info.base, info.params, t.args))
		case info.is_prelude && info.name == "Atom":
			// It holds its cell as an erased value, which is an `$AtomCell<T>`.
			cell := new(Type)
			cell.kind, cell.info, cell.args = .Named, info.pkg.types["$AtomCell"], t.args
			append(&out, cell)
		case is_list(info) || is_table(info):
			append(&out, ..t.args)
		case info.kind == .Record:
			for f in info.fields do append(&out, subst(f.type, info.params, t.args))
		case info.kind == .Union:
			for v in info.variants {
				for f in v.fields do append(&out, subst(f.type, info.params, t.args))
				for p in v.payload do append(&out, subst(p, info.params, t.args))
			}
		}
	}
	return out[:]
}

@(private = "file")
holds_anything :: proc(t: ^Type) -> bool {
	return t.kind == .Fn || t.kind == .Named && (t.info.kind == .Interface || t.info.is_prelude && t.info.name == "$Erased")
}

@(private = "file")
reachable :: proc(t: ^Type) -> map[string]^Type {
	key := type_key(t)
	if known, ok := g.reachable[key]; ok do return known
	key = strings.clone(key)
	seen := make(map[string]^Type)
	defer if lab_ir_keeps() do g.reachable[key] = seen
	stack := make([dynamic]^Type, context.temp_allocator)
	append(&stack, ..held_types(t))
	for len(stack) > 0 {
		u := canon(pop(&stack))
		if u.kind == .Variant do u = parent_of(u)
		key := type_key(u)
		if key in seen do continue
		seen[strings.clone(key)] = u
		if grows_without_end(u) do continue
		append(&stack, ..held_types(u))
	}
	return seen
}

// Whether what a value of this type holds could lead to a closure, an interface or an erased value, which could hold anything.
reaches_anything :: proc(t: ^Type) -> bool {
	t := canon(t)
	if holds_anything(t) do return true
	for _, u in reachable(t) {
		if holds_anything(u) do return true
	}
	return false
}

// Whether a value of this type could be on a cycle, or hold something that could be: whether it can reach itself through a mutable type, or reach anything at all.
@(private = "file")
on_cycle :: proc(t: ^Type) -> bool {
	t := canon(t)
	if t.kind == .Variant do t = parent_of(t)
	if holds_anything(t) do return true
	key := type_key(t)
	if known, ok := g.on_cycle[key]; ok do return known
	key = strings.clone(key)
	reach := reachable(t)
	answer := false
	for _, u in reach {
		if holds_anything(u) do answer = true
	}
	if !answer && key in reach {
		answer = t.kind == .Named && t.info.is_mutable
		for _, u in reach {
			if !answer && u.kind == .Named && u.info.is_mutable && key in reachable(u) do answer = true
		}
	}
	if lab_ir_keeps() do g.on_cycle[key] = answer
	return answer
}

// C that tells the collector about what a value holds that could be on a cycle, or nothing. `label` is C, naming it in a report. This goes by the type
// rather than `ct.rc`, which an `Option` still being defined hasn't worked out yet.
@(private = "file")
visit_of :: proc(ct: ^C_Type, t: ^Type, value, label: string) -> string {
	if ct == &builder_ct || !on_cycle(t) do return ""
	if ct.heap do return tprintf("visit((SlObj *)%s, %s);", value, label)
	if ct.type.kind == .Named && ct.type.info.kind == .Interface do return tprintf("visit(%s.self, %s);", value, label)
	if !ct.visits {
		ct.visits = true
		sbprintf(&g.trace_protos, "static void trv_%d(%s x, SlVisit visit, const char *label);\n", ct.id, ct.name)
		b := strings.builder_make(context.temp_allocator)
		u := ct.type
		sbprintf(&b, "static void trv_%d(%s x, SlVisit visit, const char *label) {{\n  switch (x.tag) {{\n", ct.id, ct.name)
		if u.kind == .Set {
			for m, i in type_members(u) {
				if v := visit_of(ctype(m), m, tprintf("x.as.sl_m%d", i), "label"); v != "" do sbprintf(&b, "  case %d: %s break;\n", i, v)
			}
		} else {
			for variant, i in u.info.variants {
				for slot in variant_slots(u, i) {
					if v := visit_of(slot.ct, slot.type, tprintf("x.as.%s.%s", c_variant(variant.name), slot.name), "label"); v != "" do sbprintf(&b, "  case %d: %s break;\n", i, v)
				}
			}
		}
		strings.write_string(&b, "  default: break;\n  }\n}\n\n")
		start := strings.builder_len(g.traces)
		strings.write_string(&g.traces, strings.to_string(b))
		append(&g.lab_mem_helpers, [2]int{start, strings.builder_len(g.traces)})
	}
	return tprintf("trv_%d(%s, visit, %s);", ct.id, value, label)
}

// A trace for the objects whose drop is `drop`, and their row in the table, unless there's nothing in them to visit after all.
@(private = "file")
define_trace :: proc(drop: string, d: Drop_Def) {
	if d.trace == "" do return
	name := strings.concatenate({"trace_", drop[5:]})
	if !debug_lines do name = same_c_name("trace", d.struct_name, d.names, d.layout, d.trace)
	if name not_in g.traces_made {
		g.traces_made[name] = true
		sbprintf(&g.trace_protos, "static void %s(SlObj *o, SlVisit visit);\n", name)
		start := strings.builder_len(g.traces)
		sbprintf(&g.traces, "static void %s(SlObj *o, SlVisit visit) {{\n  %s *x = (%s *)o;\n%s}}\n\n", name, d.struct_name, d.struct_name, d.trace)
		if g.lab_split_size > 0 && !debug_lines && d.shape.kind != .Unknown {
			append(&g.lab_mem_traces, Lab_Mem_Pending{name, strings.clone(d.struct_name), lab_mem_keep(d.shape), {start, strings.builder_len(g.traces)}})
		}
	}
	sbprintf(&g.cycle_types, "  {{%s, %s, %s, %s}},\n", drop, name, d.label, d.root ? "true" : "false")
}

// A shape that outlives the batch it was described in.
@(private = "file")
lab_mem_keep :: proc(shape: Lab_Mem_Shape) -> Lab_Mem_Shape {
	keep :: proc(slots: []Lab_Mem_Slot) -> []Lab_Mem_Slot {
		out := slice.clone(slots)
		for &slot in out do slot.name, slot.label = strings.clone(slot.name), strings.clone(slot.label)
		return out
	}
	shape := shape
	shape.slots = keep(shape.slots)
	shape.arms = slice.clone(shape.arms)
	for &arm in shape.arms do arm = keep(arm)
	return shape
}

lab_mem_slot_of :: proc(ct: ^C_Type, t: ^Type, name, label: string) -> Lab_Mem_Slot {
	return {ct, t, name, label, ct.rc && ct != &builder_ct, ct != &builder_ct && on_cycle(t) ? .Value : .None}
}

@(private = "file")
lab_mem_variants :: proc(t: ^Type, slots: [][]Slot, labels: bool) -> [][]Lab_Mem_Slot {
	arms := make([][]Lab_Mem_Slot, len(slots))
	for s, i in slots {
		variant := t.info.variants[i]
		arms[i] = make([]Lab_Mem_Slot, len(s))
		for slot, j in s {
			label := !labels ? "" : j < len(variant.fields) ? variant.fields[j].name : variant.name
			arms[i][j] = {slot.ct, slot.type, aprintf("as.%s.%s", c_variant(variant.name), slot.name), labels ? aprintf(".%s", label) : "", counts(slot.type), .None}
		}
	}
	return arms
}

// Which arms lead to a cycle is only asked once everything is defined.
@(private = "file")
lab_mem_settle :: proc(arms: [][]Lab_Mem_Slot) {
	for arm in arms do for &slot in arm {
		slot.visit = slot.ct != &builder_ct && on_cycle(slot.type) ? .Value : .None
	}
}

// Writes the traces as IR where every part of their layout is known, and
// the rest, with the helpers those need, as C.
@(private = "file")
lab_write_traces :: proc(out: ^strings.Builder) {
	text := strings.to_string(g.traces)
	for _, u in g.lab_mem_unions do lab_mem_settle(u.arms)
	gone := make([dynamic][2]int, context.temp_allocator)
	for &t in g.lab_mem_traces {
		if t.shape.kind == .Union do lab_mem_settle(t.shape.arms)
		fn := lab_mem_function(&g, t.name, .Trace, t.shape) or_continue
		append(&g.lab_memory, fn)
		append(&gone, t.span)
		sbprintf(out, "extern void %s(SlObj *, SlVisit);\n", t.name)
	}
	// A helper is only called by a trace, or by another helper.
	if len(gone) == len(g.traces_made) do append(&gone, ..g.lab_mem_helpers[:])
	slice.sort_by(gone[:], proc(a, b: [2]int) -> bool {return a[0] < b[0]})
	at := 0
	for span in gone {
		strings.write_string(out, text[at:span[0]])
		at = span[1]
	}
	strings.write_string(out, text[at:])
}

// What an object holds, for marking it as shared with another thread, is said by a `share_` that its row in `sl_share_types` names. Those are written out only
// at the end, because a program that sends nothing to another core wants none of it.

// The body of a `share_`, between its braces, or nothing if what it's for holds nothing counted and so needs no row. Without `protos`, the helpers it calls
// aren't made, as for comparing it with another.
@(private = "file")
share_text :: proc(def: Share_Def, protos, bodies: ^strings.Builder) -> string {
	if def.refuse != "" do return ""
	b := strings.builder_make(context.temp_allocator)
	for f in def.fields {
		s := share_of(f.ct, f.value, protos, bodies)
		if s == "" do continue
		if f.when_ != "" do sbprintf(&b, "    if (%s) %s\n", f.when_, s)
		else do sbprintf(&b, "    %s\n", s)
	}
	if strings.builder_len(b) == 0 && !def.forget do return ""
	loop := def.table ? "for (int64_t i = 0; i < x->used; i++) if (!(x->entries[i].hash & SL_ENTRY_DEAD)) " : def.each ? "for (int64_t i = 0; i < x->f_length; i++) " : def.ring ? "for (int64_t i = 0; i < x->count; i++) " : ""
	return tprintf("\n  %s%s *x = (%s *)o;\n  %s{{\n%s  }}\n", def.forget ? "sl_cycle_forget(o);\n  " : "", def.struct_name, def.struct_name, loop, strings.to_string(b))
}

@(private = "file")
share_refuses :: proc(name: string) -> string {
	return aprintf("`%s`", name)
}

lab_ir_share_refusal :: proc(t: ^Type) -> string {
	if !g.needs_shares || t.info.is_prelude && t.info.name == "$AtomCell" do return ""
	if walk_refuses(t) do return share_refuses(cycle_name(t))
	return ""
}

// C that marks what a value holds, or nothing if it holds nothing counted.
@(private = "file")
share_of :: proc(ct: ^C_Type, value: string, protos, bodies: ^strings.Builder) -> string {
	if !ct.rc || ct == &builder_ct do return ""
	if ct.heap do return tprintf("sl_share_add((SlObj *)%s);", value)
	if is_decimal_ct(ct) do return tprintf("sl_dec_share(%s);", value)
	if ct.type.kind == .Named && ct.type.info.kind == .Interface do return tprintf("sl_share_add(%s.self);", value)
	if !ct.shares && protos != nil {
		ct.shares = true
		sbprintf(protos, "static void shv_%d(%s x);\n", ct.id, ct.name)
		b := strings.builder_make(context.temp_allocator)
		u := ct.type
		sbprintf(&b, "static void shv_%d(%s x) {{\n  switch (x.tag) {{\n", ct.id, ct.name)
		if u.kind == .Set {
			for m, i in type_members(u) {
				if s := share_of(ctype(m), tprintf("x.as.sl_m%d", i), protos, bodies); s != "" do sbprintf(&b, "  case %d: %s break;\n", i, s)
			}
		} else {
			for variant, i in u.info.variants {
				for slot in variant_slots(u, i) {
					if s := share_of(slot.ct, tprintf("x.as.%s.%s", c_variant(variant.name), slot.name), protos, bodies); s != "" do sbprintf(&b, "  case %d: %s break;\n", i, s)
				}
			}
		}
		strings.write_string(&b, "  default: break;\n  }\n}\n\n")
		strings.write_string(bodies, strings.to_string(b))
	}
	return tprintf("shv_%d(%s);", ct.id, value)
}

// Only for aligned single-word payloads. The tag, not the width of the slot,
// decides whether share_of would add an object. Never inspect an inactive
// payload, a scalar, or anything needing its own sharing operation.
@(private = "file")
lab_share_tags :: proc(slots: [][]Slot) -> int {
	if len(slots) != 2 do return 0
	tags := 0
	for s, i in slots {
		if len(s) == 0 do continue
		ct := s[0].ct
		if !ct.rc do continue
		if !ct.heap do return 0
		tags |= 1 << uint(i)
	}
	return tags
}

// held_box always puts the union immediately after the same SlObj header.
// Use one representative for offsets, not for aliasing another box's type.
// Keep the original drop and all cycle information, including visit labels.
@(private = "file")
lab_held_share :: proc(def: Share_Def, bodies: ^strings.Builder) -> string {
	if len(def.fields) != 1 || def.each || def.ring || def.table || def.forget do return ""
	f := def.fields[0]
	if f.value != "x->v" || f.when_ != "" || f.ct.held != def.struct_name do return ""
	tags := g.lab_share_tags[f.ct]
	if tags == 0 do return lab_nested_share(&g, f.ct, bodies)
	// Use the already reserved share_<number> family, not another
	// prefix that would also have to be forbidden to foreign functions.
	name := tprintf("share_%d_held", tags)
	if name not_in g.drops_made {
		g.drops_made[strings.clone(name)] = true
		if lab_held_walk(&g, f.ct, name, bodies) do return name
		skip := tags == 3 ? "tag > 1" : tags == 1 ? "tag != 0" : "tag != 1"
		sbprintf(bodies, `static void %s(SlObj *o) {{
  const unsigned char *p = (const unsigned char *)o;
  uint8_t tag = p[offsetof(%s, v.tag)];
  if (%s) return;
  SlObj *child;
  memcpy(&child, p + offsetof(%s, v.as), sizeof child);
  sl_share_add(child);
}}

`, name, def.struct_name, skip, def.struct_name)
	}
	return name
}

// Each kind's `share_` and the table the runtime looks them up in, by `drop`. A kind holding nothing counted needs no row: what isn't in the table holds nothing.
@(private = "file")
write_shares :: proc(out: ^strings.Builder, lab_split: bool, started: bool) {
	protos, bodies, table := strings.builder_make(), strings.builder_make(), strings.builder_make()
	native := lab_split && lab_forward_native_supported()
	rows: [dynamic]Lab_Share_Row
	for def in g.shares {
		if def.refuse != "" {
			if native do append(&rows, Lab_Share_Row{def.drop, "", def.refuse})
			else do sbprintf(&table, "  {{%s, NULL, %s}},\n", def.drop, c_string(def.refuse))
			continue
		}
		if lab_split {
			name := lab_held_share(def, &bodies)
			if name == "" && g.lab_ref_runtime == .Shared do name = lab_pointer_share(&g, def, &bodies)
			if name != "" {
				if native do append(&rows, Lab_Share_Row{def.drop, strings.clone(name), ""})
				else do sbprintf(&table, "  {{%s, %s, NULL}},\n", def.drop, name)
				continue
			}
		}
		body := share_text(def, nil, nil)
		if body == "" do continue
		name := strings.concatenate({"share_", def.drop[5:]})
		if !debug_lines do name = same_c_name("share", def.struct_name, def.names, def.layout, body)
		if name not_in g.drops_made {
			g.drops_made[name] = true
			if lab_split && !debug_lines && def.shape.kind != .Unknown {
				if fn, ok := lab_mem_function(&g, name, .Share, def.shape); ok {
					append(&g.lab_memory, fn)
					sbprintf(&bodies, "extern void %s(SlObj *);\n", name)
					if native do append(&rows, Lab_Share_Row{def.drop, name, ""})
					else do sbprintf(&table, "  {{%s, %s, NULL}},\n", def.drop, name)
					continue
				}
			}
			share_text(def, &protos, &bodies) // for what it calls
			sbprintf(&protos, "static void %s(SlObj *o);\n", name)
			sbprintf(&bodies, "static void %s(SlObj *o) {{%s}}\n\n", name, body)
		}
		if native do append(&rows, Lab_Share_Row{def.drop, name, ""})
		else do sbprintf(&table, "  {{%s, %s, NULL}},\n", def.drop, name)
	}
	count := native ? len(rows) : strings.count(strings.to_string(table), "\n")
	if started do sbprintf(out, "const int sl_share_count = %d;\n", count)
	if count == 0 {
		if started do strings.write_string(out, "const SlShareType sl_share_types[1];\n")
		return
	}
	// By-value helpers are acyclic and emitted children first. The callbacks
	// themselves are only referenced by the following table.
	if !lab_split do strings.write_string(out, strings.to_string(protos))
	strings.write_string(out, "\n")
	strings.write_string(out, strings.to_string(bodies))
	if native {
		c_layout.lab_shares = rows[:]
		strings.write_string(out, `_Static_assert(sizeof(SlShareType) == 24 && offsetof(SlShareType, drop) == 0 &&
  offsetof(SlShareType, trace) == 8 && offsetof(SlShareType, refuse) == 16, "share table layout");
`)
		sbprintf(out, "extern const SlShareType sl_share_types[%d];\n", len(rows))
	} else {
		sbprintf(out, "%sconst SlShareType sl_share_types[] = {{\n%s}};\n\n", started ? "" : "static ", strings.to_string(table))
	}
	if started do return
	strings.write_string(out, "__attribute__((constructor)) static void sl_shares_start(void) { sl_shares_use(sl_share_types, sizeof sl_share_types / sizeof *sl_share_types); }\n\n")
}

// Allocates an object of this type, registering it if it's a root.
@(private = "file")
object_alloc :: proc(ct: ^C_Type, call: string) -> string {
	return ct.root ? tprintf("sl_cycle_root(%s)", call) : call
}

// Where a root keeps its place in the runtime's list of roots, right after the header.
ROOT_AT :: "  size_t sl_root;\n"

// `MutList<T>` and `List<T>` are the same in memory, as `freeze` and `toMut` hand one over as the other; so are the maps and sets. So both have a root's place if the
// mutable one is a root.
twin_is_root :: proc(t: ^Type) -> bool {
	twin := type_clone(t^)
	switch t.info.name {
	case "List": twin.info = t.info.pkg.types["MutList"]
	case "Map": twin.info = t.info.pkg.types["MutMap"]
	case "Set": twin.info = t.info.pkg.types["MutSet"]
	}
	return twin.info.is_mutable && on_cycle(twin)
}

is_cycle_root :: proc(t: ^Type) -> bool {
	if t.info.is_mutable && on_cycle(t) {
		g.has_roots = true
		return true
	}
	return false
}

@(private = "file")
define_record :: proc(ct: ^C_Type, t: ^Type) {
	ct.name = aprintf("sl_T%d *", ct.id)
	ct.rc, ct.heap = true, true
	ct.zero = "NULL"
	// A field can reach a growing type. Only the layout and the drop, sharing and tracing code are just for C.
	if g.no_text {
		for f in t.info.fields do _ = field_ctype(t, f.type)
		ct.drop_fn = "drop"
		return
	}
	sbprintf(&g.types, "typedef struct sl_T%d sl_T%d; /* %s */\n", ct.id, ct.id, ct.key)
	fields := make([dynamic]^C_Type, context.temp_allocator)
	for f in t.info.fields do append(&fields, field_ctype(t, f.type))
	ct.root = is_cycle_root(t)
	// `struct "wuffs_base__status" { .. }`: C's own struct, whole, after the fields the declaration names. See `struct_into`.
	whole := c_struct_of(t) != nil && c_struct_of(t).rest ? c_struct_of(t).c_name : ""
	if g.lab_split_size > 0 && c_struct_of(t) == nil {
		lab_record_slots(&g, ct, t, fields[:])
	}
	sbprintf(&g.types, "struct sl_T%d {{\n  SlObj h;\n%s", ct.id, ct.root ? ROOT_AT : "")
	for f, i in t.info.fields do sbprintf(&g.types, "  %s %s;\n", debug_lines ? declared_ctype(subst(f.type, t.info.params, t.args)) : fields[i].name, c_field(f.name))
	// Its size is asked for first, inside the struct, so it's in every file the record is in. For a type C only names, that's an error
	// that names the type, with both compilers, which `incomplete_structs` in c_errors.odin goes by. gcc's for the member itself only says
	// "field 'c_whole' has incomplete type", and in a build split into files that can be the first file to fail.
	if whole != "" do sbprintf(&g.types, "  _Static_assert(sizeof(%s) > 0, \"\");\n  %s %s;\n", whole, whole, C_WHOLE)
	sbprintf(&g.types, "}};\n")

	struct_name := tprintf("sl_T%d", ct.id)
	drop := strings.builder_make(context.temp_allocator)
	sbprintf(&drop, "\n%s  sl_T%d *x = (sl_T%d *)o;\n", ct.root ? "  sl_cycle_forget(o);\n" : "", ct.id, ct.id)
	for f, i in t.info.fields {
		if rel := release_of(fields[i], tprintf("x->%s", c_field(f.name))); rel != "" do sbprintf(&drop, "  %s\n", rel)
	}

	// The one mutable thing made to be shared: all it does is replace what it holds, under a lock once shared.
	share := Share_Def{struct_name = struct_name}
	atom_cell := t.info.is_prelude && t.info.name == "$AtomCell"
	if !atom_cell && walk_refuses(t) {
		share.refuse = share_refuses(cycle_name(t))
	} else {
		shared := make([dynamic]Share_Field, context.temp_allocator)
		for f, i in t.info.fields do append(&shared, Share_Field{fields[i], tprintf("x->%s", c_field(f.name)), ""})
		share.fields, share.forget = shared[:], ct.root
		if !ct.root && c_struct_of(t) == nil do share.plain_header = 16 // SlObj
	}

	// An `Atom` only leads to its cell, so a report leaves it out.
	atom := t.info.is_prelude && t.info.name == "Atom"
	trace := strings.builder_make(context.temp_allocator)
	if on_cycle(t) {
		for f, i in t.info.fields {
			label := atom ? "" : strings.concatenate({".", f.name}, context.temp_allocator)
			if v := visit_of(fields[i], subst(f.type, t.info.params, t.args), tprintf("x->%s", c_field(f.name)), c_string(label)); v != "" do sbprintf(&trace, "  %s\n", v)
		}
	}
	names := make([]string, len(t.info.fields), context.temp_allocator)
	layout := strings.builder_make(context.temp_allocator)
	strings.write_string(&layout, ct.root ? "record, root" : "record")
	for f, i in t.info.fields {
		names[i] = c_field(f.name)
		sbprintf(&layout, ", %s", place_of(fields[i]))
	}
	shape: Lab_Mem_Shape
	if g.lab_split_size > 0 && !is_c_whole(t) {
		shape = {kind = .Fields, header = ct.root ? 24 : 16, root = ct.root, slots = make([]Lab_Mem_Slot, len(fields), context.temp_allocator)}
		for f, i in t.info.fields {
			shape.slots[i] = lab_mem_slot_of(fields[i], subst(f.type, t.info.params, t.args), names[i], atom ? "" : strings.concatenate({".", f.name}, context.temp_allocator))
		}
	}
	if whole != "" do sbprintf(&layout, ", whole %s", whole)
	ct.drop_fn = define_drop({
		plain_header = c_struct_of(t) == nil ? 16 : 0,
		plain_fields = fields[:],
		own = tprintf("%d", ct.id),
		struct_name = struct_name,
		body = strings.to_string(drop),
		share = share,
		shape = shape,
		trace = strings.to_string(trace),
		label = c_string(atom ? "" : cycle_name(t)),
		root = ct.root,
		names = names,
		layout = strings.to_string(layout),
	})
}

// What a report of a cycle calls this type.
@(private = "file")
cycle_name :: proc(t: ^Type) -> string {
	if t.kind == .Named && t.info.is_prelude && t.info.name == "$AtomCell" do return tprintf("Atom<%s>", type_name(t.args[0]))
	// What a `TaskLocal` holds, which the program wrote as itself.
	if t.kind == .Named && t.info.is_prelude && t.info.name == "$Holding" do return type_name(t.args[0])
	return type_name(t)
}

// Where a record of a struct declared with `..` keeps C's own. A field's name here starts `f_`, so no field is called this.
C_WHOLE :: "c_whole"

// Whether a type is such a struct, which is the same as another only when it's that one: see `keeps_c_whole` in check.odin.
is_c_whole :: proc(t: ^Type) -> bool {
	in_c := c_struct_of(t)
	return in_c != nil && in_c.rest
}

// The fields a variant holds, as (C name, type) pairs.
@(private = "file")
Slot :: struct {
	name: string,
	ct:   ^C_Type,
	type: ^Type,
}

@(private = "file")
variant_slots :: proc(t: ^Type, index: int) -> []Slot {
	variant := t.info.variants[index]
	slots := make([dynamic]Slot)
	for f in variant.fields do append(&slots, Slot{c_field(f.name), field_ctype(t, f.type), subst(f.type, t.info.params, t.args)})
	for p, i in variant.payload do append(&slots, Slot{aprintf("sl_p%d", i), field_ctype(t, p), subst(p, t.info.params, t.args)})
	return slots[:]
}

@(private = "file")
c_variant :: proc(name: string) -> string {
	return strings.concatenate({"v_", c_field(name)})
}

@(private = "file")
write_union_body :: proc(b: ^strings.Builder, t: ^Type, slots: [][]Slot) {
	any_payload := false
	for s in slots do any_payload = any_payload || len(s) > 0
	if !any_payload do return
	sbprintf(b, "  union {{\n")
	for s, i in slots {
		if len(s) == 0 do continue
		sbprintf(b, "    struct {{\n")
		for slot in s do sbprintf(b, "      %s %s;\n", debug_lines ? declared_ctype(slot.type) : slot.ct.name, slot.name)
		sbprintf(b, "    }} %s;\n", c_variant(t.info.variants[i].name))
	}
	sbprintf(b, "  }} as;\n")
}

@(private = "file")
write_release_switch :: proc(b: ^strings.Builder, t: ^Type, slots: [][]Slot, access: string) {
	sbprintf(b, "  switch (%stag) {{\n", access)
	for s, i in slots {
		wrote := false
		for slot in s {
			rel := release_of(slot.ct, tprintf("%sas.%s.%s", access, c_variant(t.info.variants[i].name), slot.name))
			if rel == "" do continue
			if !wrote do sbprintf(b, "  case %d:\n", i)
			wrote = true
			sbprintf(b, "    %s\n", rel)
		}
		if wrote do sbprintf(b, "    break;\n")
	}
	sbprintf(b, "  default: break;\n  }}\n")
}

// The alignment of the payload union depends on *all* its arms. Keep the
// slots from define_heap_union only if none could require more than 8.
@(private = "file")
lab_variant_layout :: proc(arms: [][]Slot) -> bool {
	for arm in arms {
		for slot in arm {
			f := slot.ct
			if lab_slot_word(f) || g.lab_word_unions[f] do continue
			switch f.name {
			case "bool", "int32_t", "uint32_t", "float":
			case: return false
			}
		}
	}
	return true
}

@(private = "file")
define_heap_union :: proc(ct: ^C_Type, t: ^Type) {
	ct.name = aprintf("sl_T%d *", ct.id)
	ct.rc, ct.heap = !is_enum(t.info), true
	ct.zero = "NULL"
	sbprintf(&g.types, "typedef struct sl_T%d sl_T%d; /* %s */\n", ct.id, ct.id, ct.key)
	slots := make([][]Slot, len(t.info.variants))
	for _, i in t.info.variants do slots[i] = variant_slots(t, i)
	if g.no_text {
		ct.drop_fn = "drop"
		return
	}
	ct.root = is_cycle_root(t)
	sbprintf(&g.types, "struct sl_T%d {{\n  SlObj h;\n%s  int32_t tag;\n", ct.id, ct.root ? ROOT_AT : "")
	write_union_body(&g.types, t, slots)
	sbprintf(&g.types, "}};\n")
	if g.lab_split_size > 0 && lab_variant_layout(slots) do g.lab_variant_slots[ct] = slots

	struct_name := tprintf("sl_T%d", ct.id)
	drop := strings.builder_make(context.temp_allocator)
	sbprintf(&drop, "\n%s  sl_T%d *x = (sl_T%d *)o;\n", ct.root ? "  sl_cycle_forget(o);\n" : "", ct.id, ct.id)
	write_release_switch(&drop, t, slots, "x->")

	share := Share_Def{struct_name = struct_name}
	if walk_refuses(t) {
		share.refuse = share_refuses(cycle_name(t))
	} else {
		shared := make([dynamic]Share_Field, context.temp_allocator)
		for s, i in slots {
			for slot in s do append(&shared, Share_Field{slot.ct, tprintf("x->as.%s.%s", c_variant(t.info.variants[i].name), slot.name), tprintf("x->tag == %d", i)})
		}
		share.fields = shared[:]
	}

	trace := strings.builder_make(context.temp_allocator)
	if on_cycle(t) {
		for s, i in slots {
			variant := t.info.variants[i]
			for slot, j in s {
				label := j < len(variant.fields) ? tprintf(".%s", variant.fields[j].name) : tprintf(".%s", variant.name)
				if v := visit_of(slot.ct, slot.type, tprintf("x->as.%s.%s", c_variant(variant.name), slot.name), c_string(label)); v != "" do sbprintf(&trace, "  if (x->tag == %d) %s\n", i, v)
			}
		}
	}
	names := make([dynamic]string, context.temp_allocator)
	layout := strings.builder_make(context.temp_allocator)
	strings.write_string(&layout, ct.root ? "union, root" : "union")
	for s, i in slots {
		append(&names, c_variant(t.info.variants[i].name))
		strings.write_string(&layout, " |")
		for slot in s {
			append(&names, slot.name)
			sbprintf(&layout, " %s", place_of(slot.ct))
		}
	}
	ct.drop_fn = define_drop({
		own = tprintf("%d", ct.id),
		struct_name = struct_name,
		body = strings.to_string(drop),
		share = share,
		shape = g.lab_split_size > 0 ? {kind = .Union, header = ct.root ? 24 : 16, root = ct.root, arms = lab_mem_variants(t, slots, true)} : {},
		trace = strings.to_string(trace),
		label = c_string(cycle_name(t)),
		root = ct.root,
		names = names[:],
		layout = strings.to_string(layout),
	})
}

// Whether a value of this type holds a counted reference, from the type alone, as `ctype` sets `rc`. An `Option`, a `Result` or a union of types needs it
// before what it holds is defined: `Node?` reached before the `Node` that holds one defines `Node` in the middle of defining `Node?`, and `Node`'s drop
// has to release that field.
@(private = "file")
counts :: proc(t: ^Type) -> bool {
	t := canon(t)
	if t.kind == .Variant do t = parent_of(t)
	#partial switch t.kind {
	case .Prim: return t.prim == .String || t.prim == .Decimal
	case .Fn: return true
	case .Set:
		for m in type_members(t) do if counts(m) do return true
	case .Named:
		info := t.info
		switch info.kind {
		case .Prim: return false
		case .Interface: return true
		case .Distinct: return info.base != nil && counts(subst(info.base, info.params, t.args))
		case .Foreign: return info.drops != nil
		case .Record, .Union:
			if !is_by_value_union(info) do return !is_enum(info)
			for v in info.variants {
				for f in v.fields do if counts(subst(f.type, info.params, t.args)) do return true
				for p in v.payload do if counts(subst(p, info.params, t.args)) do return true
			}
		}
	}
	return false
}

// A type can be discovered by a body later replaced by IR. Give the splitter
// each standalone helper to follow from surviving C. Never split an existing
// work item or a provisional bridge (which may still be rolled back). These
// helpers name all their types directly, unlike the enclosing work item.
@(private = "file")
lab_helper_cut :: proc(start: int, prefix: string, id: int, required := false) {
	if g.lab_split_size == 0 || g.lab_in_bridges do return
	if start != 0 && (len(g.cuts) == 0 || g.cuts[len(g.cuts)-1].end != start) do return
	if start == strings.builder_len(g.funcs) do return
	// Give helpers for one concrete type the same placement key. Their
	// individual liveness still depends on their own function name.
	name := required ? "" : aprintf("%s_%d", prefix, id)
	append(&g.cuts, Cut{end = strings.builder_len(g.funcs), name = aprintf("sl_T%d", id), only_function = name})
}

// Gives what was just written to g.funcs, from `start`, a cut of its own with the same as IR, if there is any.
@(private = "file")
lab_con_cut :: proc(start: int, name: string, memory: ^Lab_Function) {
	if g.lab_split_size == 0 || g.lab_in_bridges || strings.builder_len(g.funcs) == start do return
	end := strings.builder_len(g.funcs)
	if n := len(g.cuts); n > 0 && g.cuts[n-1].end == end && g.cuts[n-1].only_function == name {
		g.cuts[n-1].memory = memory
		return
	}
	if start > 0 && (len(g.cuts) == 0 || g.cuts[len(g.cuts)-1].end < start) {
		append(&g.cuts, Cut{reached = {g.reached_from, len(g.reached)}, end = start, name = tprintf("before_%s", name)})
	}
	append(&g.cuts, Cut{reached = {g.reached_from, len(g.reached)}, end = end, name = name, only_function = name, memory = memory})
}

// The same for one that can be asked for before what it needs to know the layout of is written, which is made at the end then.
@(private = "file")
lab_con_cut_again :: proc(start: int, again: Lab_Con_Again) {
	end := strings.builder_len(g.funcs)
	if g.lab_split_size == 0 || g.lab_in_bridges || end == start do return
	if !lab_con_wanted(&g) do return
	// Reserve the cut before making the IR, which can write more helpers.
	// lab_helper_cut may already own this list helper. A second cut at the
	// same end would attach the IR to an empty span and leave the C live.
	if again.what != .List || len(g.cuts) == 0 || g.cuts[len(g.cuts)-1].end != end {
		lab_con_cut(start, "later", nil)
		g.cuts[len(g.cuts)-1].only_function = "" // unless it can be made
	}
	again := again
	again.cut = len(g.cuts)-1
	if lab_con_made_again(&g, again) do return
	again.name, again.prim = strings.clone(again.name), strings.clone(again.prim)
	append(&g.lab_con_later, again)
}

// `Option` and `Result` live on the stack: they're everywhere, and they can't be recursive on their own.
@(private = "file")
define_by_value_union :: proc(ct: ^C_Type, t: ^Type) {
	ct.name = aprintf("sl_T%d", ct.id)
	ct.rc = counts(t)
	slots := make([][]Slot, len(t.info.variants))
	for _, i in t.info.variants do slots[i] = variant_slots(t, i)
	slots_count := false
	for s in slots {
		for slot in s do slots_count = slots_count || slot.ct.rc
	}
	if slots_count != ct.rc do gen_error(aprintf("the code generator worked out wrongly whether `%s` holds anything counted", type_name(t)))
	if g.no_text do return
	ct.zero = "{0}"
	b := strings.builder_make(context.temp_allocator)
	sbprintf(&b, "typedef struct {{ /* %s */\n  uint8_t tag;\n", ct.key)
	write_union_body(&b, t, slots)
	if g.lab_split_size > 0 do g.lab_mem_unions[ct] = {1, lab_mem_variants(t, slots, false)}
	if g.lab_split_size > 0 do lab_union_size(ct, slots)
	if g.lab_split_size > 0 {
		if lab_word_union(slots) do g.lab_word_unions[ct] = true
		if g.lab_word_unions[ct] || g.lab_inline_sizes[ct] == 16 {
			if tags := lab_share_tags(slots); tags != 0 do g.lab_share_tags[ct] = tags
		} else if ct.rc && g.lab_inline_sizes[ct] == 24 {
			fields: [2]^C_Type
			for arm, i in slots do if len(arm) != 0 do fields[i] = arm[0].ct
			lab_share_layout(&g, ct, fields)
		}
	}
	sbprintf(&b, "}} sl_T%d;\n", ct.id)
	strings.write_string(&g.types, strings.to_string(b))
	if !ct.rc do return
	sbprintf(&g.protos, "static void ret_%d(sl_T%d x);\nstatic void rel_%d(sl_T%d x);\n", ct.id, ct.id, ct.id, ct.id)
	start := strings.builder_len(g.funcs)
	first := start
	sbprintf(&g.funcs, "static void rel_%d(sl_T%d x) {{\n", ct.id, ct.id)
	write_release_switch(&g.funcs, t, slots, "x.")
	sbprintf(&g.funcs, "}}\n\n")
	lab_helper_cut(start, "rel", ct.id)
	lab_con_cut(start, aprintf("rel_%d", ct.id), lab_con_counting(&g, aprintf("rel_%d", ct.id), ct, false))
	start = strings.builder_len(g.funcs)
	sbprintf(&g.funcs, "static void ret_%d(sl_T%d x) {{\n  switch (x.tag) {{\n", ct.id, ct.id)
	for s, i in slots {
		for slot in s {
			if r := retain_of(slot.ct, tprintf("x.as.%s.%s", c_variant(t.info.variants[i].name), slot.name)); r != "" {
				sbprintf(&g.funcs, "  case %d: %s break;\n", i, r)
			}
		}
	}
	sbprintf(&g.funcs, "  default: break;\n  }}\n}}\n\n")
	lab_helper_cut(start, "ret", ct.id)
	lab_con_cut(start, aprintf("ret_%d", ct.id), lab_con_counting(&g, aprintf("ret_%d", ct.id), ct, true))
	if !g.lab_in_bridges && g.lab_split_size > 0 && lab_forward_native_supported() {
		tags := g.lab_share_tags[ct]
		for arm in slots do if len(arm) != 0 && arm[0].ct.drop != "" do tags = 0
		if tags != 0 && g.lab_inline_sizes[ct] == 16 {
			append(&g.lab_lifetimes, Lab_Lifetime{ct.id, tags, first, start, strings.builder_len(g.funcs)})
		}
	}
}

@(private = "file")
define_set :: proc(ct: ^C_Type, t: ^Type) {
	ct.name = aprintf("sl_T%d", ct.id)
	ct.rc = counts(t) // before its members are defined, as for an `Option`
	members := make([]^C_Type, len(type_members(t)))
	members_count := false
	for m, i in type_members(t) {
		members[i] = ctype(m)
		members_count = members_count || members[i].rc
	}
	if members_count != ct.rc do gen_error(aprintf("the code generator worked out wrongly whether `%s` holds anything counted", type_name(t)))
	if g.no_text do return
	b := strings.builder_make(context.temp_allocator)
	sbprintf(&b, "typedef struct {{ /* %s */\n  int32_t tag;\n  union {{\n", ct.key)
	for m, i in members do sbprintf(&b, "    %s sl_m%d;\n", m.name, i)
	if g.lab_split_size > 0 {
		arms := make([][]Lab_Mem_Slot, len(members))
		for m, i in type_members(t) {
			arms[i] = make([]Lab_Mem_Slot, 1)
			arms[i][0] = {members[i], m, aprintf("as.sl_m%d", i), "", counts(m), .None}
		}
		g.lab_mem_unions[ct] = {4, arms}
	}
	if g.lab_split_size > 0 && len(members) > 0 {
		words, pointers := true, true
		for m in members {
			words = words && lab_slot_word(m)
			pointers = pointers && m.heap && m.rc
		}
		if words do g.lab_inline_sizes[ct] = 16
		if pointers do g.lab_pointer_sets[ct] = true
	}
	sbprintf(&b, "  }} as;\n}} sl_T%d;\n", ct.id)
	strings.write_string(&g.types, strings.to_string(b))
	if !ct.rc do return
	sbprintf(&g.protos, "static void ret_%d(sl_T%d x);\nstatic void rel_%d(sl_T%d x);\n", ct.id, ct.id, ct.id, ct.id)
	start := strings.builder_len(g.funcs)
	sbprintf(&g.funcs, "static void rel_%d(sl_T%d x) {{\n  switch (x.tag) {{\n", ct.id, ct.id)
	for m, i in members {
		if rel := release_of(m, tprintf("x.as.sl_m%d", i)); rel != "" do sbprintf(&g.funcs, "  case %d: %s break;\n", i, rel)
	}
	sbprintf(&g.funcs, "  default: break;\n  }}\n}}\n\n")
	lab_helper_cut(start, "rel", ct.id)
	lab_con_cut(start, aprintf("rel_%d", ct.id), lab_con_counting(&g, aprintf("rel_%d", ct.id), ct, false))
	start = strings.builder_len(g.funcs)
	sbprintf(&g.funcs, "static void ret_%d(sl_T%d x) {{\n  switch (x.tag) {{\n", ct.id, ct.id)
	for m, i in members {
		if r := retain_of(m, tprintf("x.as.sl_m%d", i)); r != "" do sbprintf(&g.funcs, "  case %d: %s break;\n", i, r)
	}
	sbprintf(&g.funcs, "  default: break;\n  }}\n}}\n\n")
	lab_helper_cut(start, "ret", ct.id)
	lab_con_cut(start, aprintf("ret_%d", ct.id), lab_con_counting(&g, aprintf("ret_%d", ct.id), ct, true))
}

@(private = "file")
define_interface :: proc(ct: ^C_Type, t: ^Type) {
	ct.name = aprintf("sl_T%d", ct.id)
	ct.rc = true
	sbprintf(&g.types, "typedef struct {{ /* %s */\n  SlObj *self;\n  void *const *vt;\n}} sl_T%d;\n", ct.key, ct.id)
	sbprintf(&g.protos, "static void ret_%d(sl_T%d x) {{ sl_retain(x.self); }}\nstatic void rel_%d(sl_T%d x) {{ sl_release(x.self); }}\n", ct.id, ct.id, ct.id, ct.id)
}

@(private = "file")
define_list :: proc(ct: ^C_Type, t: ^Type) {
	ct.name = aprintf("sl_T%d *", ct.id)
	ct.rc, ct.heap = true, true
	ct.zero = "NULL"
	id := ct.id
	item := ctype(t.args[0])
	if g.no_text {
		ct.drop_fn = "drop"
		return
	}
	ct.root = is_cycle_root(t)
	room := twin_is_root(t)
	sbprintf(&g.types, "typedef struct sl_T%d {{ /* %s */\n  SlObj h;\n%s  int64_t f_length;\n  int64_t cap;\n  %s *items;\n}} sl_T%d;\n", id, ct.key, room ? ROOT_AT : "", debug_lines ? declared_ctype(t.args[0]) : item.name, id)
	if g.lab_split_size > 0 {
		g.lab_list_layouts[lab_layout_id(id)] = {room, item, ct}
	}
	rel := release_of(item, "l->items[i]")
	ret := retain_of(item, "out->items[i]")
	trace := ""
	if v := visit_of(item, t.args[0], "x->items[i]", `"[]"`); v != "" do trace = tprintf("  for (int64_t i = 0; i < x->f_length; i++) {{ %s }}\n", v)
	drop_start := strings.builder_len(g.funcs)
	ct.drop_fn = define_drop({
		own = tprintf("%d", id),
		struct_name = tprintf("sl_T%d", id),
		body = tprintf("%s\n  sl_T%d *l = (sl_T%d *)o;\n  for (int64_t i = 0; i < l->f_length; i++) {{ %s }}\n  if ((void *)l->items != (void *)(l + 1)) sl_buf_free(l->items);\n", ct.root ? "\n  sl_cycle_forget(o);" : "", id, id, rel),
		// Never refused, even for a `MutList`: `freeze` keeps the object it was given, so a list that's now immutable can have this drop. What holds a `MutList` is refused instead.
		share = {struct_name = tprintf("sl_T%d", id), fields = []Share_Field{{item, "x->items[i]", ""}}, each = true, forget = ct.root},
		trace = trace,
		shape = {kind = .Items, header = room ? 24 : 16, root = ct.root, slots = []Lab_Mem_Slot{lab_mem_slot_of(item, t.args[0], "", "[]")}},
		label = c_string(cycle_name(t)),
		root = ct.root,
		layout = tprintf("list%s, %s", room ? ", root" : "", place_of(item)),
	})
	// define_drop can reuse an existing identity. Only record a new
	// definition, never a provisional bridge or a root-aware layout.
	drop_end := strings.builder_len(g.funcs)
	if g.lab_split_size > 0 && !g.lab_in_bridges && !room && !ct.root && drop_end > drop_start {
		helper := ""
		if !item.rc do helper = "fn_0_list_plain_drop"
		else if item.heap && item.drop == "" do helper = "fn_0_list_refs_drop"
		else if lab_ref_option_slot(&g, t.args[0], item) do helper = "fn_0_list_opts_drop"
		if helper != "" do append(&g.lab_drops, Lab_Pending_Drop{{name = ct.drop_fn}, helper, {drop_start, drop_end}})
	}
	// A type first reached by a bridge can't switch runtimes after the
	// inline definitions have been written into the application.
	if g.lab_split_size > 0 && g.lab_ref_runtime != .Inline && !room && !ct.root && item.heap && item.rc && item.drop == "" &&
	   (strings.builder_len(g.protos) + strings.builder_len(g.funcs)) / g.lab_split_size >= 2 {
		lab_ref_list_helpers(&g, ct)
		return
	}
	sbprintf(&g.protos, "static sl_T%d *list_new_%d(int64_t cap);\nstatic void list_push_%d(sl_T%d *l, %s item);\nstatic sl_T%d *list_copy_%d(sl_T%d *from);\n", id, id, id, id, item.name, id, id, id)
	// Keep a newly emitted list drop as a root, separate from its constructor.
	lab_helper_cut(drop_start, "list_drop", id, required = true)
	item_info: Lab_Item_Info
	sized := false
	if g.lab_split_size > 0 && !g.lab_in_bridges && !ct.root && !room && item.drop == "" {
		item_info, sized = lab_list_item_info(&g, item)
	}
	start := strings.builder_len(g.funcs)
	sbprintf(&g.funcs, `static sl_T%d *list_new_%d(int64_t cap) {{
  if (cap <= 0) cap = 4;
  size_t bytes = sizeof(%s) * (size_t)cap;
  bool inside = bytes <= SL_LIST_INSIDE;
  sl_T%d *l = %s;
  l->cap = cap;
  l->items = inside ? (void *)(l + 1) : sl_buf_alloc(bytes);
  if (!l->items) abort();
  return l;
}}

`, id, id, item.name, id, object_alloc(ct, tprintf("sl_alloc_more(sizeof(sl_T%d), inside ? bytes : 0, %s)", id, ct.drop_fn)))
	lab_helper_cut(start, "list_new", id)
	if sized do lab_note_list_helper(&g, .ListNew, aprintf("list_new_%d", id), ct.drop_fn, item_info, false, start)
	else do lab_con_list_cut(ct, item, .ListNew, start)
	start = strings.builder_len(g.funcs)
	sbprintf(&g.funcs, `static void list_push_%d(sl_T%d *l, %s item) {{
  if (l->f_length == l->cap) l->items = sl_list_grow(l->items, &l->cap, l + 1, sizeof(%s));
  l->items[l->f_length++] = item;
}}

`, id, id, item.name, item.name)
	lab_helper_cut(start, "list_push", id)
	if sized && item_info.abi <= 2 do lab_note_list_helper(&g, .ListPush, aprintf("list_push_%d", id), "", item_info, false, start)
	else do lab_con_list_cut(ct, item, .ListPush, start)
	start = strings.builder_len(g.funcs)
	sbprintf(&g.funcs, `static sl_T%d *list_copy_%d(sl_T%d *from) {{
  sl_T%d *out = list_new_%d(from->f_length + 1);
  out->f_length = from->f_length;
  memcpy(out->items, from->items, sizeof(%s) * (size_t)from->f_length);
  for (int64_t i = 0; i < out->f_length; i++) {{ %s }}
  return out;
}}

`, id, id, id, id, id, item.name, ret)
	lab_helper_cut(start, "list_copy", id)
	if sized && (!item.rc || item.heap && item_info.size == 8 && !is_decimal_ct(item)) {
		lab_note_list_helper(&g, .ListCopy, aprintf("list_copy_%d", id), ct.drop_fn, item_info, item.rc, start)
	} else do lab_con_list_cut(ct, item, .ListCopy, start)
}

// The same, of any other list, with what else is made from the pieces builtins use.
@(private = "file")
lab_con_list_cut :: proc(ct, item: ^C_Type, kind: Lab_Helper_Kind, start: int) {
	lab_con_cut_again(start, {what = .List, ct = ct, key = item, helper = kind})
}

@(private = "file")
define_scope :: proc(ct: ^C_Type) {
	g.needs_tasks = true
	ct.name = "SlScope *"
	ct.rc, ct.heap = true, true
	ct.zero = "NULL"
}

// The queue itself is in the runtime, by item size. Only releasing what's left in it depends on the type.
@(private = "file")
define_channel :: proc(ct: ^C_Type, t: ^Type) {
	g.needs_tasks = true
	ct.name = "SlChan *"
	ct.rc, ct.heap = true, true
	ct.zero = "NULL"
	item := ctype(t.args[0])
	ct.drop_fn = define_drop({
		own = tprintf("%d", ct.id),
		struct_name = "SlChan",
		body = tprintf("\n  %s x;\n  while (sl_chan_pop((SlChan *)o, &x)) {{ %s }}\n", item.name, release_of(item, "x")),
		share = {struct_name = "SlChan", fields = []Share_Field{{item, tprintf("((%s *)x->items)[(x->head + i) %% x->capacity]", item.name), ""}}, ring = true},
		shape = {kind = .Ring, header = 16, slots = []Lab_Mem_Slot{lab_mem_slot_of(item, t.args[0], "items", "")}},
		layout = tprintf("channel, %s", item.name),
	})
}

// A table reached just for lookup still needs its key's equality and
// both hashes. Only insertion can rebuild the index or turn the table;
// copying inserts into a fresh table. Keep these helpers with their
// original type and cut, dropping only spans no builtin can reach.
Lab_Table_Op :: enum {Put, Take, Copy}
Lab_Table_Part :: struct {
	id: int,
	op: Lab_Table_Op,
	span: [2]int,
}

@(private = "file")
lab_table_part :: proc(id: int, op: Lab_Table_Op, start: int) {
	if g.lab_split_size > 0 && !g.lab_in_bridges {
		append(&g.lab_table_parts, Lab_Table_Part{id, op, {start, strings.builder_len(g.funcs)}})
	}
}

@(private = "file")
lab_prune_tables :: proc() {
	if len(g.lab_table_parts) == 0 || len(g.cuts) == 0 do return
	last := g.cuts[len(g.cuts)-1].end
	left := strings.builder_len(g.funcs)
	for span in g.lab_forwards.omit do left -= span[1] - span[0]
	before := len(g.lab_forwards.omit)
	for part in g.lab_table_parts {
		if part.span[1] > last || part.op in g.lab_table_uses[part.id] do continue
		left -= part.span[1] - part.span[0]
		append(&g.lab_forwards.omit, part.span)
	}
	// Preserve the split assumed by the native helpers and their runtime.
	if left / g.lab_split_size < 2 {
		resize(&g.lab_forwards.omit, before)
	} else if before > 0 && len(g.lab_forwards.omit) > before {
		slice.sort_by(g.lab_forwards.omit[:], proc(a, b: [2]int) -> bool {return a[0] < b[0]})
	}
}

// Maps and sets: entries in insertion order, plus an open-addressed index into them. Removing leaves a hole, marked in the entry's hash, so it costs the same at any size,
// and everything that walks `entries` steps over holes. `used` is how far entries go. Once a quarter of the room is holes, adding closes them up instead of growing.
@(private = "file")
define_table :: proc(ct: ^C_Type, t: ^Type) {
	ct.name = aprintf("sl_T%d *", ct.id)
	ct.rc, ct.heap = true, true
	ct.zero = "NULL"
	id := ct.id
	k := ctype(t.args[0])
	v := ctype(len(t.args) > 1 ? t.args[1] : t_void)
	need_eq(k)
	need_hash(k)
	need_hash(k, keyed = true)
	if g.no_text {
		ct.drop_fn = "drop"
		return
	}
	// A set counts its changes, so a `for` over a `MutSet` can tell it changed. A `Set` is the same in memory, as `freeze` hands one over as the other.
	counted := t.info.name == "Set" || t.info.name == "MutSet"
	bump := counted ? "\n  m->changes++;" : ""
	sbprintf(&g.types, "typedef struct {{ %s k; %s v; uint64_t hash; }} sl_E%d;\n", debug_lines ? declared_ctype(t.args[0]) : k.name, debug_lines && len(t.args) > 1 ? declared_ctype(t.args[1]) : v.name, id)
	ct.root = is_cycle_root(t)
	room := twin_is_root(t)
	sbprintf(&g.types, "typedef struct sl_T%d {{ /* %s */\n  SlObj h;\n%s  int64_t f_length;\n  int64_t used;\n  int64_t cap;\n  sl_E%d *entries;\n  int64_t index_cap;\n  int32_t *index;\n  uint8_t *fill;\n%s  uint8_t keyed;\n}} sl_T%d;\n", id, ct.key, room ? ROOT_AT : "", id, counted ? "  int64_t changes;\n" : "", id)
	if g.lab_split_size > 0 do g.lab_table_rooms[lab_layout_id(id)] = room
	sbprintf(&g.protos, "static void table_take_%d(sl_T%d *m, int64_t e);\n", id, id)
	visit_k, visit_v := visit_of(k, t.args[0], "x->entries[i].k", `"[key]"`), len(t.args) > 1 ? visit_of(v, t.args[1], "x->entries[i].v", `"[]"`) : ""
	trace := ""
	if visit_k != "" || visit_v != "" do trace = tprintf("  for (int64_t i = 0; i < x->used; i++) {{ if (x->entries[i].hash & SL_ENTRY_DEAD) continue; %s %s }}\n", visit_k, visit_v)
	ct.drop_fn = define_drop({
		own = tprintf("%d", id),
		struct_name = tprintf("sl_T%d", id),
		body = tprintf("%s\n  sl_T%d *m = (sl_T%d *)o;\n  for (int64_t i = 0; i < m->used; i++) {{ if (m->entries[i].hash & SL_ENTRY_DEAD) continue; %s %s }}\n  sl_buf_free(m->entries);\n  sl_buf_free(m->keyed ? (char *)m->index - 16 : (char *)m->index);\n  sl_buf_free(m->fill);\n", ct.root ? "\n  sl_cycle_forget(o);" : "", id, id, release_of(k, "m->entries[i].k"), release_of(v, "m->entries[i].v")),
		share = {struct_name = tprintf("sl_T%d", id), fields = []Share_Field{{k, "x->entries[i].k", ""}, {v, "x->entries[i].v", ""}}, each = true, forget = ct.root, table = true},
		trace = trace,
		shape = {kind = .Table, header = room ? 24 : 16, root = ct.root, counts = counted, slots = []Lab_Mem_Slot{lab_mem_slot_of(k, t.args[0], "k", "[key]"), lab_mem_slot_of(v, len(t.args) > 1 ? t.args[1] : t_void, "v", "[]")}},
		label = c_string(cycle_name(t)),
		root = ct.root,
		layout = tprintf("table%s, %s, %s", room ? ", root" : "", place_of(k), place_of(v)),
	})
	sbprintf(&g.protos, "static uint64_t table_hash_%d(sl_T%d *m, %s k);\n", id, id, k.name)
	if g.lab_split_size == 0 do sbprintf(&g.protos, "static void table_runs_%d(sl_T%d *m);\n", id, id)
	sbprintf(&g.protos, "static void table_rekey_%d(sl_T%d *m);\n", id, id)
	sbprintf(&g.protos, "static sl_T%d *table_new_%d(void);\nstatic int64_t table_find_%d(sl_T%d *m, %s k, uint64_t h);\nstatic void table_put_%d(sl_T%d *m, %s k, %s v);\nstatic sl_T%d *table_copy_%d(sl_T%d *from);\n", id, id, id, id, k.name, id, id, k.name, v.name, id, id, id)
	// Each function that can be IR has a cut of its own, so they can end up apart.
	if g.lab_split_size > 0 {
		sbprintf(&g.protos, "static uint64_t table_khash_%d(%s k);\nstatic int32_t *table_index_new_%d(sl_T%d *m, int64_t cap);\nstatic void table_index_free_%d(sl_T%d *m);\nstatic void table_turn_%d(sl_T%d *m);\n",
		         id, k.name, id, id, id, id, id, id)
		sbprintf(&g.protos, "static void table_index_%d(sl_T%d *m);\nstatic void table_full_%d(sl_T%d *m, uint64_t at);\nstatic int64_t table_kfind_%d(const sl_T%d *m, %s k, uint64_t h);\nstatic int64_t table_miss_%d(const int32_t *index, %s k);\nstatic uint8_t *table_fill_%d(sl_T%d *m);\n",
		         id, id, id, id, id, id, k.name, id, k.name, id, id)
	}
	own :: proc(id: int, ct, k, v: ^C_Type, counted: bool, fn: Lab_Table_Fn, from: ^int) {
		if g.lab_split_size > 0 && !g.lab_in_bridges {
			lab_con_cut_again(from^, {what = .Table, ct = ct, key = k, value = v, counted = counted, odd = holds_nan(k.type), fn = fn})
			// What nothing uses is left out, one function at a time, as each can be a cut.
			#partial switch fn {
			case .Index_New, .Index_Free, .Turn, .Index, .Full, .Rekey, .Put: lab_table_part(id, .Put, from^)
			case .Take: lab_table_part(id, .Take, from^)
			case .Copy: lab_table_part(id, .Copy, from^)
			}
		}
		from^ = strings.builder_len(g.funcs)
	}
	from := strings.builder_len(g.funcs)
	sbprintf(&g.funcs, `/* A map places a key by the hash that's the same in every run until a run of taken places in its index grows too long, and from then on by its hash
 * keyed for this run: see SL_TABLE_BLOCK. A lookup starts with the first either way, so one in a map that never turns is the same code as before there
 * were two. A keyed map's empty places are SL_TABLE_KEYED, not -1, so a lookup there that finds nothing goes on to look by the second; and its index has
 * the map before it, so that look needs only what the first had in hand. */
/* What a keyed map puts a key by. A key equal to nothing, not even itself, as NaN or a list holding one is, can't be found, so it goes anywhere; a record
 * holding one is equal to itself as one object, and its keyed hash is where it is. */
static __attribute__((cold, noinline)) uint64_t table_khash_%d(%s k) {{%s return khash_%d(k); }}

`,
		id, k.name, !holds_nan(k.type) ? "" : k.type.kind == .Prim ? " if (k != k) return sl_map_hash_unequal();" : tprintf(" if (!eq_%d(k, k)) return sl_map_hash_unequal();", k.id), k.id)
	own(id, ct, k, v, counted, .Khash, &from)
	sbprintf(&g.funcs, `static __attribute__((always_inline)) uint64_t table_hash_%d(sl_T%d *m, %s k) {{
  (void)m;
  return hash_%d(k);
}}

`,
		id, id, k.name, k.id)
	// Only C that's left calls these, and each is left out where none does.
	lab_con_cut(from, aprintf("table_hash_%d", id), nil)
	from = strings.builder_len(g.funcs)
	sbprintf(&g.funcs, `/* How many of each SL_TABLE_BLOCK places are taken, one byte each, in a buffer of their own, once the index is larger than SL_TABLE_SMALL. */
static __attribute__((always_inline)) uint8_t *table_fill_%d(sl_T%d *m) {{ return m->fill; }}

`,
		id, id)
	lab_con_cut(from, aprintf("table_fill_%d", id), nil)
	from = strings.builder_len(g.funcs)
	sbprintf(&g.funcs, `/* An index for the map as it is: a keyed map's has 16 bytes before it, which hold the map. */
static int32_t *table_index_new_%d(sl_T%d *m, int64_t cap) {{
  if (!m->keyed) return sl_buf_alloc(sizeof(int32_t) * (size_t)cap);
  char *p = sl_buf_alloc(16 + sizeof(int32_t) * (size_t)cap);
  if (!p) return NULL;
  *(sl_T%d **)p = m;
  return (int32_t *)(p + 16);
}}

`, id, id, id)
	own(id, ct, k, v, counted, .Index_New, &from)
	sbprintf(&g.funcs, `static void table_index_free_%d(sl_T%d *m) {{ sl_buf_free(m->keyed ? (char *)m->index - 16 : (char *)m->index); }}

`, id, id)
	own(id, ct, k, v, counted, .Index_Free, &from)
	sbprintf(&g.funcs, `/* Makes it keyed, with an index to match, which the caller fills. */
static void table_turn_%d(sl_T%d *m) {{
  table_index_free_%d(m);
  m->keyed = 1;
  m->index = table_index_new_%d(m, m->index_cap);
  if (!m->index) abort();
}}

`, id, id, id, id)
	own(id, ct, k, v, counted, .Turn, &from)
	if g.lab_split_size > 0 {
		sbprintf(&g.funcs, `static void table_index_%d(sl_T%d *m) {{
  if (sl_table_index(m->index, m->index_cap, m->fill, m->keyed, m->entries, m->used, sizeof(sl_E%d), offsetof(sl_E%d, hash))) table_rekey_%d(m);
}}

`, id, id, id, id, id)
		own(id, ct, k, v, counted, .Index, &from)
		sbprintf(&g.funcs, `static __attribute__((cold, noinline)) void table_full_%d(sl_T%d *m, uint64_t at) {{
  if (!m->keyed && sl_table_long(m->index, m->index_cap, at)) table_rekey_%d(m);
}}

`, id, id, id)
		own(id, ct, k, v, counted, .Full, &from)
	} else {
		sbprintf(&g.funcs, `static void table_index_%d(sl_T%d *m) {{
  memset(m->index, m->keyed ? 0xfe : 0xff, sizeof(int32_t) * (size_t)m->index_cap);
  uint64_t mask = (uint64_t)m->index_cap - 1;
  if (m->index_cap <= SL_TABLE_SMALL) {{
    for (int64_t i = 0; i < m->used; i++) {{
      if (m->entries[i].hash & SL_ENTRY_DEAD) continue;
      uint64_t at = m->entries[i].hash & mask;
      while (m->index[at] >= 0) at = (at + 1) & mask;
      m->index[at] = (int32_t)i;
    }}
    return;
  }}
  uint8_t *fill = table_fill_%d(m);
  memset(fill, 0, SL_TABLE_FILL_BYTES(m->index_cap));
  for (int64_t i = 0; i < m->used; i++) {{
    if (m->entries[i].hash & SL_ENTRY_DEAD) continue;
    uint64_t at = m->entries[i].hash & mask;
    while (m->index[at] >= 0) at = (at + 1) & mask;
    m->index[at] = (int32_t)i;
    fill[at / SL_TABLE_BLOCK]++;
  }}
  if (!m->keyed) table_runs_%d(m);
}}

/* Whether the run of taken places through the place at is longer than SL_TABLE_RUN. */
static bool table_long_%d(sl_T%d *m, uint64_t at) {{
  uint64_t mask = (uint64_t)m->index_cap - 1, run = 1;
  for (uint64_t b = (at - 1) & mask; m->index[b] >= 0 && run <= SL_TABLE_RUN; b = (b - 1) & mask) run++;
  for (uint64_t a = (at + 1) & mask; m->index[a] >= 0 && run <= SL_TABLE_RUN; a = (a + 1) & mask) run++;
  return run > SL_TABLE_RUN;
}}

/* After a rebuild: the runs through each block that's full. */
static __attribute__((noinline)) void table_runs_%d(sl_T%d *m) {{
  const uint8_t *fill = table_fill_%d(m);
  for (int64_t b = 0; b < m->index_cap / SL_TABLE_BLOCK; b++) {{
    if (fill[b] == SL_TABLE_BLOCK && table_long_%d(m, (uint64_t)b * SL_TABLE_BLOCK)) {{
      table_rekey_%d(m);
      return;
    }}
  }}
}}

/* A put has filled a block, so the run through it may be long. */
static __attribute__((cold, noinline)) void table_full_%d(sl_T%d *m, uint64_t at) {{
  if (!m->keyed && table_long_%d(m, at)) table_rekey_%d(m);
}}

`, id, id, id, id, id, id, id, id, id, id, id, id, id, id, id)
	}
	sbprintf(&g.funcs, `static __attribute__((cold, noinline)) void table_rekey_%d(sl_T%d *m) {{
  table_turn_%d(m);
  for (int64_t i = 0; i < m->used; i++) {{
    if (!(m->entries[i].hash & SL_ENTRY_DEAD)) m->entries[i].hash = table_khash_%d(m->entries[i].k) & ~SL_ENTRY_DEAD;
  }}
  table_index_%d(m);
}}

`,
		id, id, id, id, id)
	own(id, ct, k, v, counted, .Rekey, &from)
	sbprintf(&g.funcs, `/* A look in a keyed map by the second hash. */
static __attribute__((noinline, pure)) int64_t table_kfind_%d(const sl_T%d *m, %s k, uint64_t h) {{
  uint64_t mask = (uint64_t)m->index_cap - 1;
  for (uint64_t at = h & mask;; at = (at + 1) & mask) {{
    int32_t e = m->index[at];
    if (e < 0) return -1;
    if (m->entries[e].hash == h && eq_%d(m->entries[e].k, k)) return e;
  }}
}}

`,
		id, id, k.name, k.id)
	own(id, ct, k, v, counted, .Kfind, &from)
	sbprintf(&g.funcs, `/* A lookup by the first hash came to an empty place of a keyed map: it looks again by the second. It changes nothing, which the lookup around it is
 * told, so what it has read of the map it needn't read again after each step of its walk. */
static SL_TABLE_SLOW __attribute__((pure)) int64_t table_miss_%d(const int32_t *index, %s k) {{
  const sl_T%d *m = *(sl_T%d *const *)((const char *)index - 16);
  return table_kfind_%d(m, k, khash_%d(k) & ~SL_ENTRY_DEAD);
}}

`,
		id, k.name, id, id, id, k.id)
	own(id, ct, k, v, counted, .Miss, &from)
	sbprintf(&g.funcs, `static sl_T%d *table_new_%d(void) {{
  sl_T%d *m = %s;
  m->used = 0;%s
  m->keyed = 0;
  m->cap = 8;
  m->entries = sl_buf_alloc(sizeof(sl_E%d) * 8);
  m->index_cap = 16;
  m->index = sl_buf_alloc(sizeof(int32_t) * 16);
  if (!m->entries || !m->index) abort();
  memset(m->index, 0xff, sizeof(int32_t) * 16);
  m->fill = NULL;
  return m;
}}

`,
		id, id, id, object_alloc(ct, tprintf("sl_alloc(sizeof(sl_T%d), %s)", id, ct.drop_fn)), counted ? "\n  m->changes = 0;" : "", id)
	own(id, ct, k, v, counted, .New, &from)
	sbprintf(&g.funcs, `static __attribute__((always_inline)) int64_t table_find_%d(sl_T%d *m, %s k, uint64_t h) {{
  h &= ~SL_ENTRY_DEAD;
  uint64_t mask = (uint64_t)m->index_cap - 1;
  for (uint64_t at = h & mask;; at = (at + 1) & mask) {{
    int32_t e = m->index[at];
    if (e < 0) return SL_UNLIKELY(e != -1) ? table_miss_%d(m->index, k) : -1;
    if (m->entries[e].hash == h && eq_%d(m->entries[e].k, k)) return e;
  }}
}}

`,
		id, id, k.name, id, k.id)
	lab_con_cut(from, aprintf("table_find_%d", id), nil)
	from = strings.builder_len(g.funcs)
	sbprintf(&g.funcs, `/* A put looks by the hash it'll place the key by. A map that isn't keyed has no SL_TABLE_KEYED in its index, so its look is the one before there were two. */
static void table_put_%d(sl_T%d *m, %s k, %s v) {{
  uint64_t h;
  int64_t found = -1;
  if (SL_UNLIKELY(m->keyed)) {{
    h = table_khash_%d(k) & ~SL_ENTRY_DEAD;
    found = table_kfind_%d(m, k, h);
  }} else {{
    h = table_hash_%d(m, k) & ~SL_ENTRY_DEAD;
    uint64_t mask = (uint64_t)m->index_cap - 1;
    for (uint64_t at = h & mask;; at = (at + 1) & mask) {{
      int32_t e = m->index[at];
      if (e < 0) break;
      if (m->entries[e].hash == h && eq_%d(m->entries[e].k, k)) {{
        found = e;
        break;
      }}
    }}
  }}
  if (found >= 0) {{
    %s
    %s
    m->entries[found].v = v;
    return;
  }}
  if (m->used == m->cap) {{
    if (m->used - m->f_length > m->cap / 4) {{
      int64_t to = 0;
      for (int64_t i = 0; i < m->used; i++) {{
        if (!(m->entries[i].hash & SL_ENTRY_DEAD)) m->entries[to++] = m->entries[i];
      }}
      m->used = to;
      table_index_%d(m);
      if (SL_UNLIKELY(m->keyed)) h = table_khash_%d(k) & ~SL_ENTRY_DEAD; /* it may have turned just now */
    }} else {{
      m->cap *= 2;
      m->entries = sl_buf_grow(m->entries, sizeof(sl_E%d) * (size_t)m->cap);
      if (!m->entries) abort();
    }}
  }}
  if ((m->f_length + 1) * 2 > m->index_cap) {{
    table_index_free_%d(m);
    m->index_cap *= 2;
    m->index = table_index_new_%d(m, m->index_cap);
    if (!m->index) abort();
    if (m->index_cap > SL_TABLE_SMALL) {{
      if (m->fill) sl_buf_free(m->fill);
      m->fill = sl_buf_alloc(SL_TABLE_FILL_BYTES(m->index_cap));
      if (!m->fill) abort();
    }}
    table_index_%d(m);
    if (SL_UNLIKELY(m->keyed)) h = table_khash_%d(k) & ~SL_ENTRY_DEAD;
  }}
  uint64_t mask = (uint64_t)m->index_cap - 1;
  uint64_t at = h & mask;
  while (m->index[at] >= 0) at = (at + 1) & mask;
  m->index[at] = (int32_t)m->used;
  m->entries[m->used++] = (sl_E%d){{k, v, h}};
  m->f_length++;%s
  if (m->index_cap > SL_TABLE_SMALL && SL_UNLIKELY(++table_fill_%d(m)[at / SL_TABLE_BLOCK] == SL_TABLE_BLOCK)) table_full_%d(m, at);
}}

`,
		id, id, k.name, v.name, id, id, id, k.id, release_of(k, "k"), release_of(v, "m->entries[found].v"), id, id, id, id, id, id, id, id, bump, id, id)
	own(id, ct, k, v, counted, .Put, &from)
	from = strings.builder_len(g.funcs)
	sbprintf(&g.funcs, `/* Takes an entry out of the index, moving back whatever probed past it so nothing has to step over a gap there, and leaves a hole in the entries. */
static void table_take_%d(sl_T%d *m, int64_t e) {{
  uint64_t mask = (uint64_t)m->index_cap - 1;
  uint64_t hole = m->entries[e].hash & mask;
  while (m->index[hole] != (int32_t)e) hole = (hole + 1) & mask;
  for (uint64_t next = (hole + 1) & mask; m->index[next] >= 0; next = (next + 1) & mask) {{
    uint64_t home = m->entries[m->index[next]].hash & mask;
    if (((next - home) & mask) >= ((next - hole) & mask)) {{
      m->index[hole] = m->index[next];
      hole = next;
    }}
  }}
  m->index[hole] = m->keyed ? SL_TABLE_KEYED : -1;
  if (m->index_cap > SL_TABLE_SMALL) table_fill_%d(m)[hole / SL_TABLE_BLOCK]--;
  m->entries[e].hash |= SL_ENTRY_DEAD;
  m->f_length--;%s
  while (m->used > 0 && (m->entries[m->used - 1].hash & SL_ENTRY_DEAD)) m->used--;
}}

`,
		id, id, id, bump)
	own(id, ct, k, v, counted, .Take, &from)
	from = strings.builder_len(g.funcs)
	sbprintf(&g.funcs, `static sl_T%d *table_copy_%d(sl_T%d *from) {{
  sl_T%d *m = table_new_%d();
  if (from->keyed) {{
    table_turn_%d(m);
    memset(m->index, 0xfe, sizeof(int32_t) * (size_t)m->index_cap);
  }}
  for (int64_t i = 0; i < from->used; i++) {{
    sl_E%d e = from->entries[i];
    if (e.hash & SL_ENTRY_DEAD) continue;
    %s
    %s
    table_put_%d(m, e.k, e.v);
  }}
  return m;
}}

`,
		id, id, id, id, id, id, id, retain_of(k, "e.k"), retain_of(v, "e.v"), id)
	own(id, ct, k, v, counted, .Copy, &from)
}

is_string_ct :: proc(ct: ^C_Type) -> bool {return ct.type.kind == .Prim && ct.type.prim == .String}

// The prelude's collections that change in place.
@(private = "file")
changing_collection :: proc(info: ^Named_Info) -> bool {
	return info.is_prelude && (info.name == "MutList" || info.name == "MutMap" || info.name == "MutSet")
}

@(private = "file")
need_eq :: proc(ct: ^C_Type) {
	if ct.eq do return
	ct.eq = true
	id := ct.id
	same: Lab_Mem_Shape // for the IR
	identity := false
	sbprintf(&g.protos, "static bool eq_%d(%s a, %s b);\n", id, ct.name, ct.name)
	b := strings.builder_make(context.temp_allocator)
	t := ct.type
	#partial switch t.kind {
	case .Prim:
		if is_string_ct(ct) {
			strings.write_string(&b, "  return sl_string_eq(a, b);\n")
		} else if t.prim == .Decimal {
			strings.write_string(&b, "  return sl_dec_eq(a, b);\n")
		} else {
			strings.write_string(&b, "  return a == b;\n")
		}
	case .Named:
		switch {
		case is_by_value_union(t.info), t.info.kind == .Union && !is_list(t.info):
			access_a, access_b := "a.", "b."
			if !is_by_value_union(t.info) {
				access_a, access_b = "a->", "b->"
				strings.write_string(&b, "  if (a == b) return true;\n")
			}
			sbprintf(&b, "  if (%stag != %stag) return false;\n  switch (%stag) {{\n", access_a, access_b, access_a)
			if ct.heap do same = {kind = .Union, header = ct.root ? 24 : 16, arms = make([][]Lab_Mem_Slot, len(t.info.variants), context.temp_allocator)}
			for _, i in t.info.variants {
				slots := variant_slots(t, i)
				if len(slots) == 0 do continue
				if ct.heap {
					same.arms[i] = make([]Lab_Mem_Slot, len(slots), context.temp_allocator)
					for slot, j in slots do same.arms[i][j].ct = slot.ct
				}
				sbprintf(&b, "  case %d:\n", i)
				variant := c_variant(t.info.variants[i].name)
				for slot in slots {
					need_eq(slot.ct)
					sbprintf(&b, "    if (!eq_%d(%sas.%s.%s, %sas.%s.%s)) return false;\n", slot.ct.id, access_a, variant, slot.name, access_b, variant, slot.name)
				}
				strings.write_string(&b, "    break;\n")
			}
			strings.write_string(&b, "  default: break;\n  }\n  return true;\n")
		case changing_collection(t.info):
			// A `MutList`, `MutMap` or `MutSet` is the same as another only when it's that one, as any mutable value is: what's in it now
			// may not be what's in it next. `a.freeze() == b.freeze()` compares what they hold.
			strings.write_string(&b, "  return a == b;\n")
			identity = true
		case is_list(t.info):
			item := ctype(t.args[0])
			need_eq(item)
			same = {kind = .Items, header = twin_is_root(t) ? 24 : 16, slots = make([]Lab_Mem_Slot, 1, context.temp_allocator)}
			same.slots[0].ct = item
			sbprintf(&b, "  if (a->f_length != b->f_length) return false;\n  for (int64_t i = 0; i < a->f_length; i++) {{ if (!eq_%d(a->items[i], b->items[i])) return false; }}\n  return true;\n", item.id)
		case is_table(t.info):
			v := ctype(len(t.args) > 1 ? t.args[1] : t_void)
			need_eq(v)
			same = {kind = .Table, slots = make([]Lab_Mem_Slot, 2, context.temp_allocator)}
			same.slots[0].ct, same.slots[1].ct = ctype(t.args[0]), v
			sbprintf(&b, "  if (a->f_length != b->f_length) return false;\n  for (int64_t i = 0; i < a->used; i++) {{\n    if (a->entries[i].hash & SL_ENTRY_DEAD) continue;\n    int64_t at = table_find_%d(b, a->entries[i].k, a->keyed == b->keyed ? a->entries[i].hash : table_hash_%d(b, a->entries[i].k));\n    if (at < 0 || !eq_%d(a->entries[i].v, b->entries[at].v)) return false;\n  }}\n  return true;\n", id, id, v.id)
		case t.info.is_mutable, t.info.is_prelude && (t.info.name == "Channel" || t.info.name == "$Erased" || t.info.name == "TaskLocal"):
			// A mutable value is compared by identity, not by what's in it right now. So are a channel and an `Atom`'s cell, which are no use to compare any other way,
			// and a `TaskLocal`, which is a key told apart from others by being a different object, whatever its name.
			strings.write_string(&b, "  return a == b;\n")
			identity = true
		case t.info.kind == .Interface:
			strings.write_string(&b, "  return a.self == b.self;\n")
			identity = true
		case is_c_whole(t):
			// The checker refuses `==` on one. Where it can't see one, as in a list's `contains`, it's the same only as itself, as what it
			// keeps of C's can't be compared from here.
			strings.write_string(&b, "  return a == b;\n")
			identity = ct.heap
		case:
			strings.write_string(&b, "  if (a == b) return true;\n")
			same = {kind = .Fields, header = ct.root ? 24 : 16, slots = make([]Lab_Mem_Slot, len(t.info.fields), context.temp_allocator)}
			if is_c_whole(t) do same.kind = .Unknown
			for f, i in t.info.fields {
				field := field_ctype(t, f.type)
				need_eq(field)
				same.slots[i].ct = field
				sbprintf(&b, "  if (!eq_%d(a->%s, b->%s)) return false;\n", field.id, c_field(f.name), c_field(f.name))
			}
			strings.write_string(&b, "  return true;\n")
		}
	case .Set:
		strings.write_string(&b, "  if (a.tag != b.tag) return false;\n  switch (a.tag) {\n")
		for m, i in type_members(t) {
			member := ctype(m)
			need_eq(member)
			sbprintf(&b, "  case %d: return eq_%d(a.as.sl_m%d, b.as.sl_m%d);\n", i, member.id, i, i)
		}
		strings.write_string(&b, "  default: return true;\n  }\n")
	case .Fn:
		strings.write_string(&b, "  return a == b;\n")
		identity = true
	case:
		strings.write_string(&b, "  return true;\n")
	}
	start := strings.builder_len(g.funcs)
	sbprintf(&g.funcs, "static bool eq_%d(%s a, %s b) {{\n%s}}\n\n", id, ct.name, ct.name, strings.to_string(b))
	if !g.no_text do lab_con_cut(start, aprintf("eq_%d", id), lab_con_equality(&g, ct, ctype(t_bool), same, identity))
}

// Whether a value of this type can be unequal to itself, field by field, with no object of its own in the way: a float, or a list, an option, a
// result, a map or a union of types holding one. A record or a union is the same as itself as one object, whatever it holds, so it stops the search.
// It has no other end and needs none: each step is to a part of the type as written, an argument, a member or an option's or result's own argument,
// and a type can hold itself only through a record or a union, as an alias of itself is refused.
holds_nan :: proc(t: ^Type) -> bool {
	if t == nil do return false
	#partial switch t.kind {
	case .Prim:
		return is_float_prim(t.prim)
	case .Set:
		for m in type_members(t) do if holds_nan(m) do return true
	case .Named:
		switch {
		case is_by_value_union(t.info):
			if g.ir_only != nil {
				for a in t.args do if holds_nan(a) do return true
				return false
			}
			for _, i in t.info.variants do for slot in variant_slots(t, i) do if holds_nan(slot.ct.type) do return true
		case changing_collection(t.info):
			return false
		case is_list(t.info), is_table(t.info) && !t.info.is_mutable:
			for a in t.args do if holds_nan(a) do return true
		}
	}
	return false
}

// `hash_N`, what a map places a value by, and `hashOf`'s, the same in every run. Or with `keyed`, `khash_N`, what a map places it by once a run of its
// index has grown long: keyed for each run, for every string and number in it (see `sl_map_hash_bytes`). Only what's in the value is keyed: a tag, a length
// or an address is no key's choice.
@(private = "file")
need_hash :: proc(ct: ^C_Type, keyed := false) {
	if keyed ? ct.khash : ct.hash do return
	if keyed do ct.khash = true
	else do ct.hash = true
	id := ct.id
	stable := !keyed
	name := keyed ? "khash" : "hash"
	string_hash, int_hash := stable ? "sl_string_hash" : "sl_map_hash_string", stable ? "sl_hash_int" : "sl_map_hash_int"
	sbprintf(&g.protos, "static uint64_t %s_%d(%s a);\n", name, id, ct.name)
	b := strings.builder_make(context.temp_allocator)
	t := ct.type
	shape: Lab_Mem_Shape // for the IR
	identity := false
	#partial switch t.kind {
	case .Prim:
		switch {
		case is_string_ct(ct): sbprintf(&b, "  return %s(a);\n", string_hash)
		case t.prim == .Decimal: sbprintf(&b, "  return %s(a);\n", stable ? "sl_dec_hash" : "sl_dec_map_hash")
		// `-0.0 == 0.0`, so they must hash alike, though their bits differ.
		case is_float_prim(t.prim): sbprintf(&b, "  double d = a == 0 ? 0.0 : a; uint64_t bits; memcpy(&bits, &d, 8); return %s(bits);\n", int_hash)
		case: sbprintf(&b, "  return %s((uint64_t)a);\n", int_hash)
		}
	case .Named:
		switch {
		case is_by_value_union(t.info), t.info.kind == .Union:
			access := is_by_value_union(t.info) ? "a." : "a->"
			sbprintf(&b, "  uint64_t h = sl_hash_int((uint64_t)%stag);\n  switch (%stag) {{\n", access, access)
			if ct.heap do shape = {kind = .Union, header = ct.root ? 24 : 16, arms = make([][]Lab_Mem_Slot, len(t.info.variants), context.temp_allocator)}
			for _, i in t.info.variants {
				slots := variant_slots(t, i)
				if len(slots) == 0 do continue
				if ct.heap {
					shape.arms[i] = make([]Lab_Mem_Slot, len(slots), context.temp_allocator)
					for slot, j in slots do shape.arms[i][j].ct = slot.ct
				}
				sbprintf(&b, "  case %d:\n", i)
				for slot in slots {
					if keyed && !is_by_value_union(t.info) && holds_nan(slot.ct.type) {
						need_eq(slot.ct)
						field := tprintf("a->as.%s.%s", c_variant(t.info.variants[i].name), slot.name)
						sbprintf(&b, "    if (!eq_%d(%s, %s)) return sl_map_hash_int((uint64_t)(uintptr_t)a);\n", slot.ct.id, field, field)
					}
				}
				for slot in slots {
					need_hash(slot.ct, keyed)
					sbprintf(&b, "    h = sl_hash_combine(h, %s_%d(%sas.%s.%s));\n", name, slot.ct.id, access, c_variant(t.info.variants[i].name), slot.name)
				}
				strings.write_string(&b, "    break;\n")
			}
			strings.write_string(&b, "  default: break;\n  }\n  return h;\n")
		case changing_collection(t.info):
			strings.write_string(&b, "  return sl_hash_int((uint64_t)(uintptr_t)a);\n")
			identity = true
		case is_list(t.info):
			item := ctype(t.args[0])
			need_hash(item, keyed)
			shape = {kind = .Items, header = twin_is_root(t) ? 24 : 16, slots = make([]Lab_Mem_Slot, 1, context.temp_allocator)}
			shape.slots[0].ct = item
			sbprintf(&b, "  uint64_t h = sl_hash_int((uint64_t)a->f_length);\n  for (int64_t i = 0; i < a->f_length; i++) h = sl_hash_combine(h, %s_%d(a->items[i]));\n  return h;\n", name, item.id)
		case is_table(t.info) && !t.info.is_mutable:
			// Equal maps and sets hash alike, as `==` finds them equal whatever order their entries went in: each entry's hash is added.
			k := ctype(t.args[0])
			need_hash(k, keyed)
			shape = {kind = .Table, slots = make([]Lab_Mem_Slot, 2, context.temp_allocator)}
			shape.slots[0].ct, shape.slots[1].ct = k, ctype(len(t.args) > 1 ? t.args[1] : t_void)
			sbprintf(&b, "  uint64_t h = sl_hash_int((uint64_t)a->f_length);\n  for (int64_t i = 0; i < a->used; i++) {{\n    if (a->entries[i].hash & SL_ENTRY_DEAD) continue;\n    uint64_t e = %s_%d(a->entries[i].k);\n", name, k.id)
			if len(t.args) > 1 {
				v := ctype(t.args[1])
				need_hash(v, keyed)
				sbprintf(&b, "    e = sl_hash_combine(e, %s_%d(a->entries[i].v));\n", name, v.id)
			}
			strings.write_string(&b, "    h += sl_hash_int(e);\n  }\n  return h;\n")
		case t.info.is_mutable, is_table(t.info):
			strings.write_string(&b, "  return sl_hash_int((uint64_t)(uintptr_t)a);\n")
			identity = true
		case t.info.kind == .Interface:
			strings.write_string(&b, "  return sl_hash_int((uint64_t)(uintptr_t)a.self);\n")
			identity = true
		case is_c_whole(t):
			strings.write_string(&b, "  return sl_hash_int((uint64_t)(uintptr_t)a);\n")
			identity = true
		case:
			// A record that isn't equal to itself field by field, as one holding a NaN isn't, is equal only to itself, as the one object: a keyed map
			// places it by where it is, so such records don't all share one place.
			if keyed {
				for f in t.info.fields {
					field := field_ctype(t, f.type)
					if !holds_nan(field.type) do continue
					need_eq(field)
					sbprintf(&b, "  if (!eq_%d(a->%s, a->%s)) return sl_map_hash_int((uint64_t)(uintptr_t)a);\n", field.id, c_field(f.name), c_field(f.name))
				}
			}
			strings.write_string(&b, "  uint64_t h = 17;\n")
			shape = {kind = is_c_whole(t) ? .Unknown : .Fields, header = ct.root ? 24 : 16, slots = make([]Lab_Mem_Slot, len(t.info.fields), context.temp_allocator)}
			for f, i in t.info.fields {
				field := field_ctype(t, f.type)
				need_hash(field, keyed)
				shape.slots[i].ct = field
				sbprintf(&b, "  h = sl_hash_combine(h, %s_%d(a->%s));\n", name, field.id, c_field(f.name))
			}
			strings.write_string(&b, "  return h;\n")
		}
	case .Set:
		strings.write_string(&b, "  switch (a.tag) {\n")
		for m, i in type_members(t) {
			member := ctype(m)
			need_hash(member, keyed)
			sbprintf(&b, "  case %d: return sl_hash_combine(%d, %s_%d(a.as.sl_m%d));\n", i, i, name, member.id, i)
		}
		strings.write_string(&b, "  default: return 0;\n  }\n")
	case .Fn:
		strings.write_string(&b, "  return sl_hash_int((uint64_t)(uintptr_t)a);\n")
		identity = true
	case:
		strings.write_string(&b, "  return 0;\n")
	}
	start := strings.builder_len(g.funcs)
	sbprintf(&g.funcs, "static uint64_t %s_%d(%s a) {{\n%s}}\n\n", name, id, ct.name, strings.to_string(b))
	if !g.no_text do lab_con_cut(start, aprintf("%s_%d", name, id), lab_con_hashing(&g, ct, shape, identity, keyed))
}

// A function ordering two values it only reads, for `<` and `sortedBy`, or "" if the type has no order. This goes by type and not by C type,
// as a new type is its base in memory and can have a `compare` of its own.
cmp_fn :: proc(t: ^Type) -> string {
	t := canon(t)
	if t.kind == .Variant do t = parent_of(t)
	ct := ctype(t)
	method := order_method(t)
	if t.kind == .Prim {
		if t.prim == .Bool do return ""
		if !ct.cmp {
			ct.cmp = true
			body := is_string_ct(ct) ? "return sl_string_cmp(a, b);" : t.prim == .Decimal ? "return sl_dec_cmp(a, b);" : "return a < b ? -1 : a > b;"
			// A sort needs a total order, so NaN goes after every other float and equals another NaN. `<` on two floats stays IEEE's.
			if t.prim == .Float || t.prim == .F32 do body = "return a < b ? -1 : a > b ? 1 : a == a ? (b == b ? 0 : -1) : (b == b ? 1 : 0);"
			if g.lab_split_size == 0 {
				sbprintf(&g.protos, "static int cmp_%d(%s a, %s b) {{ %s }}\n", ct.id, ct.name, ct.name, body)
			} else {
				sbprintf(&g.protos, "static int cmp_%d(%s a, %s b);\n", ct.id, ct.name, ct.name)
				start := strings.builder_len(g.funcs)
				sbprintf(&g.funcs, "static int cmp_%d(%s a, %s b) {{ %s }}\n\n", ct.id, ct.name, ct.name, body)
				if !g.no_text do lab_con_cut(start, aprintf("cmp_%d", ct.id), lab_con_ordering(&g, ct))
			}
		}
		return aprintf("cmp_%d", ct.id)
	}
	if t.kind != .Named do return ""
	if method == nil && t.info.kind == .Distinct && t.info.base != nil do return cmp_fn(subst(t.info.base, t.info.params, t.args))
	if method == nil && !t.info.is_tuple do return ""
	key := tprintf("%s%s", type_key(t), held_part(t)) // `Box<Kinds.Late>`'s `compare`, or a tuple's of one, can be another instance than `Box<Kinds>`'s
	if name, ok := g.cmps[key]; ok {
		if c.started_lets > 0 do needs(name)
		return name
	}
	name := aprintf("cmp_v%d", stable_id(tprintf("cmp %s", key)))
	g.cmps[strings.clone(key)] = name // before anything inside it, for a type whose `compare` compares another of itself
	if c.started_lets > 0 do needs(name) // as when it's made already, so a let's start that makes it reaches what its `compare` reads
	saved_node := enter_node(name)
	defer gf.node = saved_node
	sbprintf(&g.protos, "static int %s(%s a, %s b);\n", name, ct.name, ct.name)
	b := strings.builder_make(context.temp_allocator)
	memory: ^Lab_Function
	if method != nil {
		// `compare` owns its arguments, like any function. If it panics the answer doesn't matter, but no more of them should run.
		if g.tasks do strings.write_string(&b, "  if (sl_unwinding) return 0;\n")
		compare := instance(method, own_params(method), t.args).name
		sbprintf(&b, "  %s\n  %s\n  int64_t r = %s(a, b);\n  return r < 0 ? -1 : r > 0;\n", retain_of(ct, "a"), retain_of(ct, "b"), compare)
		if !g.no_text do memory = lab_con_order_method(&g, name, ct, compare)
	} else {
		strings.write_string(&b, "  int r;\n")
		slots := make([]Lab_Mem_Slot, len(t.info.fields), context.temp_allocator)
		with := make([]string, len(t.info.fields), context.temp_allocator)
		for f, i in t.info.fields {
			inner := cmp_fn(subst(f.type, t.info.params, t.args))
			if inner == "" do return ""
			slots[i].ct, with[i] = field_ctype(t, f.type), inner
			sbprintf(&b, "  if ((r = %s(a->%s, b->%s)) != 0) return r;\n", inner, c_field(f.name), c_field(f.name))
		}
		strings.write_string(&b, "  return 0;\n")
		if !g.no_text do memory = lab_con_order_parts(&g, name, ct, slots, with)
	}
	start := strings.builder_len(g.funcs)
	sbprintf(&g.funcs, "static int %s(%s a, %s b) {{\n%s}}\n\n", name, ct.name, ct.name, strings.to_string(b))
	if !g.no_text do lab_con_cut(start, name, memory)
	return name
}

// The method `${value}` calls, if its type has one. Numbers and strings don't: `int.toString` is written with `${self}`. With `name` as `debug`, it's the
// form a type gives for `debug()` and inside other values instead, such as a URL's with its password as `***`, where its `toString` has to show it.
to_string_method :: proc(t: ^Type, name := "toString") -> ^Fn_Info {
	if t.kind != .Named && t.kind != .Variant do return nil
	f, ok := t.info.methods[name]
	if !ok || !f.has_self || !refines_only(f, t.args) do return nil
	// Anything else it takes has a default written out, which `show_call` gives it.
	for p, i in f.params {
		if !p.has_default || !is_default_literal(f.decl.args[i].default) do return nil
	}
	ret := prune(f.ret)
	if ret == nil || ret.kind != .Prim || ret.prim != .String do return nil
	return f
}

// The method that shows a value: inside another value, its `debug` if it has one, and otherwise its `toString`.
show_method :: proc(t: ^Type, inside: bool) -> ^Fn_Info {
	if inside {
		if f := to_string_method(t, "debug"); f != nil do return f
	}
	return to_string_method(t)
}

// A type of one value holding something with a `toString` of its own shows as that, unless it has one too. Otherwise `type Password(Redacted<string>) where ...` would go straight to the fields.
shown_as :: proc(t: ^Type, inside := true) -> ^Type {
	t := canon(t)
	for t.kind == .Named && t.info.kind == .Distinct && t.info.base != nil && show_method(t, inside) == nil && !hides_its_insides(t) {
		base := canon_in(t.info.base, t.info.params, t.args)
		if base.kind != .Named do break
		t = base
	}
	return t
}

// C that appends a value as it's shown inside another, or by itself in `${value}` when not `inside`. This goes by type and not by C type, as a new type is
// its base in memory. `value` is borrowed, and `toString` owns its `self` like any function, so it gets a reference of its own. Inside
// another, a value of an interface is what it holds, shown as that would be (`held_show`), as its `toString` needn't hide what that type's
// `debug` does.
@(private = "file")
show_call :: proc(t: ^Type, b, value: string, inside := true) -> string {
	t := shown_as(t, inside)
	if inside && shows_what_it_holds(t) do return held_show_call(t, b, value, false)
	ct := ctype(t)
	f := show_method(t, inside)
	if f == nil && hides_its_insides(t) do return tprintf("sl_b_text(%s, %s);", b, c_string(t.info.name))
	if f == nil do return tprintf("%s(%s, %s);", need_show(ct, t), b, value)
	call: string
	if f.owner.kind == .Interface {
		index := 0
		for name, i in sorted_methods(f.owner) {
			if name == f.name do index = i
		}
		call = tprintf("((SlString *(*)(SlObj *))%s.vt[%d])(%s.self)", value, index, value)
	} else {
		inst := instance(f, own_params(f), t.args)
		defaults := strings.builder_make(context.temp_allocator)
		for _, i in f.params do sbprintf(&defaults, ", %s", default_c(f.decl.args[i].default, inst.params[i + 1]))
		call = tprintf("%s(%s%s)", inst.name, value, strings.to_string(defaults))
	}
	// If it panics or is cancelled there's no string, and whatever is around it mustn't call any more of them.
	if g.tasks do return tprintf("if (!sl_unwinding) {{ %s SlString *sl_shown = %s; if (sl_shown) {{ sl_b_string(%s, sl_shown); sl_release(sl_shown); }} }}", retain_of(ct, value), call, b)
	return tprintf("{{ %s SlString *sl_shown = %s; sl_b_string(%s, sl_shown); sl_release(sl_shown); }}", retain_of(ct, value), call, b)
}

// A prelude type that's only what the runtime holds for it, behind `$Erased`, as `Atom`, `Cancel` and `Weak` are. It shows as its name, as a
// `Channel` does: its fields are nothing a program can read.
hides_its_insides :: proc(t: ^Type) -> bool {
	erased :: proc(t: ^Type) -> bool {
		t := canon(t)
		if t.kind != .Named do return false
		if t.info.is_prelude && t.info.name == "$Erased" do return true
		for a in t.args do if erased(a) do return true
		return false
	}
	if t.kind != .Named || !t.info.is_prelude do return false
	if t.info.kind == .Distinct do return t.info.base != nil && erased(t.info.base)
	if t.info.kind != .Record || len(t.info.fields) == 0 do return false
	for f in t.info.fields do if !erased(f.type) do return false
	return true
}

// C for what `${value}` writes: a string as itself, not quoted. Quotes are for strings shown inside other values. `debug()` is this with a type's
// own `debug` chosen as it is `inside` another value.
@(private = "file")
interpolate_call :: proc(t: ^Type, b, value: string, inside := false) -> string {
	t := shown_as(t, inside)
	if inside && shows_what_it_holds(t) do return held_show_call(t, b, value, true)
	if show_method(t, inside) == nil && is_string_ct(ctype(t)) do return tprintf("sl_b_string(%s, %s);", b, value)
	if show_method(t, inside) == nil && t.kind == .Prim && t.prim == .Char do return tprintf("sl_b_char(%s, %s);", b, value)
	return show_call(t, b, value, inside)
}

// The function that shows a `t`, made the first time: one for each C type, or one of its own for a type holding a variant whose `toString`
// is made for that variant (see `held_part`), as a list of them shows each with it.
need_show :: proc(ct: ^C_Type, t: ^Type) -> string {
	t := canon(t)
	if t.kind == .Variant do t = parent_of(t) // shown as its union is
	id := ct.id
	if apart := held_part(t); apart != "" {
		key := tprintf("%s%s", type_key(t), apart)
		name, made := g.shows_apart[key]
		if !made {
			id = stable_id(tprintf("show %s", key))
			name = aprintf("show_%d", id)
			g.shows_apart[strings.clone(key)] = name
		}
		if c.started_lets > 0 do needs(name)
		if !made do emit_show(ct, t, id)
		return name
	}
	if c.started_lets > 0 do needs(tprintf("show_%d", id))
	if !ct.show {
		ct.show = true
		// Made from the first type that had this C type, as a new type is its base in memory, unless that held a variant that's made for itself.
		emit_show(ct, held_part(ct.type) == "" ? ct.type : t, id)
	}
	return tprintf("show_%d", id)
}

@(private = "file")
emit_show :: proc(ct: ^C_Type, t: ^Type, id: int) {
	saved_node := enter_node(aprintf("show_%d", id))
	defer gf.node = saved_node
	sbprintf(&g.protos, "static void show_%d(SlBuilder *b, %s a);\n", id, ct.name)
	b := strings.builder_make(context.temp_allocator)
	#partial switch t.kind {
	case .Void, .Never, .Poison, .Var:
		strings.write_string(&b, "  sl_b_text(b, \"()\");\n")
	case .Prim:
		sbprintf(&b, "  %s(b, a);\n", prim_shown(ct, t))
	case .Fn:
		strings.write_string(&b, "  sl_b_text(b, \"<fn>\");\n")
	case .Set:
		strings.write_string(&b, "  switch (a.tag) {\n")
		for m, i in type_members(t) {
			sbprintf(&b, "  case %d: %s break;\n", i, show_call(m, "b", tprintf("a.as.sl_m%d", i)))
		}
		strings.write_string(&b, "  default: break;\n  }\n")
	case .Named:
		switch {
		case is_by_value_union(t.info), t.info.kind == .Union:
			access := is_by_value_union(t.info) ? "a." : "a->"
			sbprintf(&b, "  switch (%stag) {{\n", access)
			for variant, i in t.info.variants {
				slots := make([dynamic]Slot, context.temp_allocator)
				for slot in variant_slots(t, i) {
					// `Ok()`, as it's written: a `void` has nothing to show.
					if prune(slot.type).kind != .Void do append(&slots, slot)
				}
				name := variant.name
				sbprintf(&b, "  case %d:\n    sl_b_text(b, \"%s\");\n", i, name)
				has_names := len(variant.fields) > 0
				if len(variant_slots(t, i)) > 0 && len(slots) == 0 do strings.write_string(&b, "    sl_b_text(b, \"()\");\n")
				if len(slots) > 0 do sbprintf(&b, "    sl_b_text(b, \"%s\");\n", has_names ? " { " : "(")
				for slot, j in slots {
					if j > 0 do strings.write_string(&b, "    sl_b_text(b, \", \");\n")
					if has_names do sbprintf(&b, "    sl_b_text(b, \"%s: \");\n", variant.fields[j].name)
					sbprintf(&b, "    %s\n", show_call(slot.type, "b", tprintf("%sas.%s.%s", access, c_variant(name), slot.name)))
				}
				if len(slots) > 0 do sbprintf(&b, "    sl_b_text(b, \"%s\");\n", has_names ? " }" : ")")
				strings.write_string(&b, "    break;\n")
			}
			strings.write_string(&b, "  default: break;\n  }\n")
		case is_list(t.info):
			sbprintf(&b, "  sl_b_text(b, \"[\");\n  for (int64_t i = 0; i < a->f_length; i++) {{\n    if (i > 0) sl_b_text(b, \", \");\n    %s\n  }}\n  sl_b_text(b, \"]\");\n", show_call(t.args[0], "b", "a->items[i]"))
		case is_table(t.info):
			strings.write_string(&b, "  sl_b_text(b, \"{\");\n  bool first = true;\n  for (int64_t i = 0; i < a->used; i++) {\n    if (a->entries[i].hash & SL_ENTRY_DEAD) continue;\n    if (!first) sl_b_text(b, \", \");\n    first = false;\n")
			sbprintf(&b, "    %s\n", show_call(t.args[0], "b", "a->entries[i].k"))
			if len(t.args) > 1 {
				sbprintf(&b, "    sl_b_text(b, \": \");\n    %s\n", show_call(t.args[1], "b", "a->entries[i].v"))
			}
			strings.write_string(&b, "  }\n  sl_b_text(b, \"}\");\n")
		case t.info.kind == .Interface:
			sbprintf(&b, "  sl_b_text(b, \"<%s>\");\n", t.info.name)
		case t.info.is_tuple:
			strings.write_string(&b, "  sl_b_text(b, \"(\");\n")
			for f, i in t.info.fields {
				if i > 0 do strings.write_string(&b, "  sl_b_text(b, \", \");\n")
				sbprintf(&b, "  %s\n", show_call(subst(f.type, t.info.params, t.args), "b", tprintf("a->%s", c_field(f.name))))
			}
			strings.write_string(&b, "  sl_b_text(b, \")\");\n")
		case:
			// A query's row has a name only the compiler knows, so it's its fields, as the checker shows its type.
			row := is_query_row(t.info)
			if !row do sbprintf(&b, "  sl_b_text(b, \"%s\");\n", t.info.name)
			// What a struct keeps of C's is shown as it's declared: `Status { .. }`.
			rest := is_c_whole(t)
			if len(t.info.fields) > 0 || rest do strings.write_string(&b, row ? "  sl_b_text(b, \"{ \");\n" : "  sl_b_text(b, \" { \");\n")
			for f, i in t.info.fields {
				if i > 0 do strings.write_string(&b, "  sl_b_text(b, \", \");\n")
				sbprintf(&b, "  sl_b_text(b, \"%s: \");\n  %s\n", f.name, show_call(subst(f.type, t.info.params, t.args), "b", tprintf("a->%s", c_field(f.name))))
			}
			if rest do strings.write_string(&b, len(t.info.fields) > 0 ? "  sl_b_text(b, \", ..\");\n" : "  sl_b_text(b, \"..\");\n")
			if len(t.info.fields) > 0 || rest do strings.write_string(&b, "  sl_b_text(b, \" }\");\n")
		}
	}
	body := strings.to_string(b)
	// Only something mutable can be on a cycle, as a child that points back at its parent, so that's where it stops: at one it's already inside.
	// A value of an interface is shown by its name alone, so it's on none.
	if t.kind == .Named && t.info.is_mutable && t.info.kind != .Interface && !is_by_value_union(t.info) {
		body = tprintf("  if (sl_b_showing(b, a)) {{\n    sl_b_text(b, \"<cycle>\");\n    return;\n  }}\n  SlShowing here = {{a, b->showing}};\n  b->showing = &here;\n%s  b->showing = here.outer;\n", body)
	}
	start := strings.builder_len(g.funcs)
	sbprintf(&g.funcs, "static void show_%d(SlBuilder *b, %s a) {{\n%s}}\n\n", id, ct.name, body)
	lab_con_cut_again(start, {what = .Show, ct = ct, type = t, id = id, prim = t.kind == .Prim ? prim_shown(ct, t) : ""})
}

// The runtime's function that shows a value of a primitive type inside another.
prim_shown :: proc(ct: ^C_Type, t: ^Type) -> string {
	switch {
	case is_string_ct(ct): return "sl_b_quoted"
	case t.prim == .Bool: return "sl_b_bool"
	case t.prim == .Char: return "sl_b_char_quoted"
	case t.prim == .F32: return "sl_b_f32"
	case t.prim == .Decimal: return "sl_b_dec"
	case is_float_prim(t.prim): return "sl_b_float"
	case t.prim == .U8, t.prim == .U16, t.prim == .U32, t.prim == .U64: return "sl_b_uint"
	}
	return "sl_b_int"
}

// The prelude's `debug`, which takes limits.
@(private = "file")
is_debug :: proc(f: ^Fn_Info) -> bool {
	return f != nil && f.owner == nil && f.library == "prelude" && f.name == "debug"
}

// A prelude built-in that has taken parameters since it was first written: how many it had then, after `self`, and what tells the instance given the
// new ones apart. `debug` took limits, and `Scope.spawn` took `on:`. It's 0 for any other.
@(private = "file")
grew_params :: proc(f: ^Fn_Info) -> (had: int, apart: string) {
	if is_debug(f) do return 1, " with limits"
	if f != nil && f.owner != nil && f.owner.is_prelude && f.owner.name == "Scope" && f.name == "spawn" do return 1, " on a core"
	return 0, ""
}

// Whether a call gives anything past the first `had` parameters, as `debug(x, depth: 2)` and `s.spawn(task, on: 1)` do.
gives_past :: proc(slots: []^Expr, had: int) -> bool {
	for slot, i in slots do if i >= had && slot != nil do return true
	return false
}

// A built-in as it was before it took more parameters, of only those it had (`grew_params`): what a call that gives none of the new ones calls, so
// its C is what it was. One that gives any is another instance: `debug`'s is shown by `need_cut`'s functions, and `spawn`'s calls `sl_spawn_on`.
@(private = "file")
as_it_was :: proc(f: ^Fn_Info, had: int) -> ^Fn_Info {
	if kept, ok := g.as_it_was[f]; ok do return kept
	decl := new(Fn_Decl)
	decl^ = f.decl^
	decl.args = f.decl.args[:had]
	kept := new(Fn_Info)
	kept^ = f^
	kept.decl, kept.params = decl, f.params[:had]
	kept.borrow_state, kept.borrows = .Unchecked, nil
	g.as_it_was[f] = kept
	return kept
}

// A function whose body is Sloppy, called with a parameter whose default is `None` left out, is made for that call without it: the
// parameter's gone from its C, and in its body it's `None` (`Fn_Ctx.dropped`), so a `let ... else` or `if let` on it is only what it is
// then. A call that gives it calls the function with it, and that's another C function only where both are called. A function's value,
// an interface's table and whatever else isn't a call written out have every parameter. So a program whose calls leave one out has the
// C it would have if the function didn't take it: its name, and what its body comes to. Not a built-in or an `extern`, whose C names
// its parameters by their places, nor a function with `comptime` parameters or a template, which are made for each call already.
Without_Key :: struct {
	f:    ^Fn_Info, // with every parameter
	left: u64, // those left out, by their places among those written
}

// What leaving out `f`'s parameters turns on: those it can leave out as written, those a `let ... else` or an `if let` is on, and where it
// hands one as it is to a function.
@(private = "file")
Drop_Facts :: struct {
	allowed: u64,
	folds:   u64,
	handed:  []Handed_On,
}

@(private = "file")
drop_facts :: proc(f: ^Fn_Info) -> Drop_Facts {
	if f == nil do return {}
	if known, ok := g.drop_facts[f]; ok do return known
	ready_body(f)
	facts := Drop_Facts{}
	if f.decl == nil || f.decl.body == nil || f.decl.is_extern || f.decl.is_generated || f.decl.reads_types || f.decl.is_fixture || f.decl.fixture_host do return facts
	if f.specialization != nil || f.taken != nil || f.default_of != nil || (f.owner != nil && f.owner.kind == .Interface) do return facts
	if _, made := g.made_without[f]; made do return facts
	for a in f.decl.args do if a.comptime do return facts
	for a, i in f.decl.args {
		if i >= 64 || a.default == nil || i >= len(f.bindings) || i >= len(f.params) do continue
		if name, is_name := a.default.v.(Ident); !is_name || name.name != "None" do continue
		t := prune(f.params[i].type)
		if t == nil || t.kind != .Named || t.info != option_info do continue
		if b := f.bindings[i]; b == nil || b.is_var || b.assigned || b.boxed do continue
		facts.allowed |= 1 << uint(i)
	}
	if facts.allowed == 0 do return facts
	walk := Asks_Walk{of = f.bindings[:]}
	asks_block(&walk, f.decl.body)
	facts.folds, facts.handed = walk.folds, walk.handed[:]
	// Only candidates take part in the fixed point. For everything
	// else droppable_of alone remembers the zero.
	g.drop_facts[f] = facts
	return facts
}

// Which of `f`'s parameters a call can leave out, by their places among those written: see `Without_Key`. Only one leaving out takes
// something away from: one a `let ... else` or an `if let` is on, or that's handed as it is to a function that can leave out what it's
// given. Any other is only read, which the C compiler does as well with `emit_unasked`'s constant, and leaving it out would only change
// how it inlines the function. Functions that hand parameters to each other are worked out together, to what follows from what each
// folds, so the answer is the same whichever of them the program reaches first.
@(private = "file")
droppable_params :: proc(f: ^Fn_Info) -> u64 {
	if f == nil do return 0
	if known, ok := g.droppable_of[f]; ok do return known
	if drop_facts(f).allowed == 0 {
		g.droppable_of[f] = 0
		return 0
	}
	// Each function `f` hands a parameter to, as it is, and each they hand one to, that isn't known yet.
	group := make([dynamic]^Fn_Info, context.temp_allocator)
	worth := make(map[^Fn_Info]u64, context.temp_allocator)
	append(&group, f)
	worth[f] = 0
	for i := 0; i < len(group); i += 1 {
		for h in drop_facts(group[i]).handed {
			if h.to in worth do continue
			if known, ok := g.droppable_of[h.to]; ok {
				worth[h.to] = known
			} else if drop_facts(h.to).allowed != 0 {
				append(&group, h.to)
				worth[h.to] = 0
			} else {
				g.droppable_of[h.to] = 0
			}
		}
	}
	for x in group do worth[x] = drop_facts(x).allowed & drop_facts(x).folds
	for changed := true; changed; {
		changed = false
		for x in group {
			facts := drop_facts(x)
			for h in facts.handed {
				bit := u64(1) << uint(h.index)
				if h.slot >= 64 || facts.allowed & bit == 0 || worth[x] & bit != 0 do continue
				if worth[h.to] & (1 << uint(h.slot)) != 0 {
					worth[x] |= bit
					changed = true
				}
			}
		}
	}
	for x in group do g.droppable_of[x] = worth[x]
	return worth[f]
}

// A function a program calls both with a parameter and without it would be two C functions, where it was one before, which only makes the
// program bigger. So each pass notes, for each function and the types it's made for, which of those parameters every call leaves out and
// which any does (`note_called_ways`), and one that's left out by some and not by others is kept by every call in the next pass
// (`kept_both_ways`, from `marks_grew`), which makes the one function it was: a program that never does has one pass.
@(private = "file")
Called_Ways :: struct {
	every, some: u64,
}

// What's kept, by `ways_key`, from the passes before: see `Called_Ways`.
kept_both_ways: map[string]u64

@(private = "file")
ways_key :: proc(f: ^Fn_Info, to: []^Type) -> string {
	b := strings.builder_make(context.temp_allocator)
	sbprintf(&b, "%d", uint(uintptr(f)))
	for t in to do sbprintf(&b, ",%s", type_key(canon(t)))
	return strings.to_string(b)
}

// Which of `f`'s parameters, made for `to`, a call can leave out in this pass.
@(private = "file")
leavable :: proc(f: ^Fn_Info, to: []^Type) -> u64 {
	allowed := droppable_params(f)
	if allowed == 0 do return 0
	if passes_ahead() {
		key := ways_key(f, to)
		kept_ahead(f, key)
		return allowed &~ (kept_both_ways[key] or_else 0)
	}
	if len(kept_both_ways) == 0 do return allowed
	return allowed &~ (kept_both_ways[ways_key(f, to)] or_else 0)
}

@(private = "file")
note_called_ways :: proc(f: ^Fn_Info, to: []^Type) {
	full, left := f, u64(0)
	if key, made := g.made_without[f]; made do full, left = key.f, key.left
	if leavable(full, to) == 0 do return
	key := ways_key(full, to)
	if ways, ok := g.called_ways[key]; ok {
		ways.every &= left
		ways.some |= left
		g.called_ways[key] = ways
		if !g.retry_known && newly_mixed(key, ways) != 0 do g.retry_known = true
	} else {
		g.called_ways[strings.clone(key)] = {every = left, some = left}
	}
}

// Once calls disagree on a parameter they can't agree again in this pass. Only the next pass keeps it.
@(private = "file")
newly_mixed :: proc(key: string, ways: Called_Ways) -> u64 {
	both := ways.some &~ ways.every
	if both == 0 do return 0
	return both &~ (kept_both_ways[key] or_else 0)
}

// Whether this pass found a function called both ways that the passes before didn't keep, and if so, keeps it for the next.
@(private = "file")
kept_grew :: proc() -> bool {
	grew := false
	for key, ways in g.called_ways {
		both := newly_mixed(key, ways)
		if both == 0 do continue
		kept_both_ways[strings.clone(key)] |= both
		grew = true
	}
	return grew
}

// Which of those a call with these slots leaves out: one it doesn't give, or gives `None`, or one of the function's own that's left out,
// which is `None` too, if it's of the parameter's type, so that it isn't made `Some`. Recursion passes on what it was given so.
@(private = "file")
left_out :: proc(f: ^Fn_Info, slots: []^Expr, from, to: []^Type, allowed: u64) -> u64 {
	if allowed == 0 do return 0
	mask := u64(0)
	for i in 0 ..< len(f.decl.args) {
		bit := u64(1) << uint(i)
		if i >= 64 || allowed & bit == 0 do continue
		slot := i < len(slots) ? slots[i] : nil
		if slot == nil {
			mask |= bit
			continue
		}
		name, is_name := slot.v.(Ident)
		if !is_name do continue
		is_none := false
		#partial switch res in slot.res {
		case Res_Unit: is_none = name.name == "None" && res.info == option_info
		case Res_Local: is_none = gf.fc != nil && res.binding in gf.fc.dropped
		}
		if is_none && types_equal(canon(mono(slot.type)), canon_in(f.params[i].type, from, to)) do mask |= bit
	}
	return mask
}

// `f` without the parameters `left`, made once.
@(private = "file")
without_params :: proc(f: ^Fn_Info, left: u64) -> ^Fn_Info {
	key := Without_Key{f, left}
	if made, ok := g.without[key]; ok do return made
	decl := new(Fn_Decl)
	decl^ = f.decl^
	args := make([dynamic]Param_Decl)
	params := make([dynamic]Param_Info)
	bindings := make([dynamic]^Binding)
	for a, i in f.decl.args {
		if i < 64 && left & (1 << uint(i)) != 0 do continue
		append(&args, a)
		append(&params, f.params[i])
		append(&bindings, f.bindings[i])
	}
	decl.args = args[:]
	made := new(Fn_Info)
	made^ = f^
	made.decl, made.params, made.bindings = decl, params[:], bindings[:]
	made.analyzed, made.borrow_state, made.borrows = false, .Unchecked, nil
	g.without[key] = made
	g.made_without[made] = key
	return made
}

// What tells an instance with any of the parameters a call can leave out from the one without them, which has the name the function
// would have if it didn't take them.
@(private = "file")
given_apart :: proc(f: ^Fn_Info, to: []^Type) -> string {
	full, left := f, u64(0)
	if key, made := g.made_without[f]; made do full, left = key.f, key.left
	given := leavable(full, to) &~ left
	if given == 0 do return ""
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, " given")
	for a, i in full.decl.args do if i < 64 && given & (1 << uint(i)) != 0 do sbprintf(&b, " %s", a.name)
	return strings.to_string(b)
}

// Where a local is in C: for a parameter the function was made without, `None`, written once it's read, so a type only it has isn't
// declared.
@(private = "file")
local_place :: proc(ctx: ^Fn_Ctx, b: ^Binding) -> string {
	if name, ok := ctx.names[b]; ok do return name
	t, dropped := ctx.dropped[b]
	if !dropped do return ""
	name := aprintf("((%s){{.tag = 1}})", ctype(t).name)
	ctx.names[b] = name
	return name
}

// Whether `e` reads a parameter the function was made without.
@(private = "file")
reads_dropped :: proc(e: ^Expr) -> bool {
	if e == nil || gf.fc == nil || len(gf.fc.dropped) == 0 do return false
	if _, is_name := e.v.(Ident); !is_name do return false
	local, is_local := e.res.(Res_Local)
	return is_local && local.binding in gf.fc.dropped
}

// The body of `debug` given limits: what it shows of the value, as `interpolate_call` with `inside`, cut short as it's written. A limit
// that isn't given is `None`, and none. The builder is runtime/cut.c's, which is given what writes this type, so it's once in a program.
@(private = "file")
debug_cut_body :: proc(inst: ^Instance) -> string {
	limit :: proc(i: int) -> string {
		return tprintf("sl_a%d.tag == 0 ? sl_a%d.as.v_f_Some.sl_p0 : INT64_MAX", i, i)
	}
	release := param_borrowed(inst.f, 0) ? "" : release_of(ctype(inst.to[0]), "sl_a0")
	return aprintf("  SlString *out = sl_cut_debug(%s, &sl_a0, %s, %s, %s, %s);\n%s  return out;\n", debug_writes(inst), limit(1), limit(2), limit(3), limit(4), release != "" ? tprintf("  %s\n", release) : "")
}

// The function that writes a value of what `debug`'s instance `inst` shows, cut short as `c` says, for runtime/cut.c's `sl_cut_debug`.
@(private = "file")
debug_writes :: proc(inst: ^Instance) -> string {
	shown := cut_top(inst.to[0], "a")
	g.cut_used = true
	ct := ctype(inst.to[0])
	write := tprintf("%s_writes", inst.name)
	sbprintf(&g.protos, "static void %s(SlBuilder *b, SlCut *c, const void *value);\n", write)
	start := strings.builder_len(g.funcs)
	sbprintf(&g.funcs, "static void %s(SlBuilder *b, SlCut *c, const void *value) {{\n  %s a = *(%s *)value;\n  %s\n}}\n\n", write, ct.name, ct.name, shown)
	lab_con_cut_again(start, {what = .Cut_At, type = inst.to[0], name = write, odd = true})
	return write
}

// Whether `debug` without limits checks itself against `debug` with none given, for a test: see `debug_with_limits_shows_what_debug_does`.
debug_both :: proc() -> bool {
	return os.get_env("SLOPPY_TEST_DEBUG_BOTH", context.temp_allocator) != ""
}

// `debug` without limits, which also writes the value as `debug` with no limit given does and says on standard error where that's different,
// for `debug_both`. A value held as an interface is compared too, as both show what it holds as that would be.
@(private = "file")
debug_checked_body :: proc(inst: ^Instance, plain: string) -> string {
	release := release_of(ctype(inst.to[0]), "sl_a0")
	// `short` cuts it at a byte, so a test can see that a difference is said.
	total := os.get_env("SLOPPY_TEST_DEBUG_BOTH", context.temp_allocator) == "short" ? "1" : "INT64_MAX"
	compared := tprintf("  SlString *cut = sl_cut_debug(%s, &sl_a0, INT64_MAX, INT64_MAX, INT64_MAX, %s);\n  if (out && cut && (out->len != cut->len || memcmp(out->bytes, cut->bytes, (size_t)out->len) != 0)) fprintf(stderr, \"debug with limits wrote %%.*s where debug wrote %%.*s\\n\", (int)cut->len, cut->bytes, (int)out->len, out->bytes);\n  sl_release(cut);\n", debug_writes(inst), total)
	return aprintf("  SlBuilder b;\n  sl_b_init(&b);\n  %s\n  SlString *out = sl_b_finish(&b);\n%s%s  return out;\n", plain, compared, release != "" ? tprintf("  %s\n", release) : "")
}

// C that writes `value`, the value `debug` with limits was given, into `b` as `c` says: a string or a `Char` as itself, as `${value}`
// writes it, and anything else as `cut_call` does.
@(private = "file")
cut_top :: proc(t: ^Type, value: string) -> string {
	t := shown_as(t, true)
	switch {
	case show_method(t, true) == nil && is_string_ct(ctype(t)): return tprintf("sl_cut_string(b, c, %s);", value)
	case show_method(t, true) == nil && t.kind == .Prim && t.prim == .Char: return tprintf("sl_b_char(b, %s);\n  sl_cut_over(b, c);", value)
	}
	return cut_call(t, value, top = true)
}

// C that writes a value inside another for `debug` with limits, into `b` as `c` says: as `show_call` does, through a function of
// `need_cut`'s, or by its own `debug` or `toString`, which only `total` cuts. A value held as an interface is what it holds, written as
// that would be, with the same limits (`held_show`): its interface's `toString` would be the held type's, which needn't hide what its
// `debug` does. `top` is for the value `debug` was given.
@(private = "file")
cut_call :: proc(t: ^Type, value: string, top := false) -> string {
	t := shown_as(t, true)
	if shows_what_it_holds(t) do return held_show_call(t, "b", value, top, with_limits = true)
	if show_method(t, true) != nil do return tprintf("if (!c->full) {{ %s sl_cut_over(b, c); }}", show_call(t, "b", value))
	if hides_its_insides(t) do return tprintf("sl_cut_text(b, c, %s);", c_string(t.info.name))
	return tprintf("%s(b, c, %s);", need_cut(t), value)
}

// The function that writes a `t` for `debug` with limits, made the first time it's asked for, as `need_show`'s are for `debug` without:
// one for each C type, from the first type that had it, so a type of one value is what it holds, or one for a type holding a variant.
need_cut :: proc(t: ^Type) -> string {
	t := canon(t)
	if t.kind == .Variant do t = parent_of(t) // shown as its union is
	ct := ctype(t)
	key: string
	if apart := held_part(t); apart != "" {
		key = tprintf("%s%s", type_key(t), apart)
	} else {
		key = ct.key
		if held_part(ct.type) == "" do t = ct.type
	}
	name, made := g.cut_shows[key]
	if !made {
		name = aprintf("cut_%d", stable_id(tprintf("cut %s", key)))
		g.cut_shows[strings.clone(key)] = name
	}
	if c.started_lets > 0 do needs(name)
	if !made do emit_cut(t, name)
	return name
}

// What `emit_show` writes, through `c`: a value inside others is `…` past `depth`, an item past `items` is `…` and so are the rest, and
// nothing more is written or walked once `total` is reached. A function is only called while there's room, so it doesn't ask: a map's
// value is after its key and `: `, so it asks there.
@(private = "file")
emit_cut :: proc(t: ^Type, name: string) {
	saved_node := enter_node(name)
	defer gf.node = saved_node
	ct := ctype(t)
	sbprintf(&g.protos, "static void %s(SlBuilder *b, SlCut *c, %s a);\n", name, ct.name)
	start := -1
	b := strings.builder_make(context.temp_allocator)
	Part :: struct {
		before, call: string,
	}
	// What's between `open` and `close`, each part after what's `before` it.
	parts :: proc(b: ^strings.Builder, open, close: string, parts: []Part, indent: string) {
		sbprintf(b, "%sif (sl_cut_open(b, c, \"%s\", \"%s\")) {{\n%s  do {{\n", indent, open, close, indent)
		for part, i in parts do sbprintf(b, "%s    if (!sl_cut_next(b, c, %d, \"%s\")) break;\n%s", indent, i, part.before, part.call != "" ? tprintf("%s    %s\n", indent, part.call) : "")
		sbprintf(b, "%s  }} while (0);\n%s  sl_cut_close(b, c, \"%s\");\n%s}}\n", indent, indent, close, indent)
	}
	#partial switch t.kind {
	case .Void, .Never, .Poison, .Var:
		strings.write_string(&b, "  sl_cut_text(b, c, \"()\");\n")
	case .Prim:
		if is_string_ct(ct) do strings.write_string(&b, "  sl_cut_quoted(b, c, a);\n")
		else do sbprintf(&b, "  %s(b, a);\n  sl_cut_over(b, c);\n", prim_shown(ct, t))
	case .Fn:
		strings.write_string(&b, "  sl_cut_text(b, c, \"<fn>\");\n")
	case .Set:
		strings.write_string(&b, "  switch (a.tag) {\n")
		for m, i in type_members(t) do sbprintf(&b, "  case %d: %s break;\n", i, cut_call(m, tprintf("a.as.sl_m%d", i)))
		strings.write_string(&b, "  default: break;\n  }\n")
	case .Named:
		switch {
		case is_by_value_union(t.info), t.info.kind == .Union:
			access := is_by_value_union(t.info) ? "a." : "a->"
			sbprintf(&b, "  switch (%stag) {{\n", access)
			for variant, i in t.info.variants {
				shown := make([dynamic]Part, context.temp_allocator)
				has_names := len(variant.fields) > 0
				for slot in variant_slots(t, i) {
					if prune(slot.type).kind == .Void do continue // `Ok()`, as it's written: a `void` has nothing to show
					before := tprintf("%s%s", len(shown) > 0 ? ", " : "", has_names ? tprintf("%s: ", variant.fields[len(shown)].name) : "")
					append(&shown, Part{before, cut_call(slot.type, tprintf("%sas.%s.%s", access, c_variant(variant.name), slot.name))})
				}
				sbprintf(&b, "  case %d:\n", i)
				switch {
				case len(shown) > 0: parts(&b, tprintf("%s%s", variant.name, has_names ? " { " : "("), has_names ? " }" : ")", shown[:], "    ")
				case len(variant_slots(t, i)) > 0: sbprintf(&b, "    sl_cut_text(b, c, \"%s()\");\n", variant.name)
				case: sbprintf(&b, "    sl_cut_text(b, c, \"%s\");\n", variant.name)
				}
				strings.write_string(&b, "    break;\n")
			}
			strings.write_string(&b, "  default: break;\n  }\n")
		case is_list(t.info):
			sbprintf(&b, "  if (sl_cut_open(b, c, \"[\", \"]\")) {{\n    for (int64_t i = 0; i < a->f_length; i++) {{\n      if (!sl_cut_next(b, c, i, i > 0 ? \", \" : \"\")) break;\n      %s\n    }}\n    sl_cut_close(b, c, \"]\");\n  }}\n", cut_call(t.args[0], "a->items[i]"))
		case is_table(t.info):
			strings.write_string(&b, "  if (sl_cut_open(b, c, \"{\", \"}\")) {\n    int64_t n = 0;\n    for (int64_t i = 0; i < a->used; i++) {\n      if (a->entries[i].hash & SL_ENTRY_DEAD) continue;\n      if (!sl_cut_next(b, c, n, n > 0 ? \", \" : \"\")) break;\n      n++;\n")
			sbprintf(&b, "      %s\n", cut_call(t.args[0], "a->entries[i].k"))
			if len(t.args) > 1 do sbprintf(&b, "      sl_cut_text(b, c, \": \");\n      if (!c->full) {{\n        %s\n      }}\n", cut_call(t.args[1], "a->entries[i].v"))
			strings.write_string(&b, "    }\n    sl_cut_close(b, c, \"}\");\n  }\n")
		case t.info.kind == .Interface:
			sbprintf(&b, "  sl_cut_text(b, c, \"<%s>\");\n", t.info.name)
		case t.info.is_tuple:
			shown := make([dynamic]Part, context.temp_allocator)
			for f, i in t.info.fields do append(&shown, Part{i > 0 ? ", " : "", cut_call(subst(f.type, t.info.params, t.args), tprintf("a->%s", c_field(f.name)))})
			parts(&b, "(", ")", shown[:], "  ")
		case:
			// A query's row has a name only the compiler knows, so it's its fields, as the checker shows its type.
			row := is_query_row(t.info)
			rest := is_c_whole(t)
			start = strings.builder_len(g.funcs)
			if len(t.info.fields) > 0 || rest do start = cut_record(&b, t, name, row ? "{ " : tprintf("%s {{ ", t.info.name), rest)
			else if !row do sbprintf(&b, "  sl_cut_text(b, c, \"%s\");\n", t.info.name)
		}
	}
	body := strings.to_string(b)
	if t.kind == .Named && t.info.is_mutable && t.info.kind != .Interface && !is_by_value_union(t.info) {
		body = tprintf("  if (sl_b_showing(b, a)) {{\n    sl_cut_text(b, c, \"<cycle>\");\n    return;\n  }}\n  SlShowing here = {{a, b->showing}};\n  b->showing = &here;\n%s  b->showing = here.outer;\n", body)
	}
	if start < 0 do start = strings.builder_len(g.funcs)
	sbprintf(&g.funcs, "static void %s(SlBuilder *b, SlCut *c, %s a) {{\n%s}}\n\n", name, ct.name, body)
	lab_con_cut_again(start, {what = .Cut, type = t, name = name, prim = t.kind == .Prim ? prim_shown(ct, t) : ""})
}

// A record's fields, written by runtime/cut.c's `sl_cut_record` from a table of where each is and how it's written, so a type of error
// a server logs is a table and a call, not a function's worth of calls. A string and an `int` are written there; anything else by a function
// of `cut_at`'s, which the record's table points to. Its names are one string, each after the one before's NUL.
@(private = "file")
cut_record :: proc(b: ^strings.Builder, t: ^Type, name, open: string, rest: bool) -> (start: int) {
	ct := ctype(t)
	names := strings.builder_make(context.temp_allocator)
	fields := strings.builder_make(context.temp_allocator)
	by := make([dynamic]string, context.temp_allocator)
	strings.write_string(&names, open)
	for f, i in t.info.fields {
		sbprintf(&names, "\x00%s%s: ", i > 0 ? ", " : "", f.name)
		ft := subst(f.type, t.info.params, t.args)
		how := cut_kind(ft)
		if how == "SL_CUT_BY" {
			how = tprintf("SL_CUT_BY + %d", len(by))
			append(&by, cut_at(ft))
		}
		sbprintf(&fields, "{{(uint32_t)offsetof(__typeof__(*(%s)0), %s), %s}}, ", ct.name, c_field(f.name), how)
	}
	if rest {
		sbprintf(&names, "\x00%s", len(t.info.fields) > 0 ? ", .." : "..")
		strings.write_string(&fields, "{0, SL_CUT_REST}, ")
	}
	start = strings.builder_len(g.funcs)
	// Each field's place and how it's written fit in the table's 32 bits only while the record does, so C says so rather than wrap one.
	sbprintf(&g.funcs, "static const SlCutField %s_fields[] = {{%s}};\n", name, strings.to_string(fields))
	sbprintf(&g.funcs, "_Static_assert(sizeof(*(%s)0) <= UINT32_MAX && SL_CUT_BY + %dull <= UINT32_MAX, \"a record too big for sl_cut_record\");\n", ct.name, len(by))
	table := "NULL"
	if len(by) > 0 {
		table = tprintf("%s_by", name)
		sbprintf(&g.funcs, "static void (*const %s[])(SlBuilder *, SlCut *, const void *) = {{%s}};\n", table, strings.join(by[:], ", ", context.temp_allocator))
	}
	count := len(t.info.fields) + (rest ? 1 : 0)
	sbprintf(b, "  sl_cut_record(b, c, (const char *)a, %s, %s_fields, %d, %s);\n", c_string(strings.to_string(names)), name, count, table)
	return start
}

// How `sl_cut_record` writes a field of type `t`, as `cut_call` would: a string or an `int` itself, and anything else by a function.
@(private = "file")
cut_kind :: proc(t: ^Type) -> string {
	t := shown_as(t, true)
	if t.kind == .Named && t.info.kind == .Interface || show_method(t, true) != nil || hides_its_insides(t) do return "SL_CUT_BY"
	held := canon(t)
	if held.kind == .Variant do held = parent_of(held)
	ct := ctype(held)
	if held_part(held) != "" || ct.type == nil || ct.type.kind != .Prim do return "SL_CUT_BY"
	if is_string_ct(ct) do return "SL_CUT_QUOTED"
	if ct.name == "int64_t" && prim_shown(ct, ct.type) == "sl_b_int" do return "SL_CUT_INT"
	return "SL_CUT_BY"
}

// A function that writes a `t` for `sl_cut_record`, given where it is, as `cut_call` does: one for each way of writing one.
@(private = "file")
cut_at :: proc(t: ^Type) -> string {
	ct := ctype(t)
	call := cut_call(t, "a")
	key := tprintf("%s|%s", ct.name, call)
	name, made := g.cut_shows[key]
	if !made {
		name = aprintf("cut_at_%d", stable_id(tprintf("cut at %s", key)))
		g.cut_shows[strings.clone(key)] = name
		sbprintf(&g.protos, "static void %s(SlBuilder *b, SlCut *c, const void *at);\n", name)
		start := strings.builder_len(g.funcs)
		sbprintf(&g.funcs, "static void %s(SlBuilder *b, SlCut *c, const void *at) {{\n  %s a = *(%s const *)at;\n  %s\n}}\n\n", name, ct.name, ct.name, call)
		lab_con_cut_again(start, {what = .Cut_At, type = t, name = name})
	}
	if c.started_lets > 0 do needs(name)
	return name
}

@(private = "file")
c_string :: proc(text: string) -> string {
	b := strings.builder_make(0, len(text) + 2, context.temp_allocator)
	strings.write_byte(&b, '"')
	for i := 0; i < len(text); i += 1 {
		// What needs nothing done to it goes a run at a time, which is nearly all of any text.
		plain := i
		#no_bounds_check for plain < len(text) && C_PLAIN[text[plain]] do plain += 1
		if plain > i {
			strings.write_string(&b, text[i:plain])
			i = plain
			if i >= len(text) do break
		}
		ch := text[i]
		switch {
		case ch == '"': strings.write_string(&b, "\\\"")
		case ch == '\\': strings.write_string(&b, "\\\\")
		case ch == '\n': strings.write_string(&b, "\\n")
		case ch == '?': strings.write_string(&b, "\\?") // no trigraphs
		case ch == '!' && i > 0 && text[i - 1] == '%': strings.write_string(&b, "\\041") // so that only a slip in a format string can write `%!(`, which `generate_pass` looks for
		case ch < 0x20 || ch >= 0x7f: sbprintf(&b, "\\%03o", ch)
		case: strings.write_byte(&b, ch)
		}
	}
	strings.write_byte(&b, '"')
	return strings.clone(strings.to_string(b))
}

// The bytes `c_string` writes as they are: printable ASCII but `"`, `\`, `?` and `!`, which each have something to be asked first.
@(private = "file", rodata)
C_PLAIN := [256]bool {
	0x20 = true,
	0x23 ..= 0x3e = true,
	0x40 ..= 0x5b = true,
	0x5d ..= 0x7e = true,
}

// A string literal is one immortal object, so using it never allocates or counts.
@(private = "file")
string_literal :: proc(text: string) -> string {
	if g.no_text do return "(&lit)"
	if name, ok := g.literals[text]; ok do return name
	name := aprintf("(&lit_%d)", stable_id(tprintf("lit %s", text)))
	id := name[6:len(name) - 1]
	sbprintf(&g.protos, "static SlString lit_%s = SL_LITERAL(%s);\n", id, c_string(text))
	g.literals[strings.clone(text)] = name
	return name
}

@(private = "file")
push_frame :: proc() {
	f: Frame
	if len(g.free_locals) > 0 do f.locals = pop(&g.free_locals)
	if len(g.free_locals) > 0 do f.temps = pop(&g.free_locals)
	append(&gf.fc.frames, f)
}

@(private = "file")
top_frame :: proc() -> ^Frame {
	return &gf.fc.frames[len(gf.fc.frames) - 1]
}

@(private = "file")
lab_declare_releases :: proc() {
	if g.lab_ref_releases do return
	g.lab_ref_releases = true
	g.lab_ref_runtime = .Shared
	strings.write_string(&g.protos, `extern void fn_0_rel2(void *, void *);
extern void fn_0_rel3(void *, void *, void *);
extern void fn_0_rel4(void *, void *, void *, void *);
`)
}

// A callback can have many exits with the same live owners. Pass runs of
// plain local pointers to one optimized release routine. Reading ahead is
// safe only for the local itself, never a field that a prior drop can change.
@(private = "file")
write_releases :: proc(locals: []Local) {
	if len(locals) == 0 do return
	start := strings.builder_len(gf.fc.b)
	if len(locals) < 2 || g.lab_split_size == 0 || g.no_text || g.lab_in_bridges ||
	   g.lab_ref_runtime == .Inline || (strings.builder_len(g.protos) + strings.builder_len(g.funcs)) / g.lab_split_size < 2 {
		for i := len(locals)-1; i >= 0; i -= 1 do write_release(locals[i])
		return
	}
	batch: [4]string
	n := 0
	flush :: proc(batch: [4]string, n: int) {
		if n >= 2 && !g.lab_ref_releases {
			// A discarded C body must not select the shared runtime.
			if gf.fc.fn_info != nil && gf.fc.parent == nil do gf.fc.lab_releases = true
			else do lab_declare_releases()
		}
		switch n {
		case 1: write_parts("sl_release(", batch[0], ");\n")
		case 2: w("fn_0_rel2(%s, %s);", batch[0], batch[1])
		case 3: w("fn_0_rel3(%s, %s, %s);", batch[0], batch[1], batch[2])
		case 4: w("fn_0_rel4(%s, %s, %s, %s);", batch[0], batch[1], batch[2], batch[3])
		}
	}
	for i := len(locals)-1; i >= 0; i -= 1 {
		l := locals[i]
		if !l.ct.rc do continue
		if l.ct.heap && l.ct.drop == "" && (strings.has_prefix(l.name, "sl_v") || strings.has_prefix(l.name, "sl_t")) &&
		   len(strings.trim_right(l.name, "0123456789")) == 4 {
			batch[n] = l.name
			n += 1
			if n < len(batch) do continue
			flush(batch, n)
		} else {
			flush(batch, n)
			write_release(l)
		}
		n = 0
	}
	flush(batch, n)
}

@(private = "file")
emit_release_frame :: proc(f: ^Frame, index: int, early: bool = true) {
	// Only defers and falling out of a scope can discover anything here.
	if g.no_text && len(f.defers) == 0 && f.scope == "" do return
	if f.on_exit != "" do w("%s", f.on_exit)
	write_releases(f.temps[:])
	for i := len(f.defers) - 1; i >= 0; i -= 1 {
		// A deferred expression can make temporaries of its own, and mustn't see itself as still pending. If it fails partway,
		// what's left is the defers before it and the locals: this frame's temporaries are already gone.
		saved_frames := gf.fc.frames
		gf.fc.frames = make([dynamic]Frame)
		for k in 0 ..= index do append(&gf.fc.frames, saved_frames[k])
		gf.fc.frames[index].temps = nil
		gf.fc.frames[index].on_exit = ""
		gf.fc.frames[index].defers = nil
		if g.tasks {
			for d in f.defers[:i] do append(&gf.fc.frames[index].defers, d)
		}
		push_frame()
		saved_unwind := ""
		if g.tasks {
			// Cleanup runs even while unwinding, and isn't itself cut short by a cancel.
			saved_unwind = local_name("u")
			w("SlDefer %s = sl_defer_begin();", saved_unwind)
			top_frame().on_exit = aprintf("sl_defer_end(%s);", saved_unwind)
		}
		mark_line(f.defers[i].pos)
		emit_discarded(f.defers[i])
		flush_temps()
		if g.tasks do w("sl_defer_end(%s);", saved_unwind)
		gf.fc.frames = saved_frames
	}
	if f.scope != "" {
		// Falling off the end waits for the tasks, and any other way out cancels them first. Whatever a task's panic does comes out here.
		if f.late != "" {
			w("switch (sl_scope_end_within(%s, %s, %dLL, %s)) {{ case SL_SCOPE_LATE: %s break; case SL_SCOPE_TASK_PANICKED: %s break; default: break; }}", f.scope, early ? "true" : "false", FIXTURE_SCOPE_END_NS, c_string(gf.emitting.f.name), f.late, f.panicked)
		} else {
			w("sl_scope_end(%s, %s);", f.scope, early ? "true" : "false")
		}
		if !early do emit_unwind_check()
	}
	write_releases(f.locals[:])
}

@(private = "file")
pop_frame :: proc() {
	index := len(gf.fc.frames) - 1
	emit_release_frame(&gf.fc.frames[index], index, false)
	discard_frame()
}

@(private = "file")
discard_frame :: proc() {
	// Early exits and deferred expressions can still see the live frame.
	// Only after the ordinary exit is its storage free to use again.
	f := pop(&gf.fc.frames)
	if cap(f.temps) != 0 {
		clear(&f.temps)
		append(&g.free_locals, f.temps)
	}
	if cap(f.locals) != 0 {
		clear(&f.locals)
		append(&g.free_locals, f.locals)
	}
}

// Before leaving early: releases everything in scope, or for a `break` or `continue` only as far as the loop. Unlike `pop_frame`, it keeps the
// frames, since code after the exit still needs them.
@(private = "file")
emit_unwind_all :: proc(down_to := 0) {
	for i := len(gf.fc.frames) - 1; i >= down_to; i -= 1 {
		if g.no_text && len(gf.fc.frames[i].defers) == 0 do continue
		emit_release_frame(&gf.fc.frames[i], i)
	}
}

// Tasks unwind by returning: a panic or a cancel sets a flag, and everything that can fail is followed by this. It's the same way
// out as `try`, so it releases what `try` would. Programs that don't reach tasks don't get these.
@(private = "file")
emit_unwind_check :: proc() {
	if !g.tasks do return
	// A debug build's check calls a function: see `sl_unwound` in tasks.h. An optimised build reads the flag in the branch, which gets the hint.
	if !g.no_text do strings.write_string(&gf.fc.b, positions_apart ? "if (sl_unwound()) {\n" : "if (SL_UNLIKELY(sl_unwinding)) {\n")
	emit_unwind_out()
	if !g.no_text do strings.write_string(&gf.fc.b, "}\n")
}

@(private = "file")
emit_unwind_out :: proc() {
	emit_unwind_all()
	if gf.fc.returning != "" do w("%s", gf.fc.returning)
	if gf.fc.in_test {
		w("return false;")
	} else {
		write_zero_return(ctype(gf.fc.ret))
	}
}

// A check of the generator's own, such as `xs[i]`'s, or one of sloppy.h's `_FAILS` macros, with what comes after a panic in the branch that failed.
// Arithmetic and indexing never wait, so a task can only have started to stop there, and a check that passes is followed by nothing: not a read of
// `sl_unwinding`, nor in a program without tasks a call that clang has to take as returning, which made it read the length of a list again each time
// round and kept a loop from being worked out. There a failed check ends the program, as only tasks.c sets `sl_panic_soft_hook`, and `catchPanic`
// brings that in, as every test program does. With tasks the panic returns, and the task's way out is here.
@(private = "file")
emit_failed_check :: proc(failed, call: string) {
	if !g.tasks {
		w(positions_apart ? "if (%s) {{ %s%s__builtin_unreachable(); }}" : "if (SL_UNLIKELY(%s)) {{ %s%s__builtin_unreachable(); }}", failed, call, call != "" ? " " : "")
		return
	}
	w(positions_apart ? "if (%s) {{" : "if (SL_UNLIKELY(%s)) {{", failed)
	if call != "" do w("%s", call)
	emit_unwind_out()
	w("}}")
}

// What follows a failed check's call in a built-in's C, for the same reason: without tasks it never returns.
@(private = "file")
never_back :: proc() -> string {
	return g.tasks ? "" : " __builtin_unreachable();"
}

@(private = "file")
flush_temps :: proc() {
	f := top_frame()
	write_releases(f.temps[:])
	clear(&f.temps)
}

// Registers a value that has to be released unless something takes it.
@(private = "file")
pend :: proc(name: string, ct: ^C_Type) {
	if discard_temps() do return
	if ct.rc do append(&top_frame().temps, Local{name, ct})
}

// In a check only an assertion needs the temporaries it makes, to decide which values to show (`part_still_there`).
@(private = "file")
discard_temps :: #force_inline proc() -> bool {
	return g.no_text && gf.fc != nil && gf.fc.parts == nil
}

@(private = "file")
write_call_release :: proc(local: Local) {
	write_release(local)
}

// Releases a value now if it's pending. One that isn't is a place that's only being read, or something immortal.
@(private = "file")
release_pending :: proc(name: string, batch: ^Lab_Call_Releases = nil) {
	if discard_temps() do return
	// What a failed assert would show is kept to the end of the statement, rather than released when the call it was lent to returns.
	if gf.fc.parts != nil {
		for part in gf.fc.parts do if part.value == name do return
	}
	for fi := len(gf.fc.frames) - 1; fi >= 0; fi -= 1 {
		temps := &gf.fc.frames[fi].temps
		for i := len(temps) - 1; i >= 0; i -= 1 {
			if temps[i].name == name {
				local := temps[i]
				// Only read ahead across drops for plain temporary pointers,
				// never a field or boxed place a previous drop could change.
				if batch != nil && local.ct.heap && local.ct.rc && local.ct.drop == "" &&
				   strings.has_prefix(name, "sl_t") && len(strings.trim_right(name, "0123456789")) == 4 {
					if len(batch) == cap(batch) do write_call_release(pop_front(batch))
					append(batch, local)
				} else {
					if batch != nil {
						for item in batch^ do write_call_release(item)
						clear(batch)
					}
					write_call_release(local)
				}
				ordered_remove(temps, i)
				return
			}
		}
	}
}

// Takes a temporary of this statement's for an operation that lets go of it itself, and says if it did. Not in an assert, which keeps what it
// would show, and not from an outer frame, as the operation may not run.
@(private = "file")
take_operand :: proc(name: string) -> bool {
	if gf.fc.parts != nil || len(gf.fc.frames) == 0 do return false
	temps := &gf.fc.frames[len(gf.fc.frames) - 1].temps
	for i := len(temps) - 1; i >= 0; i -= 1 {
		if temps[i].name == name {
			ordered_remove(temps, i)
			return true
		}
	}
	return false
}

// Takes over a pending value: whoever calls this now owns it.
@(private = "file")
take :: proc(name: string) -> string {
	if discard_temps() do return name
	for fi := len(gf.fc.frames) - 1; fi >= 0; fi -= 1 {
		temps := &gf.fc.frames[fi].temps
		for i := len(temps) - 1; i >= 0; i -= 1 {
			if temps[i].name == name {
				ordered_remove(temps, i)
				return name
			}
		}
	}
	return name
}

@(private = "file")
new_temp :: proc(ct: ^C_Type, init: string) -> string {
	if discard_temps() do return "temp"
	name := local_name("t")
	write_init(ct.name, name, init)
	pend(name, ct)
	return name
}

// Whether a function is one someone wrote, in a build for a debugger, so its C says where it's from. Generated code around it has no
// debugging information (see `mark_helpers`), so a debugger steps over it and stops only on lines someone can read.
@(private = "file")
is_user_fn :: proc(f: ^Fn_Info) -> bool {
	return debug_lines && f.decl.body != nil && !f.decl.is_generated && f.decl.written_at == nil && (lines_in_libraries || f.library == "" && (f.pkg == nil || f.pkg.lib == nil))
}

// Whether the standard libraries' functions say where they're from too, as for `sloppy loops --std`, which reports their loops by their own lines.
lines_in_libraries: bool

// The file a position is in, as C, by its whole path, since an object is kept by its text and can be linked from another directory.
@(private = "file")
debug_path :: proc(pos: Pos) -> string {
	@(static) paths: map[string]string
	path := path_at(gf.file, pos.offset)
	if whole, ok := paths[path]; ok do return whole
	whole := path
	if !filepath.is_abs(whole) {
		cwd, _ := os.get_working_directory(context.allocator)
		whole, _ = filepath.clean(tprintf("%s/%s", cwd, whole), context.allocator)
	}
	paths[strings.clone(path)] = strings.clone(c_string(whole))
	return paths[path]
}

@(private = "file")
line_directive :: proc(pos: Pos) -> string {
	return tprintf("#line %d %s\n", pos.line, debug_path(pos))
}

// Written after a function someone wrote, so nothing after it is taken for one of its lines.
@(private = "file")
LINE_RESET :: "#line 1 \"sloppy-generated\"\n"

// Says that the C from here on is from this line, which is where a debugger stops and what it steps by.
@(private = "file")
mark_line :: proc(pos: Pos) {
	fc := gf.fc
	if fc == nil || !fc.debug || g.no_text || pos.line <= 0 do return
	path := debug_path(pos)
	if int(pos.line) == fc.line && path == fc.line_file do return
	if path == fc.line_file do sbprintf(&fc.b, "#line %d\n", pos.line)
	else do sbprintf(&fc.b, "#line %d %s\n", pos.line, path)
	fc.line, fc.line_file = int(pos.line), path
}

// A function's definition, from its body. In a build for a debugger, one someone wrote starts by saying where it is, and all the C
// between two `#line`s goes on one line, since each line of C after a `#line` would count as the next line of the source.
@(private = "file")
write_function :: proc(signature: string, ctx: ^Fn_Ctx, pos: Pos) {
	if g.no_text do return
	body := strings.to_string(ctx.b)
	if test_cover {
		// Its own coverage byte, by its name, so it's the same whatever else there is, and an edit elsewhere leaves its C unchanged.
		name := signature[:strings.index_byte(signature, '(')]
		name = name[strings.last_index_any(name, " *") + 1:]
		slot := cover_slot(name)
		if test_since {
			// Its report says which functions ran, so each has a byte to itself, the next free one after its own. Which one may then change with
			// an edit elsewhere, and a test's record still holds, as each byte's hash says which function has it.
			for tries := 0; tries < COVER_SLOTS; tries += 1 {
				owner, taken := g.cover_taken[slot]
				if !taken || owner == name do break
				slot = slot % (COVER_SLOTS - 1) + 1
			}
			g.cover_taken[slot] = strings.clone(name)
			if ctx.shown != "" do cover_places[strings.clone(name)] = {path_at(gf.file, pos.offset), int(pos.line), ctx.shown}
			if ctx.since_part do since_parts[strings.clone(name)] = true
		}
		cover_functions[strings.clone(name)] = slot
		body = tprintf("sl_cover[%d] = 1;\n%s", slot, body)
	}
	if !ctx.debug {
		sbprintf(&g.funcs, "%s {{\n%s}}\n\n", signature, body)
		return
	}
	signature := signature
	signature, body = name_locals(ctx, signature, body)
	sbprintf(&g.funcs, "%s%s {{ ", line_directive(pos), signature)
	for line in strings.split_lines_iterator(&body) {
		directive := strings.has_prefix(line, "#line ")
		if directive do strings.write_byte(&g.funcs, '\n')
		strings.write_string(&g.funcs, line)
		strings.write_byte(&g.funcs, directive ? '\n' : ' ')
	}
	sbprintf(&g.funcs, "}}\n%s\n", LINE_RESET)
}

// A local someone named, which the C calls `sl_v7`, and the parameter it starts as a copy of, if it's one.
Named_Local :: struct {
	c, source, param: string,
}

@(private = "file")
note_local :: proc(c_name: string, b: ^Binding, value: string) {
	if !gf.fc.debug || g.no_text do return
	param := len(value) >= 5 && strings.has_prefix(value, "sl_a") ? value : ""
	for ch in param[min(4, len(param)):] do if ch < '0' || ch > '9' do param = ""
	append(&gf.fc.named, Named_Local{c_name, b.name, param})
}

// The number of a local the generator named, as `7` of `sl_v7`.
@(private = "file")
local_number :: proc(c_name: string) -> string {
	digits := len(c_name)
	for digits > 0 && c_name[digits - 1] >= '0' && c_name[digits - 1] <= '9' do digits -= 1
	return c_name[digits:]
}

// Source names a local can't keep in C, whatever else is in the function: C's keywords, and what a system header defines as something else.
@(private = "file")
C_TAKEN :: []string{
	"auto", "break", "case", "char", "const", "continue", "default", "do", "double", "else", "enum", "extern", "float", "for", "goto", "if", "inline", "int", "long",
	"register", "restrict", "return", "short", "signed", "sizeof", "static", "struct", "switch", "typedef", "union", "unsigned", "void", "volatile", "while", "asm",
	"typeof", "bool", "true", "false", "unix", "linux", "errno", "stdin", "stdout", "stderr", "environ", "complex", "imaginary", "noreturn", "alignas", "alignof",
	"i386", "main", "env", "self",
}

// For a debugger: a function's locals under their source names, where C and the rest of the function allow it, with its temporaries hidden.
// A local keeps its name if nothing else in the function's C has it and no other local in scope does; otherwise it's `name_7`. A parameter's
// copy becomes the parameter. Names the generator made up (`sl_t12`, `sl_i5`) are marked as nothing a debugger should show.
@(private = "file")
name_locals :: proc(ctx: ^Fn_Ctx, signature, body: string) -> (string, string) {
	body := body
	is_start :: #force_inline proc(ch: u8) -> bool {return ch == '_' || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')}
	is_part :: #force_inline proc(ch: u8) -> bool {return ch == '_' || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9')}
	// Where what's at `i` ends, if it's a string, a character, a comment or a `#line`, which hold no names.
	skipped :: proc(text: string, i: int) -> int {
		ch := text[i]
		switch {
		case ch == '"' || ch == '\'':
			j := i + 1
			for j < len(text) && text[j] != ch {
				if text[j] == '\\' do j += 1
				j += 1
			}
			return min(j + 1, len(text))
		case ch == '/' && i + 1 < len(text) && text[i + 1] == '*':
			end := strings.index(text[i + 2:], "*/")
			return end < 0 ? len(text) : i + 2 + end + 2
		case ch == '#' && (i == 0 || text[i - 1] == '\n'):
			end := strings.index_byte(text[i:], '\n')
			return end < 0 ? len(text) : i + end
		}
		return i
	}
	Names :: struct {

		used:    map[string]int, // how often each candidate name occurs in the function's C as generated
		final:   map[string]string, // what each C name is written as
		sources: map[string]Named_Local,
		visible: map[string]bool, // the names given that are still in scope
		scopes:  [dynamic][dynamic]string,
		hidden:  map[string]bool,
	}
	names := Names {

		used    = make(map[string]int, allocator = context.temp_allocator),
		final   = make(map[string]string, allocator = context.temp_allocator),
		sources = make(map[string]Named_Local, allocator = context.temp_allocator),
		visible = make(map[string]bool, allocator = context.temp_allocator),
		hidden  = make(map[string]bool, allocator = context.temp_allocator),
	}
	// The candidate names, counted in one pass over the function's C. Most words are ruled out by their first letter and length, which is cheaper
	// than a lookup.
	might: [128]u32
	for local in ctx.named {
		names.sources[local.c] = local
		for name in ([]string{local.source, local.param, local.source == "" ? "" : aprintf("%s_%s", local.source, local_number(local.c))}) {
			if name == "" do continue
			names.used[name] = 0
			might[name[0] & 127] |= 1 << uint(min(len(name), 31))
		}
	}
	for i := 0; i < len(body); {
		ch := body[i]
		if ch == '"' || ch == '\'' || ch == '/' || ch == '#' {
			if end := skipped(body, i); end > i {
				i = end
				continue
			}
		}
		if !is_start(ch) {
			i += 1
			for i < len(body) && is_part(body[i]) && !is_start(body[i]) do i += 1
			continue
		}
		from := i
		for i < len(body) && is_part(body[i]) do i += 1
		if might[ch & 127] & (1 << uint(min(i - from, 31))) == 0 do continue
		if count, ok := &names.used[body[from:i]]; ok do count^ += 1
	}
	uses :: proc(names: ^Names, name: string) -> int {return names.used[name]}

	name_for :: proc(names: ^Names, local: Named_Local) -> string {
		source := local.source
		if source == "" || !((source[0] >= 'a' && source[0] <= 'z') || (source[0] >= 'A' && source[0] <= 'Z')) do return ""
		plain := source[0] >= 'a' && source[0] <= 'z' && !slice.contains(C_TAKEN, source)
		for ch in transmute([]u8)source {
			if !((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_') do return ""
			if ch == '_' do plain = false
		}
		if plain && !(source in names.visible) && uses(names, source) == 0 do return source
		suffixed := aprintf("%s_%s", source, local_number(local.c))
		if suffixed in names.visible || uses(names, suffixed) != 0 do return ""
		return suffixed
	}

	// A parameter that's only copied into its local is that local.
	for local in ctx.named {
		if local.param == "" || uses(&names, local.param) != 1 do continue
		copy := tprintf(" %s = %s;\n", local.c, local.param)
		at := strings.index(body, copy)
		if at < 0 do continue
		name := name_for(&names, local)
		if name == "" do continue
		start := strings.last_index_byte(body[:at], '\n') + 1
		body = strings.concatenate({body[:start], body[at + len(copy):]}, context.temp_allocator)
		names.final[local.c], names.final[local.param] = name, name
		names.visible[name] = true
	}

	// Copies the text in runs, except for the names that change and what's added after a temporary's.
	rewrite :: proc(names: ^Names, text: string) -> string {
		b := strings.builder_make()
		written := 0 // how much of `text` has been written
		last_word := ""
		last: u8 = ';' // the last thing that isn't a space, and the one before it
		before: u8 = ';'
		append(&names.scopes, make([dynamic]string, context.temp_allocator))
		for i := 0; i < len(text); {
			ch := text[i]
			if ch == '"' || ch == '\'' || ch == '/' || ch == '#' {
				if end := skipped(text, i); end > i {
					before, last, last_word = last, '"', ""
					i = end
					continue
				}
			}
			if !is_start(ch) {
				i += 1
				if ch == ' ' || ch == '\n' || ch == '\t' do continue
				if ch == '{' do append(&names.scopes, make([dynamic]string, context.temp_allocator))
				if ch == '}' && len(names.scopes) > 1 do for name in pop(&names.scopes) do delete_key(&names.visible, name)
				before, last = last, ch
				if !is_part(ch) do last_word = ""
				for i < len(text) && is_part(text[i]) && !is_start(text[i]) do i += 1 // a number, so what's after it isn't taken for a name
				continue
			}
			from := i
			for i < len(text) && is_part(text[i]) do i += 1
			word := text[from:i]
			member := last == '.' || (last == '>' && before == '-')
			// `T *t12` or `T * *t12`, a pointer declared, as against `= *p12`, one read through: the `*` comes after a name or another `*`.
			pointer_declared := last == '*' && (before == 'a' || before == '*')
			previous := last_word
			before, last, last_word = last, 'a', word
			// Every name the generator gives a local ends in a number, so nothing else is looked up.
			if member || word[len(word) - 1] < '0' || word[len(word) - 1] > '9' do continue
			if final, ok := names.final[word]; ok {
				strings.write_string(&b, text[written:from])
				strings.write_string(&b, final)
				written = i
				continue
			}
			if local, ok := names.sources[word]; ok {
				name := name_for(names, local)
				if name == "" do name = word
				names.final[word] = name
				names.visible[name] = true
				append(&names.scopes[len(names.scopes) - 1], name)
				strings.write_string(&b, text[written:from])
				strings.write_string(&b, name)
				written = i
				continue
			}
			// A temporary, where it's declared: `T t12 = ...;` or `T t12;`.
			digits := 0
			for digits < len(word) && word[len(word) - 1 - digits] >= '0' && word[len(word) - 1 - digits] <= '9' do digits += 1
			prefix := strings.trim_prefix(word[:len(word) - digits], "sl_")
			if word in names.hidden || digits == 0 || !strings.has_prefix(word, "sl_") || !slice.contains([]string{"t", "it", "i", "r", "b", "u", "n", "m", "p", "h", "e"}, prefix) do continue
			names.hidden[word] = true // only where first seen, which is where it's declared
			declares := (previous != "" && previous != "return" && previous != "goto" && previous != "else" && previous != "case" && previous != "sizeof") || pointer_declared
			next := i
			for next < len(text) && text[next] == ' ' do next += 1
			if declares && next < len(text) && (text[next] == ';' || (text[next] == '=' && (next + 1 >= len(text) || text[next + 1] != '='))) {
				strings.write_string(&b, text[written:i])
				strings.write_string(&b, " __attribute__((nodebug))")
				written = i
			}
		}
		strings.write_string(&b, text[written:])
		pop(&names.scopes)
		return strings.to_string(b)
	}
	new_body := rewrite(&names, body)
	return rewrite(&names, signature), new_body
}

@(private = "file")
GDB_SCRIPT :: #load("../runtime/sloppy_gdb.py", string)

// What gdb runs when it loads the program, so it shows values as the language writes them with nothing installed. gdb looks in a section
// called `.debug_gdb_scripts`, where a 4 is followed by a name on a line and then Python: the script every program gets, then this program's
// types and functions. It's inside the program, not a file beside it, so it's still there when the program is copied to another machine.
@(private = "file")
write_debug_script :: proc(out: ^strings.Builder) {
	script := strings.concatenate({"\x04sloppy-gdb.py\n", GDB_SCRIPT, "\nsloppy_load({\n", strings.to_string(g.debug_types), "}, {\n", strings.to_string(g.debug_functions), "})\n"}, context.temp_allocator)
	sbprintf(out, "__attribute__((section(\".debug_gdb_scripts\"), used, nodebug)) const char sl_gdb_script[] = %s;\n\n", c_string(script))
}

// Marks the functions nobody wrote as having nothing for a debugger: every definition that doesn't come right after a `#line`. `cuts`
// are offsets in the text, which shift by what's added before them.
@(private = "file")
mark_helpers :: proc(text: string, cuts: []Cut) -> string {
	ATTRIBUTE :: "__attribute__((nodebug)) "
	b := strings.builder_make()
	cut, added := 0, 0
	after_line := false
	for at := 0; at < len(text); {
		end := strings.index_byte(text[at:], '\n')
		end = end < 0 ? len(text) : at + end + 1
		line := text[at:end]
		for cut < len(cuts) && cuts[cut].end <= at {
			cuts[cut].end += added
			cut += 1
		}
		// After `static`, which is what split_c looks for at the start of a line.
		if !after_line && is_definition_start(line) {
			static := strings.has_prefix(line, "static ") ? len("static ") : 0
			strings.write_string(&b, line[:static])
			strings.write_string(&b, ATTRIBUTE)
			added += len(ATTRIBUTE)
			line = line[static:]
		}
		strings.write_string(&b, line)
		after_line = strings.has_prefix(line, "#line ")
		at = end
	}
	for ; cut < len(cuts); cut += 1 do cuts[cut].end += added
	return strings.to_string(b)
}

// Whether a line of generated C starts a function: `static T name(...) {`, or `main`. Data has an `=` before any parenthesis.
@(private = "file")
is_definition_start :: proc(line: string) -> bool {
	if !strings.has_prefix(line, "static ") && !strings.has_prefix(line, "int main(") do return false
	if !strings.has_suffix(line, "{\n") do return false
	paren := strings.index_byte(line, '(')
	return paren >= 0 && !strings.contains(line[:paren], "=")
}

@(private = "file")
zero_literal :: proc(ct: ^C_Type) -> string {
	if ct.zero == "{0}" do return tprintf("(%s){{0}}", ct.name)
	return ct.zero
}

@(private = "file")
where_text :: proc(pos: Pos) -> string {
	if g.no_text do return ""
	if gf.fc != nil && gf.fc.callers_place do return "sl_at"
	at := gf.written_at != nil ? gf.written_at^ : pos
	return position_string(source_location(gf.file, at))
}

source_location :: proc(file: ^Source_File, at: Pos) -> string {
	return c_string(tprintf("%s:%d", path_at(file, at.offset), at.line))
}

// C text that says where something is. In a debug build it's a separate string, named after the function, so the function's C doesn't
// say what line it's on, and a line added above it doesn't change it.
@(private = "file")
position_string :: proc(text: string) -> string {
	if !positions_apart || gf.fc == nil do return text
	if name, ok := gf.fc.wheres[text]; ok do return name
	was := lab_ask_begin(&g)
	name := aprintf("%s_at%d", gf.fc.name, len(gf.fc.wheres))
	sbprintf(&g.protos, "static const char %s[] = %s;\n", name, text)
	gf.fc.wheres[strings.clone(text)] = name
	if lab_ask_end(&g, was) do lab_ask_where(&g, text, name)
	return name
}

// A function that turns one representation into another, or "" if they're already the same in memory.
@(private = "file")
conversion :: proc(from, to: ^Type) -> string {
	// Four calls in five are from a type to the very same one, which needs neither of their C types.
	if from == to do return ""
	if s := g.lab_saving; s == nil || !s.on do return conversion_of(from, to)
	was := lab_ask_begin(&g)
	name := conversion_of(from, to)
	if lab_ask_end(&g, was) do lab_ask_conversion(&g, from, to, name)
	return name
}

@(private = "file")
conversion_of :: proc(from, to: ^Type) -> string {
	from, to := canon(from), canon(to)
	if from.kind == .Variant do from = parent_of(from)
	if to.kind == .Variant do to = parent_of(to)
	// Every function value is a `SlClosure *`, but what its C function takes and gives is its type's.
	if from.kind == .Fn && to.kind == .Fn do return fn_adapter(from, to)
	from_ct, to_ct := ctype(from), ctype(to)
	// The same in memory is no conversion, but for a type of one value that holds the interface, or holds one that does: as the interface's
	// value it's itself, boxed with its own table, as one holding an `int` is. Only the type itself, `from == to`, is held as it is.
	if from_ct == to_ct && !(to.kind == .Named && to.info.kind == .Interface && is_one_value(from)) do return ""

	key := tprintf("%s>%s", from_ct.key, to_ct.key)
	from_id := from_ct.id
	// A type of one value shares storage with its payload, but its
	// interface methods and its tag in a closed set are its own.
	if (to.kind == .Set || to.kind == .Named && to.info.kind == .Interface) && from.kind == .Named && from.info.kind == .Distinct {
		key = tprintf("%s>%s", type_key(from), to_ct.key)
		from_id = stable_id(tprintf("type %s", type_key(from)))
	}
	// And `Box<Shape.Circle>`'s methods can be other instances than `Box<Shape>`'s, which is the same C type: see `key_apart`.
	if to.kind == .Named && to.info.kind == .Interface {
		if apart := key_apart(from, to); apart != type_key(from) {
			key = tprintf("%s>%s", apart, to_ct.key)
			from_id = stable_id(tprintf("type %s", apart))
		}
	}
	if name, ok := g.convs[key]; ok {
		if c.started_lets > 0 do needs(name)
		return name
	}
	name := aprintf("conv_%d_%d", from_id, to_ct.id)
	g.convs[strings.clone(key)] = name
	// One interface's value can't become another's, and what can change can't be a plain interface's value: said where it's written, or for each
	// instance, by `note_interface_value` and `check_instance`. There's nothing to make for the first.
	if to.kind == .Named && to.info.kind == .Interface && from.kind == .Named && from.info.kind == .Interface && from.info != to.info do return ""
	if c.started_lets > 0 do needs(name) // as when it's made already, so a let's start that makes it reaches the methods it boxes for
	saved_node := enter_node(name)
	defer gf.node = saved_node
	sbprintf(&g.protos, "static %s %s(%s x);\n", to_ct.name, name, from_ct.name)
	b := strings.builder_make(context.temp_allocator)
	sbprintf(&b, "static %s %s(%s x) {{\n  %s r = %s;\n", to_ct.name, name, from_ct.name, to_ct.name, to_ct.zero)

	arms := make([dynamic]Lab_Con_Arm, context.temp_allocator)
	member, table := false, ""
	switch {
	// A generic can hold a value of a type that has none, as the `e` in `Err(e)` of a closure that can't fail. It's never reached, but must be valid C.
	case from.kind == .Never || from.kind == .Void:
	case to.kind == .Set && from.kind == .Set:
		strings.write_string(&b, "  switch (x.tag) {\n")
		for m, i in type_members(from) {
			at := member_index(to, m)
			inner := conversion(m, type_members(to)[at])
			sbprintf(&b, "  case %d: r.tag = %d; r.as.sl_m%d = %s(x.as.sl_m%d); break;\n", i, at, at, inner, i)
			append(&arms, Lab_Con_Arm{i, at, inner})
		}
		strings.write_string(&b, "  default: break;\n  }\n")
	case to.kind == .Set:
		at := member_index(to, from)
		inner := conversion(from, type_members(to)[at])
		if g.lab_split_size > 0 && inner == "" && from_ct.heap && from_ct.rc && from_ct == ctype(type_members(to)[at]) {
			g.lab_set_injections[name] = at
		}
		sbprintf(&b, "  r.tag = %d;\n  r.as.sl_m%d = %s(x);\n", at, at, inner)
		member = true
		append(&arms, Lab_Con_Arm{0, at, inner})
	case to.kind == .Named && to.info == result_info && from.kind == .Named && from.info == result_info:
		ok_conv := conversion(from.args[0], to.args[0])
		err_conv := conversion(from.args[1], to.args[1])
		sbprintf(&b, "  r.tag = x.tag;\n  if (x.tag == 0) r.as.v_f_Ok.sl_p0 = %s(x.as.v_f_Ok.sl_p0);\n  else r.as.v_f_Err.sl_p0 = %s(x.as.v_f_Err.sl_p0);\n", ok_conv, err_conv)
		append(&arms, Lab_Con_Arm{0, 0, ok_conv}, Lab_Con_Arm{1, 1, err_conv})
	case to.kind == .Named && to.info == option_info && from.kind == .Named && from.info == option_info:
		inner := conversion(from.args[0], to.args[0])
		sbprintf(&b, "  r.tag = x.tag;\n  if (x.tag == 0) r.as.v_f_Some.sl_p0 = %s(x.as.v_f_Some.sl_p0);\n", inner)
		append(&arms, Lab_Con_Arm{0, 0, inner}, Lab_Con_Arm{1, 1, ""})
	case to.kind == .Named && to.info.kind == .Interface && from_ct.heap:
		table = vtable(from, to)
		sbprintf(&b, "  r.self = (SlObj *)x;\n  r.vt = %s;\n", table)
	case to.kind == .Named && to.info.kind == .Interface:
		// What isn't an object goes in a box, and that's all it costs: a call through the table is the same as for a record.
		held := held_box(from_ct)
		table = vtable(from, to)
		sbprintf(&b, "  %s *o = sl_alloc(sizeof(%s), %s);\n  o->v = x;\n  r.self = &o->h;\n  r.vt = %s;\n", held, held, from_ct.rc ? from_ct.held_drop : "NULL", table)
	case:
		sbprintf(&b, "  /* %s to %s */\n", from_ct.key, to_ct.key)
		gen_error(aprintf("the code generator can't convert `%s` to `%s` yet", type_name(from), type_name(to)))
	}
	strings.write_string(&b, "  return r;\n}\n\n")
	start := strings.builder_len(g.funcs)
	strings.write_string(&g.funcs, strings.to_string(b))
	if !g.no_text {
		if table != "" do lab_con_cut(start, name, lab_con_as_interface(&g, name, from_ct, to_ct, table))
		else if len(arms) != 0 do lab_con_cut(start, name, lab_con_convert(&g, name, from_ct, to_ct, arms[:], member))
		else if from.kind == .Never || from.kind == .Void do lab_con_cut(start, name, lab_con_empty(&g, name, from_ct, to_ct))
	}
	return name
}

/*
A function value where a `fn` is wanted whose C function gives something else: one that gives a value where one that gives nothing is, or one that
never returns where one that gives a value is. `assignable` lets both through, and calling one as the other is a call through the wrong C
type, which UBSan reports. What's given is never let go of, and one given back through memory the caller passes, as a 24-byte `Option<Decimal>` is,
is written over whatever the caller passed there instead. So it's a closure that holds the value, calls it as what it is, and lets go of what it
gave, or makes it what's wanted, which for one that never returns is the zero a call that's unwinding gives. Its parameters are the same as the
value's, as `assignable` asks, and a function by name that's given defaults or whose result is converted is a closure the checker wrote already
(`wrap_named_fn`). Where the two are called the same way, as a variant's union is the variant in memory, it's "". One of each for each pair of C
signatures, so its names come from those.
*/
@(private = "file")
fn_adapter :: proc(from, to: ^Type) -> string {
	from_ret, to_ret := ctype(from.ret), ctype(to.ret)
	same := from_ret.name == to_ret.name && len(from.params) == len(to.params)
	for p, i in from.params {
		if !same do break
		same = ctype(p).name == ctype(to.params[i]).name
	}
	if same do return ""
	if len(from.params) != len(to.params) {
		gen_error(aprintf("the code generator can't call a `%s` as a `%s`", type_name(from), type_name(to)))
		return ""
	}
	key_b := strings.builder_make(context.temp_allocator)
	sbprintf(&key_b, "adapt %s(", type_key(from.ret))
	for p, i in from.params do sbprintf(&key_b, i > 0 ? ",%s" : "%s", type_key(p))
	sbprintf(&key_b, ") to %s", type_key(to.ret))
	key := strings.to_string(key_b)
	if name, ok := g.convs[key]; ok {
		if c.started_lets > 0 do needs(name)
		return name
	}
	id := stable_id(key)
	name := aprintf("conv_%d", id)
	g.convs[strings.clone(key)] = name
	if c.started_lets > 0 do needs(name)
	saved_node := enter_node(name)
	defer gf.node = saved_node

	// What it holds: the value, whose reference it takes.
	from_ct := ctype(from)
	env := aprintf("Env_%d", id)
	sbprintf(&g.types, "typedef struct {{\n  SlClosure c;\n  %s sl_c0;\n}} %s;\n", from_ct.name, env)
	if debug_lines do sbprintf(&g.debug_types, "'%s':('env','',['adapted',]),\n", env)
	trace := ""
	if v := visit_of(from_ct, from, "x->sl_c0", c_string(" wraps")); v != "" do trace = tprintf("  %s\n", v)
	shared := make([]Share_Field, 1, context.temp_allocator)
	shared[0] = Share_Field{from_ct, "x->sl_c0", ""}
	env_drop := define_drop({
		own = tprintf("env_%d", id),
		plain_header = 24,
		plain_fields = []^C_Type{from_ct},
		struct_name = env,
		body = tprintf("\n  %s *x = (%s *)o;\n  %s\n", env, env, release_of(from_ct, "x->sl_c0")),
		share = {struct_name = env, fields = shared, plain_header = 24}, // SlClosure
		trace = trace,
		shape = {kind = .Fields, header = 24, slots = []Lab_Mem_Slot{lab_mem_slot_of(from_ct, from, "sl_c0", " wraps")}},
		label = c_string("adapted function value"),
		layout = tprintf("closure, %s", place_of(from_ct)),
	})

	// The closure's C function: the call as the value's own, with what it's given passed on as it came, since the parameters are the same.
	by_pointer := closure_takes_pointer(from.params)
	takes := strings.builder_make(context.temp_allocator)
	called_as := strings.builder_make(context.temp_allocator)
	passed := strings.builder_make(context.temp_allocator)
	strings.write_string(&takes, "(SlClosure *self")
	sbprintf(&called_as, "%s (*)(SlClosure *", from_ret.name)
	strings.write_string(&passed, "f")
	for p, i in from.params {
		ct := ctype(p)
		if by_pointer[i] {
			sbprintf(&takes, ", const %s *sl_p%d", ct.name, i)
			sbprintf(&called_as, ", const %s *", ct.name)
			sbprintf(&passed, ", sl_p%d", i)
		} else {
			sbprintf(&takes, ", %s sl_a%d", ct.name, i)
			sbprintf(&called_as, ", %s", ct.name)
			sbprintf(&passed, ", sl_a%d", i)
		}
	}
	strings.write_string(&takes, ")")
	strings.write_string(&called_as, ")")
	fn_name := aprintf("closure_%d", id)
	signature := tprintf("static %s %s%s", to_ret.name, fn_name, strings.to_string(takes))
	sbprintf(&g.protos, "%s;\n", signature)
	body := strings.builder_make(context.temp_allocator)
	sbprintf(&body, "%s {{\n  SlClosure *f = ((%s *)self)->sl_c0;\n", signature, env)
	sbprintf(&body, "  %s r = ((%s)f->fn)(%s);\n", from_ret.name, strings.to_string(called_as), strings.to_string(passed))
	if canon(to.ret).kind == .Void {
		if rel := release_of(from_ret, "r"); rel != "" do sbprintf(&body, "  %s\n", rel)
		strings.write_string(&body, "  return 0;\n}\n\n")
	} else {
		sbprintf(&body, "  return %s(r);\n}\n\n", conversion(from.ret, to.ret))
	}
	strings.write_string(&g.funcs, strings.to_string(body))

	// Making one takes the value's reference.
	sbprintf(&g.protos, "static SlClosure * %s(SlClosure * x);\n", name)
	sbprintf(&g.funcs, "static SlClosure * %s(SlClosure * x) {{\n  SlClosure * r = sl_alloc(sizeof(%s), %s);\n  r->fn = (void *)%s;\n  ((%s *)r)->sl_c0 = x;\n  return r;\n}}\n\n", name, env, env_drop, fn_name, env)
	return name
}

member_index :: proc(set: ^Type, member: ^Type) -> int {
	m := canon(member)
	if m.kind == .Variant do m = parent_of(m)
	key := type_key(m)
	for candidate, i in type_members(set) {
		if type_key(candidate) == key do return i
	}
	return 0
}

@(private = "file")
has_member :: proc(set: ^Type, member: ^Type) -> bool {
	m := canon(member)
	if m.kind == .Variant do m = parent_of(m)
	key := type_key(m)
	for candidate in type_members(set) {
		if type_key(candidate) == key do return true
	}
	return false
}

// Whether a value is being asked if it implements an interface, rather than already being a value of that interface.
@(private = "file")
asking_for_interface :: proc(target, t: ^Type) -> bool {
	return target.kind == .Named && target.info.kind == .Interface && type_key(target) != type_key(t)
}

// C that has `name` hold what's at `place`, which stays where it is, as a value of the interface. A conversion takes what it's given, so an object is
// retained after, as the same object, and what goes in a box of its own is retained before.
@(private = "file")
bind_as_interface :: proc(name, place: string, t, iface: ^Type, convert: string) -> string {
	from_ct := ctype(t)
	if from_ct.heap do return tprintf("%s = %s(%s); %s", name, convert, place, retain_of(ctype(iface), name))
	return tprintf("%s%s%s = %s(%s);", retain_of(from_ct, place), from_ct.rc ? " " : "", name, convert, place)
}

// Whether a value held as `held` can be asked for `iface` and be one: what it holds is of some type that says both. Only types that are declared say
// an interface, in a package of the program's or in the prelude, or are on an interface's list, so if none says both, the arm is the `0` it was
// before a value held as an interface could be asked, and its C is the same. `Shown`, which a type has by its `toString`, might be had by any.
@(private = "file")
could_be_both :: proc(held, iface: ^Type) -> bool {
	held, iface := canon(held), canon(iface)
	if !held_as_interface(held) || iface.kind != .Named || iface.info.kind != .Interface do return false
	if held.info == shown_info || iface.info == shown_info do return true
	pair := [2]^Named_Info{held.info, iface.info}
	if said, known := g.both_said[pair]; known do return said
	says :: proc(info, iface: ^Named_Info) -> bool {
		if info == nil do return false
		for target in info.conforms do if p := prune(target); p.kind == .Named && p.info == iface do return true
		for listed in iface.listed do if prune(listed).info == info do return true
		return false
	}
	in_package :: proc(pkg: ^Package, a, b: ^Named_Info) -> bool {
		if pkg == nil do return false
		for _, info in pkg.types do if info.kind != .Interface && says(info, a) && says(info, b) do return true
		return false
	}
	said := in_package(c.prelude, pair[0], pair[1]) || in_package(c.root, pair[0], pair[1])
	for pkg in c.packages do said = said || in_package(pkg, pair[0], pair[1])
	// A type an interface lists, as `int`, isn't in a package's types.
	for listed in pair[0].listed do said = said || says(prune(listed).info, pair[1])
	g.both_said[pair] = said
	return said
}

// Whether `p` asks a value held as an interface for another that no type of the program says both of, so no value takes it: what's in the arm isn't
// written, and what only it calls isn't in the program, as an `http` server's error whose type isn't an `HttpError` and says where too is never asked
// for its status. It's the arm's `if (0)`, with nothing in it.
asks_for_no_type :: proc(p: ^Pattern, t: ^Type) -> bool {
	if _, typed := p.v.(Pat_Typed); !typed do return false
	t := canon(t)
	target := canon(mono(c.pattern_types[p]))
	if !asking_for_interface(target, t) do return false
	if t.kind != .Set do return held_as_interface(t) && !implements_here(t, target) && !could_be_both(t, target)
	held := false
	for m in type_members(t) {
		if implements_here(m, target) || could_be_both(m, target) do return false
		held = held || held_as_interface(canon(m))
	}
	return held
}

// A `match` of a local whose arms before a `_` no value can take (`asks_for_no_type`) is that arm, so `match found { known: http.HttpError => ...,
// _ => ... }` is the C of what's after the `_`, as it was before there was anything to ask.
@(private = "file")
settled_arm :: proc(v: Match_Expr) -> ^Expr {
	// A local only: reading a top-level `let` is what makes it, so it's read as it would be.
	if _, named := v.subject.v.(Ident); !named do return nil
	if _, is_local := v.subject.res.(Res_Local); !is_local do return nil
	t := canon(mono(v.subject.type))
	skipped := false
	for arm in v.arms {
		if arm.guard == nil && asks_for_no_type(arm.pattern, t) {
			if lab_enabled && !g.no_text do gf.fc.lab_misses[arm.pattern] = true
			skipped = true
			continue
		}
		if _, wild := arm.pattern.v.(Pat_Wild); wild && arm.guard == nil && skipped do return arm.body
		return nil
	}
	return nil
}

// C that has `name` hold what the value of the interface `held` at `place` holds, as a value of `iface`, if its type says that too: the same object,
// retained, with its table for `iface`. `name` stays empty if it doesn't. See `held_as`.
@(private = "file")
bind_held_as :: proc(name, place: string, iface: ^Type, through: string) -> string {
	return tprintf("{{ void *const *as = %s(%s.vt); if (as) {{ %s.self = %s.self; %s.vt = as; %s }} }}", through, place, name, place, name, retain_of(ctype(iface), name))
}

// Use the ordinary binding code without discovering another table or
// converter. Only inspect a member while its tag is active.
lab_interface_case :: proc(out: ^strings.Builder, from, to: ^Type, part: Lab_Interface_Case) {
	t, place := from, "v"
	if part.member >= 0 {
		t = lab_result_members(from)[part.member]
		place = tprintf("v.as.sl_m%d", part.member)
		sbprintf(out, "if (v.tag == %d) ", part.member)
	}
	bind := part.lookup ? bind_held_as("r", place, to, part.name) : bind_as_interface("r", place, t, to, part.name)
	sbprintf(out, "{{ %s }} ", bind)
}

implements_here :: proc(t, iface: ^Type) -> bool {
	t := canon(t)
	if t.kind != .Named && t.kind != .Variant && t.kind != .Prim do return false
	return implements(t, iface) == ""
}

// Applies a conversion, if one's needed, to a pending value.
@(private = "file")
convert :: proc(value: string, from, to: ^Type) -> string {
	f := conversion(from, to)
	if f == "" do return value
	take(value)
	return new_temp(ctype(to), tprintf("%s(%s)", f, value))
}

sorted_methods :: proc(info: ^Named_Info) -> []string {
	names := make([dynamic]string)
	for name in info.methods do append(&names, name)
	slice.sort(names[:])
	return names[:]
}

@(private = "file")
vtable :: proc(concrete, iface: ^Type) -> string {
	key := tprintf("%s:%s", key_apart(concrete, iface), type_key(iface))
	if name, ok := g.vtables[key]; ok {
		if c.started_lets > 0 do needs(name)
		return name
	}
	name := aprintf("vt_%d", stable_id(tprintf("vt %s", key)))
	g.vtables[strings.clone(key)] = name
	// What `dispatch` looks for, to call a method with type parameters of its own.
	iface_key := type_key(iface)
	if iface_key not_in g.tables_of do g.tables_of[strings.clone(iface_key)] = make([dynamic]Table_Made)
	append(&g.tables_of[iface_key], Table_Made{name, concrete, iface, gf.at, gf.file, gf.emitting})
	if c.started_lets > 0 do needs(name)
	saved_node := enter_node(name)
	defer gf.node = saved_node
	names := sorted_methods(iface.info)
	sbprintf(&g.protos, "static void *const %s[%d];\n", name, max(len(names), 1))
	// The table is in the order of the methods' names, which is how a call finds its place. The thunks, and what they ask to be made, are in the
	// order the interface declares them, and then any it doesn't declare, by name. A split release build counts what's made of one shape in the
	// order it was made (see `release_files`), so in the order of the names a method's rename moved its type's methods from file to file.
	thunks := make(map[string]string, context.temp_allocator)
	if decl := iface.info.iface_decl; decl != nil {
		for m in decl.methods do if m.name in iface.info.methods && m.name not_in thunks do thunks[m.name] = method_thunk(concrete, iface, m.name)
	}
	for method_name in names do if method_name not_in thunks do thunks[method_name] = method_thunk(concrete, iface, method_name)
	b := strings.builder_make()
	start := strings.builder_len(g.funcs)
	items := make([]Lab_Const, len(names))
	sbprintf(&b, "static void *const %s[%d] = {{", name, max(len(names), 1))
	for method_name, i in names {
		if thunks[method_name] != "0" do items[i] = lab_const_name(thunks[method_name])
		if i > 0 do strings.write_string(&b, ", ")
		strings.write_string(&b, thunks[method_name])
	}
	if len(names) == 0 do strings.write_string(&b, "0")
	strings.write_string(&b, "};\n\n")
	strings.write_string(&g.funcs, strings.to_string(b))
	if lab_con_wanted(&g) && !g.lab_in_bridges {
		lab_con_cut(start, name, nil)
		g.cuts[len(g.cuts)-1].only_function = "" // it's data, and stays
		lab_const_note(&g, {name = name, kind = .Table, items = items})
	}
	return name
}

// Whether `debug` shows a value of `t` by what it holds: a value of an interface that can be one.
shows_what_it_holds :: proc(t: ^Type) -> bool {
	return t.kind == .Named && t.info.kind == .Interface && !is_bound_only(t.info)
}

// C that shows what `value`, of the interface `t`, holds, as `debug` shows a value of that type: with `debug`'s limits, `c`, if
// `with_limits`, and `top` if it's the value `debug` was given, which shows a string unquoted. See `held_show`.
@(private = "file")
held_show_call :: proc(t: ^Type, b, value: string, top: bool, with_limits := false) -> string {
	d := held_show(t, with_limits)
	return tprintf("%s_made(); %s(%s%s, %s.self, %s.vt, %s);", d, d, b, with_limits ? ", c" : "", value, value, top ? "true" : "false")
}

// Adapts a concrete method to the shape the interface promises: an untyped self, and its return type. For a method with type parameters of its
// own, `given` says what they are, and the table's place for it is empty: each set of them has a thunk of its own, which `dispatch` calls.
@(private = "file")
method_thunk :: proc(concrete, iface: ^Type, method_name: string, given: []^Type = nil) -> string {
	declared := iface.info.methods[method_name]
	if given == nil && len(own_tparams(declared)) > 0 do return "0"
	// What a value held as an interface that says `: Marshal` is written with: the type's own writer, found as writing the type finds it, so
	// a held value is written as the type is. See `declare_wire_of`.
	if declared.decl.is_generated && is_wire_method(method_name) do return wire_thunk(concrete, iface, method_name)
	own := concrete.info.methods[method_name]
	if own == nil do own = listed_default(concrete, iface, method_name) // a type the interface lists, which has the interface's default only through it
	from, to := own_params(own), concrete.args
	iface_from, iface_to := iface.info.params, iface.args
	identity := tprintf("vt %s:%s", key_apart(concrete, iface), type_key(iface))
	if given != nil {
		from = slice.concatenate([][]^Type{own_params(own), own.tparams}, context.temp_allocator)
		to = slice.concatenate([][]^Type{concrete.args, own_type_args(own, concrete.args, given)}, context.temp_allocator)
		iface_from = slice.concatenate([][]^Type{iface.info.params, own_tparams(declared)}, context.temp_allocator)
		iface_to = slice.concatenate([][]^Type{iface.args, given}, context.temp_allocator)
		b := strings.builder_make(context.temp_allocator)
		sbprintf(&b, "%s.%s", identity, method_name)
		for t in given do sbprintf(&b, ",%s", key_telling_variants(t))
		identity = strings.to_string(b)
	}
	inst := instance(own, from, to)
	name := aprintf("thunk_%d_%s", stable_id(identity), c_field(method_name))

	param_types := make([]^Type, len(declared.params))
	for p, i in declared.params do param_types[i] = canon_in(p.type, iface_from, iface_to)
	ret := canon_in(declared.ret, iface_from, iface_to)
	ret_ct := ctype(ret)

	b := strings.builder_make()
	sbprintf(&b, "static %s %s(SlObj *self", ret_ct.name, name)
	for t, i in param_types do sbprintf(&b, ", %s sl_a%d", ctype(t).name, i)
	strings.write_string(&b, ")")
	signature := strings.clone(strings.to_string(b))
	sbprintf(&g.protos, "%s;\n", signature)

	strings.builder_reset(&b)
	self_ct := ctype(concrete)
	self := tprintf("(%s)self", self_ct.name)
	sbprintf(&b, "%s {{\n", signature)
	if !self_ct.heap {
		// It's given the box, and the method is given what's in it, as its own.
		sbprintf(&b, "  %s v = ((%s *)self)->v;\n", self_ct.name, held_box(self_ct))
		if r := retain_of(self_ct, "v"); r != "" do sbprintf(&b, "  %s\n", r)
		strings.write_string(&b, "  sl_release(self);\n")
		self = "v"
	}
	sbprintf(&b, "  %s out = %s(%s", ctype(inst.ret).name, inst.name, self)
	// A method may take a narrower or wider type than the interface says; the checker made sure they fit.
	for _, i in param_types do sbprintf(&b, ", sl_a%d", i)
	// And what it takes beyond those, each with its default, which the checker made sure is written out.
	for i in len(param_types) ..< len(own.params) do sbprintf(&b, ", %s", default_c(own.decl.args[i].default, inst.params[i + (own.has_self ? 1 : 0)]))
	strings.write_string(&b, ");\n")
	f := conversion(inst.ret, ret)
	if f != "" {
		sbprintf(&b, "  return %s(out);\n}}\n\n", f)
	} else {
		strings.write_string(&b, "  return out;\n}\n\n")
	}
	start := strings.builder_len(g.funcs)
	strings.write_string(&g.funcs, strings.to_string(b))
	skip := own.has_self ? 1 : 0
	if !g.no_text && len(own.params) >= len(param_types) && len(inst.params) == len(own.params) + skip && same_cts(param_types, inst.params[skip:][:len(param_types)]) {
		rest := make([dynamic]Lab_Default, context.temp_allocator)
		for i in len(param_types) ..< len(own.params) {
			t := inst.params[i + skip]
			append(&rest, Lab_Default{ctype(t), lab_const_leaf(default_c(own.decl.args[i].default, t))})
		}
		lab_con_cut(start, name, lab_con_thunk(&g, name, inst.name, self_ct, ctypes_of(param_types), ctype(inst.ret), ret_ct, f, rest[:]))
	}
	return name
}

@(private = "file")
ctypes_of :: proc(types: []^Type) -> []^C_Type {
	out := make([]^C_Type, len(types), context.temp_allocator)
	for t, i in types do out[i] = ctype(t)
	return out
}

@(private = "file")
same_cts :: proc(a, b: []^Type) -> bool {
	if len(a) != len(b) do return false
	for t, i in a do if ctype(t) != ctype(b[i]) do return false
	return true
}

// A table's place for `__marshal` or `__writeJsonSpelled`, which an interface that says `: Marshal` has: the writer of the type that's held,
// given the box, or what's in it, as its own.
@(private = "file")
wire_thunk :: proc(concrete, iface: ^Type, method_name: string) -> string {
	whole := concrete.kind == .Variant ? parent_of(concrete) : concrete
	inst := marshal_target_of(whole, method_name)
	declared := iface.info.methods[method_name]
	name := aprintf("thunk_%d_%s", stable_id(tprintf("vt %s:%s", key_apart(concrete, iface), type_key(iface))), c_field(method_name))
	ret_ct := ctype(canon_in(declared.ret, iface.info.params, iface.args))
	b := strings.builder_make()
	sbprintf(&b, "static %s %s(SlObj *self", ret_ct.name, name)
	for p, i in declared.params do sbprintf(&b, ", %s sl_a%d", ctype(canon_in(p.type, iface.info.params, iface.args)).name, i)
	strings.write_string(&b, ")")
	signature := strings.clone(strings.to_string(b))
	sbprintf(&g.protos, "%s;\n", signature)
	strings.builder_reset(&b)
	self_ct := ctype(concrete)
	self := tprintf("(%s)self", self_ct.name)
	sbprintf(&b, "%s {{\n", signature)
	if !self_ct.heap {
		sbprintf(&b, "  %s v = ((%s *)self)->v;\n", self_ct.name, held_box(self_ct))
		if r := retain_of(self_ct, "v"); r != "" do sbprintf(&b, "  %s\n", r)
		strings.write_string(&b, "  sl_release(self);\n")
		self = "v"
	}
	sbprintf(&b, "  %s%s(%s", ret_ct.name == "void" ? "" : "return ", inst.name, self)
	for _, i in declared.params do sbprintf(&b, ", sl_a%d", i)
	strings.write_string(&b, ");\n}\n\n")
	start := strings.builder_len(g.funcs)
	strings.write_string(&g.funcs, strings.to_string(b))
	param_types := make([]^Type, len(declared.params), context.temp_allocator)
	for p, i in declared.params do param_types[i] = canon_in(p.type, iface.info.params, iface.args)
	if !g.no_text && ret_ct.name != "void" && len(inst.params) == len(param_types)+1 && same_cts(param_types, inst.params[1:]) {
		lab_con_cut(start, name, lab_con_thunk(&g, name, inst.name, self_ct, ctypes_of(param_types), ctype(inst.ret), ret_ct, ""))
	}
	return name
}

// A table `vtable` made, for `dispatch` to find, and where: what's made for it later is asked for there, as its table's own thunks are, since
// that's where the type became a value of the interface.
Table_Made :: struct {
	name:     string,
	concrete: ^Type,
	iface:    ^Type,
	at:       ^Expr,
	file:     ^Source_File,
	by:       ^Instance,
}

// A function that calls an interface's method with type parameters of its own, for one set of them, on whatever a value of the interface holds.
// A table holds a function for each method, and this method is a function for each set of types it's called with, which only the calls say. So
// the call goes here, with the value's table, and this compares the table with each one made for the interface. Both are found as the program
// is generated: `cover_dispatches` adds a case for each table made since it last looked, which can reach more calls and tables, until there
// are none, and `write_dispatches` writes them out. A program that never makes a value of the interface has no cases, and so no instance of
// any type's method.
Dispatch :: struct {
	name:     string,
	iface:    ^Type,
	method:   string,
	given:    []^Type,
	params:   []^Type,
	ret:      ^Type,
	cases:    [dynamic]string,
	calls:    [dynamic]Lab_Con_Case, // the same, where each is only a call
	asked: [dynamic][2]string, // the tables it goes between, where it `asks`
	held: [dynamic]Lab_Con_Held, // and what each table of one that shows them holds
	covered:  int, // how many of the interface's tables have a case
	written:  bool,
	at:       ^Expr, // the call that asked for it first, and where, for what's made for it that grows
	file:     ^Source_File,
	by:       ^Instance,
	names:    bool, // `nameOfValue`'s, which names each table's type rather than calling a method: see `held_name`
	shows:    Held_Shows, // `debug`'s, which shows what each table's type holds rather than calling a method: see `held_show`
	asks:     ^Type, // a `match`'s, which gives each table's type's table for this other interface, if it says it: see `held_as`
}

Held_Shows :: enum u8 {
	None,
	Plain, // as `debug` with no limits shows it
	Cut, // as `debug` with limits does
}

// The function that calls `f` with `given` on a value of `iface`, as C, first asked for by the call `e`: `params` and `ret` are what the call
// passes and gets.
@(private = "file")
dispatch :: proc(e: ^Expr, iface: ^Type, f: ^Fn_Info, given, params: []^Type, ret: ^Type) -> string {
	b := strings.builder_make(context.temp_allocator)
	sbprintf(&b, "%s.%s", type_key(iface), f.name)
	// A variant isn't its union here, as the method a value turns out to have may tell them apart: `both<Shape.Circle>` is another call.
	for t in given do sbprintf(&b, ",%s", key_telling_variants(t))
	key := strings.to_string(b)
	d, made := g.dispatch_of[key]
	if !made {
		d = new(Dispatch)
		d.name = aprintf("dyn_%d", stable_id(tprintf("dyn %s", key)))
		d.iface, d.method, d.given, d.params, d.ret = iface, f.name, slice.clone(given), slice.clone(params), ret
		d.at, d.file, d.by = e, gf.file, gf.emitting
		g.dispatch_of[strings.clone(key)] = d
		append(&g.dispatches, d)
		sbprintf(&g.protos, "static void %s_made(void);\n%s;\n", d.name, dispatch_signature(d))
	}
	if c.started_lets > 0 do needs(d.name)
	return d.name
}

// The function that names the type a value of `iface` holds, for `shape.nameOfValue`. Only the program's tables know which types it can be,
// so it's a `dispatch` with a case for each, made as they are, and a program that doesn't ask has none.
@(private = "file")
held_name :: proc(iface: ^Type) -> string {
	key := tprintf("name %s", type_key(iface))
	d, made := g.dispatch_of[key]
	if !made {
		d = new(Dispatch)
		d.name = aprintf("dyn_%d", stable_id(tprintf("dyn %s", key)))
		d.iface, d.method, d.ret, d.names = iface, "nameOfValue", t_string, true
		d.at, d.file, d.by = gf.at, gf.file, gf.emitting
		g.dispatch_of[strings.clone(key)] = d
		append(&g.dispatches, d)
		sbprintf(&g.protos, "static void %s_made(void);\n%s;\n", d.name, dispatch_signature(d))
	}
	if c.started_lets > 0 do needs(d.name)
	return d.name
}

// The function that gives, for a table of `held`, the table for `iface` of the same type, or 0 if that type doesn't say `iface`: how a `match` asks
// a value held as one interface whether it's another, as `found: format.SaysWhere` is asked `both: http.HttpError`. Only the program's tables know
// which types a value of `held` can be, so it's a `dispatch` with a case for each that says both, as `held_name` is. A program with no such type
// has none, so it's a macro that's 0, and a build has nothing of the arm.
@(private = "file")
held_as :: proc(held, iface: ^Type) -> string {
	key := tprintf("as %s %s", type_key(held), type_key(iface))
	d, made := g.dispatch_of[key]
	if !made {
		d = new(Dispatch)
		d.name = aprintf("dyn_%d", stable_id(tprintf("dyn %s", key)))
		d.iface, d.method, d.asks = held, "as", iface
		d.at, d.file, d.by = gf.at, gf.file, gf.emitting
		g.dispatch_of[strings.clone(key)] = d
		append(&g.dispatches, d) // declared once it's known whether it has cases: see `write_dispatches`
	}
	if c.started_lets > 0 do needs(d.name)
	return d.name
}

// `held_name`'s case for one table: what's in the box is read, not taken, and named as `nameOfValue` names a value of its type.
@(private = "file")
name_case :: proc(table: Table_Made) -> string {
	t := canon(table.concrete)
	ct := ctype(t)
	b := strings.builder_make(context.temp_allocator)
	sbprintf(&b, "  if (vt == %s) {{\n    SlString *out = NULL;\n", table.name)
	value := ct.heap ? tprintf("((%s)self)", ct.name) : tprintf("((%s *)self)->v", held_box(ct))
	value_named(&b, t, value, "    ")
	strings.write_string(&b, "    return out;\n  }\n")
	return strings.clone(strings.to_string(b))
}

// The function that shows what a value of `iface` holds, as `debug` shows a value of that type, `with_limits` for `debug` given any. Only the
// program's tables know which types it can be, so it's a `dispatch` with a case for each, as `held_name` is, and a program that never shows
// one has none, and its tables are as they'd be without it. Each case is given whether the value is `debug`'s own, which shows a string
// unquoted.
held_show :: proc(iface: ^Type, with_limits: bool) -> string {
	key := tprintf("%s %s", with_limits ? "cut" : "show", type_key(iface))
	d, made := g.dispatch_of[key]
	if !made {
		d = new(Dispatch)
		d.name = aprintf("dyn_%d", stable_id(tprintf("dyn %s", key)))
		d.iface, d.method, d.shows = iface, "debug", with_limits ? .Cut : .Plain
		d.at, d.file, d.by = gf.at, gf.file, gf.emitting
		g.dispatch_of[strings.clone(key)] = d
		append(&g.dispatches, d)
		sbprintf(&g.protos, "static void %s_made(void);\n%s;\n", d.name, dispatch_signature(d))
	}
	if c.started_lets > 0 do needs(d.name)
	return d.name
}

// `held_show`'s case for one table: what's in the box is read, not taken, and shown as `debug` shows a value of its type.
@(private = "file")
show_case :: proc(table: Table_Made, with_limits: bool) -> string {
	t := canon(table.concrete)
	ct := ctype(t)
	value := ct.heap ? tprintf("(%s)self", ct.name) : tprintf("((%s *)self)->v", held_box(ct))
	top, inside: string
	if with_limits {
		top, inside = cut_top(t, "a"), cut_call(t, "a")
	} else {
		top, inside = interpolate_call(t, "b", "a", inside = true), show_call(t, "b", "a")
	}
	if top == inside do return aprintf("  if (vt == %s) {{\n    %s a = %s;\n    %s\n    return;\n  }}\n", table.name, ct.name, value, inside)
	return aprintf("  if (vt == %s) {{\n    %s a = %s;\n    if (top) {{\n      %s\n    }} else {{\n      %s\n    }}\n    return;\n  }}\n", table.name, ct.name, value, top, inside)
}

// C that sets `out` to the name of the type `value` is, as `nameOf` writes it: what a value of an interface holds, a declared union's value's
// variant after its union, as `Told.Missing`, and a union of types' member, as that's named. An optional is its type, as it's written `int?`.
@(private = "file")
value_named :: proc(b: ^strings.Builder, t: ^Type, value, indent: string) {
	t := canon(t)
	if t.kind == .Set {
		sbprintf(b, "%sswitch (%s.tag) {{\n", indent, value)
		for m, i in type_members(t) {
			sbprintf(b, "%scase %d:\n", indent, i)
			value_named(b, m, tprintf("%s.as.sl_m%d", value, i), tprintf("%s  ", indent))
			sbprintf(b, "%s  break;\n", indent)
		}
		sbprintf(b, "%s}}\n", indent)
		return
	}
	if (t.kind == .Named || t.kind == .Variant) && t.info != option_info && (is_by_value_union(t.info) || t.info.kind == .Union) {
		// A set member's type is absent from the builtin's C body.
		// Following its pointer to the tag needs more than a forward.
		if !is_by_value_union(t.info) do reach_type(t)
		whole := named_type(t.info, t.args)
		access := is_by_value_union(t.info) ? "." : "->"
		sbprintf(b, "%sswitch (%s%stag) {{\n", indent, value, access)
		for variant, i in t.info.variants do sbprintf(b, "%scase %d: out = %s; break;\n", indent, i, string_literal(tprintf("%s.%s", described_name(whole), variant.name)))
		sbprintf(b, "%s}}\n", indent)
		return
	}
	if t.kind == .Named && t.info.kind == .Interface && !is_bound_only(t.info) {
		named := held_name(t)
		sbprintf(b, "%s%s_made();\n%sout = %s(%s.self, %s.vt);\n", indent, named, indent, named, value, value)
		return
	}
	sbprintf(b, "%sout = %s;\n", indent, string_literal(described_name(t)))
}

// `type_key`, with each variant in it told from its union, at any depth, and one that was handed from one that was meant (see `variant_part`).
// For what's made for a set of types before it's known which method they're for, which keeps them apart if it can tell.
key_telling_variants :: proc(t: ^Type) -> string {
	p := prune(t)
	if p.kind != .Variant && !holds_variant(p) do return type_key(p)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, type_key(p))
	if p.kind == .Variant do sbprintf(&b, "%s%s", variant_suffix(p), p.taken_apart ? "~" : "")
	for a, i in p.args do sbprintf(&b, "%s%s", i == 0 ? "<" : ",", key_telling_variants(a))
	if len(p.args) > 0 do strings.write_byte(&b, '>')
	return strings.to_string(b)
}

@(private = "file")
dispatch_signature :: proc(d: ^Dispatch) -> string {
	if d.asks != nil do return tprintf("static void *const *%s(void *const *vt)", d.name)
	switch d.shows {
	case .None:
	case .Plain: return tprintf("static void %s(SlBuilder *b, SlObj *self, void *const *vt, bool top)", d.name)
	case .Cut: return tprintf("static void %s(SlBuilder *b, SlCut *c, SlObj *self, void *const *vt, bool top)", d.name)
	}
	b := strings.builder_make(context.temp_allocator)
	sbprintf(&b, "static %s %s(SlObj *self, void *const *vt", ctype(d.ret).name, d.name)
	for t, i in d.params do sbprintf(&b, ", %s sl_a%d", ctype(t).name, i)
	strings.write_string(&b, ")")
	return strings.to_string(b)
}

// Gives each `dispatch` a case for each table of its interface made since it last looked. Whether there were any, as their thunks can ask for
// more to be generated.
@(private = "file")
cover_dispatches :: proc() -> bool {
	added := false
	saved_at, saved_file, saved_emitting := gf.at, gf.file, gf.emitting
	defer gf.at, gf.file, gf.emitting = saved_at, saved_file, saved_emitting
	gf.emitting = nil
	for i := 0; i < len(g.dispatches); i += 1 {
		d := g.dispatches[i]
		saved_node := enter_node(d.name)
		// A thunk can convert what it returns, which can make another table.
		for d.covered < len(g.tables_of[type_key(d.iface)]) {
			table := g.tables_of[type_key(d.iface)][d.covered]
			d.covered += 1
			// What's made for a table is asked for where the type became a value of the interface, as its table's own thunks are, unless it's
			// the call's types that grew, as `h.next((b, b))` makes them do.
			gf.at, gf.file, gf.emitting = table.at, table.file, table.by
			if d.asks != nil {
				if !implements_here(table.concrete, d.asks) do continue
				if c.started_lets > 0 do needs(table.name)
				other := vtable(table.concrete, d.asks)
				append(&d.cases, aprintf("  if (vt == %s) return %s;\n", table.name, other))
				append(&d.asked, [2]string{table.name, strings.clone(other)})
				added = true
				continue
			}
			if d.names {
				if c.started_lets > 0 do needs(table.name)
				append(&d.cases, name_case(table))
				append(&d.held, Lab_Con_Held{table.name, table.concrete})
				added = true
				continue
			}
			if d.shows != .None {
				if c.started_lets > 0 do needs(table.name)
				append(&d.cases, show_case(table, d.shows == .Cut))
				append(&d.held, Lab_Con_Held{table.name, table.concrete})
				added = true
				continue
			}
			for t in d.given do if type_size(t) > MAX_TYPE_SIZE / 2 || type_nesting(t, 0) > MAX_TYPE_NESTING / 2 do gf.at, gf.file, gf.emitting = d.at, d.file, d.by
			thunk := method_thunk(table.concrete, table.iface, d.method, d.given)
			if c.started_lets > 0 do needs(table.name)
			args := strings.builder_make(context.temp_allocator)
			for _, j in d.params do sbprintf(&args, ", sl_a%d", j)
			append(&d.cases, aprintf("  if (vt == %s) return %s(self%s);\n", table.name, thunk, strings.to_string(args)))
			append(&d.calls, Lab_Con_Case{table.name, thunk})
			added = true
		}
		gf.node = saved_node
	}
	return added
}

// Each `dispatch`, once it has all its cases. A table that isn't one of them can't be there, as a value's table is made with the value.
//
// Each call asks `_made` first, before it works out what it passes. That's nothing when the interface has tables. With none, nothing was made a
// value of it, so no value of it exists and the call can't be reached. An optimised build is told so, with `__builtin_unreachable()`, so the
// branch the call is in goes, with what it would work out for it: the `Some` of an optional that's always `None`, as a collector a program
// never has. A debug build says so and stops, should that be wrong. Neither is `inline`, as a file of its own leaves out `static`, and C's
// `inline` alone makes no function to link to.
@(private = "file")
write_dispatches :: proc() {
	for d in g.dispatches {
		if d.written do continue
		d.written = true
		g.reached_from = len(g.reached)
		for t in d.params do reach_type(t)
		if d.asks != nil {
			// With no type that says both, it's 0 where it's asked, and there's no function: a program that never has such a type has nothing of
			// the arm in a build, and its functions are the ones it had before anything asked.
			if len(d.cases) == 0 {
				sbprintf(&g.protos, "#define %s(vt) 0\n", d.name)
				continue
			}
			// A value that's none of these types isn't the other interface: no case is no type, and not a call that can't happen.
			sbprintf(&g.protos, "%s;\n", dispatch_signature(d))
			start := strings.builder_len(g.funcs)
			sbprintf(&g.funcs, "%s {{\n", dispatch_signature(d))
			for line in d.cases do strings.write_string(&g.funcs, line)
			strings.write_string(&g.funcs, "  (void)vt;\n  return 0;\n}\n\n")
			if made := lab_con_held_as(&g, d.name, d.asked[:]); made != nil {
				lab_con_cut(start, d.name, made)
				continue
			}
			append(&g.cuts, Cut{reached = {g.reached_from, len(g.reached)}, end = strings.builder_len(g.funcs), name = d.name})
			continue
		}
		reach_type(d.ret)
		// What `show_case` reads out of each box.
		if d.shows != .None do for table in g.tables_of[type_key(d.iface)][:d.covered] do reach_type(table.concrete)
		if len(d.cases) == 0 {
			start := strings.builder_len(g.funcs)
			why := tprintf("nothing is a `%s` value, so `%s` can't be called on one", type_name(d.iface), d.method)
			sbprintf(&g.funcs, "static void %s_made(void) {{\n#ifdef __OPTIMIZE__\n  __builtin_unreachable();\n#else\n  sl_panic(\"\", %s);\n#endif\n}}\n\n", d.name, c_string(why))
			made := aprintf("%s_made", d.name)
			if memory := lab_con_unmade(&g, made, why); memory != nil do lab_con_cut(start, made, memory)
		} else {
			start := strings.builder_len(g.funcs)
			sbprintf(&g.funcs, "static void %s_made(void) {{}}\n\n", d.name)
			made := aprintf("%s_made", d.name)
			lab_con_cut(start, made, lab_con_nothing(&g, made))
		}
		start := strings.builder_len(g.funcs)
		sbprintf(&g.funcs, "%s {{\n", dispatch_signature(d))
		for line in d.cases do strings.write_string(&g.funcs, line)
		strings.write_string(&g.funcs, d.shows != .None ? "  (void)self; (void)vt; (void)top;\n  abort();\n}\n\n" : "  (void)self; (void)vt;\n  abort();\n}\n\n")
		if d.names {
			if made := lab_con_held_name(&g, d.name, d.held[:]); made != nil {
				lab_con_cut(start, d.name, made)
				continue
			}
		} else if d.shows == .None && len(d.calls) == len(d.cases) && lab_con_wanted(&g) {
			lab_con_cut(start, d.name, lab_con_dispatch(&g, d.name, d.calls[:], ctypes_of(d.params), ctype(d.ret)))
			if n := len(g.cuts); n > 0 && g.cuts[n-1].end == strings.builder_len(g.funcs) do continue
		}
		if d.shows != .None && len(d.held) == len(d.cases) {
			if made := lab_con_held_show(&g, d.name, d.held[:], d.shows == .Cut); made != nil {
				lab_con_cut(start, d.name, made)
				if n := len(g.cuts); n > 0 && g.cuts[n-1].end == strings.builder_len(g.funcs) do continue
			}
		}
		append(&g.cuts, Cut{reached = {g.reached_from, len(g.reached)}, end = strings.builder_len(g.funcs), name = d.name})
	}
}

// A default that `is_default_literal` allows, as C.
@(private = "file")
default_c :: proc(e: ^Expr, t: ^Type) -> string {
	#partial switch v in e.v {
	case Int_Lit:
		return int_literal(v.text, canon(t), false)
	case Bool_Lit:
		return v.value ? "true" : "false"
	}
	panic("a default through an interface that isn't written out")
}

// What `instance` found for a function and its concrete types, remembered when there are few enough types and each is the one interned copy
// (see `intern`). Others are found by their keys, which this falls back to anyway.
@(private = "file")
Instance_Key :: struct {
	f:   ^Fn_Info,
	ids: [4]u32,
}

instance :: proc(f: ^Fn_Info, from, to: []^Type) -> ^Instance {
	inst := instance_called(f, from, to)
	if inst.given != max(u64) {
		lab_door(.Instance_Memo, inst)
		defer lab_door_close()
		inst.given = max(u64) // a function's value, an interface's table or anything else can pass it whatever it likes
	}
	return inst
}

// An instance for a call written out, which says itself which parameters it gives. A method a type takes from its interface's default is the
// default's body, made for the type (`taken_instance`).
@(private = "file")
instance_called :: proc(f: ^Fn_Info, from, to: []^Type, may_mix := true) -> ^Instance {
	f, from, to := f, from, to
	taken := f.taken != nil
	if taken do f, from, to = taken_instance(f, from, to)
	ready_body(f)
	if may_mix || taken do note_called_ways(f, to)
	inst := find_instance(f, from, to)
	if c.started_lets > 0 do needs(inst.name, f)
	return inst
}

// A parameter whose default is a constant, as `format: Format? = None` or `checks: List<Check> = []`, is that constant to the C compiler too
// when no call in the program gives it anything else, so what the function does with another value isn't in the program: `json.Value.of(order)`
// has no writer for a format's spelling, and a health route with no checks has nothing that runs them. A call passes the default itself, so
// this is the same value, said where the C compiler can see that it never varies, without having to inline the function into each call: a
// constant, `NAME_givenN`, that's only known once every call has been generated, which is why it's declared after them and before any function.
// A call that passes on a parameter of its own that's folded, as it is, gives this one only if that one is given (`passed_on`), so it holds
// through a function that hands its parameter to another, and a closure that captures one sees the constant too (`unasked_captures`).
// What's folded is what `unasked_default` says is a constant the C compiler can read through.
@(private = "file")
emit_unasked :: proc(inst: ^Instance) {
	// These constants only tell the C compiler what to fold. `left_out` and `note_called_ways` still decide which bodies are reached.
	if g.no_text do return
	f := inst.f
	offset := f.has_self ? 1 : 0
	asked := asked_params(f)
	for arg, i in f.decl.args {
		if i >= 64 || i + offset >= len(inst.params) do continue
		t := inst.params[i + offset]
		value, is_constant := Unasked{}, false
		if arg.default != nil {
			value, is_constant = unasked_default(arg.default, t)
		} else {
			// With no default, every call gives it, and it's folded if the first to be generated passes one on. Any other call is
			// checked against that at the end (`settle_unasked`).
			for p in inst.passed do if p.index == i {
				value, is_constant = p.value, true
				break
			}
		}
		if !is_constant do continue
		// A generic function's `None` is set whatever it does with it, as it always was: what it passes on reaches code that's made for its
		// types, and is only reached from here. The rest is set only where the function asks something of it, as only there can anything
		// go: elsewhere, knowing the value only lets the C compiler make more of what uses it, which moved its inlining both ways, and one
		// that passes it on whole has the function it's passed to set it (`passed_on`).
		generic_none := value.kind == .None && len(inst.from) > 0 && arg.default != nil
		// One a call has already given something isn't, which is most of them, so their C has nothing for it.
		if !generic_none && inst.given & (1 << uint(i)) != 0 do continue
		value.index = i
		if inst.folds == 0 do append(&g.folded, inst)
		inst.folds |= 1 << uint(i)
		append(&inst.is, value)
		if !generic_none && (value.kind == .None || asked & (1 << uint(i)) == 0) do continue
		inst.sets |= 1 << uint(i)
		inst.says |= 1 << uint(i)
		release := value.kind == .Empty && !param_borrowed(f, i + offset) ? release_of(ctype(t), tprintf("sl_a%d", i + offset)) : ""
		if release != "" {
			w("if (!%s_given%d) {{ %s sl_a%d = %s; }}", inst.name, i, release, i + offset, unasked_c(value))
		} else {
			w("if (!%s_given%d) sl_a%d = %s;", inst.name, i, i + offset, unasked_c(value))
		}
	}
}

// Which of the bindings a walk is given something asks about: what decides an `if`, a `while`, a `match` or its guard, a `let ... else`,
// `??`, `?.`, `?`, `is` or the list a `for` goes over, at any depth, as in `if checks.isEmpty()` or `for check in checks`. A closure's own
// body is its own walk (`unasked_captures`), as what it asks is decided where it runs.
@(private = "file")
Asks_Walk :: struct {
	of:    []^Binding,
	asked: u64,
	folds: u64, // those a `let ... else` or an `if let` is on, outside a closure
	handed: [dynamic]Handed_On, // and each place one is given as it is to a function a call names
}

// A parameter, by its place in `Asks_Walk.of`, given as it is to a function's parameter, by its place among those written.
@(private = "file")
Handed_On :: struct {
	index: int,
	to:    ^Fn_Info,
	slot:  int,
}

// Which of the walk's bindings `e` is, by its place, or -1.
@(private = "file")
walked_param :: proc(w: ^Asks_Walk, e: ^Expr) -> int {
	if e == nil do return -1
	if _, is_name := e.v.(Ident); !is_name do return -1
	local, is_local := e.res.(Res_Local)
	if !is_local do return -1
	for b, i in w.of do if b == local.binding && i < 64 do return i
	return -1
}

// The parameters of `f`, by their place among those written, that its body asks something of: see `Asks_Walk`.
@(private = "file")
asked_params :: proc(f: ^Fn_Info) -> u64 {
	if asked, ok := g.asked_of[f]; ok do return asked
	walk := Asks_Walk{of = f.bindings[:]}
	if f.decl.body != nil do asks_block(&walk, f.decl.body)
	g.asked_of[f] = walk.asked
	return walk.asked
}

@(private = "file")
asks_block :: proc(w: ^Asks_Walk, b: ^Block) {
	if b == nil do return
	for s in b.stmts do asks_stmt(w, s)
}

@(private = "file")
asks_stmt :: proc(w: ^Asks_Walk, s: ^Stmt) {
	if s == nil do return
	switch v in s.v {
	case Let_Stmt:
		if at := walked_param(w, v.value); at >= 0 && v.otherwise != nil do w.folds |= 1 << uint(at)
		asks_expr(w, v.value, v.otherwise != nil)
		asks_block(w, v.otherwise)
	case Assign_Stmt:
		asks_expr(w, v.target, false)
		asks_expr(w, v.value, false)
	case Expr_Stmt:
		asks_expr(w, v.expr, false)
	case Return_Stmt:
		asks_expr(w, v.value, false)
	case Jump_Stmt:
	case While_Stmt:
		asks_expr(w, v.cond, true)
		asks_block(w, v.body)
	case For_Stmt:
		asks_expr(w, v.iterable, true)
		asks_block(w, v.body)
	case Defer_Stmt:
		asks_expr(w, v.expr, false)
	case Assert_Stmt:
		asks_expr(w, v.cond, false)
	case Scope_Stmt:
		asks_block(w, v.body)
	}
}

@(private = "file")
asks_expr :: proc(w: ^Asks_Walk, e: ^Expr, asking: bool) {
	if e == nil do return
	#partial switch v in e.v {
	case Ident:
		if !asking do return
		if res, is_local := e.res.(Res_Local); is_local {
			for b, i in w.of do if b == res.binding && i < 64 do w.asked |= 1 << uint(i)
		}
	case String_Lit:
		for part in v.parts do asks_expr(w, part, asking)
	case List_Lit:
		for item in v.items do asks_expr(w, item, asking)
	case Field_Expr:
		asks_expr(w, v.base, asking || field_optional(v))
	case Call:
		if res, is_call := e.res.(Res_Call); is_call && res.f != nil {
			for slot, j in res.slots do if at := walked_param(w, slot); at >= 0 do append(&w.handed, Handed_On{at, res.f, j})
		}
		asks_expr(w, v.callee, asking)
		for arg in v.args do asks_expr(w, arg.value, asking)
		asks_expr(w, call_trailing(v), asking)
	case Record_Lit:
		for field in v.fields do asks_expr(w, field.value, asking)
	case With_Expr:
		asks_expr(w, v.base, asking)
		for field in v.fields do asks_expr(w, field.value, asking)
	case Into_Expr:
		asks_expr(w, v.base, asking)
		asks_expr(w, v.literal, asking)
	case Binary:
		asks_expr(w, v.left, asking || v.op == .Coalesce)
		asks_expr(w, v.right, asking)
	case Unary:
		asks_expr(w, v.value, asking)
	case Try_Expr:
		asks_expr(w, v.value, true)
	case If_Expr:
		if at := walked_param(w, v.cond); at >= 0 && v.let_name != "" do w.folds |= 1 << uint(at)
		asks_expr(w, v.cond, true)
		for clause in if_clauses(v) do asks_expr(w, clause.value, true)
		asks_block(w, v.then)
		asks_expr(w, v.otherwise, asking)
	case Match_Expr:
		asks_expr(w, v.subject, true)
		for arm in v.arms {
			asks_expr(w, arm.guard, true)
			asks_expr(w, arm.body, asking)
		}
	case Match_Type:
		for arm in v.arms do asks_expr(w, arm.body, asking)
	case Is_Expr:
		asks_expr(w, v.value, true)
	case Block_Expr:
		asks_block(w, v.block)
	case Range_Expr:
		asks_expr(w, v.from, asking)
		asks_expr(w, v.to, asking)
	case Index_Expr:
		asks_expr(w, v.base, asking || v.optional)
		asks_expr(w, v.index, asking)
	case Path_Expr:
		for step in v.steps do asks_expr(w, step.index, asking)
	}
}

// A default that's a constant the C compiler can read through, for a parameter of type `t`: `None`, and the two that are objects, whose
// contents a call that leaves them out can't show it, as a `static const` immortal object: `""`, and `[]` for a `List`, with nothing in it and
// nowhere to put anything, so `isEmpty()`, `.length` and a `for` over it are constants too. Nothing writes to an immortal object, or counts
// it: the runtime's slow path for a retain or release, a share and the cycle collector each leave one as it is, and `add` copies what isn't
// unique. `false` and a number are C constants at the call already, which the C compiler carries into a function it inlines, or that's in the
// same file; saying them again inside moved clang's inlining both ways, as `None` did in a function of no type parameters. Text that isn't
// empty is compared with `==`, which a constant doesn't fold. A variant of an enum isn't here, as its object (`unit_object`) isn't `const`;
// nor is a call, as `Map.empty()`, nor a `MutList`, which can be pushed to.
@(private = "file")
unasked_default :: proc(e: ^Expr, t: ^Type) -> (Unasked, bool) {
	held := canon(t)
	#partial switch v in e.v {
	case Ident:
		if v.name == "None" && held.kind == .Named && held.info == option_info do return {kind = .None, text = value_as(e, t), ct = ctype(t)}, true
	case String_Lit:
		if len(v.parts) == 0 && v.segments[0] == "" && held.kind == .Prim && held.prim == .String do return {kind = .Text, ct = ctype(t)}, true
	case List_Lit:
		if len(v.items) == 0 && held.kind == .Named && held.info == list_info do return {kind = .Empty, ct = ctype(t)}, true
	}
	return {}, false
}

// What a parameter is set to, as C.
@(private = "file")
unasked_c :: proc(value: Unasked) -> string {
	#partial switch value.kind {
	case .Text:
		return unasked_object(value.ct, true)
	case .Empty:
		return unasked_object(value.ct, false)
	}
	return value.text
}

// The `static const` object `unasked_default` gives: text, or an empty list of `ct`, once for each.
@(private = "file")
unasked_object :: proc(ct: ^C_Type, is_text: bool) -> string {
	key := is_text ? "text" : tprintf("list %s", ct.name)
	if name, ok := g.unasked_objects[key]; ok do return name
	id := content_id("unasked", key)
	struct_name := strings.trim_suffix(ct.name, " *")
	if is_text {
		sbprintf(&g.protos, "static const SlString unasked_%d = SL_LITERAL(\"\");\n", id)
		lab_const_note(&g, {name = aprintf("unasked_%d", id), kind = .No_Text})
	} else {
		// Its items are itself, as an address no list's items are at, and there's none to read.
		sbprintf(&g.protos, "static const %s unasked_%d = {{%s, .items = (void *)&unasked_%d}};\n", struct_name, id, IMMORTAL_HEADER, id)
		lab_const_note(&g, {name = aprintf("unasked_%d", id), kind = .No_Items, ct = ct})
	}
	name := aprintf("((%s)&unasked_%d)", ct.name, id)
	g.unasked_objects[strings.clone(key)] = name
	return name
}

// The parameter of the function being generated that `value` is, as it is, if that's one it folds: its place, and what it is when not given.
@(private = "file")
folded_param :: proc(value: ^Expr) -> (index: int, is: Unasked, ok: bool) {
	inst := gf.emitting
	if inst == nil || inst.folds == 0 || value == nil do return
	if _, is_name := value.v.(Ident); !is_name do return
	local, is_local := value.res.(Res_Local)
	if !is_local do return
	return folded_binding(local.binding)
}

@(private = "file")
folded_binding :: proc(b: ^Binding) -> (index: int, is: Unasked, ok: bool) {
	inst := gf.emitting
	if inst == nil || inst.folds == 0 || b == nil || b.is_var || b.assigned do return
	for param, i in inst.f.bindings {
		if param != b || i >= 64 || inst.folds & (1 << uint(i)) == 0 do continue
		for known in inst.is do if known.index == i do return i, known, true
	}
	return
}

// A call's `slot` for `inst`'s parameter `index`, of type `t`: given, unless it's a parameter of the function the call is in that's folded and
// has the same C type, which is then the constant whenever that one is (`settle_unasked`).
@(private = "file")
note_given :: proc(inst: ^Instance, index: int, slot: ^Expr, t: ^Type) {
	if index >= 64 {
		inst.given = max(u64)
		return
	}
	if slot == nil do return
	if from_index, value, ok := folded_param(slot); ok {
		from := gf.emitting
		from_offset := from.f.has_self ? 1 : 0
		if ctype(from.params[from_index + from_offset]) == ctype(t) {
			append(&inst.passed, Passed_On{index = index, from = from, from_index = from_index, value = value})
			return
		}
	}
	inst.given |= 1 << uint(index)
}

// What's given, once every call is generated: a parameter passed on from one that's given is given too, as is one passed a constant other than
// its own, or passed one after its first lines were written without folding it.
@(private = "file")
settle_unasked :: proc() {
	for changed := true; changed; {
		changed = false
		for inst in g.folded {
			for p in inst.passed {
				bit := u64(1) << uint(p.index)
				if inst.given & bit != 0 do continue
				same := false
				if inst.folds & bit != 0 do for known in inst.is do if known.index == p.index do same = known.kind == p.value.kind && known.text == p.value.text && known.ct == p.value.ct
				if !same || p.from.given & (1 << uint(p.from_index)) != 0 {
					inst.given |= bit
					changed = true
				}
			}
		}
	}
}

// A closure's captures that are parameters of the function it's in that are folded, each as a local of its own that's the constant when the
// parameter isn't given, so what the closure does with another value is gone too when it's made, as `emit_unasked` does for the function.
@(private = "file")
unasked_captures :: proc(ctx: ^Fn_Ctx, captures: []^Binding, body: ^Expr) {
	if gf.emitting == nil || gf.emitting.folds == 0 do return
	walk := Asks_Walk{of = captures}
	asks_expr(&walk, body, false)
	for b, i in captures {
		if b.boxed || i >= 64 || walk.asked & (1 << uint(i)) == 0 do continue
		index, value, ok := folded_binding(b)
		if !ok || value.kind == .None do continue
		gf.emitting.says |= 1 << uint(index)
		local := local_name("v")
		sbprintf(&ctx.b, "%s %s = env->sl_c%d;\nif (!%s_given%d) %s = %s;\n", ctype(mono(b.type)).name, local, i, gf.emitting.name, index, local, unasked_c(value))
		ctx.names[b] = local
	}
}

// `let f = format else { ... }` on a parameter `emit_unasked` folds says so in its test, as `!NAME_givenN || `: when no call gives it, the
// test is a constant the C compiler sees through even at `-O0`, which then leaves out the rest of the function and what only it calls.
// Without this a debug build had `json.Value.of`'s writer for a format's spelling, and its reading back, for each type, in a program that
// never gives a format.
@(private = "file")
unasked_guard :: proc(value: ^Expr) -> string {
	inst := gf.emitting
	if inst == nil || inst.folds == 0 || gf.fc == nil || gf.fc.fn_info != inst.f do return ""
	if _, is_name := value.v.(Ident); !is_name do return ""
	local, is_local := value.res.(Res_Local)
	if !is_local do return ""
	for b, i in inst.f.bindings {
		if b == local.binding && i < 64 && inst.sets & (1 << uint(i)) != 0 {
			inst.says |= 1 << uint(i)
			return tprintf("!%s_given%d || ", inst.name, i)
		}
	}
	return ""
}

// How far a type is nested, as `List<List<int>>` is 2, stopping once it's past what's asked about.
MAX_TYPE_NESTING :: 48

type_nesting :: proc(t: ^Type, above: int) -> int {
	x := prune(t)
	if x == nil || above > MAX_TYPE_NESTING do return above
	deepest := above
	for arg in x.args do deepest = max(deepest, type_nesting(arg, above + 1))
	for param in x.params do deepest = max(deepest, type_nesting(param, above + 1))
	if x.ret != nil do deepest = max(deepest, type_nesting(x.ret, above + 1))
	return deepest
}

// How many types make up `t`, counting each time one is named, as `(int, int)` is 3, stopping once it's past `MAX_TYPE_SIZE`. A type that
// doubles each time, as `grow((b, b))` makes, is far too big to write out long before it's nested too deep. The biggest any program here gives
// a generic is under 30.
MAX_TYPE_SIZE :: 2000

type_size :: proc(t: ^Type) -> int {
	count :: proc(t: ^Type, seen: ^int) {
		x := prune(t)
		if x == nil || seen^ > MAX_TYPE_SIZE do return
		seen^ += 1
		for arg in x.args do count(arg, seen)
		for param in x.params do count(param, seen)
		for member in type_members(x) do count(member, seen)
		if x.ret != nil do count(x.ret, seen)
	}
	seen := 0
	count(t, &seen)
	return seen
}

// Whether `t` is past what's made, nested too deep or too big. The size is asked first, as how deep a big one is nested takes as long to find.
too_big :: proc(t: ^Type) -> bool {
	return type_size(t) > MAX_TYPE_SIZE || type_nesting(t, 0) > MAX_TYPE_NESTING
}

// Whether what grows without end is still to be said, which it is once in a pass. Taken, as whoever asks says it: see `check_instance`.
grown_to_say :: proc() -> bool {
	if g.grew_said do return false
	g.grew_said = true
	return true
}

// `type Nest<T> = | Flat(T) | Deeper(Nest<List<T>>)` holds itself at a bigger type, so laying one out asks for the next, without end. Said once, at the
// type that does it.
@(private = "file")
grows_without_end :: proc(t: ^Type) -> bool {
	if !too_big(t) do return false
	if g.grew_said do return true
	g.grew_said = true
	info := t.kind == .Named || t.kind == .Variant ? t.info : nil
	// A function given a type more than half as deep as any is made, which makes one too deep, as `fn Box.grow(self) { Box { v: [self.v] }.grow() }`
	// does, is what grows, and the type only holds what it's given.
	if inst := gf.emitting; inst != nil && inst.asked_in != nil {
		for arg in inst.to do if type_size(arg) > MAX_TYPE_SIZE / 2 || type_nesting(arg, 0) > MAX_TYPE_NESTING / 2 {
			report_grown_call(inst.asked_in, inst.asked_at, inst.asked_end, inst.f.name, arg)
			return true
		}
	}
	if info != nil && info.type_decl != nil && info.pkg != nil && info.pkg.file != nil && !info.is_prelude {
		report(info.pkg.file, info.type_decl.pos, info.type_decl.pos.offset + len(info.name), tprintf("`%s` holds itself at a bigger type each time, so it would need a type for every depth", info.name), tprintf("Have it hold itself as it is, `%s<T>`, and keep what grows in a list. A generic type is compiled once for each type it's given.", info.name))
	} else {
		gen_error(aprintf("a type nested %d deep, `%s`, which is deeper than any is made", MAX_TYPE_NESTING + 1, type_name(t)[:min(80, len(type_name(t)))]))
	}
	return true
}

// What the call is given is past the limit itself. Half the limit is only how the argument that grows is told from the others, as what a
// function is given is under the limit when what it gives on is over.
report_grown_call :: proc(file: ^Source_File, pos: Pos, end: int, name: string, given: ^Type) {
	said := type_size(given) > MAX_TYPE_SIZE / 2 && type_nesting(given, 0) <= MAX_TYPE_NESTING / 2 ? tprintf("a type of over %d types here, which is bigger than any is made", MAX_TYPE_SIZE) : tprintf("a type %d deep here, which is deeper than any is made", MAX_TYPE_NESTING + 1)
	report(file, pos, end, tprintf("`%s` is given %s", name, said), "Give it the same type again, or keep what grows in a list or a type that holds itself. A generic function is compiled once for each type it's given.")
}

// A method a type took from an interface's default is the default, made for that type: itself, what it says the interface is of, and the
// method's own type parameters, as this instance of it has them. So it's the function a method written on the type would be.
taken_instance :: proc(f: ^Fn_Info, from, to: []^Type) -> (^Fn_Info, []^Type, []^Type) {
	given := f.taken
	self: ^Type
	if f.owner.kind == .Prim {
		self = f.owner.self_type
	} else {
		self = new(Type)
		self.kind, self.info = .Named, f.owner
		self.args = make([]^Type, len(f.owner.params))
		for p, i in f.owner.params do self.args[i] = canon_in(p, from, to)
	}
	types := make([]^Type, len(given.tparams))
	types[0] = canon(self)
	iface := prune(f.taken_as)
	for a, i in iface.args do if 1 + i < len(types) do types[1 + i] = canon_in(a, from, to)
	for p, i in f.tparams do if at := len(types) - len(f.tparams) + i; at > 0 do types[at] = canon_in(p, from, to)
	for &t in types do if t == nil do t = t_never
	return given, given.tparams, types
}

@(private = "file")
find_instance :: proc(f: ^Fn_Info, from, to: []^Type) -> ^Instance {
	// What reaches a template other than a call, as a function value does.
	if f.decl.reads_types && f.specialization == nil {
		// A function of a generic type is made for the type's arguments first. What doesn't say them is given what a call that doesn't is.
		to := to
		if missing := len(made_from(f)) - len(to); missing > 0 {
			given := make([]^Type, len(made_from(f)))
			for i in 0 ..< missing do given[i] = t_never
			copy(given[missing:], to)
			to = given
		}
		made := specialized(f, concrete_all(to), gf.at)
		return find_instance(made, made_from(made), to)
	}
	// While a strict pass lowers a function, what it makes is in its log until the function is published: see `Lab_Fn_Log`.
	log := lab_logging()
	if len(to) == 0 {
		if existing, ok := g.plain_instances[f]; ok do return existing
		if log != nil do if existing := lab_log_find_instance(log, f, plain = true); existing != nil do return existing
	}
	quick := Instance_Key{f = f}
	buf: [len(quick.ids)]^Type
	remembered := len(to) <= len(buf)
	concrete := remembered ? buf[:len(to)] : make([]^Type, len(to))
	for t, i in to {
		concrete[i] = canon(t)
		if !is_interned(concrete[i]) do remembered = false
		else if remembered do quick.ids[i] = concrete[i].canon_id
	}
	if remembered && len(to) != 0 {
		if existing, ok := g.instance_of[quick]; ok do return existing
		if log != nil do if existing := lab_log_find_instance(log, f, quick = quick); existing != nil do return existing
	}
	// In C a variant is its union, so one instance does for both, unless the function can tell them apart: see `variant_part`.
	parts := make([]string, len(concrete), context.temp_allocator)
	of := f.specialization != nil ? f.specialization.template : f
	for t, i in concrete do if t.kind == .Variant || (t.kind == .Named && len(t.args) > 0) do parts[i] = variant_part(of, t)
	// With no type arguments `quick` is the whole key. Keep specializations
	// in the second table too so `since_was_made` can find their templates.
	key := ""
	if len(concrete) > 0 || f.specialization != nil {
		b := strings.builder_make(context.temp_allocator)
		sbprintf(&b, "%d", uint(uintptr(f)))
		for t, i in concrete do sbprintf(&b, ",%s%s", type_key(t), parts[i])
		// Every function type is `fn` in a type's key, as each is a closure in C, but an instance can say which, as `nameOf` writes it out. Its
		// C name says it only for the second of two that were one, which `content_id` tells apart, so a program that has none has the C it had.
		for t in concrete do if has_a_fn_type(t) do sbprintf(&b, ";%s", described_name(t))
		key = strings.to_string(b)
		if existing, ok := g.instances[key]; ok {
			if log != nil {
				if len(to) == 0 || remembered do append(&log.instances, Lab_Logged_Instance{inst = existing, quick = quick, plain = len(to) == 0, remembered = remembered, fill = true})
			} else if len(to) == 0 do g.plain_instances[f] = existing
			else if remembered do g.instance_of[quick] = existing
			return existing
		}
		if log != nil do if existing := lab_log_find_instance(log, f, key = key); existing != nil do return existing
	}

	// `fn nest<T>(x: T) { nest([x]) }` asks for itself with a bigger type each time, and a function is made once for each type it's given.
	// Said by `walk_concrete`, which comes to it first. Nothing is made of it, and nothing else that grows is said again.
	grew: ^Type
	for t in concrete do if too_big(t) do grew = t
	if grew != nil do g.grew_said = true
	logged: Lab_Logged_Instance
	inst := new(Instance)
	if len(to) <= len(buf) do concrete = slice.clone(concrete)
	if g.ir_only != nil do lab_never_as_void(f, from, concrete)
	inst.f, inst.from, inst.to = f, from, concrete
	inst.asked_in, inst.asked_by = gf.file, gf.emitting
	if g.ir_only != nil && gf.emitting != nil && gf.emitting.name == "" do inst.asked_by = gf.emitting.asked_by
	if gf.at != nil do inst.asked_at, inst.asked_end = gf.at.pos, gf.at.end
	if g.ir_only != nil {
		// A strict build's objects are kept by what's in them, so the name stays the same when what's made before it changes.
		if log != nil {
			id: [2]u64
			inst.name = instance_id(f, concrete, key, log, &id)
			logged = {inst = inst, key = key != "" ? strings.clone(key) : "", quick = quick, plain = len(to) == 0, remembered = remembered, id = id, push = grew == nil}
		} else do inst.name = instance_id(f, concrete, key)
	} else if g.no_text {
		// The dependency graph for top-level lets still needs a distinct node, but no name has to survive this pass.
		inst.name = aprintf("fn_%d", content_id("fn", ""))
	} else {
		// Named for where it's declared and what it's generated for, like `key` but without the pointer, which changes from run to run.
		identity := strings.builder_make(context.temp_allocator)
		sbprintf(&identity, "fn %s:%s.%s", f.library == "prelude" ? f.library : (f.library != "" ? tprintf("std/%s", f.library) : (f.pkg != nil ? since_package_id(f.pkg) : "")), f.owner != nil ? f.owner.name : f.default_of != nil ? f.default_of.name : "", f.name)
		for t, i in concrete do sbprintf(&identity, ",%s%s", type_key(t), parts[i])
		if had, apart := grew_params(f); had > 0 && len(f.params) > had do strings.write_string(&identity, apart) // apart from `as_it_was`'s, which has the name it had
		strings.write_string(&identity, given_apart(f, concrete))
		inst.name = aprintf("fn_%d_%s", content_id("fn", strings.to_string(identity)), c_field(f.name)) // two generated in one place, such as an engine's queries, go in order
	}
	offset := f.has_self ? 1 : 0
	inst.params = make([]^Type, len(f.params) + offset)
	if f.has_self {
		if f.default_self != nil {
			inst.params[0] = canon_in(f.default_self, from, concrete) // a default's, which is the type that took it
		} else if f.owner.kind == .Prim {
			inst.params[0] = f.owner.self_type
		} else {
			self := new(Type)
			self.kind, self.info = .Named, f.owner
			self.args = make([]^Type, len(own_params(f)))
			for p, i in own_params(f) do self.args[i] = canon_in(p, from, concrete)
			inst.params[0] = self
		}
	}
	for p, i in f.params do inst.params[i+offset] = canon_in(p.type, from, concrete)
	inst.ret = canon_in(f.ret != nil ? f.ret : t_void, from, concrete)
	if logged.inst != nil {
		// Published with the function: added to the tables and to the worklist then, in the order it was made in.
		append(&log.instances, logged)
	} else {
		if key != "" do g.instances[strings.clone(key)] = inst
		if g.lab_saving != nil do g.lab_saving.instances[inst.name] = inst
		if len(to) == 0 do g.plain_instances[f] = inst
		else if remembered do g.instance_of[quick] = inst
		if grew == nil do append(&g.work, inst)
	}
	if g.ir_only != nil {
		// What it lends is worked out once it's made, as a build through C works it out (`lent_name`, below): a strict pass's lowering of
		// a call reads it, and writes nothing of the checker's tree. One made while a function is lowered has it worked out when it's
		// published (`lab_log_publish_instances`). See `lab_ir_analyze_ahead`.
		if len(inst.params) > 0 && logged.inst == nil do param_borrowed(f, 0)
		return inst
	}
	if g.no_text {
		// Start borrow inference in the same order as a build, including through recursive calls.
		if len(inst.params) > 0 do param_borrowed(f, 0)
		// Visit all the types a prototype would declare, even an unused parameter's.
		_ = ctype(inst.ret)
		for t in inst.params do _ = ctype(t)
		return inst
	}
	for _, i in inst.params {
		if param_borrowed(f, i) {
			inst.lent_name = strings.concatenate({inst.name, "_lent"})
			break
		}
	}
	// A call written out says where it is and calls this one. What calls through a pointer or a table, or what the language calls by itself,
	// calls the other, which says the function's own declaration: see `emit_owned_entry`.
	if about_caller(f) && inst.lent_name == "" do inst.lent_name = strings.concatenate({inst.name, "_lent"})

	declare_instance(inst)
	if g.lab_split_size > 0 && lab_defer_entry(inst) {
		inst.lab_entry = new(Lab_Entry)
		inst.lab_entry.signature_bytes = len(instance_prototype(inst))
	}
	return inst
}

// An instance a function's lowering made, or found by its key and would have remembered by its function or its types' numbers (`fill`),
// kept in the function's log (`Lab_Fn_Log`) until the function is published: then it's added to the tables `find_instance` looks in,
// and a new one to the worklist, in the order they were asked for, which is the order a pass without a log made them in.
Lab_Logged_Instance :: struct {
	inst:       ^Instance,
	key:        string,
	quick:      Instance_Key,
	plain, remembered, fill, push: bool,
	id:         [2]u64, // the name's number, and the other half of its hash: see `instance_id`
}

// A call to `needs` a function's lowering made, kept until it's published: see `lab_log_need`.
Lab_Logged_Need :: struct {
	node, name: string, // what needs it, and what it needs
	f:    ^Fn_Info,
	self: bool, // a let read while it's worked out, which `started_let` notes as a circle of one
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

// The instances in a function's log, and what it `needs`, added to the program's tables in the order they were made. In a pass that lowers
// one function at a time, nothing else was added to them since, so each takes what it would have taken then.
lab_log_publish_instances :: proc(log: ^Lab_Fn_Log) {
	for &x in log.instances {
		inst := x.inst
		if x.fill {
			if x.plain do g.plain_instances[inst.f] = inst
			else if x.remembered do g.instance_of[x.quick] = inst
			continue
		}
		if _, taken := g.instance_ids[x.id[0]]; taken {
			// Another function published since took the name: lowering this one again would name it as one at a time would.
			log.stale = true
		}
		g.instance_ids[x.id[0]] = x.id[1]
		if x.key != "" do g.instances[x.key] = inst
		if g.lab_saving != nil do g.lab_saving.instances[inst.name] = inst
		if x.plain do g.plain_instances[inst.f] = inst
		else if x.remembered do g.instance_of[x.quick] = inst
		if x.push do append(&g.work, inst)
		if len(inst.params) > 0 do param_borrowed(inst.f, 0)
	}
	clear(&log.instances)
	node := gf.node
	defer gf.node = node
	for x in log.needs {
		if x.self {
			if x.name not_in g.needs do g.needs[x.name] = make([dynamic]string)
			append(&g.needs[x.name], x.name)
		} else {
			gf.node = x.node
			needs(x.name, x.f)
		}
	}
	clear(&log.needs)
}

// What names an instance the same way whichever build it's in, as `find_instance` names it when it writes C: where its function is declared, and
// what it's made for. Two can have the same, as two generated in one place do. A strict build's instances are numbered instead, and this is
// what it records what a test entered by: see backend_lab_cover.odin.
instance_identity :: proc(inst: ^Instance) -> string {
	f := inst.f
	of := f.specialization != nil ? f.specialization.template : f
	identity := strings.builder_make()
	sbprintf(&identity, "fn %s:%s.%s", f.library == "prelude" ? f.library : (f.library != "" ? tprintf("std/%s", f.library) : (f.pkg != nil ? since_package_id(f.pkg) : "")), f.owner != nil ? f.owner.name : f.default_of != nil ? f.default_of.name : "", f.name)
	for t in inst.to {
		part := t.kind == .Variant || (t.kind == .Named && len(t.args) > 0) ? variant_part(of, t) : ""
		sbprintf(&identity, ",%s%s", type_key(t), part)
	}
	if had, apart := grew_params(f); had > 0 && len(f.params) > had do strings.write_string(&identity, apart)
	strings.write_string(&identity, given_apart(f, inst.to))
	return strings.to_string(identity)
}

// `type_key`, and which variant each type argument is when a method of `t`'s that a table or helper calls, those `iface` has or `method`, can tell
// a variant from its union (see `variant_part`). `Box<Shape.Circle>`'s table calls other instances than `Box<Shape>`'s then, and otherwise it's
// the same table. Which function types are in `t` are in it too, as in `find_instance`'s key, so `Box<fn(): int>`'s table isn't
// `Box<fn(int): string>`'s, whose methods are other instances; a type that has none has the key, and the C, it had.
@(private = "file")
key_apart :: proc(t: ^Type, iface: ^Type, method: ^Fn_Info = nil) -> string {
	key := type_key(t)
	if has_a_fn_type(t) do key = tprintf("%s;%s", key, described_name(t))
	if t.kind != .Named do return key
	has_variant := false
	for a in t.args do if prune(a).kind == .Variant do has_variant = true
	if !has_variant do return key
	methods := make([dynamic]^Fn_Info, context.temp_allocator)
	if method != nil do append(&methods, method)
	if iface != nil {
		for name in iface.info.methods {
			if own, ok := t.info.methods[name]; ok do append(&methods, own)
		}
	}
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, key)
	apart := false
	for a in t.args {
		part := ""
		for m in methods do if p := variant_part(m, a); len(p) > len(part) do part = p
		if part != "" do apart = true
		sbprintf(&b, ",%s", part)
	}
	return strings.to_string(b) if apart else key
}

// Whether a function type is in `t`, which its key doesn't tell from another.
has_a_fn_type :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil do return false
	if t.kind == .Fn do return true
	for a in t.args do if has_a_fn_type(a) do return true
	for m in type_members(t) do if has_a_fn_type(m) do return true
	return false
}

// What a variant adds to the key and the name of `f`'s instance: nothing where `f` can't tell it from its union, its name where it can, and a `~`
// after that for one that was handed rather than meant (see `taken_apart`), where `f` hands it to something that asks what a type is, which
// widens only that one. `plain<E>(x: E) { asks(x) }` is the same for `Kinds` and a `Kinds.Late` that was handed to it, and another for one
// matched out.
variant_part :: proc(f: ^Fn_Info, t: ^Type) -> string {
	t := prune(t)
	if t.kind == .Named do return held_part(t)
	if t.kind != .Variant do return ""
	seen := sees(f)
	if t.taken_apart do return variant_suffix(t) if .Meant in seen else ""
	if .Handed not_in seen do return ""
	return fmt.tprintf("%s~", variant_suffix(t)) if .Tells in seen else variant_suffix(t)
}

Sight :: enum u8 {
	Meant, // a variant matched out or written out, from its union
	Handed, // a variant only handed on, from its union
	Tells, // the one from the other
}

Seen :: bit_set[Sight; u8]

Seen_Of :: struct {
	seen: Seen,
	busy: bool,
}

// What `f` can tell apart, for `variant_part`. A template sees a variant of either kind, and so does a built-in that writes out a type's name.
// Another generic sees what it hands its own type parameters to, as they are: at a call that asks what a type is, a variant that's meant stays
// one and one that's handed is its union (`Res_Call.asks`), and anywhere else both are passed on.
@(private = "file")
sees :: proc(f: ^Fn_Info) -> Seen {
	ALL :: Seen{.Meant, .Handed, .Tells}
	f := f.taken != nil ? f.taken : f // a default a type took sees what the default does
	if f.decl.body == nil do return asks_what_type(f) ? {.Meant, .Handed} : {}
	if key, made := g.made_without[f]; made do f = key.f // what's checked is the function as written
	if known, ok := g.sees_of[f]; ok {
		if known.busy do gf.sees_cycle = true
		return known.seen
	}
	ready_body(f)
	g.sees_of[f] = {busy = true}
	outer := gf.sees_cycle
	gf.sees_cycle = false
	seen := f.decl.reads_types ? Seen{.Meant, .Handed} : Seen{}
	uses := c.generic_uses[f] // copied, as Odin ranges over a missing key's nil
	for e in uses {
		if seen == ALL do break
		callee: ^Fn_Info
		to: []^Type
		asks: u64
		#partial switch res in e.res {
		case Res_Call: callee, to, asks = res.f, res.to, res.asks
		case Res_Fn: callee, to, asks = res.f, res.to, res.asks
		case: continue
		}
		for t, i in to {
			if p := prune(t); p == nil || p.kind != .Param {
				seen += sees_through(t)
				continue
			}
			if i < 64 && asks & (1 << u64(i)) != 0 do seen += {.Meant, .Tells}
			else do seen += sees(callee)
		}
	}
	implicit := c.implicit_uses[f]
	for e in implicit {
		if seen == ALL do break
		seen += sees_through(e.type)
	}
	// A partial answer that leaned on a function still being worked out further up can grow once that one's done, so it's only kept at the top.
	if seen == ALL || !gf.sees_cycle do g.sees_of[f] = {seen = seen}
	else do delete_key(&g.sees_of, f)
	gf.sees_cycle = outer || (gf.sees_cycle && seen != ALL)
	return seen
}

// What a generic type holding a variant, at any depth, adds to a key: what its methods would be made for. A generic can run them with no call
// written, as `Box<Kinds.Late>`'s `toString` where it's shown and `compare` where it's put in order, or `List<Box<Kinds.Late>>`'s items' where
// that's sorted, and any of them through a bound, as `x.label()` on a `T: Labelled`. Nothing, as for most types, where none can tell.
@(private = "file")
held_part :: proc(t: ^Type) -> string {
	if !holds_variant(t) do return ""
	b := strings.builder_make(context.temp_allocator)
	apart := false
	for a, i in t.args {
		a := prune(a)
		part := ""
		if a.kind == .Variant {
			for _, m in t.info.methods do if tells_held(m) do if p := variant_part(m, a); len(p) > len(part) do part = p
		} else do part = held_part(a)
		apart = apart || part != ""
		sbprintf(&b, "%s%s", i == 0 ? "<" : ",", part)
	}
	if !apart do return ""
	strings.write_byte(&b, '>')
	return strings.to_string(b)
}

@(private = "file")
holds_variant :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || (t.kind != .Named && t.kind != .Variant) do return false
	for a in t.args {
		if p := prune(a); p != nil && (p.kind == .Variant || holds_variant(p)) do return true
	}
	return false
}

// What a value of a generic type holding a type parameter, at any depth, as `Box<T>` or `List<Box<T>>`, sees of it with no call written:
// what the methods of the type that holds it see (see `held_part`). Marshalling, equality and hashing can't tell a variant from its union, so
// the `__` methods are left out: a `T: Marshal` is always the union, and the other two go by the C type.
@(private = "file")
sees_through :: proc(t: ^Type) -> Seen {
	t := prune(t)
	if t == nil || (t.kind != .Named && t.kind != .Variant) || len(t.args) == 0 do return {}
	seen: Seen
	for a in t.args {
		p := prune(a)
		if p == nil do continue
		if p.kind != .Param {
			seen += sees_through(p)
			continue
		}
		for _, m in t.info.methods do if tells_held(m) do seen += sees(m)
	}
	return seen
}

// A method that could tell what its type holds: the program's or a library's own, as the prelude's `List`, `Option` and the rest only pass
// what they hold on, show it or order it, and none of the `__` ones that marshalling makes.
@(private = "file")
tells_held :: proc(m: ^Fn_Info) -> bool {
	return m.library != "prelude" && !strings.has_prefix(m.name, "$")
}

// A variant a call hands to a function that asks what a type is, as `asks` marks, is its union there, unless it's meant (see `taken_apart`).
// The checker did this where it knew the type, and this is the same where it was still a type parameter.
widen_handed :: proc(to: []^Type, asks: u64) {
	if asks == 0 do return
	for t, i in to {
		if i < 64 && asks & (1 << u64(i)) != 0 && t.kind == .Variant && !t.taken_apart do to[i] = parent_of(t)
	}
}

// `specialize`, found first by the numbers of up to four interned types, as `find_instance` finds an instance, which is what their key finds.
// Not for a template whose loops are over a call's `comptime` arguments, which are part of its key.
specialized_for :: proc(f: ^Fn_Info, types: []^Type, asked_in: ^Source_File, at: ^Expr, by: ^Instance) -> ^Specialization {
	quick := Instance_Key{f = f}
	remembered := len(types) <= len(quick.ids) && len(f.decl.value_loops) == 0
	for t, i in types {
		if !remembered do break
		if !is_interned(t) do remembered = false
		else do quick.ids[i] = t.canon_id
	}
	if remembered {
		if made, ok := g.made_of[quick]; ok do return made
	}
	made := specialize(f, types, asked_in, at, by)
	if remembered do g.made_of[quick] = made
	return made
}

// A template, made for these types: see comptime.odin. Its checking messages are reported in each pass, as the first pass's are taken back.
@(private = "file")
specialized :: proc(f: ^Fn_Info, types: []^Type, at: ^Expr) -> ^Fn_Info {
	made := specialized_for(f, types, gf.file, at, gf.emitting)
	if made in g.specializations_said do return made.f
	// While a strict pass lowers a function, it's said when the function is published, in its order: see `Lab_Fn_Log`.
	if log := lab_logging(); log != nil do append(&log.said, made)
	else do specialization_say(made)
	return made.f
}

// What checking a template's instance said, reported once per pass.
specialization_say :: proc(made: ^Specialization) {
	if made in g.specializations_said do return
	g.specializations_said[made] = true
	for s in made.said {
		if d := report(s.file, s.d.pos, s.d.end, s.d.message, s.d.help); d != nil do d.fix, d.related = s.d.fix, s.d.related
	}
}

@(private = "file")
declare_instance :: proc(inst: ^Instance) {
	// Request the layouts first: their helpers can write prototypes too.
	ret := ctype(inst.ret).name
	local: [16]string
	n := len(inst.params)
	params := n <= len(local) ? local[:n] : make([]string, n, context.temp_allocator)
	for t, i in inst.params do params[i] = declared_ctype(t)
	write :: proc(ret, name: string, params: []string) {
		sbprintf(&g.protos, "static %s %s(", ret, name)
		for t, i in params {
			if i > 0 do strings.write_string(&g.protos, ", ")
			sbprintf(&g.protos, "%s sl_a%d", t, i)
		}
		if len(params) == 0 do strings.write_string(&g.protos, "void")
		strings.write_string(&g.protos, ");\n")
	}
	inst.prototype[0] = strings.builder_len(g.protos)
	write(ret, inst.name, params)
	inst.prototype[1] = strings.builder_len(g.protos) - len(";\n")
	if inst.lent_name != "" do write(ret, inst.lent_name, params)
}

// Fetch just before copying into the definition: discovery can grow g.protos.
@(private = "file")
instance_prototype :: proc(inst: ^Instance, owned := false) -> string {
	from, end := inst.prototype[0], inst.prototype[1]
	if !owned && inst.lent_name != "" {
		size := end - from + len(inst.lent_name) - len(inst.name)
		from = end + len(";\n")
		end = from + size
	}
	return strings.to_string(g.protos)[from:end]
}

@(private = "file")
fixture_signature :: proc(inst: ^Instance) -> string {
	sig := instance_prototype(inst, owned = true)
	at := strings.index_byte(sig, '(')
	return tprintf("%s_setup%s", sig[:at], sig[at:])
}

@(private = "file")
ensure_fixture_runtime :: proc() {
	if g.fixture_runtime do return
	g.fixture_runtime = true
	strings.write_string(&g.types, FIXTURE_TYPE)
	strings.write_string(&g.protos, FIXTURE_DECLARATIONS)
	strings.write_string(&g.funcs, FIXTURE_RUNTIME)
	append(&g.cuts, Cut{reached = {g.reached_from, len(g.reached)}, end = strings.builder_len(g.funcs), name = "sl_fixture_runtime"})
}

@(private = "file")
emit_fixture_entry :: proc(inst: ^Instance) {
	ensure_fixture_runtime()
	name := inst.name
	ct := ctype(inst.ret)
	zero := ct.zero == "{0}" ? zero_literal(ct) : ct.zero
	sbprintf(&g.protos, "%s;\nstatic %s %s_value;\nstatic SlFixture %s_state;\n", fixture_signature(inst), ct.name, name, name)
	sbprintf(&g.funcs, "static void %s_drop(void) {{ %s }}\n\n", name, release_of(ct, aprintf("%s_value", name)))
	sbprintf(&g.funcs, "static SlUnit %s_task(SlClosure *self) {{\n  %s result = %s_setup();\n  if (sl_fixture_returned(&%s_state)) {{ %s_value = result; sl_fixture_ready(&%s_state, true); }}\n  return 0;\n}}\n\n", name, ct.name, name, name, name, name)
	sbprintf(&g.funcs, "static SlClosure %s_closure = {{{{{{1, SL_IMMORTAL}}, NULL}, (void *)%s_task}};\n\n", name, name)
	sbprintf(&g.funcs, "%s {{\n  SlFixture *f = &%s_state;\n  if (!f->started) sl_fixture_start(f, %s, &%s_closure, %s_drop);\n  sl_fixture_wait(f);\n  %s value = %s;\n  if (!f->has_value) return value;\n  value = %s_value;\n  %s\n  return value;\n}}\n\n", instance_prototype(inst, owned = true), name, c_string(inst.f.name), name, name, ct.name, zero, name, retain_of(ct, "value"))
}

@(private = "file")
lab_owned_memory :: proc(inst: ^Instance) -> ^Lab_Function {
	if !lab_con_wanted(&g) || about_caller(inst.f) do return nil
	cts := make([]^C_Type, len(inst.params), context.temp_allocator)
	for t, i in inst.params do cts[i] = ctype(t)
	return lab_con_owned(&g, inst, ctype(inst.ret), cts)
}

// What calls through a pointer or a table expects: everything owned. It releases what the function it calls only borrowed.
emit_owned_entry :: proc(inst: ^Instance) {
	if inst.lab_entry != nil && !g.no_text && len(g.lab) != 0 && !about_caller(inst.f) &&
	   len(inst.params) <= LAB_MAX_PARAMS {
		// The prototype already requested every layout. For plain borrowed
		// strings only, split_c can recreate the C entry from that prototype
		// if a surviving caller takes its address. Keep its exact byte count.
		ret := ctype(inst.ret).name
		e := new(Lab_Entry)
		e.adapt, e.result, e.symbol, e.argc = .Owned, ret, inst.lent_name, u8(len(inst.params))
		bytes := len(instance_prototype(inst, owned = true)) + len(" {\n   out = ();\n  return out;\n}\n\n") + len(ret) + len(e.symbol)
		for t, i in inst.params {
			if i > 0 do bytes += len(", ")
			width := len("sl_a") + (i < 10 ? 1 : 2)
			bytes += width
			if param_borrowed(inst.f, i) && t.prim == .String {
				e.releases |= 1 << uint(i)
				bytes += len("  sl_release();\n") + width
			}
		}
		end := strings.builder_len(g.funcs)
		if end > 0 && (len(g.cuts) == 0 || g.cuts[len(g.cuts)-1].end < end) {
			append(&g.cuts, Cut{end = end, name = tprintf("before_%s", inst.name)})
		}
		append(&g.cuts, Cut{end = end, name = tprintf("owned_%s", inst.name), only_function = inst.name, lab_entry = e, memory = lab_owned_memory(inst)})
		g.lab_deferred += bytes
		return
	}
	args := strings.builder_make(context.temp_allocator)
	releases := strings.builder_make(context.temp_allocator)
	for t, i in inst.params {
		if i > 0 do strings.write_string(&args, ", ")
		sbprintf(&args, "sl_a%d", i)
		if param_borrowed(inst.f, i) {
			if rel := release_of(ctype(t), tprintf("sl_a%d", i)); rel != "" do sbprintf(&releases, "  %s\n", rel)
		}
	}
	// Asking for a type can write its helpers, which have to stay, so what's written first isn't part of what's cut out here.
	ret := ctype(inst.ret).name
	signature := instance_prototype(inst, owned = true)
	append(&g.cuts, Cut{reached = {g.reached_from, len(g.reached)}, end = strings.builder_len(g.funcs), name = tprintf("before_%s", inst.name)})
	// In a build for a debugger this is at the function's first line too, so stepping into a call through a pointer passes through here into it.
	body := tprintf("  %s out = %s(%s);\n%s  return out;\n", ret, inst.lent_name, strings.to_string(args), strings.to_string(releases))
	// A function about its caller, reached where no call says where it is, names its own declaration.
	if about_caller(inst.f) do body = tprintf("  sl_where = %s;\n%s", c_string(tprintf("%s:%d", path_at(inst.f.pkg.file, inst.f.decl.pos.offset), inst.f.decl.pos.line)), body)
	if is_user_fn(inst.f) {
		body, _ = strings.replace_all(body, "\n", " ", context.temp_allocator)
		sbprintf(&g.funcs, "%s%s {{%s}}\n%s\n", line_directive(inst.f.decl.pos), signature, body, LINE_RESET)
	} else {
		sbprintf(&g.funcs, "%s {{\n%s}}\n\n", signature, body)
	}
	memory := lab_owned_memory(inst)
	append(&g.cuts, Cut{reached = {g.reached_from, len(g.reached)}, end = strings.builder_len(g.funcs), name = tprintf("owned_%s", inst.name), only_function = inst.name, memory = memory})
}

// A direct entry has no conversions or ownership adjustments. A split
// caller needs only its symbol. Count the original bytes for placement.
Lab_Entry :: struct {
	signature_bytes: int,
	symbol, result: string,
	params: []Lab_Kind,
	adapt: enum u8 {Direct, Unit, Ref_Option, Owned},
	argc: u8,
	releases: u16,
}

@(private = "file")
lab_defer_entry :: proc(inst: ^Instance) -> bool {
	// Don't leave holes in a single-file build. These sections alone must
	// already guarantee a split, even with an explicit partition size.
	if (strings.builder_len(g.protos) + strings.builder_len(g.funcs)) / g.lab_split_size < 2 do return false
	if inst.f.decl.is_fixture do return false
	scalar :: proc(t: ^Type) -> bool {return t.kind == .Prim && (t.prim == .Int || t.prim == .Bool || t.prim == .String)}
	if !scalar(inst.ret) do return false
	for t in inst.params do if !scalar(t) do return false
	return true
}

// Count even an unused entry for file and closure placement, as if the
// splitter had discarded its text. LAB_MAX_PARAMS keeps indices under 100.
lab_entry_size :: proc(e: ^Lab_Entry) -> (body, total: int) {
	body = len("  extern  ();\n  return ();\n") + len(e.result) + 2 * len(e.symbol)
	if len(e.params) == 0 do body += len("void")
	for kind, i in e.params {
		if i > 0 do body += 2 * len(", ")
		body += len(lab_c_type(kind)) + len("sl_a") + (i < 10 ? 1 : 2)
	}
	return body, e.signature_bytes + len(" {\n}\n\n") + body
}

// Calls between lowered functions go directly to lab_<name>. Only the C
// callers need this wrapper. Anything emitted during discovery (including
// helpers for parameter types) must remain independent of that decision.
@(private = "file")
write_lab_entry :: proc(inst: ^Instance, ctx: ^Fn_Ctx) {
	start := strings.builder_len(g.funcs)
	reached := [2]int{g.reached_from, len(g.reached)}
	if start > 0 && (len(g.cuts) == 0 || g.cuts[len(g.cuts)-1].end < start) {
		append(&g.cuts, Cut{reached = reached, end = start, name = aprintf("helpers_%s", inst.name)})
	}
	name := inst.lent_name != "" ? inst.lent_name : inst.name
	cut := Cut{reached = reached, name = inst.name, only_function = name, lab_entry = inst.lab_entry}
	if inst.lab_entry == nil {
		body: ^Lab_Function
		#reverse for &fn in g.lab do if strings.has_prefix(fn.name, "lab_") && fn.name[4:] == inst.name {
			body = &fn
			break
		}
		cut.memory = lab_con_entry(&g, inst, name, body)
	}
	if e := inst.lab_entry; e != nil && e.signature_bytes != 0 {
		body, total := lab_entry_size(e)
		g.lab_wrappers += body
		g.lab_deferred += total
	} else {
		sig := instance_prototype(inst)
		write_function(sig, ctx, inst.f.decl.pos)
		if e != nil do e.signature_bytes = len(sig)
	}
	cut.end = strings.builder_len(g.funcs)
	append(&g.cuts, cut)
}

@(private = "file")
borrow_walk :: proc(ctx, scratch: ^Fn_Ctx) {
	ctx.frames, ctx.names = scratch.frames, scratch.names
	ctx.lab_calls, ctx.lab_lent, ctx.lab_moves = scratch.lab_calls, scratch.lab_lent, scratch.lab_moves
	ctx.lab_lambdas, ctx.lab_lambdas_by_type = scratch.lab_lambdas, scratch.lab_lambdas_by_type
	ctx.lab_kept, ctx.lab_taken = scratch.lab_kept, scratch.lab_taken
}

// These tables are local to the ordinary walk and its lowering attempt.
// Only the values, never the map storage, go into the published code.
@(private = "file")
recycle_walk :: proc(ctx, scratch: ^Fn_Ctx) {
	reuse :: proc(m: $M) -> M {
		// Don't clear a large table for every small body that follows.
		if cap(m) > 128 do return nil
		out := m
		if len(out) != 0 do clear(&out)
		return out
	}
	scratch.frames = ctx.frames
	scratch.names = reuse(ctx.names)
	scratch.lab_calls = reuse(ctx.lab_calls)
	scratch.lab_lent = reuse(ctx.lab_lent)
	scratch.lab_moves = reuse(ctx.lab_moves)
	scratch.lab_lambdas = reuse(ctx.lab_lambdas)
	scratch.lab_lambdas_by_type = reuse(ctx.lab_lambdas_by_type)
	scratch.lab_kept = reuse(ctx.lab_kept)
	scratch.lab_taken = reuse(ctx.lab_taken)
}

@(private = "file")
emit_instance :: proc(inst: ^Instance, scratch: ^Fn_Ctx) {
	f := inst.f
	saved_node, saved_emitting := enter_node(inst.name), gf.emitting
	defer gf.node, gf.emitting = saved_node, saved_emitting
	gf.emitting = inst
	g.reached_from = len(g.reached)
	gf.file = f.pkg.file // for what it says about where it is
	gf.written_at = f.decl.written_at
	// And a change's `applyTo`, which builds the changed value and then asks its rule, to say what's wrong where a `with` would panic.
	gf.in_decoder = f.decl.is_generated && asks_rules_itself(f.name)
	ret_ct := ctype(inst.ret)
	parked := f.decl.is_fixture && !f.decl.fixture_run // one for each test; one for the whole run is a function that asks
	if f.decl.is_fixture || f.decl.fixture_host do g.needs_tasks = true
	if !g.no_text && is_user_fn(f) do sbprintf(&g.debug_functions, "'%s':'%s%s%s',\n", inst.name, f.owner != nil ? f.owner.name : "", f.owner != nil ? "." : "", f.name)
	if !g.no_text && g.lab_split_size > 0 do g.lab_written[inst.name] = inst
	if inst.lent_name != "" do emit_owned_entry(inst)
	if parked && g.tasks && !g.no_text do emit_fixture_entry(inst)

	if f.decl.body == nil {
		choice: Builtin_Choice
		body, ok := builtin_body(inst, &choice)
		if !ok {
			file, pos, end := nearest_users_place()
			report(file, pos, end, tprintf("the code generator doesn't support `%s` yet", f.name))
			return
		}
		if !g.no_text {
			start := strings.builder_len(g.funcs)
			sbprintf(&g.funcs, "%s {{\n%s}}\n\n", instance_prototype(inst), body)
			if g.lab_split_size > 0 {
				made := len(g.lab_builtins)
				if choice.forward != nil do lab_wire_forward(&g, inst, choice.forward, start)
				else if f.owner == nil do lab_static_builtin(&g, inst, ret_ct, start, body, choice.truth)
				else do lab_list_builtin(&g, inst, ret_ct, start)
				if made == len(g.lab_builtins) && choice.forward == nil {
					if made := lab_con_builtin(&g, inst, tprintf("%s.%s", f.owner != nil ? f.owner.name : "", f.name), ret_ct, choice); made != nil {
						lab_con_cut(start, made.name, made)
						g.lab_forwards.targets[inst.name] = {inst, len(g.cuts)-1}
					}
				}
			}
		}
		return
	}

	if !g.no_text || f.check_moves do analyze_fn(f)
	ctx := Fn_Ctx {
		from = inst.from,
		to   = inst.to,
		ret  = inst.ret,
		name = inst.name,
		in_fixture = f.decl.is_fixture || f.decl.fixture_host,
		run_host = f.decl.fixture_host,
		debug = is_user_fn(f),
		fn_info = f,
	}
	borrow_walk(&ctx, scratch)
	defer recycle_walk(&ctx, scratch)
	if test_since {
		ctx.shown = since_shown(f)
		ctx.since_part = since_made_for_users(f)
		if ctx.shown != "" do since_headers[inst.name] = since_header_hash(f)
	}
	saved := gf.fc
	gf.fc = &ctx
	defer gf.fc = saved
	lab_fast := lab_enabled && lab_early && !g.no_text && !g.testing && !g.asked_in_a_build && !debug_lines
	if lab_fast && len(inst.passed) == 0 {
		if wrapper, ok := lab_try_direct(inst, ret_ct.name); ok {
			g.lab_total += 1
			g.lab_skipped += 1
			g.lab_wrappers += strings.builder_len(wrapper)
			ctx.b = wrapper
			write_lab_entry(inst, &ctx)
			return
		}
	}
	// write_function copies the body into g.funcs, so the next instance can reuse its space.
	ctx.b = scratch.b
	strings.builder_reset(&ctx.b)
	if lab_fast {
		if scratch.lab_text == nil do scratch.lab_text = new(Lab_C_Text)
		ctx.lab_text = scratch.lab_text
		clear(&ctx.lab_text.lines)
		clear(&ctx.lab_text.args)
		ctx.lab_text.bytes = 0
	}
	push_frame()
	if keeps_callers_place(f) {
		// Kept before anything here can change it, as what it calls sets it and its task can park.
		w("const char *sl_at = sl_where;")
		ctx.callers_place = true
	}
	emit_unasked(inst)
	if key, made := g.made_without[f]; made {
		for b, i in key.f.bindings do if i < 64 && key.left & (1 << uint(i)) != 0 do ctx.dropped[b] = canon_in(key.f.params[i].type, inst.from, inst.to)
	}
	index := 0
	declare_param :: proc(f: ^Fn_Info, b: ^Binding, index: int) {
		value := g.no_text ? "" : tprintf("sl_a%d", index)
		if param_borrowed(f, index) {
			declare_lent(b, value)
		} else {
			declare_owned(b, value)
		}
	}
	if f.has_self {
		declare_param(f, f.self_binding, index)
		index += 1
	}
	for b in f.bindings {
		declare_param(f, b, index)
		index += 1
	}
	emit_block_stmts(f.decl.body)
	pop_frame()
	if !block_diverges_quiet(f.decl.body) do write_zero_return(ret_ct)
	scratch.b = ctx.b
	// Default lab path and fallback for early discovery.
	wrapped := false
	if lab_enabled && !g.no_text {
		g.lab_total += 1
		// Measure the original bodies, before replacing any text. Counts
		// alone overstate coverage when most eligible functions are small.
		size := len(strings.to_string(ctx.b))
		if ctx.lab_text != nil do size += ctx.lab_text.bytes
		g.lab_bytes += size
		gap: Lab_Gap
		kept_key := g.lab_keeping != nil ? lab_body_key(&ctx, lab_kept_source(g.lab_keeping, gf.file, f.decl.pos, f.decl.end), inst.params, inst.ret, g.reached_from) : 0
		if g.lab_keeping != nil {
			if at := f.decl.written_at; at != nil do kept_key = lab_kept_word(lab_kept_text(kept_key, path_at(gf.file, at.offset)), u64(at.line))
			kept_key = lab_kept_word(kept_key, inst.lab_entry != nil ? 1 : 0)
		}
		wrapper, lowered, reused := lab_reuse_instance(inst, kept_key)
		if !reused {
			if g.lab_saving != nil do lab_save_begin(&g)
			wrapper, lowered = lab_lower(&g, inst, ret_ct.name, gap = lab_gaps ? &gap : nil)
			if g.lab_saving != nil do lab_save_end(&g, kept_key, lowered, strings.to_string(wrapper), "", false, {}, 0)
		}
		if g.lab_keeping != nil do lab_keep_body(g.lab_keeping, inst.name, kept_key, lowered ? "lowered" : "refused", strings.to_string(wrapper), lab_entry_text(inst.lab_entry))
		if lowered {
			g.lab_replaced += size
			g.lab_wrappers += len(strings.to_string(wrapper))
			ctx.b = wrapper
			wrapped = true
		} else {
			if ctx.lab_releases do lab_declare_releases()
			if ctx.lab_end_check do lab_declare_end_checks()
			lab_finish_text()
			if lab_gaps do append(&g.lab_fallbacks, lab_fallback(gf.file, inst, size, gap))
		}
	}
	if wrapped do write_lab_entry(inst, &ctx)
	else if !g.no_text do write_function(parked ? fixture_signature(inst) : instance_prototype(inst), &ctx, f.decl.pos)
}

// What another build can change that a key doesn't have, as it's the same for every body.
@(private = "file")
lab_saving_settings :: proc() -> u64 {
	return lab_kept_word(u64(g.lab_split_size), (positions_apart ? 1 : 0) | (debug_lines ? 2 : 0) | (lab_early ? 4 : 0) | (merge_closures ? 8 : 0) | (ir_only_symbols ? 16 : 0))
}

@(private = "file")
lab_reuse_instance :: proc(inst: ^Instance, key: u64) -> (wrapper: strings.Builder, lowered, ok: bool) {
	if g.lab_saving == nil do return
	it := lab_reuse(&g, key) or_return
	if !it.lowered do return {}, false, true
	fn := &g.lab[it.function]
	at := 0
	if inst.lab_entry != nil {
		// Its callers already go to an entry, which it has to be good enough for, as it was.
		if lab_forward_entry(&g, inst, fn) do return {}, true, true
		inst.lab_entry = nil
		at = 1
	}
	for ref_option in it.forward[at:max(at, it.forwards)] do lab_forward_entry(&g, inst, fn, ref_option)
	wrapper = strings.builder_make(0, len(it.text) + 1)
	strings.write_string(&wrapper, it.text)
	return wrapper, true, true
}

@(private = "file")
lab_reuse_lambda :: proc(ctx: ^Fn_Ctx, key: u64, prologue: int, pending: ^Lab_Callback_Entry) -> (entry: string, direct, ok: bool) {
	if g.lab_saving == nil do return
	it := lab_reuse(&g, key) or_return
	if !it.lowered do return "", false, true
	if it.entered == 1 do pending^ = it.callback
	if it.entered == 2 do append(&g.lab_callbacks, it.callback)
	if !it.direct {
		resize(&ctx.b.buf, prologue)
		strings.write_string(&ctx.b, it.text)
	}
	return it.symbol, it.direct, true
}

// Everything the walk wrote for a body, its own panic positions included, with what it takes and gives.
@(private = "file")
lab_body_key :: proc(ctx: ^Fn_Ctx, source: u64, params: []^Type, ret: ^Type, reached_from: int) -> u64 {
	k := g.lab_keeping
	strings.builder_reset(&k.notes) // of a body that was lowered without this walk
	clear(&k.boxes)
	h := lab_kept_text(lab_kept_text(source, ctx.name), strings.to_string(ctx.b))
	h = lab_kept_word(h, u64(g.tasks ? 1 : 0) | (ctx.callers_place ? 2 : 0) | (ctx.lab_releases ? 4 : 0) | (ctx.lab_end_check ? 8 : 0))
	for p in params do h = lab_kept_word(h, lab_kept_deep(k, p))
	h = lab_kept_word(h, lab_kept_deep(k, ret))
	h = lab_kept_word(h, lab_kept_calls(k, ctx.lab_calls))
	h = lab_kept_word(h, lab_kept_reached(k, g.interned[:], g.reached[reached_from:]))
	if text := ctx.lab_text; text != nil {
		for line in text.lines {
			h = lab_kept_word(h, u64(line.at) << 24 | u64(line.kind) << 16 | u64(line.argc))
			h = lab_kept_text(lab_kept_text(lab_kept_text(h, line.type), line.name), line.value)
		}
		for arg in text.args do h = lab_kept_text(h, arg)
	}
	wheres: u64
	for text, name in ctx.wheres do wheres += lab_kept_text(lab_kept_text(1, text), name)
	return lab_kept_word(h, wheres)
}

@(private = "file")
lab_entry_text :: proc(e: ^Lab_Entry) -> string {return e == nil ? "" : tprintf("%v", e^)}

@(private = "file")
block_diverges_quiet :: proc(b: ^Block) -> bool {
	for s in b.stmts {
		if _, is_return := s.v.(Return_Stmt); is_return do return true
	}
	return false
}

// A binding that takes over a value already owned, as a parameter or a pattern's copy.
@(private = "file")
declare_owned :: proc(b: ^Binding, value: string) {
	ct := ctype(mono(b.type))
	name := local_name("v")
	if b.boxed {
		box := box_type(ct)
		alloc := tprintf("sl_alloc(sizeof(%s), %s)", box, g.box_drops[box])
		w("%s *%s = %s;", box, name, g.box_roots[box] ? tprintf("sl_cycle_root(%s)", alloc) : alloc)
		w("%s->v = %s;", name, value)
		gf.fc.names[b] = strings.concatenate({name, "->v"})
		note_local(name, b, "")
		boxed := box_ct(ct)
		if !g.no_text do append(&top_frame().locals, Local{name, boxed})
		return
	}
	write_init(debug_lines ? declared_ctype(mono(b.type)) : ct.name, name, value)
	gf.fc.names[b] = name
	note_local(name, b, value)
	if !g.no_text do append(&top_frame().locals, Local{name, ct})
}

// A binding that only reads a value something else goes on holding, so there's nothing to release here.
@(private = "file")
declare_lent :: proc(b: ^Binding, value: string) {
	name := local_name("v")
	write_init(declared_ctype(mono(b.type)), name, value)
	gf.fc.names[b] = name
	note_local(name, b, value)
}

// A value of an interface's type is an object and a table of methods. So a value that isn't an object, such as an `int` or a type of one value around one, goes in
// a small box of its own when it becomes one: the value plus the header every object has, and nothing else. There's one per C type, as `Quantity` and `int` are the
// same in memory, and the table says which it is. It never changes, so it holds only what was made before it, which keeps it off any cycle not through what it holds.
@(private = "file")
held_box :: proc(ct: ^C_Type) -> string {
	lab_keep_box(g.lab_keeping, ct)
	was := lab_ask_begin(&g)
	defer if lab_ask_end(&g, was) do lab_ask_box(&g, ct)
	if ct.held != "" do return ct.held
	if g.lab_keeping != nil do g.lab_keeping.making += 1
	defer if g.lab_keeping != nil do g.lab_keeping.making -= 1
	name := aprintf("sl_Held%d", ct.id)
	ct.held = name
	sbprintf(&g.types, "typedef struct {{ SlObj h; %s v; }} %s;\n", ct.name, name)
	if debug_lines do sbprintf(&g.debug_types, "'%s':('box',''),\n", name)
	// One that holds nothing counted has no `drop`, so it's freed at once and there's nothing in it to mark as shared or to trace.
	if !ct.rc do return name
	trace := ""
	if v := visit_of(ct, ct.type, "x->v", `""`); v != "" do trace = tprintf("  %s\n", v)
	ct.held_drop = define_drop({
		plain_header = 16,
		plain_fields = []^C_Type{ct},
		own = name,
		struct_name = name,
		body = tprintf(" %s *x = (%s *)o; %s ", name, name, release_of(ct, "x->v")),
		share = {struct_name = name, fields = []Share_Field{{ct, "x->v", ""}}},
		trace = trace,
		shape = {kind = .Fields, header = 16, slots = []Lab_Mem_Slot{lab_mem_slot_of(ct, ct.type, "v", "")}},
		label = c_string(cycle_name(ct.type)),
		layout = tprintf("held, %s", place_of(ct)),
	})
	return name
}

// A `var` a closure captures lives in a small object both can reach.
@(private = "file")
box_type :: proc(ct: ^C_Type) -> string {
	if name, ok := g.boxes[ct.key]; ok do return name
	name := aprintf("sl_Box%d", ct.id)
	g.boxes[ct.key] = name
	// What it holds could lead to a closure, which could hold this box. A report gets which `var` it is from the closure.
	root := reaches_anything(ct.type)
	g.box_roots[name] = root
	g.has_roots = g.has_roots || root
	sbprintf(&g.types, "typedef struct {{ SlObj h; %s%s v; }} %s;\n", root ? "size_t sl_root; " : "", ct.name, name)
	if debug_lines do sbprintf(&g.debug_types, "'%s':('box',''),\n", name)
	g.box_drops[name] = define_drop({
		plain_header = 16,
		plain_fields = []^C_Type{ct},
		own = name,
		struct_name = name,
		body = tprintf(" %s%s *x = (%s *)o; %s ", root ? "sl_cycle_forget(o); " : "", name, name, release_of(ct, "x->v")),
		share = {struct_name = name, refuse = share_refuses("var")},
		trace = root ? tprintf("  %s\n", visit_of(ct, ct.type, "x->v", `""`)) : "",
		shape = {kind = .Fields, header = root ? 24 : 16, root = root, slots = []Lab_Mem_Slot{lab_mem_slot_of(ct, ct.type, "v", "")}},
		label = `""`,
		root = root,
		layout = tprintf("box%s, %s", root ? ", root" : "", place_of(ct)),
	})
	return name
}

@(private = "file")
box_ct :: proc(ct: ^C_Type) -> ^C_Type {
	out := new(C_Type)
	out.name = strings.concatenate({box_type(ct), " *"})
	out.rc, out.heap = true, true
	out.zero = "NULL"
	return out
}

@(private = "file")
emit_block_stmts :: proc(b: ^Block) {
	for s in b.stmts {
		emit_stmt(s)
		if gf.fc.cut {
			gf.fc.cut = false
			break
		}
	}
}

// Only lexical block boundaries and the implicit unit return are free
// in a callback. Never advance past an unaccounted effect.
@(private = "file")
write_boundary :: proc(line: string) {
	if g.no_text do return
	strings.write_string(&gf.fc.b, line)
}

@(private = "file")
emit_block :: proc(b: ^Block) {
	write_boundary("{\n")
	push_frame()
	emit_block_stmts(b)
	pop_frame()
	write_boundary("}\n")
}

// A block whose last expression is its value, which goes into `result`.
@(private = "file")
emit_block_value :: proc(b: ^Block, result: string, type: ^Type) {
	write_boundary("{\n")
	push_frame()
	for s, i in b.stmts {
		if e, is_expr := s.v.(Expr_Stmt); is_expr && i == len(b.stmts) - 1 {
			mark_line(s.pos)
			emit_into(e.expr, result, type)
			flush_temps()
			continue
		}
		emit_stmt(s)
		if gf.fc.cut {
			gf.fc.cut = false
			break
		}
	}
	pop_frame()
	write_boundary("}\n")
}

// Evaluates an expression and stores it as `type`, unless it never finishes.
@(private = "file")
emit_into :: proc(e: ^Expr, result: string, type: ^Type) {
	value := value_as(e, type)
	if canon(mono(e.type)).kind == .Never do return
	take(value)
	w("%s = %s;", result, value)
}

@(private = "file")
emit_discarded :: proc(e: ^Expr) {
	#partial switch v in e.v {
	case If_Expr:
		emit_if(e, v, "", nil)
		return
	case Match_Expr:
		if arm := settled_arm(v); arm != nil {
			emit_branch(arm, "", nil)
			return
		}
		emit_match(e, v, "", nil)
		return
	case Block_Expr:
		emit_block(v.block)
		return
	}
	before := gf.fc.lab_discard
	gf.fc.lab_discard = e
	gen_expr(e)
	gf.fc.lab_discard = before
}

@(private = "file")
emit_stmt :: proc(s: ^Stmt) {
	if _, deferred := s.v.(Defer_Stmt); !deferred do mark_line(s.pos)
	switch v in s.v {
	case Let_Stmt:
		emit_let(s, v)
	case Assign_Stmt:
		emit_assign(v)
		flush_temps()
	case Expr_Stmt:
		emit_discarded(v.expr)
		flush_temps()
	case Return_Stmt:
		emit_return(s, v)
	case Jump_Stmt:
		emit_jump(v.is_continue)
	case While_Stmt:
		emit_while(s, v)
	case For_Stmt:
		emit_for(s, v)
	case Defer_Stmt:
		append(&top_frame().defers, v.expr)
	case Assert_Stmt:
		emit_assert(s, v)
		flush_temps()
	case Scope_Stmt:
		w("{{")
		push_frame()
		declare_owned(c.bindings[s], "sl_scope_new()")
		top_frame().scope = gf.fc.names[c.bindings[s]]
		// The one a fixture provides from, which `parse_fixture` allows only as its last statement: its tasks have a while to end in once the test is over.
		body := gf.fc.in_fixture && gf.emitting != nil ? gf.emitting.f.decl.body : nil
		at_top := body != nil && len(body.stmts) > 0 && body.stmts[len(body.stmts) - 1] == s
		if at_top && v.body != nil && len(v.body.stmts) > 0 {
			if ret, is_return := v.body.stmts[len(v.body.stmts) - 1].v.(Return_Stmt); is_return && ret.is_provide {
				top_frame().late = gf.fc.run_host ? "sl_host_failed = true;" : aprintf("%s_state.failed = true;", gf.fc.name)
				top_frame().panicked = gf.fc.run_host ? "sl_host_tasks_panicked = true;" : aprintf("%s_state.tasks_panicked = true;", gf.fc.name)
			}
		}
		emit_block(v.body)
		pop_frame()
		w("}}")
	}
}

// The value is only held long enough to copy out what's wanted. After that, whoever got the pieces can be the only one holding them.
@(private = "file")
emit_let_pattern :: proc(s: ^Stmt, v: Let_Stmt) {
	type := canon(mono(c.pattern_types[s]))
	ct := ctype(type)
	value := value_as(v.value, type)
	take(value)
	flush_temps()
	name := local_name("t")
	w("%s %s = %s;", ct.name, name, value)
	if v.otherwise != nil {
		w("if (!(%s)) {{", pattern_test(let_pattern(v), name, type))
		if rel := release_of(ct, name); rel != "" do w("%s", rel)
		emit_block(v.otherwise)
		w("}}")
	}
	emit_pattern_bindings(let_pattern(v), name, type)
	if rel := release_of(ct, name); rel != "" do w("%s", rel)
}

@(private = "file")
emit_let :: proc(s: ^Stmt, v: Let_Stmt) {
	if let_pattern(v) != nil {
		emit_let_pattern(s, v)
		return
	}
	saved_named := g.let_named
	g.let_named = {v.value, v.name}
	defer g.let_named = saved_named
	// `let _ = item`, where `item` stays where it is: keeping it only to let it go at once does nothing. It's what a closure that's only there to
	// capture something is, as `Channel.send` makes to mark an item as shared.
	if _, is_name := v.value.v.(Ident); is_name && v.name == "_" && v.otherwise == nil && !v.value.moves {
		if _, is_local := v.value.res.(Res_Local); is_local {
			_ = borrow(v.value)
			return
		}
	}
	b := c.bindings[s]
	// On a parameter the function was made without, which is `None`: only the `else`, as if it were written here, and as it leaves, nothing
	// after it in this block is written.
	if v.otherwise != nil && let_err_name(v) == "" && reads_dropped(v.value) {
		emit_block_stmts(v.otherwise)
		gf.fc.cut = true
		return
	}
	if v.otherwise != nil {
		value_type := canon(mono(v.value.type))
		value := gen_expr(v.value)
		ct := ctype(value_type)
		take(value)
		name := local_name("t")
		w("%s %s = %s;", ct.name, name, value)
		is_option := value_type.info == option_info
		w("if (%s%s.tag != 0) {{", unasked_guard(v.value), name)
		push_frame()
		if let_err_name(v) != "" {
			declare_owned(c.bindings[rawptr(uintptr(s) + 1)], tprintf("%s.as.v_f_Err.sl_p0", name))
		} else if !is_option {
			if rel := release_of(ctype(value_type.args[1]), tprintf("%s.as.v_f_Err.sl_p0", name)); rel != "" do w("%s", rel)
		}
		emit_block(v.otherwise)
		pop_frame()
		w("}}")
		variant := is_option ? "v_f_Some" : "v_f_Ok"
		flush_temps()
		declare_owned(b, tprintf("%s.as.%s.sl_p0", name, variant))
		return
	}
	value := value_as(v.value, mono(b.type))
	take(value)
	flush_temps()
	declare_owned(b, value)
}

@(private = "file")
emit_assign :: proc(v: Assign_Stmt) {
	place: string
	type: ^Type
	index_length, index := "", ""
	#partial switch target in v.target.v {
	case Ident:
		res := v.target.res.(Res_Local)
		place = gf.fc.names[res.binding]
		type = mono(res.binding.type)
	case Field_Expr:
		base := borrow(target.base)
		place = field_place(base, canon(mono(target.base.type)), target.name)
		field, _ := find_field(canon(mono(target.base.type)), target.name)
		type = mono(field.type)
	case Index_Expr:
		items: string
		index_length, items = list_parts(target.base, borrow(target.base))
		index = local_name("i")
		w("int64_t %s = %s;", index, gen_expr(target.index))
		place = tprintf("%s[%s]", items, index)
		type = mono(v.target.type)
		if loop_in_range(target.base, target.index) do index = "" // a `MutList` the loop can't change, whose length it goes by
	}
	ct := ctype(type)
	if v.op == .Set && replaces_receiver(v) do g.reuse_field = place
	if with, is_with := v.value.v.(With_Expr); is_with && v.op == .Set && same_place(v.target, with.base) do g.with_into = place
	g.reuse_text = v.op == .Set && appends_to_itself(v)
	value: string
	held := held_number(canon(type))
	reciprocal, negative, exact := exact_divisor(v.value)
	if (v.op == .Mul || v.op == .Add || v.op == .Sub) && held.kind == .Prim && held.prim == .Decimal {
		value = decimal_of(gen_expr(v.value), mono(v.value.type))
	} else if v.op == .Div && exact && held.kind == .Prim && held.prim == .Decimal {
		// `total /= 2` in a `T: Arithmetic` made for a `Decimal`, as `total / 2` is.
		value = decimal_literal_c(reciprocal, negative)
	} else {
		value = value_as(v.value, type)
	}
	// After the value, which could have changed the list's length.
	if index != "" do emit_index_check(index_length, index, v.target.pos)
	// `total += x` only reads `x`, so a `Decimal` there is let go with the statement's other temporaries.
	if v.op == .Set || !is_decimal_ct(ct) do take(value)
	if v.op == .Set {
		start := strings.builder_len(gf.fc.b)
		if ct.rc {
			old := local_name("t")
			w("%s %s = %s;", ct.name, old, place)
			w("%s = %s;", place, value)
			w("%s", release_of(ct, old))
		} else {
			w("%s = %s;", place, value)
		}
		return
	}
	op: Binary_Op
	switch v.op {
	case .Add: op = .Add
	case .Sub: op = .Sub
	case .Mul: op = .Mul
	case .Div: op = .Div
	case .Rem: op = .Rem
	case .Bit_And: op = .Bit_And
	case .Bit_Or: op = .Bit_Or
	case .Bit_Xor: op = .Bit_Xor
	case .Shl: op = .Shl
	case .Shr: op = .Shr
	case .Set:
	}
	if is_decimal_ct(ct) {
		// The old value is let go once the new one is made from it.
		result := local_name("t")
		w("%s %s = %s;", ct.name, result, arithmetic(op, place, value, canon(type), v.target.pos, take_operand(value) ? 2 : 0))
		w("%s %s = %s;", release_of(ct, place), place, result)
		emit_unwind_check()
	} else if checked := checked_arithmetic(op, canon(type)); checked != "" && g.tasks {
		// Into a temporary, which clang can follow as a loop's counter, where an answer also written when it panicked can't be. It's still written
		// then, as it was, wherever anything could see it on the way out: a `defer`, or what holds the object or `var` it's in.
		result := local_name("t")
		w("%s %s;", ct.name, result)
		res, is_local := v.target.res.(Res_Local)
		seen := !is_local || res.binding.boxed
		for f in gf.fc.frames do seen = seen || len(f.defers) > 0
		emit_failed_check(tprintf("%s_FAILS(%s, %s, %s, &%s, %s)", checked, ct.name, place, value, result, where_text(v.target.pos)), seen ? tprintf("%s = %s;", place, result) : "")
		w("%s = %s;", place, result)
	} else {
		// Without tasks a panic in it never returns, and `^=`, `&=`, `|=` and a float's can't panic.
		w("%s = %s;", place, arithmetic(op, place, value, canon(type), v.target.pos))
	}
	if t := canon(type); t.kind == .Named do gen_rule_check(v.target, t.info, place, ct)
}

// One of the built-ins that copy what they're called on if anything else holds it, and run no Sloppy.
@(private = "file")
makes_a_changed_copy :: proc(res: Res_Call) -> bool {
	if res.receiver == nil || res.f.decl.body != nil || res.f.owner == nil || !res.f.owner.is_prelude do return false
	switch tprintf("%s.%s", res.f.owner.name, res.f.name) {
	case "List.add", "Map.put", "Map.remove", "Set.add", "Set.remove": return true
	}
	return false
}

// Whether two expressions are the same local or the same chain of fields off it, so reading one is reading the other.
@(private = "file")
same_place :: proc(a, b: ^Expr) -> bool {
	#partial switch x in a.v {
	case Ident:
		y, is_ident := b.v.(Ident)
		res_a, a_local := a.res.(Res_Local)
		res_b, b_local := b.res.(Res_Local)
		return is_ident && x.name == y.name && a_local && b_local && res_a.binding == res_b.binding
	case Field_Expr:
		y, is_field := b.v.(Field_Expr)
		return is_field && !field_optional(x) && !field_optional(y) && x.name == y.name && same_place(x.base, y.base)
	}
	return false
}

// `self.xs = self.xs.add(x)`, which would copy the list every time, because the field still holds it while it's being added to. A local gets
// this by moving, except one a closure can see. These built-ins run no Sloppy, so nothing can see the field empty in between.
@(private = "file")
replaces_receiver :: proc(v: Assign_Stmt) -> bool {
	res, is_call := v.value.res.(Res_Call)
	if !is_call || !makes_a_changed_copy(res) do return false
	if target, is_local := v.target.res.(Res_Local); is_local && !target.binding.boxed do return false
	return same_place(v.target, res.receiver)
}

// `out = "${out}${c}"`, which would copy all of `out` every time. Its last use can hand over its bytes instead.
@(private = "file")
appends_to_itself :: proc(v: Assign_Stmt) -> bool {
	text, is_text := v.value.v.(String_Lit)
	if !is_text || len(text.parts) == 0 || len(text.segments[0]) > 0 || !same_place(v.target, text.parts[0]) do return false
	first := canon(mono(text.parts[0].type))
	return text.parts[0].moves && first.kind == .Prim && first.prim == .String
}

@(private = "file")
emit_return :: proc(s: ^Stmt, v: Return_Stmt) {
	if v.is_skip && gf.fc.in_fixture {
		value := value_as(v.value, t_string)
		take(value)
		why := local_name("t")
		w("SlString *%s = %s;", why, value)
		w("free(%s_state.skip); %s_state.skip = strndup(%s->bytes, (size_t)%s->len);", gf.fc.name, gf.fc.name, why, why)
		out := local_name("t")
		w("%s %s = {{.tag = 1}};", ctype(gf.fc.ret).name, out)
		w("%s.as.v_f_Err.sl_p0 = %s;", out, why)
		emit_unwind_all()
		w("return %s;", out)
		return
	}
	// The last of a `scope` that ends the fixture: once the test is over, the scope's body goes on past here, as if it had come to its end, so its tasks are waited
	// for and not cancelled. See `parse_fixture`.
	in_scope := false
	if v.is_provide do for f in gf.fc.frames do in_scope ||= f.scope != ""
	if in_scope && gf.fc.run_host {
		emit_discarded(v.value)
		flush_temps()
		emit_unwind_check()
		return
	}
	if v.is_provide && !gf.fc.run_host {
		value := value_as(v.value, gf.fc.ret)
		take(value)
		w("%s_value = %s;", gf.fc.name, value)
		w(in_scope ? "sl_fixture_hold(&%s_state);" : "sl_fixture_provide(&%s_state);", gf.fc.name)
		if in_scope {
			emit_unwind_check()
			return
		}
		emit_unwind_all()
		write_zero_return(ctype(gf.fc.ret))
		return
	}
	if v.is_skip {
		g.test_skips = true
		w("{{ SlString *why = %s; free(sl_skip_reason); sl_skip_reason = strndup(why->bytes, (size_t)why->len); }}", value_as(v.value, t_string))
		emit_unwind_all()
		w("return true;")
		return
	}
	ret_ct := ctype(gf.fc.ret)
	if v.value == nil {
		emit_unwind_all()
		if gf.fc.in_test {
			w("return %s;", gf.fc.failed != "" ? tprintf("!%s", gf.fc.failed) : "true")
		} else {
			write_zero_return(ret_ct)
		}
		return
	}
	value := value_as(v.value, gf.fc.ret)
	take(value)
	// The value is worked out before the `defer`s run. One that panics, or calls what fails an `assert`, unwinds from there instead of returning, and the value
	// is released on the way, as nothing else will. Only with tasks, where a panic unwinds at all, and only where there's a `defer` to run.
	if g.tasks && ret_ct.rc && !g.no_text {
		for f in gf.fc.frames {
			if len(f.defers) == 0 do continue
			kept := local_name("r")
			write_init(ret_ct.name, kept, value)
			value = kept
			gf.fc.returning = release_of(ret_ct, kept)
			break
		}
	}
	emit_unwind_all()
	gf.fc.returning = ""
	write_parts("return ", value, ";\n")
}

// A `break` or a `continue`.
@(private = "file")
emit_jump :: proc(is_continue: bool) {
	// No C `switch` or loop is ever between a statement and its loop.
	left_scope := false
	for f in gf.fc.frames[gf.fc.loop_frame:] do left_scope ||= f.scope != ""
	emit_unwind_all(gf.fc.loop_frame)
	// Leaving a `scope` is where a task's panic comes out, and that leaves more than the loop. The frames just released aren't part of it.
	if left_scope && g.tasks {
		saved_frames := gf.fc.frames
		gf.fc.frames = make([dynamic]Frame)
		append(&gf.fc.frames, ..saved_frames[:gf.fc.loop_frame])
		emit_unwind_check()
		gf.fc.frames = saved_frames
	}
	w(is_continue ? "continue;" : "break;")
}

// What a `for` names for each item: its position, if it has one, and then the item, or the names its pattern gives the pieces of it.
loop_bindings :: proc(s: ^Stmt, out: ^[dynamic]^Binding) {
	v := s.v.(For_Stmt)
	if for_index_name(v) != "" && for_index_name(v) != "_" do append(out, c.bindings[rawptr(uintptr(s) + 2)])
	if !strings.has_prefix(v.name, "$item") {
		if v.name != "_" do append(out, c.bindings[s])
		return
	}
	// The pattern is a `let` at the top of the body: see the parser.
	let := v.body.stmts[0].v.(Let_Stmt)
	keys := make([dynamic]rawptr, context.temp_allocator)
	pattern_binding_keys(let_pattern(let), &keys)
	for key in keys {
		b, ok := c.bindings[key]
		if !ok || b.name == "_" || slice.contains(out[:], b) do continue
		append(out, b)
	}
}

// Shows what it says, what each side of a comparison turned out to be, and the values of its pieces, which is nearly always the next question.
// A `&&` checks its operands one after the other, and a `||` checks its right only when its left is false, as they would anyway, so each
// one's pieces are still there to show when it fails. None of that is written unless it fails.
@(private = "file")
emit_assert :: proc(s: ^Stmt, v: Assert_Stmt) {
	parts := make([dynamic]Assert_Part)
	saved_parts, saved_depth := gf.fc.parts, gf.fc.parts_depth
	gf.fc.parts, gf.fc.parts_depth = &parts, len(gf.fc.frames)
	clear(&gf.fc.moved)
	clear(&gf.fc.written)
	gf.fc.written_from, gf.fc.written_to = v.from, s.end
	note_written(v.cond)
	emit_assert_check(s, v, v.cond)
	gf.fc.parts, gf.fc.parts_depth = saved_parts, saved_depth
}

@(private = "file")
emit_assert_check :: proc(s: ^Stmt, v: Assert_Stmt, e: ^Expr) {
	binary, is_binary := e.v.(Binary)
	if is_binary && binary.op == .And {
		// Once the left is true, what it was made of is no longer the question.
		noted := len(gf.fc.parts)
		emit_assert_check(s, v, binary.left)
		resize(gf.fc.parts, noted)
		emit_assert_check(s, v, binary.right)
		return
	}
	if is_binary && binary.op == .Or {
		left := gen_expr(binary.left)
		noted := len(gf.fc.parts)
		w("if (!%s) {{", left)
		push_frame()
		gf.fc.parts_depth += 1
		emit_assert_check(s, v, binary.right)
		gf.fc.parts_depth -= 1
		pop_frame()
		w("}}")
		resize(gf.fc.parts, noted)
		return
	}
	cond, left, right: string
	left_type, right_type: ^Type
	is_comparison := false
	if is_binary {
		#partial switch binary.op {
		case .Eq, .Ne, .Lt, .Gt, .Le, .Ge:
			is_comparison = true
		}
	}
	if is_comparison {
		cond, left, right, left_type, right_type = gen_comparison_sides(e, binary)
	} else {
		cond = gen_expr(e)
	}
	w("if (!%s) {{", cond)
	w("fprintf(stderr, \"%%s: assertion failed: %%s\\n\", %s, %s);", where_text(s.pos), c_string(gf.file.text[v.from:s.end]))
	b := local_name("b")
	w("SlBuilder %s;", b)
	w("sl_b_init(&%s);", b)
	sides_shown := make([dynamic]string, context.temp_allocator)
	lines: [dynamic]Lab_Assert_Line
	if is_comparison && e == v.cond {
		if lab_enabled {
			append(&lines, Lab_Assert_Line{binary.left, left_type, "  left:  "}, Lab_Assert_Line{binary.right, right_type, "  right: "})
		}
		w("sl_b_text(&%s, \"  left:  \");", b)
		w("%s", show_call(left_type, tprintf("&%s", b), left))
		w("sl_b_text(&%s, \"\\n  right: \");", b)
		w("%s", show_call(right_type, tprintf("&%s", b), right))
		w("sl_b_text(&%s, \"\\n\");", b)
	} else if is_comparison {
		// One comparison of several, as `y == 2` in `x == 1 || y == 2`: "left" and "right" would read as the whole assert's, so each side is
		// shown by what it's written as. A literal says what it is already.
		sides := [2]^Expr{binary.left, binary.right}
		side_types := [2]^Type{left_type, right_type}
		side_values := [2]string{left, right}
		for side, i in sides {
			#partial switch _ in side.v {
			case Int_Lit, Float_Lit, Bool_Lit, Char_Lit, Dot_Name:
				continue
			}
			if lit, is_text := side.v.(String_Lit); is_text && len(lit.parts) == 0 do continue
			text := strings.join(strings.fields(gf.file.text[side.pos.offset:side.end], context.temp_allocator), " ", context.temp_allocator)
			append(&sides_shown, text)
			if lab_enabled do append(&lines, Lab_Assert_Line{side, side_types[i], aprintf("  %s = ", text)})
			w("sl_b_text(&%s, %s);", b, c_string(tprintf("  %s = ", text)))
			w("%s", show_call(side_types[i], tprintf("&%s", b), side_values[i]))
			w("sl_b_text(&%s, \"\\n\");", b)
		}
	}
	// Directly inside a `for` in a test's own body, it says which item each enclosing loop was on, and goes on to the next item, so a table of
	// cases shows every failing row. The test fails at its end.
	in_loop := gf.fc.in_test && gf.fc.failed != "" && len(gf.fc.loops) > 0 && gf.fc.loops[len(gf.fc.loops) - 1].frame == gf.fc.loop_frame
	names := make([dynamic]^Binding, context.temp_allocator)
	if in_loop {
		for l in gf.fc.loops do loop_bindings(l.s, &names)
	}
	emit_assert_parts(tprintf("&%s", b), v.cond, is_comparison ? binary.left : nil, is_comparison ? binary.right : nil, names[:], sides_shown[:], &lines)
	if lab_enabled do gf.fc.lab_asserts[e] = lines[:]
	for name, i in names {
		w("sl_b_text(&%s, %s);", b, c_string(tprintf("%s%s = ", i == 0 ? "  case:  " : ", ", name.name)))
		w("%s", show_call(canon(mono(name.type)), tprintf("&%s", b), gf.fc.names[name]))
	}
	if len(names) > 0 do w("sl_b_text(&%s, \"\\n\");", b)
	w("fprintf(stderr, \"%%.*s\", (int)%s.len, %s.bytes);", b, b)
	w("sl_b_free(&%s);", b)
	if in_loop {
		w("%s = true;", gf.fc.failed)
		emit_jump(true)
	} else if gf.fc.in_test {
		emit_unwind_all()
		w("return false;")
	} else if g.tasks {
		// It unwinds like a panic, so one in a closure or a function a test calls fails that test, and the next one runs. In a test program
		// that's all it does, as what failed has been said.
		w(g.testing ? "sl_panic_quiet(%s, \"an assertion failed\");" : "sl_panic(%s, \"an assertion failed\");", where_text(s.pos))
		emit_unwind_check()
	} else {
		emit_unwind_all()
		w("exit(101);")
	}
	w("}}")
}

// A line for each piece noted so far that's still there, once each, in the order written. Left out: the whole condition (it's false), the
// sides of a comparison (they have lines of their own), and the loop variables a `case:` line shows.
@(private = "file")
emit_assert_parts :: proc(b: string, whole, left, right: ^Expr, loop_names: []^Binding, shown_already: []string, lines: ^[dynamic]Lab_Assert_Line) {
	parts := slice.clone(gf.fc.parts[:], context.temp_allocator)
	slice.stable_sort_by(parts, proc(a, b: Assert_Part) -> bool {
		if a.e.pos.offset != b.e.pos.offset do return a.e.pos.offset < b.e.pos.offset
		return a.e.end > b.e.end
	})
	shown := make(map[string]bool, context.temp_allocator)
	for text in shown_already do shown[text] = true
	for part in parts {
		if part.e == whole || part.e == left || part.e == right do continue
		if res, is_local := part.e.res.(Res_Local); is_local && slice.contains(loop_names, res.binding) do continue
		if !part_still_there(part) do continue
		text := strings.join(strings.fields(gf.file.text[part.e.pos.offset:part.e.end], context.temp_allocator), " ", context.temp_allocator)
		if text in shown do continue
		shown[text] = true
		if lab_enabled do append(lines, Lab_Assert_Line{part.e, part.type, aprintf("  %s = ", text)})
		w("sl_b_text(%s, %s);", b, c_string(tprintf("  %s = ", text)))
		w("%s", show_call(part.type, b, part.value))
		w("sl_b_text(%s, \"\\n\");", b)
	}
}

// A piece that counts its references isn't copied when it's noted, so a passing assert costs nothing more. It can be shown if it's a
// temporary that nothing's taken, or read from a temporary like that or a local that's still there.
@(private = "file")
part_still_there :: proc(part: Assert_Part) -> bool {
	if !ctype(part.type).rc do return true
	root := part.value
	for c, i in part.value {
		if !(c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')) {
			root = part.value[:i]
			break
		}
	}
	if !part.place && root != part.value do return false
	for f in gf.fc.frames {
		for t in f.temps do if t.name == root do return true
	}
	if !part.place do return false
	for name in gf.fc.moved do if name == root || strings.has_prefix(name, root) && strings.has_prefix(name[len(root):], "->") do return false
	for _, name in gf.fc.names {
		if name == root || strings.has_prefix(name, root) && strings.has_prefix(name[len(root):], "->") do return true
	}
	return false
}

// While an assert's condition is written, each piece worth showing is noted with where its value can be read if it fails. Only what's in
// the assert's own frame is: anything in a deeper one, like the right of a `&&` inside a call, is gone by then. A plain value is copied, as
// what it was read from can change. One that's counted isn't, and `part_still_there` says whether it can be shown.
@(private = "file")
note_part :: proc(e: ^Expr, value: string, place: bool) {
	if len(gf.fc.frames) != gf.fc.parts_depth || !worth_showing(e) do return
	if e not_in gf.fc.written || e.pos.offset < gf.fc.written_from || e.end > gf.fc.written_to do return
	for part in gf.fc.parts do if part.e == e do return
	t := canon(mono(e.type))
	#partial switch t.kind {
	case .Void, .Never, .Fn, .Poison, .Param, .Var:
		return
	}
	ct := ctype(t)
	if ct.rc {
		if place || is_temp_name(value) do append(gf.fc.parts, Assert_Part{e, value, t, place})
		return
	}
	held := value
	if !is_temp_name(value) && !(place && steady_place(e)) {
		// Only what's read without running anything is read again.
		if strings.contains(value, "(") do return
		held = local_name("p")
		w("%s %s = %s;", ct.name, held, value)
	}
	append(gf.fc.parts, Assert_Part{e, held, t, false})
}

// A place that nothing can change, so reading it again later gives what was read: a `let`, and fields of one that aren't `var`.
@(private = "file")
steady_place :: proc(e: ^Expr) -> bool {
	if !stays_put(e) do return false
	root := e
	for {
		#partial switch v in root.v {
		case Field_Expr:
			root = v.base
			continue
		case Index_Expr:
			root = v.base
			continue
		case Ident:
			res, is_local := root.res.(Res_Local)
			return is_local && !res.binding.is_var
		}
		return false
	}
}

@(private = "file")
is_temp_name :: proc(value: string) -> bool {
	if len(value) < 5 || !strings.has_prefix(value, "sl_t") do return false
	for c in value[4:] do if c < '0' || c > '9' do return false
	return true
}

// The pieces of an assert's condition that can be shown, which is what's worked out in its own frame: not what's in a closure, an `if`, a
// `match` or a block. Anything else generated along the way, such as a default argument, is from wherever that was written.
@(private = "file")
note_written :: proc(e: ^Expr) {
	if e == nil do return
	gf.fc.written[e] = true
	#partial switch v in e.v {
	case String_Lit:
		for part in v.parts do note_written(part)
	case List_Lit:
		for item in v.items do note_written(item)
	case Field_Expr:
		note_written(v.base)
	case Call:
		note_written(v.callee)
		for arg in v.args do note_written(arg.value)
		if res, is_call := e.res.(Res_Call); is_call do note_written(res.receiver)
	case Record_Lit:
		for f in v.fields do note_written(f.value)
	case With_Expr:
		note_written(v.base)
		for f in v.fields do note_written(f.value)
	case Binary:
		note_written(v.left)
		note_written(v.right)
	case Unary:
		note_written(v.value)
	case Try_Expr:
		note_written(v.value)
	case Is_Expr:
		note_written(v.value)
	case Index_Expr:
		note_written(v.base)
		note_written(v.index)
	}
}

// What a reader would want the value of: what's named, called, read or worked out, and not what's written out as it is.
@(private = "file")
worth_showing :: proc(e: ^Expr) -> bool {
	#partial switch v in e.v {
	case Ident:
		_, is_local := e.res.(Res_Local)
		return is_local
	case Field_Expr:
		#partial switch _ in e.res {
		case Res_Unit, Res_Fn, Res_Const:
			return false
		}
		return true
	case Call:
		#partial switch _ in e.res {
		case Res_Call, Res_Value_Call, Res_Conversion:
			return true
		}
		return false
	case Index_Expr, Is_Expr, Binary:
		return true
	}
	return false
}

@(private = "file")
emit_while :: proc(s: ^Stmt, v: While_Stmt) {
	saved_loop := gf.fc.loop_frame
	defer gf.fc.loop_frame = saved_loop
	gf.fc.loop_frame = len(gf.fc.frames)
	w("while (1) {{")
	push_frame()
	if v.pattern != nil {
		type := canon(mono(v.cond.type))
		value := gen_expr(v.cond)
		w("if (!(%s)) {{", pattern_test(v.pattern, value, type))
		emit_release_frame(top_frame(), len(gf.fc.frames) - 1)
		w("break;")
		w("}}")
		emit_pattern_bindings(v.pattern, value, type)
	} else if v.let_name != "" {
		value := gen_expr(v.cond)
		w("if (%s.tag != 0) {{", value)
		emit_release_frame(top_frame(), len(gf.fc.frames) - 1)
		w("break;")
		w("}}")
		take(value)
		flush_temps()
		declare_owned(c.bindings[s], tprintf("%s.as.v_f_Some.sl_p0", value))
	} else {
		cond := gen_expr(v.cond)
		name := local_name("t")
		w("bool %s = %s;", name, cond)
		flush_temps()
		w("if (!%s) break;", name)
	}
	emit_block(v.body)
	pop_frame()
	w("}}")
}

MUTSET_CHANGED :: "this `MutSet` changed while being looped over: loop over `set.toList()` to change it as you go"

mutset_changed :: proc() -> string {return c_string(MUTSET_CHANGED)}

@(private = "file")
emit_for :: proc(s: ^Stmt, v: For_Stmt) {
	t := canon(mono(v.iterable.type))
	b := c.bindings[s]
	saved_loop := gf.fc.loop_frame
	if gf.fc.in_test {
		// Every branch below has its loop's frame next.
		append(&gf.fc.loops, Test_Loop{s = s, frame = len(gf.fc.frames)})
	}
	if t.kind == .Named && t.info == range_info {
		// A range written here is never made. One that was kept is read once, before the first iteration, and only then is it known whether it
		// includes its end.
		from, to, inclusive: string // `inclusive` is "" for `..`, "1" for `..=`, and otherwise C that says whether
		if r, is_range := v.iterable.v.(Range_Expr); is_range {
			from = gen_expr(r.from)
			to = gen_expr(r.to)
			inclusive = r.inclusive ? "1" : ""
		} else {
			kept := borrow(v.iterable)
			from, to, inclusive = tprintf("%s->%s", kept, c_field("from")), tprintf("%s->%s", kept, c_field("to")), local_name("c")
			w("bool %s = %s->%s;", inclusive, kept, c_field("inclusive"))
		}
		i := local_name("i")
		end := local_name("n")
		w("int64_t %s = %s;", end, to)
		read_once := read_lists_once(v.body)
		// Steps only while there's further to go, so `0..=n` reaches the largest `int` without overflowing.
		more := local_name("m")
		first: ^Expr
		source: ^Binding
		stop := ""
		switch inclusive {
		case "":
			first, source = first_byte_read(v.body, b)
			if first == nil {
				w("for (int64_t %s = %s; %s < %s; %s++) {{", i, from, i, end, i)
			} else {
				// Only run the valid prefix. A break leaves i below stop; a
				// continue still advances. Report the first bad read below.
				stop = local_name("n")
				w("int64_t %s = %s, %s = %s;", i, from, stop, end)
				w("if (%s < 0) %s = %s; else if (%s > %s->len) %s = %s->len;", i, stop, i, stop, gf.fc.names[source], stop, gf.fc.names[source])
				w("SL_BYTE_LOOP for (; %s < %s; %s++) {{", i, stop, i)
			}
		case "1":
			w("for (int64_t %s = %s, %s = %s <= %s; %s; %s = %s < %s, %s += %s) {{", i, from, more, i, end, more, more, i, end, i, more)
		case:
			w("for (int64_t %s = %s, %s = %s ? %s <= %s : %s < %s; %s; %s = %s ? %s < %s : %s + 1 < %s, %s += %s) {{", i, from, more, inclusive, i, end, i, end, more, more, inclusive, i, end, i, end, i, more)
		}
		gf.fc.loop_frame = len(gf.fc.frames)
		push_frame()
		declare_owned(b, i)
		// `for i in 0..xs.length` only goes through positions of `xs`: its end is read once, before the first time round.
		in_range := 0
		if r, is_range := v.iterable.v.(Range_Expr); is_range && !r.inclusive && !b.is_var {
			from, from_literal := r.from.v.(Int_Lit)
			from_literal = from_literal && !strings.has_prefix(from.text, "-")
			if source != nil {
				append(&gf.fc.in_range, In_Range{source, b})
				in_range = 1
			} else if f, is_field := r.to.v.(Field_Expr); from_literal && is_field && !field_optional(f) && f.name == "length" {
				// A `MutList` too, where the body can't change it.
				list := fixed_list(f.base)
				if list == nil do list = read_once_list(f.base)
				// A literal zero is nonnegative even for a whole number whose
				// other literal spellings might stand for a signed bit pattern.
				if list == nil && from.text == "0" && !b.boxed do list = byte_source(f.base)
				if list != nil {
					append(&gf.fc.in_range, In_Range{list, b})
					in_range = 1
				}
			}
		}
		emit_block(v.body)
		resize(&gf.fc.in_range, len(gf.fc.in_range) - in_range)
		resize(&gf.fc.read_once, len(gf.fc.read_once) - read_once)
		pop_frame()
		w("}}")
		// The failing read below unwinds the enclosing block. Its deferred
		// assertions can no longer name this loop's counter or continue it.
		gf.fc.loop_frame = saved_loop
		if gf.fc.in_test do pop(&gf.fc.loops)
		if first != nil {
			failed := tprintf("%s < %s && %s >= %s", i, end, i, stop)
			place, location := gf.fc.names[source], where_text(first.pos)
			if first.res.(Res_Call).f.owner == bytes_info {
				emit_failed_check(failed, tprintf("sl_bytes_index_unfit(%s, %s, %s->len);", location, i, place))
			} else {
				emit_failed_check(failed, tprintf("sl_where = %s; sl_string_byte_at(%s, %s);", location, place, i))
			}
		}
		flush_temps()
		return
	}
	defer gf.fc.loop_frame = saved_loop
	defer if gf.fc.in_test do pop(&gf.fc.loops)

	// The loop holds the collection, so it stays alive, and its last use can still move into the loop.
	ct := ctype(t)
	value := gen_expr(v.iterable)
	take(value)
	flush_temps()
	holder := local_name("it")
	w("%s %s = %s;", ct.name, holder, value)
	append(&top_frame().locals, Local{holder, ct})
	i := local_name("i")
	// One character at a time from the text itself, so nothing's allocated per character. `i` is a byte offset, as `slice` and `indexOf` take.
	// And a grapheme cluster at a time, each its own string, from sl_unicode.c.
	if t.kind == .Named && (t.info == chars_info || t.info == graphemes_info) {
		after := local_name("n")
		w("for (int64_t %s = %s->f_from, %s = 0; %s < %s->f_text->len; %s = %s) {{", i, holder, after, i, holder, i, after)
		gf.fc.loop_frame = len(gf.fc.frames)
		push_frame()
		if for_index_name(v) != "" do declare_owned(c.bindings[rawptr(uintptr(s) + 2)], i)
		if t.info == graphemes_info do g.needs_unicode = true
		declare_owned(b, tprintf("%s(%s->f_text, %s, &%s)", t.info == chars_info ? "sl_char_at" : "sl_grapheme_at", holder, i, after))
		emit_block(v.body)
		pop_frame()
		w("}}")
		return
	}
	// A byte at a time, as an `int`. A `MutBytes` that changes in the loop is read again each time, as where its bytes are can move. `Bytes` never
	// change, so their length and where they are are read once, which a call in the loop would otherwise stop clang from doing.
	if t.kind == .Named && t.info.is_prelude && (t.info == bytes_info || t.info.name == "MutBytes") {
		length, at := tprintf("%s->len", holder), tprintf("%s->bytes", holder)
		if t.info == bytes_info {
			length, at = local_name("n"), local_name("b")
			w("int64_t %s = %s->len; const char *%s = %s->bytes;", length, holder, at, holder)
		}
		w("for (int64_t %s = 0; %s < %s; %s++) {{", i, i, length, i)
		gf.fc.loop_frame = len(gf.fc.frames)
		push_frame()
		if for_index_name(v) != "" do declare_owned(c.bindings[rawptr(uintptr(s) + 2)], i)
		declare_owned(b, tprintf("(int64_t)(unsigned char)%s[%s]", at, i))
		emit_block(v.body)
		pop_frame()
		w("}}")
		return
	}
	item_ct := ctype(t.args[0])
	item: string
	// A `List`, `Map` or `Set` never changes, and the loop holds it, so how many it has and where they are are read once. Clang can't tell that
	// for itself when the loop calls something, which could change anything it can't see. A `MutList` that changes in the loop is read again each time.
	fixed := t.info.is_prelude && (t.info.name == "List" || t.info.name == "Map" || t.info.name == "Set")
	if is_table(t.info) {
		// Its position among the live entries: holes don't count.
		slot := local_name("p")
		used, entries := tprintf("%s->used", holder), tprintf("%s->entries", holder)
		if fixed {
			used, entries = local_name("n"), local_name("e")
			// Its type written out, not `__typeof__`: a debugger is only kept from showing a temporary that follows the name of a type (see `name_locals`).
			w("int64_t %s = %s->used; sl_E%d *%s = %s->entries;", used, holder, ct.id, entries, holder)
		}
		if t.info.name == "MutSet" {
			// What a loop over a set that changes would visit depends on the table's layout, so a change is a panic at the next step. It's looked for before
			// the end is, so a change on the last time round is found too, and only a `break` gets out without it.
			changes := local_name("c")
			w("int64_t %s = %s->changes;", changes, holder)
			w("for (int64_t %s = 0, %s = -1;; %s++) {{", slot, i, slot)
			emit_failed_check(tprintf("%s->changes != %s", holder, changes), tprintf("sl_panic(%s, %s);", where_text(s.pos), mutset_changed()))
			w("if (%s >= %s) break;", slot, used)
		} else {
			w("for (int64_t %s = 0, %s = -1; %s < %s; %s++) {{", slot, i, slot, used, slot)
		}
		w("if (%s[%s].hash & SL_ENTRY_DEAD) continue;", entries, slot)
		w("%s++;", i)
		item = tprintf("%s[%s].k", entries, slot)
	} else {
		length, items := tprintf("%s->f_length", holder), tprintf("%s->items", holder)
		if fixed {
			length, items = local_name("n"), local_name("e")
			w("int64_t %s = %s->f_length; %s *%s = %s->items;", length, holder, debug_lines ? declared_ctype(t.args[0]) : item_ct.name, items, holder)
		}
		w("for (int64_t %s = 0; %s < %s; %s++) {{", i, i, length, i)
		item = tprintf("%s[%s]", items, i)
	}
	gf.fc.loop_frame = len(gf.fc.frames)
	push_frame()
	// `i` in `for i, x in xs` is a position of `xs`.
	in_range := 0
	if for_index_name(v) != "" {
		index := c.bindings[rawptr(uintptr(s) + 2)]
		declare_owned(index, i)
		if list := fixed_list(v.iterable); list != nil && fixed && !is_table(t.info) && !index.is_var {
			append(&gf.fc.in_range, In_Range{list, index})
			in_range = 1
		}
	}
	if b.lent_item {
		declare_lent(b, item)
	} else {
		if r := retain_of(item_ct, item); r != "" do w("%s", r)
		declare_owned(b, item)
	}
	emit_block(v.body)
	resize(&gf.fc.in_range, len(gf.fc.in_range) - in_range)
	pop_frame()
	w("}}")
}

// Evaluates an expression as an owned value of this type, still pending until someone takes it.
@(private = "file")
value_as :: proc(e: ^Expr, want: ^Type) -> string {
	value := gen_expr(e)
	gf.at = e // what's converted, for an error about it
	return convert(value, mono(e.type), mono(want))
}

// `id.value`, which reads what a type of one value holds. That's `id` in memory, so it's `id`'s place, to borrow from as `self` in a rule was,
// and when it's kept, it's `id` itself, moved if that's its last use, as `int(id)` was.
@(private = "file")
is_held_read :: proc(e: ^Expr) -> bool {
	v, is_field := e.v.(Field_Expr)
	if !is_field || field_optional(v) || v.base.type == nil do return false
	return reads_held(prune(v.base.type), v.name)
}

// Somewhere to read a value from without owning it, valid for the rest of this statement.
@(private = "file")
borrow :: proc(e: ^Expr) -> string {
	// The fallback through gen_expr records its own dependency.
	#partial switch v in e.v {
	case Ident:
		if res, is_local := e.res.(Res_Local); is_local {
			reach(e)
			place := local_place(gf.fc, res.binding)
			if gf.fc.parts != nil do note_part(e, place, true)
			return place
		}
	case Field_Expr:
		if !field_optional(v) && !chain_is_optional(e) {
			if _, is_static := e.res.(Res_Unit); !is_static {
				_, is_fn := e.res.(Res_Fn)
				_, is_const := e.res.(Res_Const)
				if !is_fn && !is_const {
					reach(e)
					place := field_place(borrow(v.base), canon(mono(v.base.type)), v.name, e.pos)
					if gf.fc.parts != nil do note_part(e, place, true)
					return place
				}
			}
		}
	}
	return gen_expr(e)
}

// Notes that its work item's C can reach into the expression's type: see `needs_of`. Every way to an expression's C goes through
// `gen_expr_value` or `borrow`.
@(private = "file")
reach :: #force_inline proc(e: ^Expr) {
	if g.no_text || e.type == nil || e.type.kind == .Prim do return
	t := mono(e.type)
	if t.canon_id == 0 || t.kind == .Prim do return
	if n := len(g.reached); n > g.reached_from && g.reached[n - 1] == t.canon_id do return
	append(&g.reached, t.canon_id)
}

// A pattern that takes something apart reaches into its type too, with no expression of that type for `reach` to see: a tuple inside a
// variant's payload, as `.Item((settings, problems))` has, is only ever a place.
@(private = "file")
reach_type :: proc(type: ^Type) {
	if g.no_text || type == nil || type.kind == .Prim do return
	t := mono(type)
	if t.canon_id == 0 || t.kind == .Prim do return
	if n := len(g.reached); n > g.reached_from && g.reached[n - 1] == t.canon_id do return
	append(&g.reached, t.canon_id)
}

// Reading a field: a record's directly, and one that every variant has by checking which variant it is.
@(private = "file")
field_place :: proc(base: string, t: ^Type, name: string, pos := Pos{}) -> string {
	if discard_temps() do return "field"
	t := canon(t)
	#partial switch t.kind {
	case .Prim:
		if t.prim == .Decimal do return tprintf("sl_dec_%s_of(%s)", name, base)
		return tprintf("%s->len", base)
	case .Named, .Variant:
		// Worked out from its ends, as nothing stores it.
		if t.info.is_prelude && t.info.name == "Range" && name == "length" do return tprintf("SL_RANGE_LENGTH(%s->f_from, %s->f_to, %s->f_inclusive, %s)", base, base, base, where_text(pos))
		if t.info.kind == .Record {
			place := tprintf("%s->%s", base, c_field(name))
			return place
		}
		if reads_held(t, name) do return base
		if t.info.is_prelude && (t.info.name == "Bytes" || t.info.name == "MutBytes") && name == "length" do return tprintf("%s->len", base)
		if t.kind == .Variant {
			variant := t.info.variants[t.variant]
			// `square[0]`, what it holds by position.
			if len(variant.payload) > 0 && len(name) > 0 && name[0] >= '0' && name[0] <= '9' do return tprintf("%s%sas.%s.sl_p%s", base, is_by_value_union(t.info) ? "." : "->", c_variant(variant.name), name)
			return tprintf("%s->as.%s.%s", base, c_variant(variant.name), c_field(name))
		}
		// Whichever variants have it. The checker made sure the value can only be one of those.
		b := strings.builder_make(context.temp_allocator)
		count := 0
		for variant, i in t.info.variants {
			has := false
			for f in variant.fields do has = has || f.name == name
			if !has do continue
			if count > 0 do strings.write_string(&b, " : ")
			sbprintf(&b, "%s->tag == %d ? %s->as.%s.%s", base, i, base, c_variant(variant.name), c_field(name))
			count += 1
		}
		text := strings.to_string(b)
		// The last option needs no test.
		last := strings.last_index(text, "?")
		if count > 0 {
			last_colon := strings.last_index(text, " : ")
			head := last_colon >= 0 ? strings.concatenate({text[:last_colon], " : "}) : ""
			return strings.clone(tprintf("(%s%s)", head, strings.trim_space(text[last + 1:])))
		}
	case .Set:
		b := strings.builder_make(context.temp_allocator)
		strings.write_byte(&b, '(')
		for m, i in type_members(t) {
			inner := field_place(tprintf("%s.as.sl_m%d", base, i), m, name)
			if i < len(type_members(t)) - 1 {
				sbprintf(&b, "%s.tag == %d ? %s : ", base, i, inner)
			} else {
				strings.write_string(&b, inner)
			}
		}
		strings.write_byte(&b, ')')
		return strings.clone(strings.to_string(b))
	}
	return "0 /* no such field */"
}

@(private = "file")
new_owned_copy :: proc(ct: ^C_Type, place: string) -> string {
	start := strings.builder_len(gf.fc.b)
	name := new_temp(ct, place)
	if ct.rc && ct.heap do write_parts("sl_retain(", name, ");\n")
	else if r := retain_of(ct, name); r != "" do w("%s", r)
	return name
}

gen_expr :: proc(e: ^Expr) -> string {
	value := gen_expr_value(e)
	if gf.fc.parts != nil do note_part(e, value, false)
	return value
}

@(private = "file")
gen_expr_value :: proc(e: ^Expr) -> string {
	gf.at = e
	reach(e)
	switch v in e.v {
	case Path_Expr:
		// Checking made it a `FieldPath` literal, and code is only generated for what checked.
		return "0"
	case Into_Expr:
		// Checking made it a literal, as for a path.
		return "0"
	case Int_Lit:
		t := canon(mono(e.type))
		return checked_literal(e, int_literal(v.text, t, false), t)
	case Float_Lit:
		if n := held_number(canon(mono(e.type))); n.kind == .Prim && n.prim == .Decimal do return checked_literal(e, decimal_literal_c(v.text, false), canon(mono(e.type)))
		return tprintf("((%s)%s)", ctype(mono(e.type)).name, strip_underscores(v.text))
	case Char_Lit:
		return tprintf("((uint32_t)%d)", i64(v.value))
	case Bool_Lit:
		return v.value ? "true" : "false"
	case String_Lit:
		return gen_string(e, v)
	case List_Lit:
		return gen_list(e, v)
	case Ident:
		return gen_ident(e, v)
	case Field_Expr:
		return gen_field(e, v)
	case Dot_Name:
		return gen_unit(e)
	case Call:
		return gen_call(e, v)
	case Record_Lit:
		return gen_record(e, v)
	case With_Expr:
		return gen_with(e, v)
	case Lambda:
		return gen_lambda(e, v)
	case Binary:
		return gen_binary(e, v)
	case Unary:
		return gen_unary(e, v)
	case Try_Expr:
		return gen_try(e, v)
	case If_Expr:
		ct := ctype(mono(e.type))
		result := local_name("t")
		start := strings.builder_len(gf.fc.b)
		w("%s %s = %s;", ct.name, result, ct.zero)
		emit_if(e, v, result, mono(e.type))
		pend(result, ct)
		return result
	case Match_Expr:
		arm := settled_arm(v)
		if arm != nil {
			if _, is_block := arm.v.(Block_Expr); !is_block do return value_as(arm, mono(e.type))
		}
		ct := ctype(mono(e.type))
		result := local_name("t")
		w("%s %s = %s;", ct.name, result, ct.zero)
		if arm != nil {
			emit_branch(arm, result, mono(e.type))
		} else {
			emit_match(e, v, result, mono(e.type))
		}
		pend(result, ct)
		return result
	case Match_Type:
		// In an instance it's been replaced by its arm by now, and a template is only generated as its instances. See comptime.odin.
		unsupported(e.pos, e.end, "a `match type` outside an instance")
		return "0"
	case Is_Expr:
		// Worked out here, for the same reason as in gen_comparison: the subject can be a temporary that the end of a statement releases.
		subject := borrow(v.value)
		return new_temp(ctype(t_bool), pattern_test(v.pattern, subject, canon(mono(v.value.type))))
	case Index_Expr:
		length, items := list_parts(v.base, borrow(v.base))
		index := local_name("i")
		w("int64_t %s = %s;", index, gen_expr(v.index))
		if !loop_in_range(v.base, v.index) do emit_index_check(length, index, e.pos)
		return new_owned_copy(ctype(mono(e.type)), tprintf("%s[%s]", items, index))
	case Block_Expr:
		ct := ctype(mono(e.type))
		result := local_name("t")
		w("%s %s = %s;", ct.name, result, ct.zero)
		emit_block_value(v.block, result, mono(e.type))
		pend(result, ct)
		return result
	case Range_Expr:
		// An ordinary `Range`, as `gen_record` would make it. A `for` over one written there doesn't come here.
		from := gen_expr(v.from)
		to := gen_expr(v.to)
		ct := ctype(canon(mono(e.type)))
		name := new_temp(ct, object_alloc(ct, tprintf("sl_alloc(sizeof(%s), %s)", strings.trim_suffix(ct.name, " *"), drop_of(ct))))
		w("%s->%s = %s; %s->%s = %s; %s->%s = %s;", name, c_field("from"), from, name, c_field("to"), to, name, c_field("inclusive"), v.inclusive ? "true" : "false")
		return name
	}
	return "0"
}

@(private = "file")
run_local :: proc(e: ^Expr) -> ^Binding {
	if e == nil do return nil
	if _, name := e.v.(Ident); !name do return nil
	r, local := e.res.(Res_Local)
	if !local || r.binding.is_var || r.binding.boxed do return nil
	return r.binding
}

@(private = "file")
byte_source :: proc(e: ^Expr) -> ^Binding {
	data := run_local(e)
	if data == nil do return nil
	t := canon(mono(data.type))
	if t.kind == .Prim && t.prim == .String || t.kind == .Named && t.info == bytes_info do return data
	return nil
}

// In `for i in lo..hi { let b = data.at(i); ... }` the first thing that
// would happen at a bad position is always this panic. Don't look past any
// statement or into a larger expression, even one that seems harmless.
@(private = "file")
first_byte_read :: proc(body: ^Block, index: ^Binding) -> (^Expr, ^Binding) {
	// When stepping through the source, stop at the failing read with
	// its index still in scope, not after the loop.
	if gf.fc.debug && positions_apart do return nil, nil
	if index == nil || index.is_var || index.boxed || len(body.stmts) == 0 do return nil, nil
	let, bound := body.stmts[0].v.(Let_Stmt)
	if !bound || let.value == nil || let.otherwise != nil || let_pattern(let) != nil do return nil, nil
	if _, call := let.value.v.(Call); !call do return nil, nil
	res, ok := let.value.res.(Res_Call)
	if !ok || !immutable_byte_read(res.f) || len(res.slots) != 1 || run_local(res.slots[0]) != index do return nil, nil
	data := byte_source(res.receiver)
	if data == nil || gf.fc.names[data] == "" do return nil, nil
	return let.value, data
}

@(private = "file")
immutable_byte_read :: proc(f: ^Fn_Info) -> bool {
	return f != nil && f.library == "prelude" && f.owner != nil && f.decl.body == nil &&
	       (f.owner == bytes_info && f.name == "at" || f.owner.name == "string" && f.name == "byteAt") &&
	       f.has_self && param_borrowed(f, 0)
}

@(private = "file")
byte_in_range :: proc(base, index: ^Expr) -> bool {
	data, i := run_local(base), run_local(index)
	for r in gf.fc.in_range do if r.list == data && r.index == i do return true
	return false
}

// A local `List` that can't be given another, which a loop's counter can be known to stay inside: `xs` in `for i in 0..xs.length`.
@(private = "file")
fixed_list :: proc(e: ^Expr) -> ^Binding {
	if _, is_name := e.v.(Ident); !is_name do return nil
	res, is_local := e.res.(Res_Local)
	if !is_local || res.binding.is_var || res.binding.boxed do return nil
	t := canon(mono(res.binding.type))
	if t.kind != .Named || !t.info.is_prelude || t.info.name != "List" do return nil
	return res.binding
}

// Whether `xs[i]` is a position of `xs` that a loop around it goes through, so it can't be out of range. A `List` never changes, and neither
// can `xs` or `i`, nor a `MutList` that `read_lists_once` found the loop can't change.
@(private = "file")
loop_in_range :: proc(base, index: ^Expr) -> bool {
	list := fixed_list(base)
	if list == nil do list = read_once_list(base)
	if list == nil do return false
	if _, is_name := index.v.(Ident); !is_name do return false
	res, is_local := index.res.(Res_Local)
	if !is_local do return false
	for r in gf.fc.in_range do if r.list == list && r.index == res.binding {
		if loop_remarks != "" do index_check_left_out[base] = true
		return true
	}
	return false
}

// The lists in `xs[i]` whose check `loop_in_range` left out, so `sloppy loops` says nothing of them. Only kept for that.
index_check_left_out: map[^Expr]bool

@(private = "file")
emit_index_check :: proc(length, index: string, pos: Pos) {
	emit_failed_check(tprintf("(uint64_t)%s >= (uint64_t)%s", index, length), tprintf("sl_index_unfit(%s, %s, %s);", where_text(pos), index, length))
}

// A list's length and where its items are, as C: read through the list each time, or the locals a loop around it read them into once.
@(private = "file")
list_parts :: proc(e: ^Expr, base: string) -> (length, items: string) {
	if list := read_once_list(e); list != nil {
		for r in gf.fc.read_once do if r.list == list do return r.length, r.items
	}
	return tprintf("%s->f_length", base), tprintf("%s->items", base)
}

@(private = "file")
read_once_list :: proc(e: ^Expr) -> ^Binding {
	if _, is_name := e.v.(Ident); !is_name do return nil
	res, is_local := e.res.(Res_Local)
	return is_local && read_once_list_of(res.binding) ? res.binding : nil
}

@(private = "file")
read_once_list_of :: proc(list: ^Binding) -> bool {
	for r in gf.fc.read_once do if r.list == list do return true
	return false
}

// Before a `for i in` a range: the length of each list its body indexes, and where its items are, read into locals once, when nothing in the body
// can change them. Read through the list each time, clang has to take a store to an item as perhaps a change to where the items are, and can't
// tell how far the loop reaches into them. A `List` never changes, and a `MutList` doesn't in a body that calls nothing (see `leaves_lists_alone`),
// as only a call can make it grow or shrink, and a task can't give way without one. Returns how many it read, for the loop to take back after.
@(private = "file")
read_lists_once :: proc(body: ^Block) -> int {
	lists := make([dynamic]^Binding, context.temp_allocator)
	if !leaves_lists_alone(body, &lists) do return 0
	start := len(gf.fc.read_once)
	for list in lists {
		if read_once_list_of(list) do continue // an outer loop read it
		name := gf.fc.names[list]
		item := canon(mono(list.type)).args[0]
		length, items := local_name("n"), local_name("e")
		w("int64_t %s = %s->f_length; %s *%s = %s->items;", length, name, debug_lines ? declared_ctype(item) : ctype(item).name, items, name)
		append(&gf.fc.read_once, Read_Once{list, length, items})
	}
	return len(gf.fc.read_once) - start
}

// Whether a loop's body can't change a list's length or where its items are: it calls no function, and its only operators, conversions and
// comparisons are on numbers, strings and the like, which the generator writes out or the runtime does. Notes in `lists` each local list it indexes
// that was there before the loop and can't be given another.
@(private = "file")
leaves_lists_alone :: proc(b: ^Block, lists: ^[dynamic]^Binding) -> bool {
	if b == nil do return true
	for s in b.stmts {
		#partial switch v in s.v {
		case Let_Stmt:
			if v.otherwise != nil || let_pattern(v) != nil || !leaves_lists_alone_expr(v.value, lists) do return false
		case Assign_Stmt:
			if !leaves_lists_alone_expr(v.target, lists) || !leaves_lists_alone_expr(v.value, lists) do return false
		case Expr_Stmt:
			if !leaves_lists_alone_expr(v.expr, lists) do return false
		case Jump_Stmt:
		case:
			return false
		}
	}
	return true
}

@(private = "file")
leaves_lists_alone_expr :: proc(e: ^Expr, lists: ^[dynamic]^Binding) -> bool {
	if e == nil do return true
	// What a user's own method could be behind: an `Ord`, a rule, an operator on a type of its own.
	plain :: proc(t: ^Type) -> bool {return canon(mono(t)).kind == .Prim}
	#partial switch v in e.v {
	case Int_Lit, Float_Lit, Bool_Lit, Char_Lit:
		return true
	case Ident:
		_, is_local := e.res.(Res_Local)
		return is_local
	case Field_Expr:
		return !field_optional(v) && leaves_lists_alone_expr(v.base, lists)
	case Binary:
		return plain(e.type) && plain(v.left.type) && plain(v.right.type) && leaves_lists_alone_expr(v.left, lists) && leaves_lists_alone_expr(v.right, lists)
	case Unary:
		return plain(e.type) && leaves_lists_alone_expr(v.value, lists)
	case If_Expr:
		return v.let_name == "" && len(if_clauses(v)) == 0 && leaves_lists_alone_expr(v.cond, lists) && leaves_lists_alone(v.then, lists) && leaves_lists_alone_expr(v.otherwise, lists)
	case Block_Expr:
		return leaves_lists_alone(v.block, lists)
	case Call:
		res, is_conversion := e.res.(Res_Conversion)
		return is_conversion && res.info.kind == .Prim && !v.asks && len(v.args) == 1 && plain(v.args[0].value.type) && leaves_lists_alone_expr(v.args[0].value, lists)
	case Index_Expr:
		t := canon(mono(v.base.type))
		if v.optional || t.kind != .Named || !t.info.is_prelude || t.info.name != "List" && t.info.name != "MutList" do return false
		if !leaves_lists_alone_expr(v.base, lists) || !leaves_lists_alone_expr(v.index, lists) do return false
		if _, is_name := v.base.v.(Ident); is_name {
			res := v.base.res.(Res_Local)
			if !res.binding.is_var && !res.binding.boxed && res.binding in gf.fc.names && !slice.contains(lists[:], res.binding) do append(lists, res.binding)
		}
		return true
	}
	return false
}

// `T name = MACRO(T, args, where)`, for one of sloppy.h's checks that panic. With tasks it's the macro's `_FAILS` form, so that what comes after a
// panic goes in its branch. Without, a panic in these never returns already, and the C is as it was.
@(private = "file")
checked_temp :: proc(ct: ^C_Type, macro, args, where_at: string) -> string {
	if !g.tasks do return new_temp(ct, tprintf("%s(%s, %s, %s)", macro, ct.name, args, where_at))
	name := local_name("t")
	w("%s %s;", ct.name, name)
	emit_failed_check(tprintf("%s_FAILS(%s, %s, &%s, %s)", macro, ct.name, args, name, where_at), "")
	pend(name, ct)
	return name
}

@(private = "file")
strip_underscores :: proc(text: string) -> string {
	out, _ := strings.remove_all(text, "_")
	return out
}

// A number written out as a `Decimal`, as its two words, which the checker made sure it fits.
@(private = "file")
decimal_literal_c :: proc(text: string, negative: bool) -> string {
	coef, scale, _, big := decimal_literal(text)
	ctype(t_decimal)
	if big do return decimal_heap_literal(decimal_literal_digits(text), scale, negative)
	hi := u64(coef >> 64) | u64(scale) << 49 | (negative && coef != 0 ? 1 << 63 : 0)
	return aprintf("SL_DEC_LIT(0x%xULL, 0x%xULL)", u64(coef), hi)
}

// One past 34 digits, or at 16383 places, is an immortal `SlDecHeap` laid out in the C, as a string literal is, and the value points to it.
@(private = "file")
decimal_heap_literal :: proc(digits: string, scale: i64, negative: bool) -> string {
	key := tprintf("\x00decimal %s %d", digits, scale)
	name, made := g.literals[key]
	if !made {
		name = aprintf("declit_%d", stable_id(tprintf("decimal %s %d", digits, scale)))
		// Base 10^9 limbs, the least significant first.
		limbs := strings.builder_make(context.temp_allocator)
		count := 0
		for end := len(digits); end > 0; end -= 9 {
			from := max(end - 9, 0)
			limb := 0
			for ch in digits[from:end] do limb = limb * 10 + int(ch - '0')
			sbprintf(&limbs, "%s%d", count > 0 ? ", " : "", limb)
			count += 1
		}
		// A type of its own for each length, named, as a split build declares the object in every file.
		room := max(count, 1)
		type_key := tprintf("\x00decimal type %d", room)
		if type_key not_in g.literals {
			sbprintf(&g.types, "typedef struct {{ SlObj h; int32_t scale, len; uint32_t limb[%d]; }} SlDecLit%d;\n", room, room)
			g.literals[strings.clone(type_key)] = ""
		}
		sbprintf(&g.protos, "static SlDecLit%d %s = {{%s, %d, %d, {{%s}}}};\n", room, name, IMMORTAL_HEADER, scale, count, strings.to_string(limbs))
		g.literals[strings.clone(key)] = name
	}
	hi := u64(0x7FFE000000000000) | (negative && digits != "" ? 1 << 63 : 0)
	return aprintf("SL_DEC_LIT((uint64_t)(uintptr_t)&%s, 0x%xULL)", name, hi)
}

// An integer where a `Decimal` goes, as in `price * qty`, made one first, which is exact.
@(private = "file")
decimal_of :: proc(value: string, from: ^Type) -> string {
	f := canon(from)
	if f.kind != .Prim || f.prim == .Decimal do return value
	if f.prim == .U8 || f.prim == .U16 || f.prim == .U32 || f.prim == .U64 do return aprintf("sl_dec_from_uint((uint64_t)%s)", value)
	return aprintf("sl_dec_from_int((int64_t)%s)", value)
}

@(private = "file")
int_literal :: proc(text: string, t: ^Type, negative: bool) -> string {
	if n := held_number(t); n.kind == .Prim && n.prim == .Decimal do return decimal_literal_c(text, negative)
	ct := ctype(t)
	if discard_temps() do return "number"
	digits := strip_underscores(text)
	n := held_number(t)
	suffix := "LL"
	if n.kind == .Prim && n.prim == .U64 do suffix = "ULL"
	if n.kind == .Prim && is_float_prim(n.prim) do suffix = ""
	return aprintf("((%s)%s%s%s)", ct.name, negative ? "-" : "", digits, suffix)
}

// A number literal in a `T: Arithmetic` that turned out to be a type of one value becomes one, made as `Quantity(0)` would be, rule and all.
@(private = "file")
checked_literal :: proc(e: ^Expr, value: string, t: ^Type) -> string {
	if t.kind != .Named || rule_of(t.info) == nil do return value
	name := new_temp(ctype(t), value)
	gen_rule_check(e, t.info, name, ctype(t), t)
	return name
}

// What a type of one value holds underneath, for its arithmetic: a `Quantity` is an `int`.
@(private = "file")
held_number :: proc(t: ^Type) -> ^Type {
	t := t
	for t.kind == .Named && t.info.kind == .Distinct && t.info.base != nil do t = canon_in(t.info.base, t.info.params, t.args)
	return t
}

@(private = "file")
gen_ident :: proc(e: ^Expr, v: Ident) -> string {
	switch res in e.res {
	case Res_Local:
		if res.binding in gf.fc.dropped do return local_place(gf.fc, res.binding) // `None`, which has nothing to count
		t := mono(res.binding.type)
		ct := ctype(t)
		if discard_temps() do return "local"
		place := gf.fc.names[res.binding]
		if !ct.rc {
			// A `var` can change before this value is used, so it's copied. Other locals never change.
			if res.binding.is_var do return new_temp(ct, place)
			return place
		}
		if e.moves {
			if lab_enabled && !g.no_text {
				gf.fc.lab_moves[e] = true
				if lab_movable_owner(t) do gf.fc.lab_db_moves[e] = true
			}
			start := strings.builder_len(gf.fc.b)
			name := new_temp(ct, place)
			w("%s = %s;", place, zero_literal(ct))
			if gf.fc.parts != nil do append(&gf.fc.moved, place)
			return name
		}
		return new_owned_copy(ct, place)
	case Res_Const:
		// A C constant is C's name where it's used, so a variable is read each time.
		if res.binding.at_start != nil && res.binding.at_start.extern_const != nil do return gen_expr(res.binding.at_start.value)
		if res.binding.at_start != nil do return started_let(res.binding)
		return constant_value(res.binding)
	case Res_Fn:
		return fn_value_closure(e, res)
	case Res_Unit:
		return gen_unit(e)
	case Res_Call, Res_Variant_Call, Res_Conversion, Res_Value_Call, Res_Record, Res_Lambda:
	}
	unsupported(e.pos, e.end, tprintf("the value `%s`", v.name))
	return "0"
}

// A number or string is written out where it's used. Anything bigger is laid out once in the C as immortal objects, like string literals, so
// using it never allocates or counts, and it needs no setup before `main`.
@(private = "file")
constant_value :: proc(b: ^Binding) -> string {
	if !is_literal_data(b.const_value) do return gen_expr(b.const_value)
	if name, ok := g.constants[b]; ok do return name
	t := canon(b.type)
	ct := ctype(t)
	data, made := constant_made(b.const_value, t)
	name := data
	if !ct.heap {
		name = aprintf("const_%d", content_id("const", tprintf("%s = %s", ct.name, data)))
		sbprintf(&g.protos, "static %s %s = %s;\n", ct.name, name, data)
		lab_const_note(&g, {name = name, kind = .Value, ct = ct, value = made})
	}
	g.constants[b] = name
	return name
}

/*
Top-level `let`s worked out at start. Each one reached is a static, filled once by a function of its own, which `sl_start_lets` calls before
`main`, or before the first test, in dependency order. Then what it holds is made immortal by the walk that marks what goes to another core, so
reading one is reading a constant: no count, on any thread. Only what's reached is there, so a program with none, or that reaches none, gets the
C it would have without them.

Which needs which is found here, where it's known which functions each calls. While generating, each function, and each method table or helper
written once and used from many places, notes by C name what it calls and which of these it reads. A let needs whatever's read by anything it
reaches, stopping at another let, which needs what it needs for itself. A closure or a method reached through an interface is noted by whatever
made it, which is as early as it can be called.
*/

// The function or helper being generated, by its C name, for what it `needs`.
@(private = "file")
enter_node :: proc(name: string) -> string {
	saved := gf.node
	gf.node = name
	return saved
}

// Notes that what's being generated calls this function, or uses this helper or let, by its C name. A function is also noted by its Sloppy
// name, for saying what a cycle goes through.
@(private = "file")
needs :: proc(name: string, f: ^Fn_Info = nil) {
	if gf.node == "" || gf.node == name do return
	if log := lab_logging(); log != nil {
		append(&log.needs, Lab_Logged_Need{node = gf.node, name = f != nil ? name : strings.clone(name), f = f})
		return
	}
	if s := g.lab_saving; s != nil && s.on && s.depth == 0 do lab_ask_need(&g, name, f == nil)
	list := &g.needs[gf.node]
	if list == nil {
		g.needs[gf.node] = make([dynamic]string)
		list = &g.needs[gf.node]
	}
	if len(list) > 0 && list[len(list) - 1] == name do return
	// An instance owns its name. Helper names can be temporary.
	append(list, f != nil ? name : strings.clone(name))
	if f != nil && f.library == "" && !f.decl.is_generated && (f.pkg == nil || f.pkg.lib == nil) && name not_in g.node_names {
		g.node_names[name] = f.owner != nil ? aprintf("%s.%s", f.owner.name, f.name) : f.name
	}
}

// Reading a top-level `let` that's worked out at start, which is reading its static.
@(private = "file")
started_let :: proc(b: ^Binding) -> string {
	name, known := g.lets[b]
	if !known {
		// Named by `stable_id`, which numbers it on a collision, and started in the order it's come to.
		lab_log_taint(.Let)
		d := b.at_start
		name = aprintf("let_%d_%s", stable_id(tprintf("let %s:%s.%s", b.pkg != nil ? package_key(b.pkg) : "", d.owner, d.name)), c_field(d.name))
		g.lets[b] = name
		g.let_of[name] = b
		append(&g.let_work, b)
		append(&g.lets_reached, b)
		if g.ir_only == nil {
			sbprintf(&g.protos, "static %s %s;\n", ctype(canon(b.type)).name, name)
			lab_const_note(&g, {name = name, kind = .Let, ct = ctype(canon(b.type))})
		}
	}
	// Its own value read while it's worked out, as `let A = A + 1`, is a circle of one, which `needs` leaves out as a function calling itself.
	if gf.node == name {
		if log := lab_logging(); log != nil {
			append(&log.needs, Lab_Logged_Need{node = name, name = name, self = true})
		} else {
			if name not_in g.needs do g.needs[name] = make([dynamic]string)
			append(&g.needs[name], name)
		}
	}
	needs(name)
	return name
}

// The function that fills a let's static, and then makes what it holds immortal. A panic in it ends the program, saying which let it was.
@(private = "file")
emit_let_start :: proc(b: ^Binding) {
	d := b.at_start
	name := g.lets[b]
	saved_node := enter_node(name)
	defer gf.node = saved_node
	gf.file = b.pkg.file
	gf.written_at = nil
	gf.in_decoder = false
	gf.current_depth = 0
	live_start()
	live := make(Live)
	analyze_expr(d.value, &live)
	ctx := Fn_Ctx {
		ret   = t_void,
		name  = tprintf("start_%s", name),
		debug = debug_lines,
	}
	if test_since && b.pkg != nil && b.pkg.lib == nil && !strings.has_prefix(path_at(b.pkg.file, d.pos.offset), "<") do ctx.shown = tprintf("let %s", b.name)
	ctx.b = strings.builder_make()
	saved := gf.fc
	gf.fc = &ctx
	defer gf.fc = saved
	push_frame()
	t := canon(b.type)
	value := value_as(d.value, t)
	take(value)
	flush_temps()
	w("%s = %s;", name, value)
	pop_frame()
	if lab_enabled && lab_con_wanted(&g) && !debug_lines && !test_since && emit_let_lowered(b, name, ctx.name, t) do return
	if forever := share_of(ctype(t), name, &g.protos, &g.funcs); forever != "" {
		g.needs_shares = true
		w("sl_immortal_begin();")
		w("%s", forever)
		w("sl_immortal_end();")
	}
	w("return 0;")
	// Leaving early, on a panic in a program with tasks, returns what a `void` function does.
	signature := tprintf("static %s %s(void)", ctype(t_void).name, ctx.name)
	sbprintf(&g.protos, "%s;\n", signature)
	write_function(signature, &ctx, d.pos)
	append(&g.cuts, Cut{reached = {g.reached_from, len(g.reached)}, end = strings.builder_len(g.funcs), name = ctx.name})
}

// Treat the initializer as a function of no arguments.
@(private = "file")
let_instance :: proc(b: ^Binding, let: string, t: ^Type) -> ^Instance {
	d := b.at_start
	ret, body, decl, f, inst := new(Stmt), new(Block), new(Fn_Decl), new(Fn_Info), new(Instance)
	ret^ = {pos = d.value.pos, end = d.value.end, v = Return_Stmt{value = d.value}}
	body.pos, body.stmts = d.pos, make([]^Stmt, 1)
	body.stmts[0] = ret
	decl.name, decl.pos, decl.body = d.name, d.pos, body
	f.pkg, f.name, f.decl, f.ret = b.pkg, d.name, decl, t
	inst.f, inst.name, inst.ret = f, aprintf("fn_%s", let), t
	inst.let_of = b
	return inst
}

@(private = "file")
emit_let_lowered :: proc(b: ^Binding, let, name: string, t: ^Type) -> bool {
	inst := let_instance(b, let, t)
	saved := gf.emitting
	gf.emitting = inst
	defer gf.emitting = saved
	ct := ctype(t)
	gf.fc.ret = t
	wrapper, lowered := lab_lower(&g, inst, ct.name)
	gf.fc.ret = t_void
	if !lowered do return false
	g.lab_startups += 1
	inst.prototype[0] = strings.builder_len(g.protos)
	sbprintf(&g.protos, "static %s %s(void);\n", ct.name, inst.name)
	inst.prototype[1] = strings.builder_len(g.protos) - len(";\n")
	g.lab_written[inst.name] = inst
	made := Fn_Ctx{name = inst.name, ret = t, b = wrapper}
	write_lab_entry(inst, &made)

	forever := share_of(ct, let, &g.protos, &g.funcs)
	if forever != "" do g.needs_shares = true
	start := strings.builder_len(g.funcs)
	sbprintf(&g.protos, "static %s %s(void);\n", ctype(t_void).name, name)
	sbprintf(&g.funcs, "static %s %s(void) {{\n  %s value = %s();\n", ctype(t_void).name, name, ct.name, inst.name)
	if g.tasks do strings.write_string(&g.funcs, "  if (sl_unwound()) return 0;\n")
	sbprintf(&g.funcs, "  %s = value;\n", let)
	if forever != "" do sbprintf(&g.funcs, "  sl_immortal_begin();\n  %s\n  sl_immortal_end();\n", forever)
	strings.write_string(&g.funcs, "  return 0;\n}\n\n")
	lab_con_cut(start, strings.clone(name), lab_con_let(&g, strings.clone(name), let, inst.name, ct, forever != ""))
	return true
}

// What `main`, or the tests, start with: each let reached, after those it needs. One that needs itself is an error `walk_concrete` says.
@(private = "file")
ordered_lets :: proc() -> []^Binding {
	if len(g.lets_reached) == 0 do return nil
	Step :: struct {
		let: ^Binding,
		through: string,
	}
	// What each needs directly: the lets read by anything it reaches, without going on through those lets.
	direct := make(map[^Binding][dynamic]Step, context.temp_allocator)
	for b in g.lets_reached {
		start := g.lets[b]
		// For each thing reached, the first of the program's own functions on the way there.
		via := make(map[string]string, context.temp_allocator)
		via[start] = ""
		stack := make([dynamic]string, context.temp_allocator)
		found := make([dynamic]Step, context.temp_allocator)
		append(&stack, start)
		for len(stack) > 0 {
			at := pop(&stack)
			reached, any := g.needs[at]
			if !any do continue
			for next in reached {
				if next in via && next != start do continue
				if other, is_let := g.let_of[next]; is_let {
					via[next] = ""
					append(&found, Step{other, via[at]})
					continue
				}
				via[next] = via[at] != "" ? via[at] : g.node_names[next]
				append(&stack, next)
			}
		}
		direct[b] = found
	}
	order := make([dynamic]^Binding, context.temp_allocator)
	state := make(map[^Binding]int, context.temp_allocator) // 1 while its needs are being ordered first, 2 once it's in `order`
	path := make([dynamic]Step, context.temp_allocator)
	// A circle is left where it's met, and the walk goes on.
	visit :: proc(b: ^Binding, direct: ^map[^Binding][dynamic]Step, state: ^map[^Binding]int, order: ^[dynamic]^Binding, path: ^[dynamic]Step) {
		switch state[b] {
		case 2:
			return
		case 1:
			// A circle, which `walk_concrete` said, as it finds the same ones.
			return
		}
		state[b] = 1
		append(path, Step{b, ""})
		for step in direct[b] do visit(step.let, direct, state, order, path)
		pop(path)
		state[b] = 2
		append(order, b)
	}
	for b in g.lets_reached do visit(b, &direct, &state, &order, &path)
	return order[:]
}

@(private = "file")
start_lets :: proc() -> string {
	order := ordered_lets()
	if len(order) == 0 do return ""
	b := strings.builder_make()
	strings.write_string(&b, "static void sl_start_lets(void) {\n")
	for let in order {
		sbprintf(&b, "  sl_starting = %s;\n  start_%s();\n", c_string(let.name), g.lets[let])
		if g.tasks do strings.write_string(&b, "  if (sl_unwinding) exit(101);\n")
	}
	strings.write_string(&b, "  sl_starting = NULL;\n}\n\n")
	sbprintf(&g.protos, "static void sl_start_lets(void);\n")
	start := strings.builder_len(g.funcs)
	strings.write_string(&g.funcs, strings.to_string(b))
	if lab_con_wanted(&g) {
		lets := make([][2]string, len(order), context.temp_allocator)
		for let, i in order do lets[i] = {let.name, g.lets[let]}
		lab_con_cut(start, "sl_start_lets", lab_con_start_lets(&g, lets))
	} else do append(&g.cuts, Cut{reached = {g.reached_from, len(g.reached)}, end = strings.builder_len(g.funcs), name = "sl_start_lets"})
	return "  sl_start_lets();\n"
}

// C for a constant's value, valid in a static initializer. Objects get a static of their own, ahead of whatever points at them. What would need
// a conversion to be laid out is worked out at start instead, as the checker decides: see `laid_out_as`.
@(private = "file")
constant_data :: proc(e: ^Expr, want: ^Type) -> string {
	text, _ := constant_made(e, want)
	return text
}

// The same, and what it is for writing it without C: see backend_lab_constants.odin.
@(private = "file")
constant_made :: proc(e: ^Expr, want: ^Type) -> (string, Lab_Const) {
	t := canon(want)
	if t.kind == .Variant do t = parent_of(t)
	ct := ctype(t)
	object :: proc(ct: ^C_Type, body: string, def: Lab_Const_Def) -> (string, Lab_Const) {
		identity := tprintf("%s {%s", ct.name, body)
		if g.sharing_data {
			if name, ok := g.data_shared[identity]; ok do return name, lab_const_leaf(name)
		}
		id := content_id("const", identity)
		sbprintf(&g.protos, "static %s const_%d = {{%s%s}};\n", strings.trim_suffix(ct.name, " *"), id, IMMORTAL_HEADER, body)
		name := aprintf("(&const_%d)", id)
		if g.sharing_data do g.data_shared[strings.clone(identity)] = name
		def := def
		def.name, def.ct = name[2:len(name)-1], ct
		lab_const_note(&g, def)
		return name, lab_const_leaf(name)
	}
	variant_of :: proc(t: ^Type, ct: ^C_Type, index: int, inside: string, parts: []Lab_Const_Part) -> (string, Lab_Const) {
		name := t.info.variants[index].name
		body := inside == "" ? tprintf(".tag = %d", index) : tprintf(".tag = %d, .as.%s = {{%s}}", index, c_variant(name), inside)
		made := Lab_Const{kind = .Union, index = index, parts = parts}
		if is_by_value_union(t.info) do return aprintf("{{%s}}", body), made
		return object(ct, tprintf(", %s", body), {kind = .Variant, value = made})
	}
	#partial switch v in e.v {
	case List_Lit:
		item := canon(t.args[0])
		b := strings.builder_make(context.temp_allocator)
		items := make([]Lab_Const, len(v.items))
		for value, i in v.items {
			text: string
			text, items[i] = constant_made(value, item)
			sbprintf(&b, "%s, ", text)
		}
		// Never a null pointer, even when empty, because copying it passes this to `memcpy`.
		identity := tprintf("%s[%d]%s", ctype(item).name, len(v.items), strings.to_string(b))
		if g.sharing_data {
			if name, ok := g.data_shared[identity]; ok do return object(ct, tprintf(", .f_length = %d, .cap = %d, .items = %s", len(v.items), len(v.items), name), {kind = .List, count = len(v.items), value = {name = name}})
		}
		id := content_id("items", identity)
		if g.sharing_data do g.data_shared[strings.clone(identity)] = aprintf("items_%d", id)
		initial := len(v.items) > 0 ? tprintf(" = {{%s}}", strings.to_string(b)) : ""
		sbprintf(&g.protos, "static %s items_%d[%d]%s;\n", ctype(item).name, id, max(len(v.items), 1), initial)
		name := aprintf("items_%d", id)
		lab_const_note(&g, {name = name, kind = .Items, ct = ctype(item), items = items})
		return object(ct, tprintf(", .f_length = %d, .cap = %d, .items = items_%d", len(v.items), len(v.items), id), {kind = .List, count = len(v.items), value = {name = name}})
	case Record_Lit:
		res := e.res.(Res_Record)
		// One the checker made as a constant, as an `@` path, is one object wherever it's written, and what's in it is shared with any the same,
		// since none of it can change: see `gen_record`.
		key := ""
		saved_sharing := g.sharing_data
		if v.constant && resolved_data(e) {
			key = constant_record_key(t, e)
			if name, ok := g.constants_laid_out[key]; ok do return name, lab_const_leaf(name)
			g.sharing_data = true
		}
		declared := res.variant >= 0 ? res.info.variants[res.variant].fields : res.info.fields
		b := strings.builder_make(context.temp_allocator)
		parts := make([dynamic]Lab_Const_Part, 0, len(v.fields))
		for field in v.fields {
			for f, i in declared {
				if f.name != field.name do continue
				text, part := constant_made(field.value, subst(f.type, t.info.params, t.args))
				append(&parts, Lab_Const_Part{i, part})
				sbprintf(&b, ".%s = %s, ", c_field(f.name), text)
			}
		}
		name: string
		made: Lab_Const
		if res.variant >= 0 do name, made = variant_of(t, ct, res.variant, strings.to_string(b), parts[:])
		else do name, made = object(ct, tprintf(", %s", strings.to_string(b)), {kind = .Record, value = {parts = parts[:]}})
		g.sharing_data = saved_sharing
		if key != "" do g.constants_laid_out[strings.clone(key)] = name
		return name, made
	case Call:
		#partial switch res in e.res {
		case Res_Variant_Call:
			b := strings.builder_make(context.temp_allocator)
			parts := make([]Lab_Const_Part, len(res.slots))
			for slot, i in res.slots {
				text, part := constant_made(slot, subst(res.info.variants[res.index].payload[i], t.info.params, t.args))
				parts[i] = {i, part}
				sbprintf(&b, ".sl_p%d = %s, ", i, text)
			}
			return variant_of(t, ct, res.index, strings.to_string(b), parts)
		case Res_Conversion:
			return constant_made(v.args[0].value, canon(v.args[0].value.type))
		}
	case Ident, Field_Expr, Dot_Name:
		if held, is_field := e.v.(Field_Expr); is_field && is_held_read(e) do return constant_made(held.base, canon(held.base.type))
		#partial switch res in e.res {
		case Res_Const:
			if !ct.heap do return constant_made(res.binding.const_value, t)
			name := constant_value(res.binding)
			return name, lab_const_leaf(name)
		case Res_Unit:
			if is_by_value_union(res.info) do return aprintf("{{.tag = %d}}", res.index), {kind = .Union, index = res.index}
			name := gen_unit(e)
			return name, lab_const_leaf(name)
		}
	}
	text := gen_expr(e)
	return text, lab_const_leaf(text)
}

// A top-level function used as a value: a closure with nothing captured, shared by everyone who uses it.
@(private = "file")
fn_value_closure :: proc(e: ^Expr, res: Res_Fn) -> (value: string) {
	defer if lab_enabled && !g.no_text && gf.fc != nil && lab_closure_type(mono(e.type)) do gf.fc.lab_thunks[e] = value
	if res.f.decl.is_extern do return extern_value_closure(res.f)
	note_zstd_level_value(res.f)
	to := make([]^Type, len(res.to))
	for t, i in res.to do to[i] = mono(t)
	widen_handed(to, res.asks)
	inst := instance(res.f, res.from, to)
	if name, ok := g.thunks[inst.name]; ok do return name
	id := stable_id(tprintf("closure %s", inst.name))
	b := strings.builder_make(context.temp_allocator)
	sbprintf(&b, "static %s closure_%d(SlClosure *self", ctype(inst.ret).name, id)
	args := strings.builder_make(context.temp_allocator)
	by_pointer := closure_takes_pointer(inst.params)
	for t, i in inst.params {
		sbprintf(&b, by_pointer[i] ? ", const %s *sl_a%d" : ", %s sl_a%d", ctype(t).name, i)
		if i > 0 do strings.write_string(&args, ", ")
		sbprintf(&args, by_pointer[i] ? "*sl_a%d" : "sl_a%d", i)
	}
	strings.write_string(&b, ")")
	// Declared with its parameters, as `()` would conflict with a `bool` one, which C promotes in a call through an unprototyped name.
	signature := strings.clone(strings.to_string(b), context.temp_allocator)
	sbprintf(&b, " {{ return %s(%s); }}\n", inst.name, strings.to_string(args))
	start := strings.builder_len(g.funcs)
	strings.write_string(&g.funcs, strings.to_string(b))
	if made := lab_con_value_thunk(&g, inst, id, by_pointer); made != nil do lab_con_cut(start, made.name, made)
	sbprintf(&g.protos, "%s;\nstatic SlClosure closure_obj_%d = {{%s, (void *)closure_%d}};\n", signature, id, IMMORTAL_HEADER, id)
	lab_const_note(&g, {name = aprintf("closure_obj_%d", id), kind = .Function, value = {name = aprintf("closure_%d", id)}})
	name := aprintf("(&closure_obj_%d)", id)
	g.thunks[inst.name] = name
	return name
}

// A C function used as a value: a closure whose body is the call, with what `gen_extern_call` does to get there and back, so a `blocking`
// one still goes to the pool. A closure owns what it's given, so it releases that after the call.
@(private = "file")
extern_value_closure :: proc(f: ^Fn_Info) -> string {
	key := tprintf("extern %s", c_fn_name(f))
	if name, ok := g.thunks[key]; ok do return name
	id := stable_id(key)
	ret := canon(f.ret)
	ret_ct := ctype(ret)
	ctx := Fn_Ctx {
		ret  = ret,
		name = aprintf("closure_%d", id),
	}
	ctx.b = strings.builder_make()
	saved := gf.fc
	gf.fc = &ctx
	push_frame()
	signature := strings.builder_make(context.temp_allocator)
	sbprintf(&signature, "static %s closure_%d(SlClosure *self", ret_ct.name, id)
	values := make([]string, len(f.params), context.temp_allocator)
	param_types := make([]^Type, len(f.params), context.temp_allocator)
	for p, i in f.params do param_types[i] = canon(p.type)
	by_pointer := closure_takes_pointer(param_types)
	for p, i in f.params {
		ct := ctype(param_types[i])
		values[i] = aprintf("sl_a%d", i)
		if by_pointer[i] {
			sbprintf(&signature, ", const %s *sl_p%d", ct.name, i)
			w("%s sl_a%d = *sl_p%d;", ct.name, i, i)
		} else {
			sbprintf(&signature, ", %s sl_a%d", ct.name, i)
		}
		append(&top_frame().locals, Local{values[i], ct})
	}
	strings.write_string(&signature, ")")
	result := extern_call(f, values, gf.at != nil ? gf.at.pos : f.decl.pos)
	if ret.kind != .Void do take(result)
	pop_frame()
	if ret.kind != .Void do w("return %s;", result)
	gf.fc = saved
	write_function(strings.to_string(signature), &ctx, {})
	sbprintf(&g.protos, "%s;\nstatic SlClosure closure_obj_%d = {{%s, (void *)closure_%d}};\n", strings.to_string(signature), id, IMMORTAL_HEADER, id)
	lab_const_note(&g, {name = aprintf("closure_obj_%d", id), kind = .Function, value = {name = aprintf("closure_%d", id)}})
	name := aprintf("(&closure_obj_%d)", id)
	g.thunks[key] = name
	return name
}

// A variant with nothing in it. Heap unions share one immortal object per variant.
@(private = "file")
gen_unit :: proc(e: ^Expr) -> string {
	res, ok := e.res.(Res_Unit)
	if !ok {
		unsupported(e.pos, e.end, "this value")
		return "0"
	}
	// ctype interns (or copies) the shape. None is a common default,
	// repeated at each call in every pass.
	buf: [4]^Type
	args := len(res.args) <= len(buf) ? buf[:len(res.args)] : make([]^Type, len(res.args), context.temp_allocator)
	for a, i in res.args do args[i] = mono(a)
	t := Type{kind = .Named, info = res.info, args = args}
	ct := ctype(&t)
	if discard_temps() do return "unit"
	if is_by_value_union(res.info) {
		value := aprintf("((%s){{.tag = %d}})", ct.name, res.index)
		return value
	}
	return unit_object(ct, res.index)
}

// The one immortal object of a heap union's variant that holds nothing. A union that's all such variants is never counted (see `is_enum`), so
// each of its values has to be one of these, however it's written: `.Red`, `Color.Red {}` or `color with {}`.
unit_object :: proc(ct: ^C_Type, index: int) -> string {
	key := tprintf("%s.%d", ct.key, index)
	if name, exists := g.units[key]; exists do return name
	name := aprintf("(&unit_%d_%d)", ct.id, index)
	struct_name := strings.trim_suffix(ct.name, " *")
	sbprintf(&g.protos, "static %s unit_%s = {{%s, .tag = %d}};\n", struct_name, name[7:len(name) - 1], IMMORTAL_HEADER, index)
	lab_const_note(&g, {name = name[2:len(name)-1], kind = .Variant, ct = ct, value = {index = index}})
	// Only an all-empty heap union is uncounted. A unit of a mixed union
	// still needs the full C object including space for its largest arm.
	if g.lab_split_size > 0 && ct.heap && !ct.rc && !ct.root {
		symbol := name[2:len(name)-1]
		g.lab_unit_ids[symbol] = len(g.lab_units)
		append(&g.lab_units, Lab_Unit{name = symbol, tag = index})
	}
	g.units[strings.clone(key)] = name
	return name
}

Lab_Unit :: struct {
	name, entry: string,
	tag: int,
}

// Share the address between ordinary C and all backends. Neither the
// spelling of a call alone nor a zero-argument constructor proves layout.
lab_native_enum :: proc(call: ^Lab_Call) -> bool {
	if call.deferred || call.no_release || !strings.has_prefix(call.instance, "fn_unit_") do return false
	shape, ok := g.lab_shapes[call.instance]
	if !ok || shape.op != .Unit || !lab_enum(shape.type) do return false
	t := prune(shape.type)
	ct := ctype(t)
	if call.result != .Obj || len(call.params) != 0 || len(call.takes) != 0 || len(call.records) != 1 ||
	   call.records[0] != lab_layout_id(ct.id) || shape.index < 0 || shape.index >= len(t.info.variants) {
		return false
	}
	name := unit_object(ct, shape.index)
	index, found := g.lab_unit_ids[name[2:len(name)-1]]
	if !found || g.lab_units[index].entry != "" do return false
	g.lab_units[index].entry = call.symbol
	return true
}

@(private = "file")
gen_string :: proc(e: ^Expr, v: String_Lit) -> string {
	reuse := g.reuse_text
	g.reuse_text = false
	if len(v.parts) == 0 do return string_literal(v.segments[0])
	if known, is_known := names_only(v); is_known {
		if lab_enabled && !g.no_text do gf.fc.lab_names[e] = strings.clone(known)
		return string_literal(known)
	}
	if !reuse {
		if call, shown := shown_by_call(e, v); shown {
			if lab_enabled && !g.no_text do gf.fc.lab_shown[e] = call
			return gen_expr(call)
		}
	}
	b := local_name("b")
	start := strings.builder_len(gf.fc.b)
	w("SlBuilder %s;", b)
	if reuse {
		place := gf.fc.names[v.parts[0].res.(Res_Local).binding]
		w("sl_b_adopt(&%s, %s);", b, place)
		w("%s = NULL;", place)
	} else {
		w("sl_b_init(&%s);", b)
	}
	pend(b, &builder_ct)
	for segment, i in v.segments {
		if len(segment) > 0 {
			start = strings.builder_len(gf.fc.b)
			w("sl_b_bytes(&%s, %s, %d);", b, c_string(segment), len(segment))
		}
		if i >= len(v.parts) || (reuse && i == 0) do continue
		part := v.parts[i]
		value := borrow(part)
		start = strings.builder_len(gf.fc.b)
		w("%s", interpolate_call(mono(part.type), tprintf("&%s", b), value))
		if lab_enabled && !g.no_text && (canon(mono(part.type)).kind != .Prim || is_decimal(mono(part.type)) ||
		   gf.emitting != nil && gf.emitting.f.name == "$number" && lab_number_prim(mono(part.type))) {
			gf.fc.lab_parts[part] = true
		}
		if canon(mono(part.type)).kind != .Prim do emit_unwind_check() // a `toString` may be in there, at any depth
	}
	take(b)
	start = strings.builder_len(gf.fc.b)
	name := new_temp(ctype(t_string), tprintf("sl_b_finish(&%s)", b))
	return name
}

// `nameOf<T>()`, which is text known once `T` is, so it's never called: see `finish_call`.
is_name_of :: proc(f: ^Fn_Info) -> bool {
	return f != nil && f.owner == nil && f.pkg == c.prelude && f.name == "nameOf" && f.decl.body == nil
}

// Text made of nothing but names, as `"${nameOf<http.Request>()}Problem"`, which is known when the program is compiled, so it's a literal.
@(private = "file")
names_only :: proc(v: String_Lit) -> (string, bool) {
	b := strings.builder_make(context.temp_allocator)
	for segment, i in v.segments {
		strings.write_string(&b, segment)
		if i >= len(v.parts) do continue
		res, is_call := v.parts[i].res.(Res_Call)
		if !is_call || !is_name_of(res.f) do return "", false
		strings.write_string(&b, described_name(canon(mono(res.to[0]))))
	}
	return strings.to_string(b), true
}

// `"${value}"`, all of the text, of a value with a `toString` of its own, is what that gives: the call, as `value.toString()`, with nothing
// built around it.
shown_by_call :: proc(e: ^Expr, v: String_Lit, inside := false, through_distinct := false) -> (^Expr, bool) {
	if len(v.parts) != 1 || v.segments[0] != "" || v.segments[1] != "" do return nil, false
	part := v.parts[0]
	t := canon(mono(part.type))
	if g.ir_only != nil && t.kind == .Variant do t = parent_of(t)
	if through_distinct do t = shown_as(t, inside)
	if t.kind != .Named do return nil, false
	if !through_distinct && shown_as(t, inside) != t do return nil, false
	f := show_method(t, inside)
	if f == nil || f.owner == nil || f.owner != t.info do return nil, false
	from, to: []^Type
	if len(f.owner.params) > 0 {
		owner := own_params(f)
		from = slice.concatenate([][]^Type{owner, f.tparams})
		mine := make([]^Type, len(f.tparams))
		for p, i in f.tparams {
			at, refines := slice.linear_search(owner, p)
			if !refines || at >= len(t.args) do return nil, false
			mine[i] = t.args[at]
		}
		to = slice.concatenate([][]^Type{t.args, mine})
	} else if len(f.tparams) > 0 {
		return nil, false
	}
	callee := new(Expr)
	callee.pos, callee.end = part.pos, part.end
	callee.v = Field_Expr{base = part, name = f.name, name_pos = part.pos, name_end = part.end}
	call := new(Expr)
	call.pos, call.end, call.type = e.pos, e.end, e.type
	call.v = Call{callee = callee}
	call.res = res_call_with(f, from, to, make([]^Expr, len(f.params)), part, 0)
	return call, true
}

@(private = "file")
gen_list :: proc(e: ^Expr, v: List_Lit) -> string {
	t := canon(mono(e.type))
	ct := ctype(t)
	item := t.args[0]
	values := make([dynamic]string, context.temp_allocator)
	for value in v.items do append(&values, value_as(value, item))
	name := new_temp(ct, tprintf("list_new_%d(%d)", ct.id, len(v.items)))
	for value in values {
		take(value)
		w("list_push_%d(%s, %s);", ct.id, name, value)
	}
	return name
}

@(private = "file")
gen_field :: proc(e: ^Expr, v: Field_Expr) -> string {
	switch res in e.res {
	case Res_Unit:
		return gen_unit(e)
	case Res_Fn:
		return fn_value_closure(e, res)
	case Res_Const:
		// A C constant is C's name where it's used, so a variable is read each time.
		if res.binding.at_start != nil && res.binding.at_start.extern_const != nil do return gen_expr(res.binding.at_start.value)
		if res.binding.at_start != nil do return started_let(res.binding)
		return constant_value(res.binding)
	case Res_Local, Res_Call, Res_Variant_Call, Res_Conversion, Res_Value_Call, Res_Record, Res_Lambda:
	}
	base_type := canon(mono(v.base.type))
	// A type of one value is what it holds in memory, so `id.value` is `id`, as `int(id)` was.
	if reads_held(base_type, v.name) do return gen_expr(v.base)
	if base_type.kind == .Named && base_type.info == option_info && (field_optional(v) || chain_is_optional(v.base)) {
		// `a?.b`: empty stays empty, and otherwise it's the field, wrapped unless it's already optional.
		base := borrow(v.base)
		ct := ctype(mono(e.type))
		result := local_name("t")
		w("%s %s = {{.tag = 1}};", ct.name, result)
		inner_type := canon(base_type.args[0])
		field, _ := find_field(inner_type, v.name)
		place := field_place(tprintf("%s.as.v_f_Some.sl_p0", base), inner_type, v.name, e.pos)
		field_ct := ctype(field.type)
		w("if (%s.tag == 0) {{", base)
		if field_ct == ct {
			w("%s = %s;", result, place)
		} else {
			w("%s.tag = 0;", result)
			w("%s.as.v_f_Some.sl_p0 = %s;", result, place)
		}
		if r := retain_of(ct, result); r != "" do w("%s", r)
		w("}}")
		pend(result, ct)
		return result
	}
	ct := ctype(mono(e.type))
	base := borrow(v.base)
	place := field_place(base, base_type, v.name, e.pos)
	return new_owned_copy(ct, place)
}

@(private = "file")
gen_args :: proc(slots: []^Expr, params: []^Type, defaults: ^Fn_Decl) -> []string {
	values := make([]string, len(slots))
	for slot, i in slots {
		switch {
		case slot != nil:
			values[i] = value_as(slot, params[i])
		case defaults != nil && defaults.args[i].default != nil:
			values[i] = value_as(defaults.args[i].default, params[i])
		case:
			values[i] = "0"
		}
	}
	return values
}

@(private = "file")
concrete_all :: proc(types: []^Type) -> []^Type {
	out := make([]^Type, len(types))
	for t, i in types do out[i] = mono(t)
	return out
}

@(private = "file")
gen_call :: proc(e: ^Expr, v: Call) -> string {
	switch res in e.res {
	case Res_Call:
		if made, ok := gen_expected(res); ok do return made
		if res.f.pkg == c.prelude && res.f.owner == nil && res.f.name == "callerName" && res.f.decl.body == nil do return string_literal(callers_name())
		return gen_fn_call(e, v, res)
	case Res_Variant_Call:
		return gen_variant_call(e, res)
	case Res_Conversion:
		return gen_conversion(e, v, res)
	case Res_Value_Call:
		return gen_value_call(e, v, res)
	case Res_Local, Res_Const, Res_Fn, Res_Unit, Res_Record, Res_Lambda:
	}
	unsupported(e.pos, e.end, "this call")
	return "0"
}

// What `callerName()` says where it's written: the named function around the C being written, as a person calls it, or the test.
@(private = "file")
callers_name :: proc() -> string {
	for fc := gf.fc; fc != nil; fc = fc.parent {
		if fc.test_name != "" do return fc.test_name
		f := fc.fn_info
		if f == nil do continue
		name := f.owner != nil ? tprintf("%s.%s", f.owner.name, f.name) : f.name
		if f.pkg == nil || f.pkg == c.root || f.pkg == c.prelude || f.pkg.name == "" do return name
		return tprintf("%s.%s", f.pkg.name, name)
	}
	return ""
}

// `Age(n).expect("why")` and `Span { from: a, to: b }.expect("why")`: the value made with its rule asked and a panic if it breaks it, as
// making one did before a rule gave a `Result`, so a program sure of its values is as small and as fast as it was. The panic says what
// `expect` would.
@(private = "file")
gen_expected :: proc(res: Res_Call) -> (string, bool) {
	if res.f.owner != result_info || res.f.name != "expect" || res.receiver == nil do return "", false
	why, found := "", false
	for slot in res.slots {
		if slot == nil || slot == res.receiver do continue
		if lit, is_lit := slot.v.(String_Lit); is_lit && len(lit.parts) == 0 && len(lit.segments) == 1 do why, found = lit.segments[0], true
	}
	result := mono(res.receiver.type)
	if !found || result.kind != .Named || result.info != result_info do return "", false
	made := new_clone(res.receiver^)
	#partial switch &v in made.v {
	case Call:
		if !v.asks do return "", false
		v.asks = false
	case Record_Lit:
		if !v.asks do return "", false
		v.asks = false
	case With_Expr:
		if !v.asks do return "", false
		v.asks = false
	case:
		return "", false
	}
	made.type = result.args[0]
	saved, saved_why := g.expected, g.expected_why
	g.expected, g.expected_why = made, why
	defer g.expected, g.expected_why = saved, saved_why
	value := gen_expr(made)
	// Lowering sees the original Result receiver, not the unwrapped copy.
	if lab_enabled && !g.no_text && gf.fc != nil {
		if site, ok := gf.fc.lab_rules[made]; ok do gf.fc.lab_rules[res.receiver] = site
	}
	return value, true
}

// The place `panic(why, at:)` names: C text, which `at`'s bytes are copied into, up to a length a place has, or where the panic is written
// when `at` is `None`.
@(private = "file")
place_given :: proc(at: ^Expr, t: ^Type, here: string) -> string {
	ct := ctype(t)
	value := value_as(at, t)
	take(value)
	given, text := local_name("p"), local_name("p")
	w("%s %s = %s;", ct.name, given, value)
	w("char %s[1024] = \"\";", text)
	w("if (%s.tag == 0) {{ size_t n = (size_t)%s.as.v_f_Some.sl_p0->len; if (n >= sizeof %s) n = sizeof %s - 1; memcpy(%s, %s.as.v_f_Some.sl_p0->bytes, n); %s[n] = 0; }}", given, given, text, text, text, given, text)
	at := local_name("p")
	w("const char *%s = %s.tag == 0 ? %s : %s;", at, given, text, here)
	if r := release_of(ct, given); r != "" do w("%s", r)
	return at
}

@(private = "file")
gen_fn_call :: proc(e: ^Expr, v: Call, res: Res_Call) -> string {
	res := res
	f := res.f
	reuse, reuse_when := g.reuse_field, g.reuse_when
	g.reuse_field, g.reuse_when = "", ""
	note_zstd_level(res)
	// A `snapshot` that differs has said so by the time it's back, and what's left is what a failed `assert` does there.
	if f.owner == nil && f.name == "snapshot" && f.pkg == c.prelude && !g.in_snapshot {
		g.in_snapshot = true
		call := gen_fn_call(e, v, res)
		g.in_snapshot = false
		w("%s;", call)
		w("if (sl_snapshot_differs) {{")
		w("sl_snapshot_differs = false;")
		if gf.fc.in_test {
			emit_unwind_all()
			w("return false;")
		} else if g.tasks {
			w(g.testing ? "sl_panic_quiet(%s, \"a snapshot differs\");" : "sl_panic(%s, \"a snapshot differs\");", where_text(e.pos))
			emit_unwind_check()
		} else {
			emit_unwind_all()
			w("exit(101);")
		}
		w("}}")
		return "0"
	}
	// What `any` makes is said, when a test fails, by the name it's bound to, or as the call is written.
	if f.owner == nil && f.name == "any" && f.pkg == c.prelude {
		label := g.let_named.value == e && g.let_named.name != "_" ? g.let_named.name : ""
		if label == "" && e.pos.offset < e.end && e.end <= len(gf.file.text) do label = gf.file.text[e.pos.offset:e.end]
		w("sl_any_called_as = %s;", c_string(label))
	}
	if f.owner == nil && f.decl.body == nil {
		switch f.name {
		case "bench":
			if f.pkg == c.prelude do g.benched = true
		case "panic":
			value := value_as(res.slots[0], t_string)
			take(value)
			at := where_text(e.pos)
			if len(res.slots) > 1 && res.slots[1] != nil do at = place_given(res.slots[1], canon(f.params[1].type), at)
			w("sl_panic_string(%s, %s);", at, value)
			emit_unwind_check()
			return "0"
		case "panicAtCaller":
			if f.pkg != c.prelude do break
			value := value_as(res.slots[0], t_string)
			take(value)
			// The checker let it be called only where the function is marked, which keeps its caller's place from the start.
			w("sl_panic_string(%s, %s);", gf.fc.callers_place ? "sl_at" : where_text(e.pos), value)
			emit_unwind_check()
			return "0"
		case "callerPlace":
			if f.pkg != c.prelude do break
			at := gf.fc.callers_place ? "sl_at" : where_text(e.pos)
			return new_temp(ctype(t_string), tprintf("sl_string_copy(%s, (int64_t)strlen(%s))", at, at))
		case "$embed":
			// Only ever written by the compiler, with both written out: see embedded.odin.
			path, _ := res.slots[0].v.(String_Lit)
			hash, _ := res.slots[1].v.(String_Lit)
			if hash.segments[0] == EMPTY_FILE_HASH do return string_literal("")
			name := aprintf("sl_embed_%s", hash.segments[0])
			if name not_in g.embeds {
				g.embeds[name] = strings.clone(path.segments[0])
				sbprintf(&g.protos, "extern SlString %s;\n", name)
			}
			return tprintf("(&%s)", name)
		}
	}

	if f.decl.is_extern do return gen_extern_call(e, res)
	// `build.files`, as the files it was given: see embedded.odin.
	if call_made(v) != nil do return gen_expr(call_made(v))

	to := concrete_all(res.to)
	widen_handed(to, res.asks)
	// A template's call is to what it's made into for these types, before anything asks what that lends.
	if f.decl.reads_types && f.specialization == nil {
		f = specialized(f, to, e)
		res = res_call_clone(res)
		res.f = f
		res_call_generics(res, made_from(f), res.to)
	}
	callee, _ := v.callee.v.(Field_Expr)
	// What it's given that can't be what it is here was said when this instance was come to: see `check_instance`.
	// `a?.method()`: the call only happens if there's a value.
	if res.receiver != nil {
		base_type := canon(mono(res.receiver.type))
		// A method of the optional itself takes all of it: that's how `a?.toString()` works.
		if base_type.kind == .Named && base_type.info == option_info && f.owner != option_info && (field_optional(callee) || chain_is_optional(res.receiver)) {
			base := borrow(res.receiver)
			ct := ctype(mono(e.type))
			result := local_name("t")
			// `a?.doIt()` with nothing to return is `void` either way, not an optional to start empty.
			if canon(mono(e.type)).kind == .Void do w("%s %s = 0;", ct.name, result)
			else do w("%s %s = {{.tag = 1}};", ct.name, result)
			w("if (%s.tag == 0) {{", base)
			push_frame()
			inner := canon(base_type.args[0])
			inner_ct := ctype(inner)
			receiver := new_owned_copy(inner_ct, tprintf("%s.as.v_f_Some.sl_p0", base))
			value := finish_call(e, res, f, to, receiver, "")
			ret_type := canon_in(f.ret, res.from, to)
			if canon(mono(e.type)).kind == .Void {
				// `a?.doIt()` with nothing to return.
			} else if ctype(ret_type) == ct {
				take(value)
				w("%s = %s;", result, value)
			} else {
				take(value)
				w("%s.tag = 0;", result)
				w("%s.as.v_f_Some.sl_p0 = %s;", result, value)
			}
			pop_frame()
			w("}}")
			pend(result, ct)
			return result
		}
	}

	receiver := ""
	if res.receiver != nil && !lends_in_place(v, res, 0) do receiver = gen_expr(res.receiver)
	return finish_call(e, res, f, to, receiver, reuse, reuse_when)
}

// Calling C: strings are lent for the call and copied on the way back, and NULL becomes `None`. `Bytes` are lent as an `SlBytes`, and come
// back in room C got from `sl_bytes_alloc`, which becomes the `Bytes` without a copy. C never holds anything Sloppy owns, so a value's reference
// is released at the end of the statement as usual, which for a `blocking` call is after the pool is done with it.
//
// A library written against the scheduler is different: its strings are `SlString *`, lent going in and owned coming out, so text
// with NUL bytes survives and nothing has to be measured or copied. A program's own C sees a C string, so one with a NUL in it panics
// rather than letting C act on part of it. The libraries here decide that for themselves.
@(private = "file")
gen_extern_call :: proc(e: ^Expr, res: Res_Call) -> string {
	f := res.f
	if closes_handle(f) {
		if lab_enabled && !g.no_text && gf.fc != nil do gf.fc.lab_extern_names[e] = c_fn_name(f)
		note_extern(f)
		return extern_close(f, borrow(res.slots[0]), e.pos)
	}
	values := make([]string, len(res.slots), context.temp_allocator)
	for slot, i in res.slots {
		type := canon(f.params[i].type)
		// A handle is only lent to C, so it's only read here, without a reference of its own.
		values[i] = is_handle(type) && is_handle(slot.type) ? borrow(slot) : value_as(slot, type)
	}
	value := extern_call(f, values, e.pos)
	if lab_enabled && !g.no_text && gf.fc != nil do gf.fc.lab_extern_names[e] = c_fn_name(f)
	return value
}

closes_handle :: proc(f: ^Fn_Info) -> bool {
	return len(f.params) == 1 && is_handle(f.params[0].type) && canon(f.params[0].type).info.drops == f
}

// A handle's drop, called by hand: close once, leaving nothing for the last release to do.
@(private = "file")
extern_close :: proc(f: ^Fn_Info, value: string, pos: Pos) -> string {
	ret := canon(f.ret)
	if ret.kind == .Void {
		w("if (%s->handle) {{ %s(%s->handle); %s->handle = NULL; }}", value, c_fn_name(f), value, value)
		return "0"
	}
	// A numeric close returns zero if the handle was already closed.
	c_type := f.decl.c_sig != nil && f.decl.c_sig.ret_c_type != "" ? f.decl.c_sig.ret_c_type : ctype(ret).name
	r := local_name("r")
	w("%s %s = 0;", c_type, r)
	w("if (%s->handle) {{ %s = %s(%s->handle); %s->handle = NULL; }}", value, r, c_fn_name(f), value, value)
	if f.decl.c_sig == nil || f.decl.c_sig.ret_c_type == "" do return r
	return c_number_back(r, c_type, tprintf("`%s` returned it as a C `%s`", f.name, c_type), pos)
}

// What a call to this C function needs linked and started, and its library, if it's one of ours.
@(private = "file")
note_extern :: proc(f: ^Fn_Info) -> ^Library {
	lib := find_library(f.library)
	if lib != nil do g.libraries_reached[lib.name] = true
	if d := f.decl; d != nil && d.c_sig != nil && d.c_sig.checked && f.pkg != nil && is_compilers_own(f.pkg) && !g.checks_noted[d] {
		g.checks_noted[d] = true
		append(&g.checks_reached, f)
	}
	if lib != nil && lib.on_tasks do g.needs_tasks = true
	if f.name == TLS_ENTRY do g.needs_tls = true
	if f.name == FETCH_TLS_ENTRY do g.needs_fetch_tls = true
	if f.name == NET_TLS_ENTRY do g.needs_net_tls = true
	if f.name == HTTP_H2_ENTRY || f.name == HTTP_H2_TRAIL do g.needs_http_h2 = true
	if f.name == FETCH_H2_ENTRY do g.needs_fetch_h2 = true
	if f.library == CRYPTO_ARGON2_LIB.name && strings.has_prefix(c_fn_name(f), CRYPTO_ARGON2_PREFIX) do g.needs_argon2 = true
	else if f.library == CRYPTO_OPENSSL_LIB.name && strings.has_prefix(c_fn_name(f), CRYPTO_OPENSSL_PREFIX) do g.needs_openssl_crypto = true
	if f.library == ZSTD_ENC_LIB.name && strings.has_prefix(c_fn_name(f), ZSTD_ENC_PREFIX) do g.needs_zstd_encoder = true
	return lib
}

// `Bytes` or `Bytes?`, which C that isn't the runtime's own is given and gives back as an `SlBytes`.
is_c_bytes :: proc(t: ^Type) -> bool {
	t := canon(t)
	if t.kind == .Named && t.info == option_info do t = canon(t.args[0])
	return t.kind == .Named && t.info == bytes_info
}

// The call itself, from values already worked out in Sloppy's form, which this converts for C and back. `pos` is where a panic says it was.
@(private = "file")
extern_call :: proc(f: ^Fn_Info, values: []string, pos: Pos) -> string {
	lib := note_extern(f)
	runtime := (lib != nil && (lib.on_tasks || lib.lends_strings)) || f.library == "prelude" // the prelude's C is the runtime's own
	nul_panic := tprintf("sl_panic(%s, \"a string with a NUL byte in it was lent to `%s`, and C would only see the part before it\");", where_text(pos), f.name)
	args := make([dynamic]string, context.temp_allocator)
	arg_types := make([dynamic]string, context.temp_allocator) // what each is in C, for a call on the pool
	sig := f.decl.c_sig
	if sig == nil {
		for value, i in values do extern_lend(f, canon(f.params[i].type), value, runtime, nul_panic, pos, &args, &arg_types)
		return extern_returned(f, canon(f.ret), args[:], arg_types[:], runtime, pos)
	}
	// Each parameter C takes, where `values` has only what the caller passed: see `Extern_Sig`.
	slots := make([dynamic]string, context.temp_allocator) // each `out` and `inout`, where C leaves it
	slot_of := make([dynamic]int, context.temp_allocator)
	held := make([dynamic]string, context.temp_allocator) // for each slot, the handle made of it as soon as C returns, or nothing
	after := strings.builder_make(context.temp_allocator)
	for x, i in sig.params {
		type := canon(x.resolved)
		value := x.arg >= 0 ? values[x.arg] : ""
		c_type := x.c_type != "" ? x.c_type : ctype(type).name
		what := tprintf("`%s` of `%s`, which is a C `%s`", x.name, f.name, c_type)
		is_length := x.length_of.text != ""
		if is_length do value = x.source >= 0 ? tprintf("%s->len", values[sig.params[x.source].arg]) : "0"
		switch {
		case x.pointer && c_struct_of(type) != nil:
			// A copy's address, for C to read. What C writes there is lost: an `inout` is what comes back.
			in_c := c_struct_of(type)
			made := local_name("s")
			w("%s %s = {{0}};", in_c.c_name, made)
			struct_into(type, value, made, f.name, pos)
			append(&args, tprintf("&%s", made))
			append(&arg_types, tprintf("%s *", in_c.c_name))
		case (x.kind == .Out || x.kind == .Inout) && c_struct_of(type) != nil:
			in_c := c_struct_of(type)
			slot := local_name("o")
			w("%s %s = {{0}};", in_c.c_name, slot)
			if x.kind == .Inout do struct_into(type, value, slot, f.name, pos)
			append(&slots, slot)
			append(&slot_of, i)
			append(&held, "")
			append(&args, tprintf("&%s", slot))
			append(&arg_types, tprintf("%s *", in_c.c_name))
		case x.pointer:
			// The bytes alone, as C's own functions take them. A `MutBytes` has room for as many as it holds, and C is trusted to write no more.
			// On the pool, C writes there while other tasks run. None of them can have it, as what can change never goes from one task to another.
			append(&args, tprintf("(void *)%s->bytes", value))
			append(&arg_types, "void *")
		case x.kind == .Out || x.kind == .Inout:
			// Room on this function's stack, which is the task's own, so the pool can write there while the task is parked.
			if type.kind == .Named && type.info == option_info do type = canon(type.args[0])
			if type.kind == .Named do c_type = opaque_spelling(type.info)
			start := "0"
			if x.kind == .Inout do start = x.c_type != "" || is_length ? c_number_into(value, c_type, what, pos) : value
			slot := local_name("o")
			append(&slots, slot)
			append(&slot_of, i)
			if type.kind == .Prim && type.prim == .String {
				// C leaves a pointer to a string, which is copied once it returns: one of its own, through a `const char **`, or one it
				// made for the caller, through a `char **`, which `frees` says. The slot is of that type, so C can't be writing anything else there.
				pointee := x.frees.text != "" ? "char *" : "const char *"
				w("%s%s = NULL;", pointee, slot)
				if x.frees_fn != nil && f.decl.is_blocking && g.tasks {
					note_extern(x.frees_fn)
					sbprintf(&after, "if (sl_unwinding && %s) %s((void *)%s);\n", slot, c_fn_name(x.frees_fn), slot)
				}
				append(&held, "")
				append(&args, tprintf("&%s", slot))
				append(&arg_types, tprintf("%s*", pointee))
				continue
			}
			w("%s %s = %s;", c_type, slot, start)
			if is_handle(type) {
				// Held as soon as C returns, before anything can unwind the task, so what C made is dropped even then.
				// Its place in what comes back, which is where its type is a `T?`.
				came := sig.ret != nil ? 1 : 0
				for other in sig.params do came += other.kind == .Out || other.kind == .Inout ? 1 : 0
				ct := ctype(came == 1 ? canon(f.ret) : canon(canon(f.ret).args[len(slots) - 1 + (sig.ret != nil ? 1 : 0)]))
				some := local_name("t")
				w("%s %s = {{.tag = 1}};", ct.name, some)
				pend(some, ct)
				sbprintf(&after, "if (%s) {{ %s.tag = 0; %s.as.v_f_Some.sl_p0 = sl_alloc(sizeof(SlHandle), %s); %s.as.v_f_Some.sl_p0->handle = (void *)%s; }}\n", slot, some, some, drop_of(ctype(type)), some, slot)
				append(&held, some)
			} else {
				append(&held, "")
			}
			append(&args, tprintf("&%s", slot))
			append(&arg_types, tprintf("%s *", c_type))
		case x.c_type != "" || x.kind == .Length:
			append(&args, c_number_into(value, c_type, what, pos))
			append(&arg_types, c_type)
		case:
			extern_lend(f, type, value, runtime, nul_panic, pos, &args, &arg_types)
		}
	}
	// C would write a `long` through a pointer to an `int`, past the end of it, and clang only warns of that, which the build doesn't show. So a
	// slot of the wrong type is an error here, as it is to gcc, and so is one of the other sign. A string that's lent is held to neither, as
	// it's lent to an `unsigned char *` in any other call.
	if len(slots) > 0 {
		for &type, i in arg_types {
			if type != "const char *" do continue
			type = "const void *"
			args[i] = tprintf("(const void *)%s", args[i])
		}
		w("%s", STRICT_POINTERS)
	}
	returned := extern_returned(f, sig.ret_resolved != nil ? canon(sig.ret_resolved) : canon(t_void), args[:], arg_types[:], runtime, pos, strings.trim_suffix(strings.to_string(after), "\n"), len(slots) > 0)
	if len(slots) == 0 do return returned
	w("_Pragma(\"GCC diagnostic pop\")")
	// What C returned and what it left in each slot, in order, as one value or a tuple.
	whole := canon(f.ret)
	parts := make([dynamic]string, context.temp_allocator)
	if sig.ret != nil do append(&parts, returned)
	count := len(slots) + len(parts)
	for slot, i in slots {
		x := sig.params[slot_of[i]]
		part := count == 1 ? whole : canon(whole.args[len(parts)])
		switch {
		case held[i] != "":
			append(&parts, held[i])
		case c_struct_of(part) != nil:
			// An `inout` that lends a buffer gets the same buffer back, from the record that was passed.
			append(&parts, struct_back(part, slot, f.name, pos, x.kind == .Inout && x.arg >= 0 && lends_a_buffer(part) ? values[x.arg] : ""))
		case part.kind == .Named && part.info == option_info:
			inner := canon(part.args[0])
			ct := ctype(part)
			some := local_name("t")
			w("%s %s = {{.tag = %s ? 0 : 1}};", ct.name, some, slot)
			if inner.kind == .Prim {
				w("if (%s) %s.as.v_f_Some.sl_p0 = sl_string_copy_valid(%s, (int64_t)strlen(%s));", slot, some, slot, slot)
				if x.frees_fn != nil {
					note_extern(x.frees_fn)
					w("if (%s) %s((void *)%s);", slot, c_fn_name(x.frees_fn), slot)
				}
			} else {
				w("%s.as.v_f_Some.sl_p0 = (void *)%s;", some, slot)
			}
			pend(some, ct)
			append(&parts, some)
		case x.c_type != "":
			append(&parts, c_number_back(slot, x.c_type, tprintf("`%s` left it in `%s` as a C `%s`", f.name, x.name, x.c_type), pos))
		case:
			append(&parts, slot)
		}
	}
	if count == 1 do return parts[0]
	ct := ctype(whole)
	tuple := new_temp(ct, object_alloc(ct, tprintf("sl_alloc(sizeof(%s), %s)", strings.trim_suffix(ct.name, " *"), drop_of(ct))))
	for part, i in parts {
		take(part)
		w("%s->%s = %s;", tuple, c_field(tprintf("%d", i)), part)
	}
	return tuple
}

// What an `extern` block asks of the C compiler, written before `main` with a `#line` for each declaration, so that what's wrong is reported
// at the declaration's own line. Nothing here is in the program that's built.
//
// A struct is always held to what its copying relies on: that an array has as many as it says, and that a number is of the size and kind
// it says. A `checked` block's are compared exactly too, and so is each of its constants, with a `_Generic`, which is how C compares two types.
// A `_Static_assert` says the declaration is wrong, and a second `_Generic` with nothing for any other type makes the C compiler say what
// type the header gave.
//
// A `checked` function is compared through a call of it, as C has no way to ask for one parameter's type, and comparing a function's whole
// type would need every way of writing every parameter at once. A call is also all that a macro or a function with `...` can be asked. See
// `extern_check`.
//
// A call is held to more than the C compiler holds the rest of the program to, by `#pragma GCC diagnostic`, and what's asked of what it
// gives is asked with less. So each check's call is in one function and the rest in others, and each kind of part is written with every
// check's of its kind, under one setting for them all: see `Extern_Part`. Each part has its declaration's `#line`, so an error is where it
// was, but the errors of declarations that are wrong come in that order: what each drop is, each drop's call, each function's call, and so on.
// Each `error` or `ignored` has clang copy all it knows of every warning, about 56 KB, and a setting for each check was 19 of them:
// `examples/chat`'s C had 1,368, and clang took 179 MB for it, where it took 112 MB without them.
@(private = "file")
extern_checks :: proc(apart: bool) -> string {
	checks: [dynamic]Outside_Check
	add :: proc(checks: ^[dynamic]Outside_Check, pkg: ^Package, d: ^Fn_Decl, apart: bool) {
		if d.c_sig == nil || !d.c_sig.checked || !d.is_extern do return
		append(checks, Outside_Check{pkg = pkg, decl = d, ask = apart ? outside_ask(d) : ""})
	}
	// A user's declaration is checked even when no call reaches it. Keep types
	// and constants in the same list so fallback diagnostics stay in order.
	for pkg in c.packages {
		if pkg.ast == nil || is_compilers_own(pkg) do continue
		for d in pkg.ast.types {
			if d.c_number != "" || d.c_struct != nil || d.kind == .Foreign && d.c_checked && d.drops.text != "" {
				append(&checks, Outside_Check{pkg = pkg, type_decl = d})
			}
		}
		for d in pkg.ast.fns do add(&checks, pkg, d, apart)
	}
	// A library's, the prelude's and SQL's are checked where a program calls them. Its header is there then, and a program doesn't
	// pay for a comparison of what it doesn't use. The compiler's tests call them all between them.
	// A native build asks about most of them without writing them: see `outside_ask`.
	for f in g.checks_reached do add(&checks, f.pkg, f.decl, apart)
	if apart {
		c_layout.outside = checks
		return ""
	}
	return outside_text(checks[:])
}

// A check as one line for lab_outside_settle to answer: the C name, what it can return, what frees something of it, and each parameter after how
// it's probed. These are what `extern_check` writes as C, which is still written for one that isn't plainly right.
Outside_Check :: struct {
	pkg:       ^Package,
	decl:      ^Fn_Decl,
	type_decl: ^Type_Decl,
	ask:       string, // empty for checks only the C compiler can answer
}

@(private = "file")
outside_ask :: proc(d: ^Fn_Decl) -> string {
	sig := d.c_sig
	if sig.is_const do return ""
	// A user can supply C spellings. Keep the query to names, tags and
	// our C number types, with optional const and trailing stars. Besides
	// making a valid parameter, none can contain the query's separators.
	plain :: proc(s: string) -> bool {
		base := strings.trim_prefix(strings.trim_right(s, " *"), "const ")
		if is_c_name(base) || is_c_number_name(base) do return true
		for tag in ([]string{"struct ", "union ", "enum "}) do if strings.has_prefix(base, tag) do return is_c_name(base[len(tag):])
		return false
	}
	name := d.c_name != "" ? d.c_name : d.name
	if !is_c_name(name) do return ""
	frees := make([dynamic]string, context.temp_allocator)
	if sig.frees_fn != nil do append(&frees, c_fn_name(sig.frees_fn))
	for x in sig.params do if x.frees_fn != nil do append(&frees, c_fn_name(x.frees_fn))
	b := strings.builder_make()
	for free in frees do if !is_c_name(free) do return ""
	returns := c_spellings(sig.ret_resolved, sig.ret_c_type, sig.runtime)
	for type in returns do if !plain(type) do return ""
	sbprintf(&b, "?%s\t%s\t%s", name, strings.join(returns, "|", context.temp_allocator), strings.join(frees[:], "|", context.temp_allocator))
	for x in sig.params {
		type, probe := probe_type(sig, x)
		if !plain(type) do return ""
		how: rune
		switch probe {
		case .Typed: how = 'T'
		case .Slot:  how = 'S'
		case .Bytes: how = 'B'
		case .Whole: how = 'W'
		}
		sbprintf(&b, "\t%c%s", how, type)
	}
	return strings.to_string(b)
}

// Those checks as C.
outside_text :: proc(checks: []Outside_Check) -> string {
	if len(checks) == 0 do return ""
	parts: Extern_Parts
	for &part in parts do part = strings.builder_make(context.temp_allocator)
	count := 0
	for it in checks {
		if d := it.type_decl; d != nil {
			extern_number_check(&parts[.Plain], it.pkg, d, &count)
			extern_struct_check(&parts[.Plain], it.pkg, d, &count)
			extern_drop_check(&parts, it.pkg, d, &count)
		} else do extern_check(&parts, it.pkg, it.decl, &count)
	}
	return written_checks(&parts, count)
}

@(private = "file")
written_checks :: proc(written: ^Extern_Parts, count: int) -> string {
	parts := written^
	out := strings.builder_make(context.temp_allocator)
	strings.write_string(&out, strings.to_string(parts[.Plain]))
	has :: proc(parts: ^Extern_Parts, part: Extern_Part) -> bool { return strings.builder_len(parts[part]) > 0 }
	if has(&parts, .Drop_Types) || has(&parts, .Calls) {
		sbprintf(&out, "#pragma GCC diagnostic push\n%s", STRICT_CALL)
		// What a drop is: asked of a call with nothing said of what it's passed, but for a name C doesn't have, which is said here first.
		if has(&parts, .Drop_Types) do sbprintf(&out, "#pragma GCC diagnostic push\n%s#pragma GCC diagnostic error \"-Wimplicit-function-declaration\"\n%s#pragma GCC diagnostic pop\n", QUIET_CALL, strings.to_string(parts[.Drop_Types]))
		// A drop's call, where a name C doesn't have was said already, by what's above. clang says it again in each function, gcc once.
		if has(&parts, .Drop_Calls) do sbprintf(&out, "#pragma GCC diagnostic push\n#pragma GCC diagnostic ignored \"-Wimplicit-function-declaration\"\n%s#pragma GCC diagnostic pop\n", strings.to_string(parts[.Drop_Calls]))
		if has(&parts, .Calls) {
			// A function's call, where a string lent to an `unsigned char *` isn't an error.
			sbprintf(&out, "#pragma GCC diagnostic ignored \"-Wpointer-sign\"\n%s", strings.to_string(parts[.Calls]))
			// And again, with a number's `out` as itself and the rest as `0`, where a pointer to the other sign is an error. A name C doesn't
			// have was said at the first call.
			if has(&parts, .Signs) do sbprintf(&out, "#pragma GCC diagnostic ignored \"-Wimplicit-function-declaration\"\n#pragma GCC diagnostic error \"-Wpointer-sign\"\n%s", strings.to_string(parts[.Signs]))
			sbprintf(&out, "%s%s", QUIET_CALL, strings.to_string(parts[.Returns]))
		}
		strings.write_string(&out, "#pragma GCC diagnostic pop\n")
	}
	if count > 0 do strings.write_string(&out, LINE_RESET)
	return strings.clone(strings.to_string(out))
}

// The parts of the checks, each kind written together, in this order, under one setting of the C compiler's warnings for all of its kind:
// see `extern_checks`, which writes the settings.
@(private = "file")
Extern_Part :: enum {
	Plain, // what needs no setting of its own: numbers, structs and constants
	Drop_Types, // what a drop is, under `QUIET_CALL`, but for a name C doesn't have
	Drop_Calls, // a drop's call, under `STRICT_CALL`, but for a name C doesn't have, which `Drop_Types` said
	Calls, // a function's call, under `STRICT_CALL`
	Signs, // a function's call again, where `-Wpointer-sign` is an error too, and a name C doesn't have isn't, as `Calls` said it
	Returns, // what a function's call gives, under `QUIET_CALL`
}

@(private = "file")
Extern_Parts :: [Extern_Part]strings.Builder

// Where a check's error is reported: the declaration's own line. Not `line_directive`, which keeps what it works out for the whole run of a
// debug build, and a check is written in any build.
@(private = "file")
check_line :: proc(pkg: ^Package, pos: Pos) -> string {
	whole := path_at(pkg.file, pos.offset)
	// One of the compiler's own is named by its file alone, as the error names the function, and a line there moves when anything above it does.
	if is_compilers_own(pkg) do return tprintf("#line 1 %s\n", c_string(whole))
	if !filepath.is_abs(whole) {
		cwd, _ := os.get_working_directory(context.temp_allocator)
		whole, _ = filepath.clean(tprintf("%s/%s", cwd, whole), context.temp_allocator)
	}
	return tprintf("#line %d %s\n", pos.line, c_string(whole))
}

// The same, for a strict build's macro entries: see kit_macro_entries.
extern_check_line :: proc(pkg: ^Package, pos: Pos) -> string {return check_line(pkg, pos)}

// A package the compiler has in it: the prelude, SQL's, or a library's.
@(private = "file")
is_compilers_own :: proc(pkg: ^Package) -> bool {
	return pkg.lib != nil || pkg.file != nil && strings.has_prefix(pkg.file.path, "<")
}

// `type Off = int "off_t"`: that C's type is a whole number, as what's passed and what comes back are converted as one. A name the header
// doesn't have is the C compiler's own error, at the type's line.
@(private = "file")
extern_number_check :: proc(out: ^strings.Builder, pkg: ^Package, d: ^Type_Decl, count: ^int) {
	if d.c_number == "" do return
	strings.write_string(out, check_line(pkg, d.pos))
	why := tprintf("`%s` isn't a whole number in %s, and `%s` is declared as one. A number type here is for a C type that's an integer or an `enum`.", d.c_number, d.c_header, d.name)
	sbprintf(out, "_Static_assert((%s)1.5 == 1, %s);\n", d.c_number, c_string(why))
	count^ += 1
}

// `type Png = "wuffs_png__decoder *" drops free` in a `checked` block that doesn't declare `free`: that C has a function of that name which takes
// one. Nothing else is known of it, so it's asked two ways. Its own type is compared with a function's that takes the type, a pointer to
// `const` of it, or a pointer to `void`, whatever it returns, which is what says so in this compiler's words. Then a call of it with one,
// under `STRICT_CALL`, has the C compiler say what it takes instead. That's in a function of its own, which `extern_checks` writes after
// every drop's first, so this compiler's words come before the C compiler's. A name C doesn't have is the C compiler's error at the first.
// A macro has no type to compare, so one that drops is declared in the block, where a call is all that's asked of it.
@(private = "file")
extern_drop_check :: proc(parts: ^Extern_Parts, pkg: ^Package, d: ^Type_Decl, count: ^int) {
	if d.kind != .Foreign || !d.c_checked || d.drops.text == "" do return
	info := pkg.types[d.name]
	if info == nil || info.type_decl != d || info.drops == nil || !info.drops.decl.drops_only do return
	name := d.drops.text
	spelling := opaque_spelling(info)
	line := check_line(pkg, d.drops.pos)
	id := count^
	count^ += 1
	takes := make([dynamic]string, context.temp_allocator)
	append(&takes, spelling)
	if strings.has_suffix(spelling, "*") && !strings.has_prefix(spelling, "const ") do append(&takes, tprintf("const %s", spelling))
	append(&takes, "void *", "const void *")
	compatible := strings.builder_make(context.temp_allocator)
	for type, i in takes do sbprintf(&compatible, "%s__builtin_types_compatible_p(__typeof__(&%s), sl_extern_returned (*)(%s))", i > 0 ? " || " : "", name, type)
	why := tprintf("`%s` can't drop a `%s`: in %s it isn't a function that takes one `%s` and nothing else. The next error says what it takes.", name, d.name, d.c_header, spelling)
	out := &parts[.Drop_Types]
	sbprintf(out, "%sstatic inline void sl_extern_check_%d(%s sl_a0) {{\n", line, id, spelling)
	sbprintf(out, "%stypedef __typeof__(%s(sl_a0)) sl_extern_returned;\n", line, name)
	sbprintf(out, "%s_Static_assert(%s, %s);\n", line, strings.to_string(compatible), c_string(why))
	// And it returns nothing or a number, as a declared one has to: what it returns is thrown away, so a pointer would be lost.
	why = tprintf("`%s` can't drop a `%s`: in %s it returns something that isn't a number, and what a drop returns is thrown away, so a pointer it returned would never be freed. Write a small C helper that calls it and returns nothing, and name that.", name, d.name, d.c_header)
	sbprintf(out, "%s_Static_assert(_Generic((sl_extern_returned *)0, void *: 1, _Bool *: 1, char *: 1, signed char *: 1, unsigned char *: 1, short *: 1, unsigned short *: 1, int *: 1, unsigned *: 1, long *: 1, unsigned long *: 1, long long *: 1, unsigned long long *: 1, float *: 1, double *: 1, long double *: 1, default: 0), %s);\n", line, c_string(why))
	sbprintf(out, "%s}}\n", line)
	out = &parts[.Drop_Calls]
	sbprintf(out, "%sstatic inline void sl_extern_call_%d(%s sl_a0) {{\n", line, id, spelling)
	sbprintf(out, "%s(void)%s(sl_a0);\n", line, name)
	sbprintf(out, "%s}}\n", line)
}

// A struct's checks. Whatever its block, what copying it a field at a time relies on: that an array has as many as the declaration says, that a
// number is as big as the declaration says and of the same kind, and that C lets the field be assigned. In a `checked` block, also that each
// field is exactly the type it says. A field that isn't there is the C compiler's own error, at the field's line.
@(private = "file")
extern_struct_check :: proc(out: ^strings.Builder, pkg: ^Package, d: ^Type_Decl, count: ^int) {
	in_c := d.c_struct
	if in_c == nil do return
	info := pkg.types[d.name]
	if info == nil || info.type_decl != d do return
	// With `..`, a record holds C's struct whole, so C has to say how big it is. One it only names, as a library's decoder often is, can't be
	// held: `explain_c_errors` says so before the C compiler's "incomplete type", which this asks for at the declaration's line.
	if in_c.rest {
		sbprintf(out, "%senum {{ sl_extern_whole_%d = sizeof(%s) }};\n", check_line(pkg, d.pos), count^, in_c.c_name)
		count^ += 1
		// What's kept whole is copied in and out by value, which is right for a struct, and for a union, whose bytes are all there is to it.
		// `__builtin_classify_type` is gcc's and clang's: 12 for a struct, 13 for a union, and 5 for a pointer, which is what an array is
		// by the time it's a value. A type that's an array of one struct, as GMP's `mpz_t` is, is passed to C as a pointer to it, so a
		// copy of it would be the wrong thing to pass, and C's own "incompatible pointer types" doesn't say why. A number or a pointer
		// kept "whole" is a declaration that names the wrong type. A union can't have fields named, as they'd be written over each other.
		kind := tprintf("__builtin_classify_type(*(%s *)0)", in_c.c_name)
		// A value of an array type is a pointer, so its type isn't the type it was declared with. `explain_c_errors` says what to write
		// before the C compiler's lines, as the calls fail first, with C's own words: see `array_structs` there, which looks for these.
		is_array := tprintf("!__builtin_types_compatible_p(%s, __typeof__(((void)0, *(%s *)0)))", in_c.c_name, in_c.c_name)
		line := check_line(pkg, d.pos)
		why_array := tprintf("%s makes `%s` an array, so `%s` can't keep it whole with `..`.", in_c.header, in_c.c_name, d.name)
		sbprintf(out, "%s_Static_assert(!(%s), %s);\n", line, is_array, c_string(why_array))
		why_kind := tprintf("`%s` isn't a struct in %s, so `%s` can't be one that keeps it whole with `..`. A number has a type of its own here, as `type %s = int \"%s\"`, and a pointer is an opaque type, as `type %s = \"%s\"`.", in_c.c_name, in_c.header, d.name, d.name, in_c.c_name, d.name, in_c.c_name)
		sbprintf(out, "%s_Static_assert(%s || %s == 12 || %s == 13, %s);\n", line, is_array, kind, kind, c_string(why_kind))
		if len(d.fields) > 0 || len(in_c.lengths) > 0 {
			why_union := tprintf("`%s` is a union in %s, whose members share their bytes, so the fields `%s` names would be written over each other. Name none and keep it whole, `struct \"%s\" {{ .. }}`, and read and set it through C's own functions.", in_c.c_name, in_c.header, d.name, in_c.c_name)
			sbprintf(out, "%s_Static_assert(%s != 13, %s);\n", line, kind, c_string(why_union))
		}
		// And it's a member of the record, so it's only aligned as well as a record is. `sl_new_block` in sloppy.c hands out memory in steps
		// of 16 bytes from what `malloc` returned, so a record is aligned to 16, or to what `malloc` aligns to where that's less, which is
		// `max_align_t`'s. A struct C aligns to more, as one with an AVX vector or an `alignas(64)` in it, would be handed to C misaligned.
		why := tprintf("%s aligns `%s`, which `%s` keeps whole with `..`, to more bytes than a record here is aligned to, so C would get one at an address it can't be at. Make it an opaque type, `type %s = \"%s *\"`, which C allocates where it has to be, with `drops` naming what frees one.", in_c.header, in_c.c_name, d.name, d.name, in_c.c_name)
		sbprintf(out, "%s_Static_assert(_Alignof(%s) <= (_Alignof(max_align_t) < 16 ? _Alignof(max_align_t) : 16), %s);\n", check_line(pkg, d.pos), in_c.c_name, c_string(why))
	}
	for field, i in info.fields {
		c_field_type := in_c.fields[i]
		ft := canon(field.type)
		if c_field_type.pointer {
			extern_lent_check(out, pkg, d, in_c, field.name, d.fields[i].pos, ft.kind == .Named && ft.info == bytes_info, count)
			continue
		}
		item := c_field_type.count > 0 ? canon(ft.args[0]) : ft
		type := c_field_type.c_type != "" ? c_field_type.c_type : c_struct_of(item) != nil ? c_struct_of(item).c_name : ctype(item).name
		// The field's type is asked for once, so one the header doesn't have is one error.
		id := count^
		count^ += 1
		line := check_line(pkg, d.fields[i].pos)
		sbprintf(out, "%stypedef __typeof__(((%s *)0)->%s) sl_extern_field_%d;\n", line, in_c.c_name, field.name, id)
		place := tprintf("(*(sl_extern_field_%d *)0)", id)
		one := c_field_type.count > 0 ? tprintf("%s[0]", place) : place
		shown := c_field_type.count > 0 ? tprintf("%s[%d]", type, c_field_type.count) : type
		whose := tprintf("`%s` of `%s`", field.name, in_c.c_name)
		if c_field_type.count > 0 {
			strings.write_string(out, line)
			why := tprintf("%s isn't an array of %d in %s. A list of that many would be copied into it, past its end if it's shorter.", whose, c_field_type.count, in_c.header)
			sbprintf(out, "_Static_assert(__builtin_types_compatible_p(sl_extern_field_%d, __typeof__(%s)[%d]), %s);\n", id, one, c_field_type.count, c_string(why))
		}
		strings.write_string(out, line)
		if c_struct_of(item) != nil {
			why := tprintf("%s isn't a `%s` in %s.", whose, type, in_c.header)
			sbprintf(out, "_Static_assert(__builtin_types_compatible_p(__typeof__(%s), %s), %s);\n", one, type, c_string(why))
		} else {
			why := tprintf("%s isn't the size or the kind of number in %s that `%s` is, so it would be copied wrong. Write C's own type for it, as `cint` for an `int`.", whose, in_c.header, type)
			sbprintf(out, "_Static_assert(sizeof(%s) == sizeof(%s) && ((__typeof__(%s))-1 < 0) == ((%s)-1 < 0) && ((__typeof__(%s))1.5 == 1) == ((%s)1.5 == 1), %s);\n", one, type, one, type, one, type, c_string(why))
		}
		// `1 ? p : (void *)1` is a pointer to `void` that's `const` if what `p` points at is.
		strings.write_string(out, line)
		why := tprintf("%s is `const` in %s, so nothing can be copied into it. Leave it out of the declaration, and C has it as zero.", whose, in_c.header)
		sbprintf(out, "_Static_assert(_Generic(1 ? &%s : (void *)1, const void *: 0, default: 1), %s);\n", one, c_string(why))
		if !in_c.checked do continue
		generic := tprintf("_Generic(%s, %s: 1", place, type)
		if c_field_type.count > 0 do generic = tprintf("_Generic(&%s, %s (*)[%d]: 1", place, type, c_field_type.count)
		strings.write_string(out, line)
		why = tprintf("%s isn't declared as %s has it. This `extern` makes it `%s`, and the next error says what the header has.", whose, in_c.header, shown)
		sbprintf(out, "_Static_assert(%s, default: 0), %s); enum {{ sl_extern_check_%d = %s) }};\n", generic, c_string(why), id, generic)
	}
	// `len: csize = lengthOf ptr`: a number field of C's, held to its size and kind as any number field is, and compared exactly where the block is `checked`.
	for length in in_c.lengths {
		if length.resolved == nil do continue
		type := length.c_type != "" ? length.c_type : ctype(canon(length.resolved)).name
		id := count^
		count^ += 1
		line := check_line(pkg, length.pos)
		sbprintf(out, "%stypedef __typeof__(((%s *)0)->%s) sl_extern_field_%d;\n", line, in_c.c_name, length.name, id)
		place := tprintf("(*(sl_extern_field_%d *)0)", id)
		whose := tprintf("`%s` of `%s`", length.name, in_c.c_name)
		why := tprintf("%s isn't the size or the kind of number in %s that `%s` is, so it would be copied wrong. Write C's own type for it, as `csize` for a `size_t`.", whose, in_c.header, type)
		sbprintf(out, "%s_Static_assert(sizeof(%s) == sizeof(%s) && ((__typeof__(%s))-1 < 0) == ((%s)-1 < 0) && ((__typeof__(%s))1.5 == 1) == ((%s)1.5 == 1), %s);\n", line, place, type, place, type, place, type, c_string(why))
		why = tprintf("%s is `const` in %s, so nothing can be copied into it.", whose, in_c.header)
		sbprintf(out, "%s_Static_assert(_Generic(1 ? &%s : (void *)1, const void *: 0, default: 1), %s);\n", line, place, c_string(why))
		if !in_c.checked do continue
		generic := tprintf("_Generic(%s, %s: 1", place, type)
		why = tprintf("%s isn't declared as %s has it. This `extern` makes it `%s`, and the next error says what the header has.", whose, in_c.header, type)
		sbprintf(out, "%s_Static_assert(%s, default: 0), %s); enum {{ sl_extern_check_%d = %s) }};\n", line, generic, c_string(why), id, generic)
	}
}

// A field that lends a buffer, as `ptr: pointer MutBytes`. Whatever its block, C's field has to be a pointer to bytes, or to `void`, that
// can be assigned, as the address of the buffer's bytes is copied into it. In a `checked` block a `pointer Bytes` has to be a pointer to
// `const` too, as a parameter has: C that may write through it is lent a `MutBytes`.
@(private = "file")
extern_lent_check :: proc(out: ^strings.Builder, pkg: ^Package, d: ^Type_Decl, in_c: ^Extern_Struct, name: string, pos: Pos, reads: bool, count: ^int) {
	id := count^
	count^ += 1
	line := check_line(pkg, pos)
	sbprintf(out, "%stypedef __typeof__(((%s *)0)->%s) sl_extern_field_%d;\n", line, in_c.c_name, name, id)
	place := tprintf("(*(sl_extern_field_%d *)0)", id)
	whose := tprintf("`%s` of `%s`", name, in_c.c_name)
	READS :: "const char *: 1, const signed char *: 1, const unsigned char *: 1, const void *: 1"
	WRITES :: "char *: 1, signed char *: 1, unsigned char *: 1, void *: 1"
	why := tprintf("%s isn't a pointer to bytes in %s, so a buffer can't be lent in it. A `pointer` field is C's `uint8_t *`, `char *` or `void *`, `const` or not.", whose, in_c.header)
	sbprintf(out, "%s_Static_assert(_Generic(%s, %s, %s, default: 0), %s);\n", line, place, READS, WRITES, c_string(why))
	why = tprintf("%s is `const` in %s, so nothing can be copied into it.", whose, in_c.header)
	sbprintf(out, "%s_Static_assert(_Generic(1 ? &%s : (void *)1, const void *: 0, default: 1), %s);\n", line, place, c_string(why))
	if !in_c.checked || !reads do return
	why = tprintf("%s isn't a pointer to `const` in %s, so C may write through it, and a `Bytes` can't change. Write `pointer MutBytes` for it, and lend a `MutBytes`: `data.toMut()` copies a `Bytes` into one.", whose, in_c.header)
	sbprintf(out, "%s_Static_assert(_Generic(%s, %s, default: 0), %s);\n", line, place, READS, c_string(why))
}

// What a call's check makes an error, where the C compiler would only warn, or say nothing: an argument that's converted and may not be the
// same number after, a pointer to another type, and one that loses a `const`.
STRICT_CALL :: `#pragma GCC diagnostic error "-Wconversion"
#pragma GCC diagnostic error "-Wsign-conversion"
#pragma GCC diagnostic error "-Wfloat-conversion"
#pragma GCC diagnostic error "-Wincompatible-pointer-types"
#pragma GCC diagnostic error "-Wint-conversion"
#pragma GCC diagnostic error "-Wimplicit-function-declaration"
#ifdef __clang__
#pragma GCC diagnostic error "-Wincompatible-pointer-types-discards-qualifiers"
#else
#pragma GCC diagnostic error "-Wdiscarded-qualifiers"
#endif
`

// And what the same call says nothing of, where it's written again only to ask what type it gives. A `__typeof__` is no different: only a
// conversion that may change a number goes unsaid there, and the rest would be said twice.
QUIET_CALL :: `#pragma GCC diagnostic ignored "-Wconversion"
#pragma GCC diagnostic ignored "-Wsign-conversion"
#pragma GCC diagnostic ignored "-Wfloat-conversion"
#pragma GCC diagnostic ignored "-Wincompatible-pointer-types"
#pragma GCC diagnostic ignored "-Wint-conversion"
#pragma GCC diagnostic ignored "-Wimplicit-function-declaration"
#pragma GCC diagnostic ignored "-Wpointer-sign"
#ifndef __clang__
#pragma GCC diagnostic ignored "-Wdiscarded-qualifiers"
#endif
`

// How a parameter is asked about in a check.
@(private = "file")
Probe :: enum {
	Typed, // passed as its own type, where C's `char` and `unsigned char` are one
	Slot, // a number C writes through a pointer, which has to be of the same sign too
	Bytes, // what C only reads, which the header has to say
	Whole, // a struct by value, which nothing else stands in for
}

// A parameter's type as a call passes it: see `extern_call` and `extern_lend`, which this follows.
@(private = "file")
probe_type :: proc(sig: ^Extern_Sig, x: Extern_Param) -> (string, Probe) {
	t := canon(x.resolved)
	inner := t.kind == .Named && t.info == option_info ? canon(t.args[0]) : t
	is_string := inner.kind == .Prim && inner.prim == .String
	number :: proc(x: Extern_Param, t: ^Type) -> string {
		return x.c_type != "" ? x.c_type : ctype(t).name
	}
	switch {
	case c_struct_of(t) != nil:
		if x.pointer || x.kind == .Out || x.kind == .Inout do return tprintf("%s *", c_struct_of(t).c_name), .Typed
		return c_struct_of(t).c_name, .Whole
	case x.pointer:
		return "unsigned char *", t.kind == .Named && t.info == bytes_info ? .Bytes : .Typed
	case x.kind == .Out || x.kind == .Inout:
		if is_string do return x.frees.text != "" ? "char **" : "const char **", .Typed
		if inner.kind == .Named do return tprintf("%s *", opaque_spelling(inner.info)), .Typed
		return tprintf("%s *", number(x, t)), .Slot
	case x.c_type != "" || x.kind == .Length:
		return number(x, t), .Typed
	case !sig.runtime && is_c_bytes(t):
		return "SlBytes", .Whole
	case is_string && (!sig.runtime || inner != t):
		return "char *", .Typed
	case inner.kind == .Named && inner.info.kind == .Foreign:
		return opaque_spelling(inner.info), .Typed
	}
	return ctype(inner).name, .Typed
}

// A `checked` function's check: a function nothing calls, with a parameter for each one C takes, of the type a call here passes. In it,
// a call of the C function with those, under `STRICT_CALL`. In another with the same parameters, a comparison of what the call gives with
// what the declaration says it returns. So each parameter is held to taking what it's passed with nothing lost, and the result to being
// exactly the type declared. A constant's is its value's type, compared exactly.
@(private = "file")
extern_check :: proc(parts: ^Extern_Parts, pkg: ^Package, d: ^Fn_Decl, count: ^int) {
	sig := d.c_sig
	name := d.c_name != "" ? d.c_name : d.name
	returns := c_spellings(sig.ret_resolved, sig.ret_c_type, sig.runtime)
	line := check_line(pkg, d.pos)
	id := count^
	count^ += 1
	if sig.is_const {
		extern_const_check(&parts[.Plain], line, id, name, sig.header, returns)
		return
	}
	params := make([dynamic]string, context.temp_allocator)
	passed := make([dynamic]string, context.temp_allocator) // what the first call passes: everything, but a number's slot as a pointer to anything
	signed := make([dynamic]string, context.temp_allocator) // and the second, where a pointer to a number of the other sign is an error
	second := false
	frees := make([dynamic]string, context.temp_allocator)
	if sig.frees_fn != nil do append(&frees, c_fn_name(sig.frees_fn))
	for x, i in sig.params {
		type, probe := probe_type(sig, x)
		append(&params, tprintf("%s sl_a%d", type, i))
		append(&passed, probe == .Slot ? tprintf("(void *)sl_a%d", i) : tprintf("sl_a%d", i))
		switch probe {
		case .Typed: append(&signed, "0")
		case .Slot, .Whole: append(&signed, tprintf("sl_a%d", i))
		case .Bytes: append(&signed, tprintf("(const void *)sl_a%d", i))
		}
		second = second || probe == .Slot || probe == .Bytes
		if x.frees_fn != nil do append(&frees, c_fn_name(x.frees_fn))
	}
	append(&params, "void *sl_freed")
	call := tprintf("%s(%s)", name, strings.join(passed[:], ", ", context.temp_allocator))
	takes := strings.join(params[:], ", ", context.temp_allocator)
	// Each part is a function of its own, as `extern_checks` writes each kind together: see `Extern_Part`.
	extern_call_check(&parts[.Calls], line, id, takes, call, frees[:])
	if second {
		out := &parts[.Signs]
		sbprintf(out, "%sstatic inline void sl_extern_signs_%d(%s) {{\n", line, id, takes)
		sbprintf(out, "%s(void)%s(%s);\n", line, name, strings.join(signed[:], ", ", context.temp_allocator))
		sbprintf(out, "%s}}\n", line)
	}
	// The call again, for its type alone: gcc says nothing of a conversion in a `__typeof__`, so the one above is what's held to them.
	extern_returns_check(&parts[.Returns], line, id, takes, call, name, sig.header, returns)
}

// A `checked` constant's check: its value's type, compared exactly with one of `returns`. As a strict build writes it too, for a constant it
// reads through an entry of its own: see kit_macro_entries.
extern_const_check :: proc(out: ^strings.Builder, line: string, id: int, name, header: string, returns: []string) {
	generic := strings.builder_make(context.temp_allocator)
	sbprintf(&generic, "_Generic((%s)", name)
	for type in returns do sbprintf(&generic, ", %s: 1", type)
	why := tprintf("`%s` isn't declared as %s has it. This `extern` makes it `%s`, and the next error says what the header has. Write C's own types where they differ, as `cuint` for an `unsigned`.", name, header, returns[0])
	strings.write_string(out, line)
	sbprintf(out, "_Static_assert(%s, default: 0), %s); enum {{ sl_extern_check_%d = %s) }};\n", strings.to_string(generic), c_string(why), id, strings.to_string(generic))
}

// A `checked` function's call, as `extern_check` writes it under `STRICT_CALL`, and as a strict build writes it for a macro it calls through an
// entry of its own: see kit_macro_entries.
extern_call_check :: proc(out: ^strings.Builder, line: string, id: int, takes, call: string, frees: []string) {
	sbprintf(out, "%sstatic inline void sl_extern_check_%d(%s) {{\n", line, id, takes)
	sbprintf(out, "%s(void)%s;\n", line, call)
	// What frees takes a `void *`, so no sign matters to it.
	for free in frees do sbprintf(out, "%s(void)%s(sl_freed);\n", line, free)
	sbprintf(out, "%s}}\n", line)
}

// And what that call gives, compared with what the declaration returns, as one of `returns`.
extern_returns_check :: proc(out: ^strings.Builder, line: string, id: int, takes, call, name, header: string, returns: []string) {
	sbprintf(out, "%sstatic inline void sl_extern_returns_%d(%s) {{\n", line, id, takes)
	sbprintf(out, "%stypedef __typeof__(%s) sl_extern_returned;\n", line, call)
	// What it returns. `void` isn't a type a `_Generic` can name, so for that the C compiler is asked about a pointer to it.
	nothing := returns[0] == "void"
	compatible := strings.builder_make(context.temp_allocator)
	generic := strings.builder_make(context.temp_allocator)
	strings.write_string(&generic, nothing ? "_Generic((sl_extern_returned *)0" : "_Generic(*(sl_extern_returned *)0")
	for type, i in returns {
		sbprintf(&compatible, "%s__builtin_types_compatible_p(sl_extern_returned, %s)", i > 0 ? " || " : "", type)
		sbprintf(&generic, nothing ? ", %s *: 1" : ", %s: 1", type)
	}
	makes := nothing ? "return nothing, and the next error says what the header has it return, as a pointer to one" : tprintf("return `%s`, and the next error says what the header has", returns[0])
	why := tprintf("`%s` doesn't return what %s has it return. This `extern` makes it %s. Write C's own types where they differ, as `csize` for a `size_t`.", name, header, makes)
	sbprintf(out, "%s_Static_assert(%s, %s); enum {{ sl_extern_said = %s) }};\n", line, strings.to_string(compatible), c_string(why), strings.to_string(generic))
	sbprintf(out, "%s}}\n", line)
}

// How what an `extern` declaration returns, or a constant is, can be written in C. More than one where the header may say either, as it
// may say `char *` for a string that's copied as a `const char *`.
@(private = "file")
c_spellings :: proc(type: ^Type, c_type: string, runtime: bool) -> []string {
	if c_type != "" do return slice.clone([]string{c_type}, context.temp_allocator)
	if type == nil do return slice.clone([]string{"void"}, context.temp_allocator)
	t := canon(type)
	if t.kind == .Named && t.info == option_info do t = canon(t.args[0])
	switch {
	case t.kind == .Void:
		return slice.clone([]string{"void"}, context.temp_allocator)
	case c_struct_of(t) != nil:
		return slice.clone([]string{c_struct_of(t).c_name}, context.temp_allocator)
	case t.kind == .Prim && t.prim == .String || t.kind == .Named && t.info == bytes_info:
		if runtime do return slice.clone([]string{"SlString *", "const SlString *"}, context.temp_allocator)
		if t.kind == .Named do return slice.clone([]string{"SlBytes"}, context.temp_allocator)
		return slice.clone([]string{"const char *", "char *"}, context.temp_allocator)
	case t.kind == .Named && t.info.kind == .Foreign:
		if t.info.type_decl != nil && t.info.type_decl.c_spelling != "" {
			spelling := t.info.type_decl.c_spelling
			// What's written as a pointer can be one to `const`, as `T *` can. A `typedef`'s name is all there is of it.
			if strings.has_suffix(spelling, "*") && !strings.has_prefix(spelling, "const ") do return slice.clone([]string{spelling, tprintf("const %s", spelling)}, context.temp_allocator)
			return slice.clone([]string{spelling}, context.temp_allocator)
		}
		return slice.clone([]string{tprintf("%s *", t.info.name), tprintf("const %s *", t.info.name)}, context.temp_allocator)
	}
	return slice.clone([]string{ctype(t).name}, context.temp_allocator)
}

// A record that's a C struct, copied into one of C's, a field at a time. A field C has and the declaration doesn't is left as zero.
// `what` says whose it is, for a number that doesn't fit.
@(private = "file")
struct_into :: proc(type: ^Type, value, target, whose: string, pos: Pos) {
	t := canon(type)
	in_c := c_struct_of(t)
	// With `..`, C's own struct first, as the record kept it, and then the fields the declaration names over it. By `memcpy`, as C won't assign
	// a struct that has a `const` member.
	if in_c.rest do w("memcpy(&%s, &%s->%s, sizeof(%s));", target, value, C_WHOLE, target)
	for field, i in t.info.fields {
		c_field_type := in_c.fields[i]
		ft := canon(field.type)
		from := tprintf("%s->%s", value, c_field(field.name))
		to := tprintf("%s.%s", target, field.name)
		what := tprintf("`%s` of the `%s` given to `%s`", field.name, t.info.name, whose)
		switch {
		case c_field_type.count > 0:
			emit_failed_check(tprintf("%s->f_length != %d", from, c_field_type.count), tprintf("sl_panic(%s, \"`%s` of a `%s` is an array of %d in C, and the list given to `%s` isn't that long\");", where_text(pos), field.name, t.info.name, c_field_type.count, whose))
			i_name := local_name("i")
			w("for (int64_t %s = 0; %s < %d; %s++) {{", i_name, i_name, c_field_type.count, i_name)
			item := tprintf("%s->items[%s]", from, i_name)
			if c_field_type.c_type != "" do item = c_number_into(item, c_field_type.c_type, what, pos)
			w("%s[%s] = %s;", to, i_name, item)
			w("}}")
		case c_field_type.pointer:
			// A buffer lent for the call: the address of its bytes, as a `pointer` parameter passes. See `extern_call`.
			w("%s = (void *)%s->bytes;", to, from)
		case c_struct_of(ft) != nil:
			struct_into(ft, from, to, whose, pos)
		case c_field_type.c_type != "":
			w("%s = %s;", to, c_number_into(from, c_field_type.c_type, tprintf("%s, which is a C `%s`", what, c_field_type.c_type), pos))
		case:
			w("%s = %s;", to, from)
		}
	}
	// And how long each lent buffer is, in the field of C's that says so, which the record doesn't have.
	for length in in_c.lengths {
		if length.source < 0 do continue
		bytes := tprintf("%s->%s->len", value, c_field(t.info.fields[length.source].name))
		c_type := length.c_type != "" ? length.c_type : ctype(canon(length.resolved)).name
		w("%s.%s = %s;", target, length.name, c_number_into(bytes, c_type, tprintf("the length of `%s` of the `%s` given to `%s`, which is a C `%s`", t.info.fields[length.source].name, t.info.name, whose, c_type), pos))
	}
}

// And back: a new record with what C's struct has in the fields the declaration names.
//
// A buffer that was lent in a field isn't C's to give back, so the new record holds the one the record passed held, which is `lent`: only
// an `inout` brings back a struct that lends, as the checker refuses one as an `out` or returned. C is held to having left the pointer and
// its length as they were. One it moved would be memory nothing here knows of, so that's a panic where the call is.
@(private = "file")
struct_back :: proc(type: ^Type, source, whose: string, pos: Pos, lent := "") -> string {
	t := canon(type)
	in_c := c_struct_of(t)
	ct := ctype(t)
	values := make([dynamic]string, context.temp_allocator)
	kept := make([dynamic]bool, context.temp_allocator) // a lent buffer, which is the passed record's, and so needs a reference of this one's own
	for field, i in t.info.fields {
		c_field_type := in_c.fields[i]
		ft := canon(field.type)
		from := tprintf("%s.%s", source, field.name)
		what := tprintf("`%s` left it in `%s` of a `%s` as a C `%s`", whose, field.name, t.info.name, c_field_type.c_type)
		append(&kept, c_field_type.pointer)
		switch {
		case c_field_type.pointer:
			was := tprintf("%s->%s", lent, c_field(field.name))
			emit_failed_check(tprintf("(const void *)%s != (const void *)%s->bytes", from, was), tprintf("sl_panic(%s, \"`%s` moved `%s` of the `%s` it was lent, and a buffer that's lent stays the program's: C can't swap it for memory of its own\");", where_text(pos), whose, field.name, t.info.name))
			for length in in_c.lengths {
				if length.source != i do continue
				emit_failed_check(tprintf("(int64_t)%s.%s != %s->len", source, length.name, was), tprintf("sl_panic(%s, \"`%s` changed `%s` of the `%s` it was lent, which is how long the buffer in `%s` is, and that's the program's to say\");", where_text(pos), whose, length.name, t.info.name, field.name))
			}
			append(&values, was)
		case c_field_type.count > 0:
			list_ct := ctype(ft)
			list := new_temp(list_ct, tprintf("list_new_%d(%d)", list_ct.id, c_field_type.count))
			i_name := local_name("i")
			w("for (int64_t %s = 0; %s < %d; %s++) {{", i_name, i_name, c_field_type.count, i_name)
			item := tprintf("%s[%s]", from, i_name)
			if c_field_type.c_type != "" do item = c_number_back(item, c_field_type.c_type, what, pos)
			w("list_push_%d(%s, %s);", list_ct.id, list, item)
			w("}}")
			append(&values, list)
		case c_struct_of(ft) != nil:
			append(&values, struct_back(ft, from, whose, pos, lent != "" ? tprintf("%s->%s", lent, c_field(field.name)) : ""))
		case c_field_type.c_type != "":
			append(&values, c_number_back(from, c_field_type.c_type, what, pos))
		case:
			append(&values, from)
		}
	}
	name := new_temp(ct, object_alloc(ct, tprintf("sl_alloc(sizeof(%s), %s)", strings.trim_suffix(ct.name, " *"), drop_of(ct))))
	for field, i in t.info.fields {
		if kept[i] {
			w("%s->%s = %s;", name, c_field(field.name), values[i])
			if r := retain_of(ctype(canon(field.type)), values[i]); r != "" do w("%s", r)
			continue
		}
		take(values[i])
		w("%s->%s = %s;", name, c_field(field.name), values[i])
	}
	// And with `..`, all of C's struct as it came back, which is where what the declaration doesn't name is kept.
	if in_c.rest do w("memcpy(&%s->%s, &%s, sizeof(%s));", name, C_WHOLE, source, source)
	return name
}

@(private = "file")
STRICT_POINTERS :: "_Pragma(\"GCC diagnostic push\") _Pragma(\"GCC diagnostic error \\\"-Wincompatible-pointer-types\\\"\") _Pragma(\"GCC diagnostic error \\\"-Wpointer-sign\\\"\")"

// What C calls an opaque type: what its declaration says, or a pointer to a type of its own name.
@(private = "file")
opaque_spelling :: proc(info: ^Named_Info) -> string {
	if info.type_decl != nil && info.type_decl.c_spelling != "" do return info.type_decl.c_spelling
	return tprintf("%s *", info.name)
}

// An `int` as one of C's own number types, or a panic if it doesn't fit, where C would have taken part of it without a word.
@(private = "file")
c_number_into :: proc(value, c_type, what: string, pos: Pos) -> string {
	if c_type == "int64_t" || c_type == "long long" do return tprintf("(%s)%s", c_type, value)
	n := local_name("n")
	w("int64_t %s = %s;", n, value)
	emit_failed_check(tprintf("(int64_t)(%s)%s != %s || ((%s)%s < 0) != (%s < 0)", c_type, n, n, c_type, n, n), tprintf("sl_c_unfit(%s, %s, %s);", where_text(pos), n, c_string(what)))
	return tprintf("(%s)%s", c_type, n)
}

// One of C's own number types as an `int`. Only an unsigned one of 64 bits can hold what an `int` can't.
@(private = "file")
c_number_back :: proc(value, c_type, what: string, pos: Pos) -> string {
	n := local_name("n")
	w("int64_t %s = (int64_t)%s;", n, value)
	switch c_type {
	case "unsigned long", "unsigned long long", "size_t":
		emit_failed_check(tprintf("%s < 0", n), tprintf("sl_c_unfit_back(%s, (uint64_t)%s, %s);", where_text(pos), n, c_string(what)))
	case:
		// A type the header names, as `ino_t`: whether it's one of those is the C compiler's to say.
		if !is_c_number_name(c_type) do emit_failed_check(tprintf("(%s)-1 > 0 && sizeof(%s) >= 8 && %s < 0", c_type, c_type, n), tprintf("sl_c_unfit_back(%s, (uint64_t)%s, %s);", where_text(pos), n, c_string(what)))
	}
	return n
}

// One of C's number types that has a name here, as `long` has `clong`, and not one a declaration names itself.
@(private = "file")
is_c_number_name :: proc(c_type: string) -> bool {
	for pair in C_NUMBER_TYPES do if pair[1] == c_type do return true
	return false
}

// One value as C takes it, added to the call's arguments.
@(private = "file")
extern_lend :: proc(f: ^Fn_Info, type: ^Type, value: string, runtime: bool, nul_panic: string, pos: Pos, args, arg_types: ^[dynamic]string) {
	switch {
	case c_struct_of(type) != nil:
		// A struct goes by value, as a copy made here.
		in_c := c_struct_of(type)
		made := local_name("s")
		w("%s %s = {{0}};", in_c.c_name, made)
		struct_into(type, value, made, f.name, pos)
		append(args, made)
		append(arg_types, in_c.c_name)
	case !runtime && is_c_bytes(type):
		// The bytes and how many, lent for the call: see `SlBytes` in sloppy.h. A `Bytes?` that's `None` has no bytes.
		lent := local_name("t") // not `y`, as C has `y0` and `y1`: see GENERATED_NUMBERED
		if type.info == option_info {
			w("SlBytes %s = {{NULL, 0}};", lent)
			w("if (%s.tag == 0) %s = (SlBytes){{(const uint8_t *)%s.as.v_f_Some.sl_p0->bytes, %s.as.v_f_Some.sl_p0->len}};", value, lent, value, value)
		} else {
			w("SlBytes %s = {{(const uint8_t *)%s->bytes, %s->len}};", lent, value, value)
		}
		append(args, lent)
		append(arg_types, "SlBytes")
	case type.kind == .Named && type.info == option_info:
		inner := canon(type.args[0])
		some := tprintf("%s.as.v_f_Some.sl_p0", value)
		some_type := ctype(inner).name
		if inner.kind == .Prim {
			if f.library == "" {
				w("if (%s.tag == 0 && sl_has_nul(%s)) %s", value, some, nul_panic)
				emit_unwind_check()
			}
			some, some_type = tprintf("%s->bytes", some), "const char *"
		}
		if is_handle(inner) do some, some_type = tprintf("%s->handle", some), "void *"
		append(args, tprintf("(%s.tag == 0 ? %s : NULL)", value, some))
		append(arg_types, some_type)
	case is_handle(type) && f.library != "":
		// A library's own handles are its own, and it's trusted not to use one it's closed, as it is with NUL bytes.
		append(args, tprintf("%s->handle", value))
		append(arg_types, "void *")
	case is_handle(type):
		h := local_name("h")
		w("void *%s = %s->handle;", h, value)
		// A connection's C names are the engine's, and a stream's the pool's, but the program wrote `Db` and `close`.
		sql := is_sql_pkg(type.info.pkg)
		w("if (!%s) sl_panic(%s, \"this `%s` was used after `%s` closed it\");", h, where_text(pos), sql ? "Db" : type_name(type), sql ? "close" : type.info.drops.name)
		emit_unwind_check()
		append(args, h)
		append(arg_types, "void *")
	case type.kind == .Prim && type.prim == .String && !runtime:
		if f.library == "" {
			w("if (sl_has_nul(%s)) %s", value, nul_panic)
			emit_unwind_check()
		}
		append(args, tprintf("%s->bytes", value))
		append(arg_types, "const char *")
	case:
		append(args, value)
		append(arg_types, ctype(type).name)
	}
}

// The call, from arguments in C's form, and what it returns in Sloppy's.
@(private = "file")
extern_returned :: proc(f: ^Fn_Info, ret: ^Type, args: []string, arg_types: []string, runtime: bool, pos: Pos, after := "", strict := false) -> string {
	sig := f.decl.c_sig
	frees := ""
	if sig != nil && sig.frees_fn != nil {
		note_extern(sig.frees_fn)
		frees = c_fn_name(sig.frees_fn)
	}
	ct := ctype(ret)
	copied_string := ret.kind == .Prim && ret.prim == .String && !runtime || ret.kind == .Named && ret.info == option_info && canon(ret.args[0]).kind == .Prim && !runtime
	made_bytes := !runtime && is_c_bytes(ret)
	ret_type := copied_string ? "const char *" : made_bytes ? "SlBytes" : ret.kind == .Named && (ret.info == option_info || ret.info.kind == .Foreign) ? "void *" : ct.name
	c_number := sig != nil && sig.ret_c_type != "" && ret.kind == .Prim
	if c_number do ret_type = sig.ret_c_type
	returned_struct := c_struct_of(ret)
	if returned_struct != nil do ret_type = returned_struct.c_name
	call: string
	if sig != nil && sig.is_const {
		call = tprintf("(%s)", c_fn_name(f))
	} else if f.decl.is_blocking && g.tasks {
		call = blocking_extern_call(f, args[:], arg_types[:], ret.kind == .Void ? "" : ret_type, copied_string, frees, strict, returned_struct != nil && returned_struct.rest, runtime)
	} else {
		call = tprintf("%s(%s)", c_fn_name(f), strings.join(args[:], ", ", context.temp_allocator))
	}
	// A string the pool copied has been freed there too.
	if f.decl.is_blocking && g.tasks do frees = ""
	null_panic := tprintf("sl_panic(%s, \"%s returned NULL, but its `extern` declaration doesn't say it can be empty\");", where_text(pos), f.name)
	if sig != nil && sig.is_const do null_panic = tprintf("sl_panic(%s, \"%s is NULL, but its `extern` declaration says it's a `string`\");", where_text(pos), f.decl.shown_as)
	// C that was told its task is cancelled can return anything, NULL too: the task stops as soon as it's back, and an empty result is nothing to release.
	null_unless_told := f.decl.is_blocking && g.tasks ? " && !sl_unwinding" : ""
	switch {
	case ret.kind == .Void:
		w("%s;", call)
		if after != "" do w("%s", after)
		emit_unwind_check()
		return "0"
	case returned_struct != nil:
		r := local_name("r")
		w("%s %s = %s;", ret_type, r, call)
		if after != "" do w("%s", after)
		emit_unwind_check()
		return struct_back(ret, r, f.name, pos)
	case c_number:
		r := local_name("r")
		w("%s %s = %s;", ret_type, r, call)
		if after != "" do w("%s", after)
		emit_unwind_check()
		return c_number_back(r, ret_type, tprintf("`%s` %s it as a C `%s`", f.decl.shown_as != "" ? f.decl.shown_as : f.name, sig.is_const ? "has" : "returned", ret_type), pos)
	case made_bytes:
		// Room from `sl_bytes_alloc` that becomes the `Bytes` itself. It's adopted here, on the task's own thread, even after a call on the pool.
		p := local_name("p")
		fn_name := c_string(f.name)
		w("SlBytes %s = %s;", p, call)
		if after != "" do w("%s", after)
		if ret.info == option_info {
			result := local_name("t")
			w("%s %s = {{.tag = %s.data ? 0 : 1}};", ct.name, result, p)
			w("if (%s.data) %s.as.v_f_Some.sl_p0 = sl_bytes_adopt(%s, %s, %s);", p, result, p, where_text(pos), fn_name)
			pend(result, ct)
			emit_unwind_check()
			return result
		}
		w("if (!%s.data%s) %s", p, null_unless_told, null_panic)
		// A task that stops as soon as C is back, as one that C was told is cancelled does, has the room go back.
		if f.decl.is_blocking && g.tasks do w("if (sl_unwinding && %s.data) sl_bytes_free((uint8_t *)%s.data);", p, p)
		emit_unwind_check()
		made := new_temp(ct, tprintf("sl_bytes_adopt(%s, %s, %s)", p, where_text(pos), fn_name))
		emit_unwind_check()
		return made
	case ret.kind == .Prim && ret.prim == .String && !runtime:
		p := local_name("p")
		w("const char *%s = %s;", p, call)
		if after != "" do w("%s", after)
		w("if (!%s%s) %s", p, null_unless_told, null_panic)
		// The pool's copy, or what `frees` names, goes back if the task stops here, as one that C was told is cancelled does.
		if f.decl.is_blocking && g.tasks do w("if (sl_unwinding) free((void *)%s);", p)
		else if frees != "" do w("if (sl_unwinding && %s) %s((void *)%s);", p, frees, p)
		emit_unwind_check()
		copy := new_temp(ct, tprintf("sl_string_copy_valid(%s, (int64_t)strlen(%s))", p, p))
		if f.decl.is_blocking && g.tasks do w("free((void *)%s);", p)
		if frees != "" do w("%s((void *)%s);", frees, p)
		return copy
	case ret.kind == .Named && ret.info == option_info:
		inner := canon(ret.args[0])
		p := local_name("p")
		result := local_name("t")
		copied := inner.kind == .Prim && !runtime
		w("%s %s = %s;", copied ? "const char *" : "void *", p, call)
		if after != "" do w("%s", after)
		w("%s %s = {{.tag = %s ? 0 : 1}};", ct.name, result, p)
		if copied {
			w("if (%s) %s.as.v_f_Some.sl_p0 = sl_string_copy_valid(%s, (int64_t)strlen(%s));", p, result, p, p)
			if f.decl.is_blocking && g.tasks do w("free((void *)%s);", p)
			if frees != "" do w("if (%s) %s((void *)%s);", p, frees, p)
		} else if is_handle(inner) {
			inner_ct := ctype(inner)
			w("if (%s) {{ %s.as.v_f_Some.sl_p0 = sl_alloc(sizeof(SlHandle), %s); %s.as.v_f_Some.sl_p0->handle = %s; }}", p, result, drop_of(inner_ct), result, p)
		} else {
			w("%s.as.v_f_Some.sl_p0 = %s;", result, p)
		}
		pend(result, ct)
		emit_unwind_check()
		return result
	case ret.kind == .Named && ret.info.kind == .Foreign:
		p := local_name("p")
		w("void *%s = %s;", p, call)
		if after != "" do w("%s", after)
		w("if (!%s%s) %s", p, null_unless_told, null_panic)
		if !is_handle(ret) {
			emit_unwind_check()
			return p
		}
		// Held before the check, so a call that returns as its task is cancelled, such as an `accept` that was waiting, has what it made dropped.
		handle := new_handle(ct, p)
		emit_unwind_check()
		return handle
	}
	name := new_temp(ct, call)
	if after != "" do w("%s", after)
	emit_unwind_check()
	return name
}

// A `blocking` C function, in a program with tasks: what it's given and what it gives back go in a struct on this task's stack, and a function of
// its own makes the call from there, on the pool or right here if nothing else is waiting for the thread. A C string that comes back is copied
// on the pool, as it could be one of that thread's own. Returns the call's result, or nothing for a `void` one.
@(private = "file")
blocking_extern_call :: proc(f: ^Fn_Info, args: []string, arg_types: []string, ret_type: string, copied_string: bool, frees: string, strict: bool, whole := false, runtime := false) -> string {
	name := c_fn_name(f)
	// By what it's given and gives back too, as two packages can each declare the same C function, and not the same way.
	key := tprintf("blocking %s(%s)%s%s%s%s", name, strings.join(arg_types, ",", context.temp_allocator), ret_type, copied_string ? " copied" : "", frees, whole ? " whole" : "")
	if _, ok := g.thunks[key]; !ok {
		id := stable_id(key)
		fields := strings.builder_make(context.temp_allocator)
		call := strings.builder_make(context.temp_allocator)
		sbprintf(&call, "%s(", name)
		for t, i in arg_types {
			sbprintf(&fields, " %s sl_a%d;", t, i)
			sbprintf(&call, "%sb->sl_a%d", i > 0 ? ", " : "", i)
		}
		strings.write_string(&call, ")")
		if ret_type != "" do sbprintf(&fields, " %s r;", ret_type)
		if len(fields.buf) == 0 do strings.write_string(&fields, " char none;")
		sbprintf(&g.types, "typedef struct {{%s }} SlBlockingCall%d;\n", strings.to_string(fields), id)
		sbprintf(&g.protos, "static void blocking_%d(void *arg);\n", id)
		body: string
		switch {
		case ret_type == "": body = tprintf("%s;", strings.to_string(call))
		case copied_string && frees != "": body = tprintf("const char *r = %s;\n  b->r = r ? strdup(r) : NULL;\n  if (r && !b->r) abort();\n  if (r) %s((void *)r);", strings.to_string(call), frees)
		case copied_string: body = tprintf("const char *r = %s;\n  b->r = r ? strdup(r) : NULL;\n  if (r && !b->r) abort();", strings.to_string(call))
		// A struct kept whole may have a `const` member, which C won't assign a struct with.
		case whole: body = tprintf("%s r = %s;\n  memcpy(&b->r, &r, sizeof r);", ret_type, strings.to_string(call))
		case: body = tprintf("b->r = %s;", strings.to_string(call))
		}
		start := strings.builder_len(g.funcs)
		// One that fills an `out` is held to the pointer's type, as a call made here is: see `STRICT_POINTERS`.
		if strict do sbprintf(&g.funcs, "%s\n", STRICT_POINTERS)
		sbprintf(&g.funcs, "static void blocking_%d(void *arg) {{\n  SlBlockingCall%d *b = arg;\n  (void)b;\n  %s\n}}\n", id, id, body)
		sbprintf(&g.funcs, strict ? "_Pragma(\"GCC diagnostic pop\")\n\n" : "\n")
		g.thunks[strings.clone(key)] = aprintf("%d", id)
		if !strict && !whole && frees == "" {
			made := aprintf("blocking_%d", id)
			memory := lab_con_blocking(&g, made, f, name, copied_string, runtime)
			lab_con_cut(start, made, memory)
			if memory != nil do g.lab_blocking[f] = made
		}
	}
	id := g.thunks[key]
	b := local_name("b")
	init := strings.builder_make(context.temp_allocator)
	for a, i in args do sbprintf(&init, "%s.sl_a%d = %s", i > 0 ? ", " : "", i, a)
	w("SlBlockingCall%s %s = {{%s}};", id, b, strings.to_string(init))
	w("sl_blocking_extern(blocking_%s, &%s);", id, b)
	return ret_type == "" ? "(void)0" : tprintf("%s.r", b)
}

// finish_call folds this case before discovering a List<int> instance.
// Copy on every invocation, even for zero bytes: Weak can see the lifetime.
lab_bytes_literal :: proc(l: ^Lab_Lowering, e, arg: ^Expr) -> (int, bool) {
	if l.gen.ir_only != nil do return 0, false
	data, ok := literal_bytes(arg)
	if !ok do return 0, false
	name := aprintf("fn_bytes_copy_%s_%d", gf.fc.name, len(l.fn.calls))
	l.globals[name] = aprintf("(sl_where = %s, sl_string_copy(%s, %d))", source_location(gf.file, e.pos), c_string(data), len(data))
	call := Lab_Call{instance = name, result = .Obj, records = slice.clone([]string{lab_record_key(lab_body_type(l, e))})}
	return lab_text_call(l, e, call), true
}

// A literal byte sequence needs no temporary List<int>. Keep the ordinary
// call for any expression or bad byte, including its evaluation and panic.
@(private = "file")
literal_bytes :: proc(arg: ^Expr) -> (string, bool) {
	if arg == nil do return "", false
	list, ok := arg.v.(List_Lit)
	if !ok do return "", false
	data := make([]byte, len(list.items), context.temp_allocator)
	for item, i in list.items {
		lit, whole := item.v.(Int_Lit)
		if !whole do return "", false
		digits := strip_underscores(lit.text)
		// Leave any spelling C might read as octal to int_literal.
		if len(digits) > 1 && digits[0] == '0' && digits[1] != 'x' do return "", false
		n, parsed := strconv.parse_u64(digits)
		if !parsed || n > 255 do return "", false
		data[i] = byte(n)
	}
	return string(data), true
}

@(private = "file")
lab_default_arg :: proc(e: ^Expr, t: ^Type, value: string) -> string {
	// The prototype already converts a zero literal to the parameter type.
	if value == "((int64_t)0LL)" || value == "((double)0.0)" do return "0"
	// Pass a copy of the same empty variant rather than constructing a
	// fresh compound literal at every call. Never take its address.
	if unit, ok := e.res.(Res_Unit); ok && is_by_value_union(unit.info) {
		ct := ctype(t)
		if value != tprintf("((%s){{.tag = %d}})", ct.name, unit.index) do return value
		name := aprintf("unit_%d_%d", ct.id, unit.index)
		if name not_in g.units {
			sbprintf(&g.protos, "static const %s %s = {{.tag = %d}};\n", ct.name, name, unit.index)
			lab_const_note(&g, {name = name, kind = .Value, ct = ct, value = {kind = .Union, index = unit.index}})
			g.units[name] = name
		}
		return name
	}
	return value
}

// Only the final ordinary call of a void callback can fall through on
// unwind. Both paths release the same temporaries and locals in order.
// A scope would cancel on early exit; defers can generate more callbacks.
@(private = "file")
lab_terminal_call :: proc(e: ^Expr) -> bool {
	if gf.fc.lab_tail != e || gf.fc.returning != "" do return false
	for frame in gf.fc.frames {
		if frame.scope != "" || frame.on_exit != "" || len(frame.defers) != 0 do return false
	}
	return true
}

// Borrowed operands are released in call order, unlike write_releases.
// Keep only the final run adjacent to the task check.
@(private = "file")
Lab_Call_Releases :: [dynamic; 3]Local

@(private = "file")
lab_declare_end_checks :: proc() {
	if !g.lab_ref_unwind {
		g.lab_ref_unwind = true
		g.lab_ref_runtime = .Shared
		strings.write_string(&g.protos, `extern bool fn_0_end1(void *);
extern bool fn_0_end2(void *, void *);
extern bool fn_0_end3(void *, void *, void *);
`)
	}
}

@(private = "file")
lab_release_unwind :: proc(batch: []Local) {
	start := strings.builder_len(gf.fc.b)
	// Early discovery can bypass this entire walk. Don't let a discarded
	// ordinary body request declarations or change split thresholds.
	if gf.fc.parent != nil do lab_declare_end_checks()
	else do gf.fc.lab_end_check = true
	switch len(batch) {
	case 1: w("if (fn_0_end1(%s)) {{", batch[0].name)
	case 2: w("if (fn_0_end2(%s, %s)) {{", batch[0].name, batch[1].name)
	case 3: w("if (fn_0_end3(%s, %s, %s)) {{", batch[0].name, batch[1].name, batch[2].name)
	}
	emit_unwind_out()
	w("}}")
}

@(private = "file")
finish_call :: proc(e: ^Expr, res: Res_Call, f: ^Fn_Info, to: []^Type, receiver, reuse: string, reuse_when := "") -> string {
	f, res, to := f, res, to
	// What's lent in place was decided by the callee as it was checked, and the walk before this one went by that too.
	lending := res
	// What the call gives, where a type's own method may give less: `fn Point.size(self): int` for a `fn size(self): int | string`.
	said: ^Type
	// A method of a `T`'s bound, in an instance where `T` is a type of its own: that type's method, called directly. Or another interface's,
	// through its own table.
	if f.owner != nil && f.owner.kind == .Interface && res.receiver != nil {
		if own, own_from, own_to := bound_method(f, res.receiver, res.from, to); own != nil {
			said = canon_in(f.ret, res.from, to)
			res = res_call_clone(res)
			res.f = own
			res_call_generics(res, own_from, own_to)
			f, to = own, own_to
			// One that takes more than the interface says gets the rest from their defaults, below.
			if len(own.params) > len(res.slots) {
				slots := make([]^Expr, len(own.params), context.temp_allocator)
				copy(slots, res.slots)
				res.slots = slots
			}
		}
	}
	if f.owner != nil && f.owner.kind == .Interface {
		// Through the vtable, after evaluating the arguments.
		index := 0
		for name, i in sorted_methods(f.owner) {
			if name == f.name do index = i
		}
		params := make([]^Type, len(f.params))
		for p, i in f.params do params[i] = canon_in(p.type, res.from, to)
		ret := canon_in(f.ret, res.from, to)
		receiver := receiver
		// One with type parameters of its own has no place in the table, as each type it's called with is another function. A function
		// for these types finds the table's own: see `dispatch`. Whether there's any is asked before the arguments are worked out.
		through := ""
		if len(own_tparams(f)) > 0 {
			iface := canon(named_type(f.owner, to[:min(len(f.owner.params), len(to))]))
			through = dispatch(e, iface, f, method_args(f, res.from, to), params, ret)
			if lab_enabled && !g.no_text && gf.fc != nil {
				gf.fc.lab_dispatches[e] = {name = through, iface = iface, params = params, ret = ret,
				                          result_ret = said != nil ? said : ret}
			}
			w("%s_made();", through)
		}
		args: []string
		after := make([dynamic]Local, context.temp_allocator)
		if is_bound_call(lending) {
			// A `T` that's the interface itself, where what's lent is still lent, and the table's method keeps a reference of its own.
			lends := e.v.(Call)
			args = make([]string, len(res.slots))
			for slot, i in res.slots {
				if !lends_in_place(lends, lending, i + 1) do args[i] = value_as(slot, params[i])
			}
			for slot, i in res.slots {
				if lends_in_place(lends, lending, i + 1) do args[i] = lend_owned(slot, params[i], true, &after)
			}
			if lends_in_place(lends, lending, 0) do receiver = lend_owned(res.receiver, canon(mono(res.receiver.type)), true, &after)
		} else {
			args = gen_args(res.slots, params, f.decl)
		}
		call := strings.builder_make(context.temp_allocator)
		if through != "" {
			sbprintf(&call, "%s(%s.self, %s.vt", through, receiver, receiver)
		} else {
			fn_cast := strings.builder_make(context.temp_allocator)
			sbprintf(&fn_cast, "(%s (*)(SlObj *", ctype(ret).name)
			for p in params do sbprintf(&fn_cast, ", %s", ctype(p).name)
			strings.write_string(&fn_cast, "))")
			sbprintf(&call, "((%s%s.vt[%d]))(%s.self", strings.to_string(fn_cast), receiver, index, receiver)
			if lab_enabled && !g.no_text && gf.fc != nil && res.receiver != nil {
				iface := canon(mono(res.receiver.type))
				if lab_interface_option(iface) && chain_is_optional(e) do iface = iface.args[0]
				if lab_interface(iface) && iface.info == f.owner {
					// Keep the exact slot and prototype, including inherited methods.
					gf.fc.lab_dispatches[e] = {fn_cast = strings.clone(strings.to_string(fn_cast)), slot = index,
					                          iface = iface, params = params, ret = ret,
					                          result_ret = said != nil ? said : ret}
				}
			}
		}
		take(receiver)
		for a in args {
			take(a)
			sbprintf(&call, ", %s", a)
		}
		strings.write_string(&call, ")")
		name := new_temp(ctype(ret), strings.to_string(call))
		for a in after do release_last_loan(a)
		emit_unwind_check()
		if said != nil do return convert(name, ret, said)
		return name
	}

	gf.at = e // what asked for it, if it's new
	// `nameOf<T>()` is text known once `T` is, so it's that text where it's asked, as a literal is: a library that compares a name with
	// `nameOf<http.HttpError>()` pays what comparing with the name spelled would, with no call and nothing to release.
	if is_name_of(f) {
		text := described_name(canon(to[0]))
		if lab_enabled && !g.no_text do gf.fc.lab_names[e] = strings.clone(text)
		return string_literal(text)
	}
	slots := res.slots
	// An assertion may need the original list to show how it failed.
	if f.owner == bytes_info && f.name == "new" && f.library == "prelude" && f.decl.body == nil && len(slots) == 1 && gf.fc.parts == nil {
		if data, known := literal_bytes(slots[0]); known {
			// Even the empty result has its own lifetime, observable through Weak.
			w("sl_where = %s;", where_text(e.pos))
			name := new_temp(ctype(f.ret), tprintf("sl_string_copy(%s, %d)", c_string(data), len(data)))
			emit_unwind_check()
			return name
		}
	}
	if had, _ := grew_params(f); had > 0 && !gives_past(slots, had) do f, slots = as_it_was(f, had), slots[:min(had, len(slots))]
	// Only a function made without some parameters needs a slot's place mapped back to the call as written.
	written := make([dynamic]int, context.temp_allocator)
	allowed := leavable(f, to)
	if left := left_out(f, slots, res.from, to, allowed); left != 0 {
		kept := make([dynamic]^Expr, context.temp_allocator)
		for slot, i in slots do if i >= 64 || left & (1 << uint(i)) == 0 {
			append(&kept, slot)
			append(&written, i)
		}
		f, slots = without_params(f, left), kept[:]
	}
	// No need to look up leavable again for a function with nothing
	// to omit. A taken default can change the function and its types.
	inst := instance_called(f, res.from, to, may_mix = allowed != 0)
	offset := f.has_self ? 1 : 0
	params := inst.params[offset:]
	lends := e.v.(Call)
	// What's lent in place is read at the call, after everything else here. `analyze_expr` has to walk them in this order too.
	buf: [9]string
	n := len(slots) + offset
	all := n <= len(buf) ? buf[:n] : make([]string, n)
	args := all[offset:]
	// Remember the decision across the two walks. Wide calls can
	// still ask again without allocating a second argument array.
	lent := u64(0)
	for slot, i in slots {
		if !g.no_text do note_given(inst, i, slot, params[i])
		at := len(written) > 0 ? written[i] : i
		if lends_in_place(lends, lending, at + offset) {
			if i < 64 do lent |= 1 << uint(i)
			if lab_enabled && !g.no_text && gf.fc != nil && slot != nil do gf.fc.lab_lent[slot] = true
			continue
		}
		// A closure written in the call to a built-in that's only lent it can't outlive the call, so it goes on the stack, with nothing to allocate or free.
		if slot != nil && f.decl.body == nil && !f.decl.is_extern && param_borrowed(f, i + offset) {
			if lambda, is_lambda := &slot.v.(Lambda); is_lambda do lambda.on_stack = true
		}
		switch {
		case slot != nil:
			if g.lab_split_size > 0 && !g.no_text && inst.f == f && lab_call_only(f, i, slot, params[i]) &&
			   types_equal(canon(mono(slot.type)), canon(params[i])) {
				previous := gf.fc.lab_child
				gf.fc.lab_child = slot
				defer gf.fc.lab_child = previous
				args[i] = value_as(slot, params[i])
				continue
			}
			args[i] = value_as(slot, params[i])
		case f.decl.args[i].default != nil:
			// It was checked with the callee's type parameters, which is what `E? = None` is written in terms of.
			from_before, to_before := gf.fc.from, gf.fc.to
			gf.fc.from, gf.fc.to = res.from, to
			args[i] = value_as(f.decl.args[i].default, params[i])
			if lab_enabled && !g.no_text && f.decl.body != nil {
				args[i] = lab_default_arg(f.decl.args[i].default, params[i], args[i])
			}
			gf.fc.from, gf.fc.to = from_before, to_before
		case:
			args[i] = "0"
		}
	}
	after := make([dynamic]Local, context.temp_allocator)
	if lent != 0 || len(slots) > 64 {
		for slot, i in slots {
			if i < 64 {
				if lent & (1 << uint(i)) == 0 do continue
			} else {
				at := len(written) > 0 ? written[i] : i
				if !lends_in_place(lends, lending, at + offset) do continue
			}
			args[i] = lend_owned(slot, params[i], !param_borrowed(f, i + offset), &after)
		}
	}
	receiver := receiver
	if f.has_self && lends_in_place(lends, lending, 0) {
		if lab_enabled && !g.no_text && gf.fc != nil && res.receiver != nil do gf.fc.lab_lent[res.receiver] = true
		receiver = lend_owned(res.receiver, inst.params[0], !param_borrowed(f, 0), &after)
	}
	in_place := ""
	if len(gf.fc.in_range) > 0 && reuse == "" && immutable_byte_read(f) && len(slots) == 1 && byte_in_range(res.receiver, slots[0]) {
		// Preserve the diagnostic location set by the ordinary non-task call.
		if !g.tasks do w("sl_where = %s;", where_text(e.pos))
		in_place = tprintf("(int64_t)(unsigned char)%s->bytes[%s]", receiver, args[0])
	} else if g.tasks && reuse == "" && f.has_self && param_borrowed(f, 0) {
		in_place = checked_in_place(f, receiver, args, e.pos)
	}
	// In-place checks above visit their own defers. Other calls can
	// unwind before the bound method's result conversion, just as below.
	if discard_temps() {
		if g.tasks && in_place == "" && !never_unwinds(f) do emit_unwind_check()
		if said != nil do return convert("result", inst.ret, said)
		return "result"
	}
	if in_place == "" && builtin_panics(f) do w("sl_where = %s;", where_text(e.pos))
	if lab_enabled && !g.no_text && in_place == "" && (f == res.f || g.made_without[f].f == res.f || g.as_it_was[res.f] == f) &&
	   (!builtin_panics(f) || lab_callers_place(f) || lab_text_location(f) || lab_duration_location(f) || lab_mutlist_checked(f) || lab_scope_checked(f) || lab_atom_write(inst) || lab_shared_checked(f) || lab_channel_send(inst) || lab_expect(f) || lab_bytes_checked(f) || lab_float_checked(f) || lab_decimal_builtin(f)) &&
	   len(inst.params) == len(slots) + offset &&
	   (said == nil || lab_bound_result(said, inst.ret) ||
	    (lab_closure_type(said) && lab_closure_type(inst.ret)) ||
	    (lab_reply_set(said) && lab_result_member(said, inst.ret) >= 0)) &&
	   lab_call_target(f, inst) {
		gf.fc.lab_calls[e] = inst
		if f != lending.f do gf.fc.lab_kept[e] = slice.clone(slots)
	}
	// After the arguments, which can read the field or assign to it, and then this isn't what it holds now.
	if reuse != "" do w("if (%s%s == %s) {{ %s = NULL; sl_release(%s); }}", reuse_when != "" ? tprintf("%s && ", reuse_when) : "", reuse, receiver, reuse, receiver)
	if f.has_self do all[0] = receiver
	for a, i in all do if !param_borrowed(f, i) do take(a)
	ct := ctype(inst.ret)
	callee := inst.lent_name != "" ? inst.lent_name : inst.name
	compact := g.lab_split_size > 0 && (gf.fc.parent != nil || gf.fc.fn_info != nil) && !g.no_text && gf.fc.parts == nil
	discard := compact && gf.fc.lab_discard == e && inst.ret.kind == .Void && said == nil &&
	           in_place == "" && reuse == "" && !chain_is_optional(e)
	start := strings.builder_len(gf.fc.b)
	name := in_place != "" ? new_temp(ct, in_place) : new_call_temp(ct, callee, all, discard)
	check := in_place == "" && !never_unwinds(f) && !(discard && lab_terminal_call(e))
	releases: Lab_Call_Releases
	batch: ^Lab_Call_Releases
	if compact && check && g.tasks && positions_apart && len(after) == 0 &&
	   g.lab_ref_runtime != .Inline && (strings.builder_len(g.protos) + strings.builder_len(g.funcs)) / g.lab_split_size >= 2 {
		batch = &releases
	}
	// Whatever was made to lend it is released now, as it would be in the function had that owned it, not at the end of the statement.
	if f.has_self && param_borrowed(f, 0) do release_pending(receiver, batch)
	for a, i in args {
		if param_borrowed(f, i + offset) do release_pending(a, batch)
	}
	for a in after do release_last_loan(a)
	if check && g.tasks {
		if len(releases) != 0 do lab_release_unwind(releases[:])
		else do emit_unwind_check()
	}
	if said != nil do return convert(name, inst.ret, said)
	return name
}

@(private = "file")
lab_call_target :: proc(f: ^Fn_Info, inst: ^Instance) -> bool {
	return f.decl.body != nil && (len(inst.from) == 0 || lab_simple_instance(inst, caller = gf.emitting)) ||
	       lab_builtin_call(f) || lab_char_callee(inst) || lab_text_builtin(inst) || lab_private_builtin(gf.emitting, inst) || lab_sql_any(gf.emitting, inst) ||
	       lab_pool_cast(gf.emitting, inst) || lab_scope_checked(f) || lab_atom_write(inst) || lab_channel_send(inst) || lab_expect(f) || lab_decimal_builtin(f)
}

// `s.byteAt(i)`, `b.at(i)` and `b.set(i, byte)` of `Bytes` or `MutBytes`, written where they're called in a program with tasks, as `xs[i]` is, so a
// check that passes is followed by nothing. The C function would return after its panic, and the call be followed by a look at `sl_unwinding`.
// Returns what the call would, or "" for any other function.
@(private = "file")
checked_in_place :: proc(f: ^Fn_Info, receiver: string, args: []string, pos: Pos) -> string {
	if f.decl.body != nil || f.owner == nil || f.library != "prelude" || len(args) == 0 do return ""
	byte_at := f.owner.name == "string" && f.name == "byteAt"
	at := (f.owner.name == "Bytes" || f.owner.name == "MutBytes") && f.name == "at"
	set := f.owner.name == "MutBytes" && f.name == "set"
	if !byte_at && !at && !set do return ""
	out_of_range := tprintf("(uint64_t)%s >= (uint64_t)%s->len", args[0], receiver)
	if byte_at {
		emit_failed_check(out_of_range, tprintf("sl_where = %s; sl_string_byte_at(%s, %s);", where_text(pos), receiver, args[0]))
	} else {
		emit_failed_check(out_of_range, tprintf("sl_bytes_index_unfit(%s, %s, %s->len);", where_text(pos), args[0], receiver))
	}
	if set {
		emit_failed_check(tprintf("(uint64_t)%s > 255", args[1]), tprintf("sl_byte_unfit(%s, %s);", where_text(pos), args[1]))
		w("((char *)%s->bytes)[%s] = (char)%s;", receiver, args[0], args[1])
		return "0"
	}
	return tprintf("(int64_t)(unsigned char)%s->bytes[%s]", receiver, args[0])
}

// A prelude function that can't panic, wait or call anything that could, so its task can't have started to stop in it, and a call of it needs no
// look afterwards: `MutList.push`, and one that only compares and reads lengths, as `isEmpty` does.
@(private = "file")
never_unwinds :: proc(f: ^Fn_Info) -> bool {
	// What a type's declaration says, which only makes values. `nameOf` is never called: see `finish_call`.
	if f.owner == nil && f.library == "prelude" {
		switch f.name {
		case "docOf", "interfacesOf", "ownPackages", "ruleOf", "literalsOf", "nameOfValue", "$noRule", "$noLiterals": return true
		// The tree's number made from text that's known to be one, which is a cast and a variant, and the field that isn't there.
		case "$as", "$numbered", "$absent", "$isAbsent": return true
		}
	}
	if f.owner == nil || f.library != "prelude" && !is_decimal_pkg(f.pkg) do return false
	if f.decl.body == nil {
		switch f.owner.name {
		case "MutList":
			return f.name == "push" || f.name == "empty" || f.name == "freeze"
		case "Decimal":
			return f.name == "normalized" || f.name == "abs" || f.name == "$read"
		}
		return false
	}
	if len(f.decl.body.stmts) != 1 do return false
	r, is_return := f.decl.body.stmts[0].v.(Return_Stmt)
	return is_return && r.value != nil && !r.is_skip && !r.is_provide && cant_fail(r.value)
}

// Whether an expression can be worked out without anything that panics or calls: reading what it's given, and comparing numbers.
@(private = "file")
cant_fail :: proc(e: ^Expr) -> bool {
	#partial switch v in e.v {
	case Int_Lit, Float_Lit, Bool_Lit, Char_Lit:
		return true
	case Ident:
		_, is_local := e.res.(Res_Local)
		return is_local
	case Unary:
		return v.op == .Not && cant_fail(v.value)
	case Binary:
		#partial switch v.op {
		case .Eq, .Ne, .Lt, .Gt, .Le, .Ge:
			t := canon(v.left.type)
			return t.kind == .Prim && t.prim != .String && cant_fail(v.left) && cant_fail(v.right)
		case .And, .Or:
			return cant_fail(v.left) && cant_fail(v.right)
		}
	case Field_Expr:
		// What a list, a map, a set, a string or `Bytes` holds its length in. A `Range` works its own out, and can panic.
		if field_optional(v) || v.name != "length" || !cant_fail(v.base) do return false
		t := canon(v.base.type)
		if t.kind == .Prim do return t.prim == .String
		if t.kind != .Named || !t.info.is_prelude do return false
		switch t.info.name {
		case "List", "MutList", "Map", "MutMap", "Set", "MutSet", "Bytes", "MutBytes":
			return true
		}
	case If_Expr:
		if v.let_name != "" || len(if_clauses(v)) > 0 || v.cond == nil || v.otherwise == nil || !cant_fail(v.cond) || !cant_fail_block(v.then) do return false
		if b, is_block := v.otherwise.v.(Block_Expr); is_block do return cant_fail_block(b.block)
		return cant_fail(v.otherwise)
	}
	return false
}

// A block that's only an expression that can't fail.
@(private = "file")
cant_fail_block :: proc(b: ^Block) -> bool {
	if b == nil || len(b.stmts) != 1 do return false
	s, is_expr := b.stmts[0].v.(Expr_Stmt)
	return is_expr && cant_fail(s.expr)
}

// The method an interface's `f` is on what the receiver turned out to be, and the call's types for it, when it isn't the interface itself: a
// call on a `T: Shown` in an instance where `T` is `Point`. Where `T` is another interface, it's that interface's method, as its table is laid
// out by its own methods: `T: Sized` where `T` is `Measured`. `from` and `to` are the call's, which say what `f`'s own type parameters are.
bound_method :: proc(f: ^Fn_Info, receiver: ^Expr, from, to: []^Type) -> (^Fn_Info, []^Type, []^Type) {
	t := canon(mono(receiver.type))
	if t.kind == .Named && t.info == option_info && f.owner != option_info do t = canon(t.args[0]) // `x?.label()`
	if t.kind == .Variant do t = parent_of(t)
	if (t.kind != .Named && t.kind != .Prim) || t.info == f.owner do return nil, nil, nil
	if f.name not_in t.info.methods && is_wire_method(f.name) do make_wire_methods(t.info)
	own, ok := t.info.methods[f.name]
	// A type the interface lists, which has the interface's default only through it.
	if !ok && t.info.kind != .Interface && f.owner != nil && f.owner.kind == .Interface && len(f.owner.params) == 0 {
		own = listed_default(t, named_type(f.owner, nil), f.name)
		ok = own != nil
	}
	if !ok || !own.has_self || !refines_only(own, t.args, len(own_tparams(own)) > 0) do return nil, nil, nil
	if len(own_tparams(own)) == 0 do return own, own_params(own), t.args
	// A method with type parameters of its own is given the ones the call gave the interface's, in order, as `h.added<string, int>()` gives
	// `Printer.added` its `B` and `R`. That's the call written to `Printer` directly.
	given := method_args(f, from, to)
	if len(given) != len(own_tparams(own)) do return nil, nil, nil
	return own, slice.concatenate([][]^Type{own_params(own), own.tparams}), slice.concatenate([][]^Type{t.args, own_type_args(own, t.args, given)})
}

// What a call gives a method's own type parameters, in order: `int` and `string` for `B` and `R` in `h.added<int, string>()`.
method_args :: proc(f: ^Fn_Info, from, to: []^Type) -> []^Type {
	theirs := own_tparams(f)
	given := make([]^Type, len(theirs))
	for p, i in theirs {
		at, found := slice.linear_search(from, p)
		given[i] = found && at < len(to) ? canon(to[at]) : t_never
	}
	return given
}

// Each of a method's type parameters, for an instance of it on a value with type arguments `args` whose own are `given`: one that names its
// type's again is that type argument, and the rest are `given`, in order.
own_type_args :: proc(f: ^Fn_Info, args, given: []^Type) -> []^Type {
	out := make([]^Type, len(f.tparams))
	next := 0
	for p, i in f.tparams {
		if at, refines := slice.linear_search(f.owner_params, p); refines {
			out[i] = at < len(args) ? args[at] : t_never
		} else {
			out[i] = next < len(given) ? given[next] : t_never
			next += 1
		}
	}
	return out
}

// Whether each of a method's type parameters is its type's, named again to ask more of it, as `fn Bag.size<T: Ord>(self)` does, and `args`, the
// type's, have what it asks. Then the type's arguments are all an instance needs. A parameter of the method's own isn't known from the type,
// unless `own_too`, when the call says what it is and only the others are asked about.
@(private = "file")
refines_only :: proc(f: ^Fn_Info, args: []^Type, own_too := false) -> bool {
	for p in f.tparams {
		at, refines := slice.linear_search(f.owner_params, p)
		if !refines {
			if own_too do continue
			return false
		}
		if at >= len(args) do continue
		for b in type_constraints(p) {
			if satisfies(args[at], subst(b, f.owner_params, args)) != "" do return false
		}
	}
	return true
}

// The ones written in C that can panic, so the message can name the line that called them.
@(private = "file")
builtin_panics :: proc(f: ^Fn_Info) -> bool {
	if about_caller(f) do return true
	if f.owner == nil do return names_callers_place(f)
	// It's written in Sloppy, but all it can panic about is what it was called with, and it calls C that reads where it was called.
	if f.owner.name == "string" && (f.name == "chars" || f.name == "graphemes") do return true
	if f.owner.name == "int" && f.name == "toString" do return true
	// And where a task was started is what the watchdog says, if it holds its thread. `onEnd` on a scope that's ended names its line.
	if f.owner.name == "Scope" && (f.name == "parallel" || f.name == "spawn" || f.name == "onEnd") do return true
	// These too, but only when the program calls them: inside the prelude, as when `update` calls `modify`, the call isn't the line to name.
	if f.owner.is_prelude && f.owner.name == "Atom" && (f.name == "update" || f.name == "modify" || f.name == "set") do return gf.file != c.prelude.file
	// A send that puts what can't go to another core into a channel that has gone to one.
	if f.owner.is_prelude && f.owner.name == "Channel" && (f.name == "send" || f.name == "sendIfOpen" || f.name == "trySend") do return gf.file != c.prelude.file
	if f.owner.is_prelude && f.owner.name == "SharedMap" && (f.name == "update" || f.name == "put" || f.name == "remove") do return gf.file != c.prelude.file
	if names_callers_place(f) do return true
	if f.decl.body != nil do return false
	switch f.owner.name {
	case "Channel": return f.name == "bounded"
	case "string": return f.name == "slice" || f.name == "byteAt" || f.name == "charAt" || f.name == "toInt"
	case "Bytes": return f.name == "new" || f.name == "at" || f.name == "slice" || f.name == "toMut"
	case "float": return f.name == "fixed" || f.name == "fromBits32" || f.name == "roundToInt"
	case "MutList": return f.name == "set" || f.name == "insert" || f.name == "remove"
	case "Option", "Result": return f.name == "expect"
	case "MutBytes":
		switch f.name {
		case "empty", "zeroed", "truncate", "push", "pushAll", "at", "set", "slice", "$withCapacity", "$push2", "$push4", "$push8": return true
		}
	case "Decimal": return f.name == "fromFloat" || f.name == "round" || f.name == "divide" || f.name == "movePoint"
	}
	return false
}

// A function whose panics, of any kind, name the line that called it: one whose body calls `panicAtCaller` or `callerPlace`, or one of the
// prelude's below. Each call says where it is in `sl_where`, as for one written in C, and the function keeps that in `sl_at` and says it for
// its own checks and for what it calls.
@(private = "file")
keeps_callers_place :: proc(f: ^Fn_Info) -> bool {
	return about_caller(f) || names_callers_place(f)
}

// Whether its body calls `panicAtCaller` or `callerPlace`, or the interface's default it took does.
about_caller :: proc(f: ^Fn_Info) -> bool {
	return f.about_caller || f.taken != nil && f.taken.about_caller
}

// Prelude functions written in Sloppy that can only panic about what they were given, where it's `<prelude>:N`, a user can't find the call. Their
// checks are an `int`'s overflow, an index, or what `any`'s helpers pass on to each other, so no `panicAtCaller` in their bodies marks them.
@(private = "file")
names_callers_place :: proc(f: ^Fn_Info) -> bool {
	if f.library != "prelude" || f.decl.body == nil do return false
	// What `any` panics about, as a rule it couldn't keep, is said at the test's line that asked for the value: `any` calls `panicAtCaller`.
	if f.owner == nil do return strings.has_prefix(f.name, "$any")
	switch f.owner.name {
	case "Choices": return true
	case "List", "MutList": return f.name == "$item"
	case "Duration": return f.name == "millis" || f.name == "seconds" || f.name == "minutes" || f.name == "hours"
	}
	return false
}

@(private = "file")
gen_variant_call :: proc(e: ^Expr, res: Res_Variant_Call) -> string {
	t := Type{kind = .Named, info = res.info, args = concrete_all(res.args)}
	ct := ctype(&t)
	variant := res.info.variants[res.index]
	params := make([]^Type, len(variant.payload))
	for p, i in variant.payload do params[i] = canon_in(p, res.info.params, t.args)
	if discard_temps() {
		for slot, i in res.slots do _ = value_as(slot, params[i])
		if !is_by_value_union(res.info) do _ = drop_of(ct)
		return "variant"
	}
	values := make([]string, len(res.slots), context.temp_allocator)
	for slot, i in res.slots do values[i] = value_as(slot, params[i])
	if is_by_value_union(res.info) {
		start := strings.builder_len(gf.fc.b)
		name := local_name("t")
		w("%s %s = {{.tag = %d}};", ct.name, name, res.index)
		for value, i in values {
			take(value)
			w("%s.as.%s.sl_p%d = %s;", name, c_variant(variant.name), i, value)
		}
		pend(name, ct)
		return name
	}
	struct_name := strings.trim_suffix(ct.name, " *")
	start := strings.builder_len(gf.fc.b)
	name := new_temp(ct, object_alloc(ct, tprintf("sl_alloc(sizeof(%s), %s)", struct_name, drop_of(ct))))
	w("%s->tag = %d;", name, res.index)
	for value, i in values {
		take(value)
		w("%s->as.%s.sl_p%d = %s;", name, c_variant(variant.name), i, value)
	}
	return name
}

@(private = "file")
gen_conversion :: proc(e: ^Expr, v: Call, res: Res_Conversion) -> string {
	value_expr := v.args[0].value
	if res.info.kind == .Prim {
		target := res.info.self_type
		from := canon(mono(value_expr.type))
		from_ct, to_ct := ctype(from), ctype(target)
		if from_ct == to_ct do return gen_expr(value_expr)
		if from.kind == .Prim && from.prim == .Decimal {
			// Only read.
			value := borrow(value_expr)
			if is_float_prim(target.prim) do return aprintf("((%s)sl_dec_to_double(%s))", to_ct.name, value)
			name := new_temp(ctype(t_int), tprintf("SL_DEC_TO_INT(%s, %s)", value, where_text(e.pos)))
			emit_unwind_check()
			if target.prim == .Int || target.prim == .I64 do return name
			narrowed := new_temp(to_ct, tprintf("SL_CONVERT(%s, %s, %s)", to_ct.name, name, where_text(e.pos)))
			emit_unwind_check()
			return narrowed
		}
		value := gen_expr(value_expr)
		take(value)
		if target.prim == .Decimal do return decimal_of(value, from)
		// A `float` too big for an `f32` doesn't fit, as a whole number too big for an `i8` doesn't. One too small to tell from zero is rounded.
		if target.prim == .F32 && from_ct.type.kind == .Prim && from_ct.type.prim == .Float {
			name := local_name("t")
			w("%s %s;", to_ct.name, name)
			emit_failed_check(tprintf("SL_FLOAT_TO_F32_FAILS(%s, &%s, %s)", value, name, where_text(e.pos)), "")
			return name
		}
		// To a float is otherwise a plain cast. From a float truncates, and that and narrowing an integer both trap if the result doesn't fit.
		if target.prim == .Float || target.prim == .F32 || from_ct.type.kind != .Prim {
			return aprintf("((%s)%s)", to_ct.name, value)
		}
		if is_float_prim(from_ct.type.prim) {
			lo, hi := float_to_int_range(target.prim)
			// The `_FAILS` form with or without tasks, as `sl_float_unfit` returns as far as clang knows.
			name := local_name("t")
			w("%s %s;", to_ct.name, name)
			emit_failed_check(tprintf("SL_FLOAT_TO_INT_FAILS(%s, %s, %s, %s, %s, &%s, %s)", to_ct.name, value, lo, hi, c_string(res.info.name), name, where_text(e.pos)), "")
			return name
		}
		return checked_temp(to_ct, "SL_CONVERT", value, where_text(e.pos))
	}
	// New and opaque types are their base in memory. What's given becomes the base first, as a `Cat` does to be held by `type Pet(Shown)`,
	// an `int` by `type U(int | string)`, and a function value that gives something by `type Handler(fn(int))`.
	value := gen_expr(value_expr)
	held := canon(mono(value_expr.type))
	if made := canon(mono(v.asks ? canon(mono(e.type)).args[0] : e.type)); made.kind == .Named && made.info.kind == .Distinct && made.info.base != nil {
		base := canon(subst(made.info.base, made.info.params, made.args))
		value = convert(value, held, base)
		held = base
	}
	if v.asks do return gen_ruled(e, res.info, value, canon(mono(e.type)).args[0], ctype(held))
	if !v.unchecked && !gf.in_decoder do gen_rule_check(e, res.info, value, ctype(held))
	return value
}

// Checks a value's rule once it's made. The rule gets its own reference to the value, as any function does.
@(private = "file")
gen_rule_check :: proc(e: ^Expr, info: ^Named_Info, value: string, ct: ^C_Type, of: ^Type = nil) {
	if e.rule_proved do return
	// `.expect("why")` on a make lends the value to its rule, as the `Result` it stands for would: the panic is what's different.
	ok := asks_rule(e, info, value, ct, of, lend = e == g.expected)
	if ok == "" do return
	why := tprintf("this isn't a valid `%s`, which has to satisfy `%s`", info.name, info.type_decl.rule_text)
	if e == g.expected {
		d := info.type_decl
		why = tprintf("%s: %s", g.expected_why, d.rule_message != "" ? d.rule_message : why)
	}
	if lab_enabled && !g.no_text && (e == g.expected || info.kind == .Distinct || info.kind == .Record) {
		if site, ok := gf.fc.lab_rules[e]; ok && !gf.fc.callers_place && gf.written_at == nil {
			site.why = strings.clone(why)
			gf.fc.lab_rules[e] = site
		}
	}
	w("if (!%s) sl_panic(%s, %s);", ok, where_text(e.pos), c_string(why))
	emit_unwind_check()
}

// Whether a value holds to its type's rule, as a C `bool`, or nothing if the type has no rule. The rule gets its own reference to the value,
// as any function does.
@(private = "file")
asks_rule :: proc(e: ^Expr, info: ^Named_Info, value: string, ct: ^C_Type, of: ^Type = nil, lend := false) -> string {
	rule := rule_of(info)
	if rule == nil do return ""
	// A generic type's rule is asked of the type this value is, which is what the expression that made it is.
	args: []^Type
	if len(rule.tparams) > 0 {
		made := canon(mono(of != nil ? of : e.type))
		if made.kind != .Named || made.info != info || len(made.args) != len(rule.tparams) do return ""
		args = made.args
	}
	inst := instance(rule, rule.tparams, args)
	if lab_enabled && !g.no_text && gf.emitting != nil && (info.kind == .Record || info.kind == .Distinct) {
		gf.fc.lab_rules[e] = {instance = inst}
	}
	// Lent, where the rule only reads it, as a call written out would be. A literal's own check still gives it a reference, as it always has.
	if lend && inst.lent_name != "" && param_borrowed(rule, 0) {
		ok := new_temp(ctype(t_bool), tprintf("%s(%s)", inst.lent_name, value))
		emit_unwind_check()
		return ok
	}
	if retain := retain_of(ct, value); retain != "" do w("%s", retain)
	ok := new_temp(ctype(t_bool), tprintf("%s(%s)", inst.name, value))
	emit_unwind_check()
	return ok
}

// What a float has to be, once truncated, to fit: `lo <= x < hi`. A double can hold these limits exactly, unlike the largest `int`.
@(private = "file")
float_to_int_range :: proc(p: Prim) -> (lo, hi: string) {
	#partial switch p {
	case .I8: return "-128.0", "128.0"
	case .I16: return "-32768.0", "32768.0"
	case .I32: return "-2147483648.0", "2147483648.0"
	case .U8: return "0.0", "256.0"
	case .U16: return "0.0", "65536.0"
	case .U32: return "0.0", "4294967296.0"
	case .U64: return "0.0", "18446744073709551616.0"
	}
	return "-9223372036854775808.0", "9223372036854775808.0"
}

@(private = "file")
gen_value_call :: proc(e: ^Expr, v: Call, res: Res_Value_Call) -> string {
	// `a?.run()`, where `run` is a field that holds a function: as with a method, the call only happens if there's a value.
	if field, is_field := v.callee.v.(Field_Expr); is_field && field.base.type != nil {
		base_type := canon(mono(field.base.type))
		if base_type.kind == .Named && base_type.info == option_info && (field_optional(field) || chain_is_optional(field.base)) {
			base := borrow(field.base)
			ct := ctype(mono(e.type))
			nothing := canon(mono(e.type)).kind == .Void
			result := local_name("t")
			if nothing do w("%s %s = 0;", ct.name, result)
			else do w("%s %s = {{.tag = 1}};", ct.name, result)
			w("if (%s.tag == 0) {{", base)
			push_frame()
			t := canon(mono(v.callee.type))
			// With a reference of its own, since its arguments can replace what holds it, and so can the closure while it runs.
			closure := new_owned_copy(ctype(t), field_place(tprintf("%s.as.v_f_Some.sl_p0", base), canon(base_type.args[0]), field.name))
			value := call_closure(closure, t, res)
			if nothing {
				// `a?.run()` with nothing to return.
			} else if ctype(t.ret) == ct {
				take(value)
				w("%s = %s;", result, value)
			} else {
				take(value)
				w("%s.tag = 0;", result)
				w("%s.as.v_f_Some.sl_p0 = %s;", result, value)
			}
			pop_frame()
			w("}}")
			pend(result, ct)
			return result
		}
	}
	// A closure in a `var` field can replace itself while it runs, and mustn't be freed until it finishes, so it needs a reference.
	replaceable := borrows_in_place(v.callee) && !(is_place(v.callee) && stays_put(v.callee))
	callee := replaceable ? gen_expr(v.callee) : borrow(v.callee)
	return call_closure(callee, canon(mono(v.callee.type)), res)
}

// Which of a function value's parameters its C function takes as a pointer to the caller's copy. x86-64 has six registers for `self` and the
// first arguments, and a `Decimal` that doesn't fit what's left goes on the stack, which the caller writes twice to retain it and the callee
// reads back: through a function value, `fn(Decimal, Decimal, Decimal)` took 5.5 ns a call that way, and 4.6 with the last by pointer. Both ends
// work it out from the parameters' types alone, so they agree. It's the same on every target, though others have more registers, as the C a
// program becomes doesn't depend on where it's compiled or for what, and a pointer costs them next to nothing. Every program without such a
// function value has the C it had.
closure_takes_pointer :: proc(params: []^Type) -> []bool {
	out := make([]bool, len(params), context.temp_allocator)
	used := 1
	for p, i in params {
		switch ctype(p).name {
		case "SlDecimal":
			if used + 2 <= 6 {
				used += 2
			} else {
				out[i] = true
				used += 1
			}
		case "double", "float":
		case:
			used += 1
		}
	}
	return out
}

@(private = "file")
call_closure :: proc(callee: string, t: ^Type, res: Res_Value_Call) -> string {
	args := gen_args(res.slots, t.params, nil)
	by_pointer := closure_takes_pointer(t.params)
	fn_cast := strings.builder_make(context.temp_allocator)
	sbprintf(&fn_cast, "(%s (*)(SlClosure *", ctype(t.ret).name)
	for p, i in t.params do sbprintf(&fn_cast, by_pointer[i] ? ", const %s *" : ", %s", ctype(p).name)
	strings.write_string(&fn_cast, "))")
	call := strings.builder_make(context.temp_allocator)
	sbprintf(&call, "((%s%s->fn))(%s", strings.to_string(fn_cast), callee, callee)
	for a, i in args {
		take(a)
		if by_pointer[i] do sbprintf(&call, ", (const %s[1]){{%s}}", ctype(t.params[i]).name, a)
		else do sbprintf(&call, ", %s", a)
	}
	strings.write_string(&call, ")")
	name := new_temp(ctype(t.ret), strings.to_string(call))
	emit_unwind_check()
	return name
}

@(private = "file")
gen_record :: proc(e: ^Expr, v: Record_Lit) -> string {
	res := e.res.(Res_Record)
	t := canon(&Type{kind = .Named, info = res.info, args = concrete_all(res.args)})
	ct := ctype(t)

	// What the checker made as a constant, as an `@` path, with nothing in it that's only known when the program runs (`@Order.lines[2]`, but
	// not `@Order.lines[i]`), is laid out once, as a top-level `let`'s value is, so making one never allocates or counts.
	if v.constant {
		name := resolved_data(e) ? constant_data(e, t) : ""
		if lab_enabled && !g.no_text && lab_field_path(t) do gf.fc.lab_paths[e] = {t, name}
		if name != "" do return name
	}

	if res.variant >= 0 && is_enum(res.info) do return unit_object(ct, res.variant)
	declared: []Field = res.info.fields
	if res.variant >= 0 do declared = res.info.variants[res.variant].fields
	// A `StringTemplate`, for the length of the call: immortal, and the closure in it stays pending, to be released after the call.
	if v.on_stack {
		closure := gen_expr(v.fields[0].value)
		id := next_id()
		w("%s record_%d;", strings.trim_suffix(ct.name, " *"), id)
		w("record_%d.h.rc = 1; record_%d.h.flags = SL_IMMORTAL; record_%d.h.size_class = 0; record_%d.h.drop = NULL;", id, id, id, id)
		w("record_%d.%s = %s;", id, c_field(v.fields[0].name), closure)
		name := local_name("t")
		w("%s %s = &record_%d;", ct.name, name, id)
		return name
	}
	discard := discard_temps()
	values: []string
	if !discard do values = make([]string, len(v.fields), context.temp_allocator)
	for field, i in v.fields {
		field_type := t_void
		for f in declared {
			if f.name == field.name do field_type = canon_in(f.type, res.info.params, t.args)
		}
		value: string
		if field.from_default {
			// It was checked with the type's own parameters, which is what `items: List<T> = []` is written in terms of.
			from_before, to_before := gf.fc.from, gf.fc.to
			gf.fc.from, gf.fc.to = res.info.params, t.args
			value = value_as(field.value, field_type)
			gf.fc.from, gf.fc.to = from_before, to_before
		} else {
			value = value_as(field.value, field_type)
		}
		if !discard do values[i] = value
	}

	struct_name := strings.trim_suffix(ct.name, " *")
	if is_by_value_union(res.info) {
		unsupported(e.pos, e.end, "named fields in this union")
		return "0"
	}
	drop := drop_of(ct)
	name := "record"
	if !discard {
		name = new_temp(ct, object_alloc(ct, tprintf("sl_alloc(sizeof(%s), %s)", struct_name, drop)))
		if res.variant >= 0 do w("%s->tag = %d;", name, res.variant)
		for field, i in v.fields {
			take(values[i])
			if res.variant >= 0 {
				w("%s->as.%s.%s = %s;", name, c_variant(res.info.variants[res.variant].name), c_field(field.name), values[i])
			} else {
				w("%s->%s = %s;", name, c_field(field.name), values[i])
			}
		}
	}
	// Made through a type parameter, the type may have no rule, and then it's always `Ok`. A variant has none.
	if v.asks do return gen_ruled(e, res.variant < 0 ? res.info : nil, name, t, ct)
	// A decoder checks the rule itself, so breaking it is a problem to report, not a panic.
	if res.variant < 0 && !gf.in_decoder do gen_rule_check(e, res.info, name, ct)
	return name
}

// A value just made whose rule wasn't asked in a build: an `Ok` if it holds to it, and otherwise an `Err` saying which rule it breaks.
// Without a rule, it's always `Ok`.
@(private = "file")
gen_ruled :: proc(e: ^Expr, info: ^Named_Info, made: string, t: ^Type, ct: ^C_Type) -> string {
	result_ct := ctype(canon(mono(e.type)))
	ok := info != nil ? asks_rule(e, info, made, ct, t, lend = true) : ""
	result := local_name("t")
	take(made)
	w("%s %s = {{.tag = 0}};", result_ct.name, result)
	if ok == "" {
		w("%s.as.v_f_Ok.sl_p0 = %s;", result, made)
	} else {
		w("if (%s) {{ %s.as.v_f_Ok.sl_p0 = %s; }} else {{ %s %s.tag = 1; %s.as.v_f_Err.sl_p0 = %s; }}", ok, result, made, release_of(ct, made), result, result, rule_refusal(info))
	}
	pend(result, result_ct)
	return result
}

// The `Refusal` a type's rule fails with, laid out once as an immortal object, as literal data is, so a failure stores a pointer and
// allocates nothing, as a string literal did. Its code and message are what the rule's `else` says, or `invalid` and "this value isn't valid",
// which is what a decoder tells a client of a rule with none. Its `rule`, for a developer, is the type and the rule as written, and only a rule
// with no `else` has one, as one with an `else` has its own words. A generic type's instances share one, as nothing in it names their arguments.
@(private = "file")
rule_refusal :: proc(info: ^Named_Info) -> string {
	if name, ok := g.refusals[info]; ok do return name
	d := info.type_decl
	code := d.rule_code != "" ? d.rule_code : "invalid"
	message := d.rule_message != "" ? d.rule_message : "this value isn't valid"
	t := named_type(refusal_info, nil)
	rule_field: Field
	for f in refusal_info.fields do if f.name == "rule" do rule_field = f
	option := canon(rule_field.type)
	none, some := -1, -1
	for v, i in option.info.variants {
		if v.name == "None" do none = i
		if v.name == "Some" do some = i
	}
	rule := tprintf("{{.tag = %d}}", none)
	if d.rule_message == "" do rule = tprintf("{{.tag = %d, .as.%s = {{.sl_p0 = %s, }}}}", some, c_variant("Some"), string_literal(tprintf("this isn't a valid `%s`, which has to satisfy `%s`", info.name, d.rule_text)))
	ct := ctype(t)
	body := tprintf(", .%s = %s, .%s = %s, .%s = %s, ", c_field("code"), string_literal(code), c_field("message"), string_literal(message), c_field("rule"), rule)
	id := content_id("const", tprintf("%s {%s", ct.name, body))
	sbprintf(&g.protos, "static %s const_%d = {{%s%s}};\n", strings.trim_suffix(ct.name, " *"), id, IMMORTAL_HEADER, body)
	name := aprintf("(&const_%d)", id)
	g.refusals[info] = name
	return name
}

// `value with { field: x }`: in place if nothing else holds the value, and otherwise a copy.
@(private = "file")
gen_with :: proc(e: ^Expr, v: With_Expr) -> string {
	t := canon(mono(v.base.type))
	ct := ctype(t)
	into := g.with_into
	g.with_into = ""
	to := canon(mono(e.type))
	if v.asks do to = to.args[0]
	// A value of a union whose variants hold nothing has no fields to change, and a copy would be an object that's never let go: it's itself.
	if held := t.kind == .Variant ? parent_of(t) : t; held.kind == .Named && is_enum(held.info) {
		base := gen_expr(v.base)
		// Given other type arguments, it's that type's object for the same variant, which `with` only takes once it's known.
		if ctype(to) != ctype(held) && t.kind == .Variant do base = unit_object(ctype(to), t.variant)
		if v.asks do return gen_ruled(e, to.info, base, to, ctype(to))
		return base
	}
	if to.kind == .Named && t.kind == .Named && ctype(to) != ct {
		made := gen_with_other_args(v, t, to)
		if v.asks do return gen_ruled(e, to.info, made, to, ctype(to))
		return made
	}
	if !v.asks && into != "" && changes_one_of_its_fields(v) do return gen_with_in_place(e, v, into, t, ct)
	base := gen_expr(v.base)
	take(base)
	name := local_name("t")
	w("%s %s = %s;", ct.name, name, base)
	pend(name, ct)

	values := make([dynamic]string, context.temp_allocator)
	for field in v.fields {
		f, _ := find_field(t, field.name)
		append(&values, value_as(field.value, f.type))
	}

	clone := clone_fn(ct, t)
	w("if (!sl_is_unique(%s)) {{ %s c = %s(%s); sl_release(%s); %s = c; }}", name, ct.name, clone, name, name, name)
	for field, i in v.fields {
		f, _ := find_field(t, field.name)
		field_ct := ctype(f.type)
		place := field_place(name, t, field.name)
		if rel := release_of(field_ct, place); rel != "" do w("%s", rel)
		take(values[i])
		w("%s = %s;", place, values[i])
	}
	if v.asks do return gen_ruled(e, t.info, name, t, ct)
	if t.kind == .Named && !gf.in_decoder do gen_rule_check(e, t.info, name, ct)
	return name
}

// `r = r with { names: r.names.put(k, v) }`, which would copy the map every time, because the record still holds it while it's being added to. If nothing else has the
// record, nothing can see it either, so the map's taken out of it for the call, and the record itself is reused.
@(private = "file")
changes_one_of_its_fields :: proc(v: With_Expr) -> bool {
	if len(v.fields) != 1 do return false
	value := v.fields[0].value
	res, is_call := value.res.(Res_Call)
	if !is_call || !makes_a_changed_copy(res) do return false
	receiver, is_field := res.receiver.v.(Field_Expr)
	return is_field && !field_optional(receiver) && receiver.name == v.fields[0].name && same_place(receiver.base, v.base)
}

@(private = "file")
gen_with_in_place :: proc(e: ^Expr, v: With_Expr, into: string, t: ^Type, ct: ^C_Type) -> string {
	field := v.fields[0]
	f, _ := find_field(t, field.name)
	field_ct := ctype(f.type)
	unique := local_name("u")
	w("bool %s = sl_is_unique(%s);", unique, into)
	g.reuse_field, g.reuse_when = field_place(into, t, field.name), unique
	value := value_as(field.value, f.type)
	take(value)
	name := local_name("t")
	clone := clone_fn(ct, t)
	w("%s %s = %s;", ct.name, name, into)
	w("if (%s) {{ %s = NULL; }} else {{ %s = %s(%s); }}", unique, into, name, clone, name)
	place := field_place(name, t, field.name)
	if rel := release_of(field_ct, place); rel != "" do w("%s", rel)
	w("%s = %s;", place, value)
	pend(name, ct)
	if t.kind == .Named && !gf.in_decoder do gen_rule_check(e, t.info, name, ct)
	return name
}

// `with` that gives a `T` another value is another type in C, so it's always a new object, sharing what isn't replaced with the old one.
@(private = "file")
gen_with_other_args :: proc(v: With_Expr, from, to: ^Type) -> string {
	base := gen_expr(v.base)
	values := make([]string, len(to.info.fields), context.temp_allocator)
	for field in v.fields {
		for f, i in to.info.fields {
			if f.name == field.name do values[i] = value_as(field.value, canon_in(f.type, to.info.params, to.args))
		}
	}
	ct := ctype(to)
	name := new_temp(ct, object_alloc(ct, tprintf("sl_alloc(sizeof(%s), %s)", strings.trim_suffix(ct.name, " *"), drop_of(ct))))
	for f, i in to.info.fields {
		if values[i] != "" {
			take(values[i])
			w("%s->%s = %s;", name, c_field(f.name), values[i])
			continue
		}
		place := field_place(base, from, f.name)
		w("%s->%s = %s;", name, c_field(f.name), place)
		if r := retain_of(field_ctype(from, f.type), place); r != "" do w("%s", r)
	}
	return name
}

@(private = "file")
clone_fn :: proc(ct: ^C_Type, t: ^Type) -> string {
	name := aprintf("clone_%d", ct.id)
	if ct.clone do return name
	ct.clone = true
	struct_name := strings.trim_suffix(ct.name, " *")
	sbprintf(&g.protos, "static %s %s(%s from);\n", ct.name, name, ct.name)
	b := strings.builder_make(context.temp_allocator)
	sbprintf(&b, "static %s %s(%s from) {{\n  %s out = %s;\n", ct.name, name, ct.name, ct.name, object_alloc(ct, tprintf("sl_alloc(sizeof(%s), %s)", struct_name, drop_of(ct))))
	// Past the header, as another thread can be changing the count of what's shared.
	body := tprintf("  memcpy((char *)out + sizeof(SlObj), (const char *)from + sizeof(SlObj), sizeof(%s) - sizeof(SlObj));\n", struct_name)
	strings.write_string(&b, ct.root ? tprintf("  size_t at = out->sl_root;\n%s  out->sl_root = at;\n", body) : body)
	base := t
	if base.kind == .Variant do base = parent_of(base)
	if base.info.kind == .Union {
		strings.write_string(&b, "  switch (out->tag) {\n")
		for _, i in base.info.variants {
			sbprintf(&b, "  case %d:\n", i)
			for slot in variant_slots(base, i) {
				if r := retain_of(slot.ct, tprintf("out->as.%s.%s", c_variant(base.info.variants[i].name), slot.name)); r != "" do sbprintf(&b, "    %s\n", r)
			}
			strings.write_string(&b, "    break;\n")
		}
		strings.write_string(&b, "  default: break;\n  }\n")
	} else {
		for f in base.info.fields {
			if r := retain_of(field_ctype(base, f.type), tprintf("out->%s", c_field(f.name))); r != "" do sbprintf(&b, "  %s\n", r)
		}
	}
	strings.write_string(&b, "  return out;\n}\n\n")
	// The ordinary walk can request a clone before lowering replaces its
	// caller. When it already starts at a cut, let the splitter follow it
	// from surviving C (including a later lab replacement bridge).
	start := strings.builder_len(g.funcs)
	strings.write_string(&g.funcs, strings.to_string(b))
	if made := lab_con_clone(&g, ct); made != nil {
		lab_con_cut(start, made.name, made)
	} else if g.lab_split_size > 0 && !g.no_text && (start == 0 || len(g.cuts) > 0 && g.cuts[len(g.cuts)-1].end == start) {
		append(&g.cuts, Cut{reached = {g.reached_from, len(g.reached)}, end = strings.builder_len(g.funcs),
		                    name = name, only_function = name})
	}
	return name
}

/*
Closures. Each lambda is a C function and a struct of what it captures. A generic function's lambda is one for each instance, and many lambdas are the same
anyway, as `() => {}` is. The linker can't keep one of each, as each one's address is taken. So in a build that keeps no names (`merge_closures`), the
struct is named for what it holds and the function for its C, and closures that are the same are one. Nothing goes by which function a closure has: two
closures are equal only if they're the same object, and the runtime finds a closure's drop by its header, never by its function. What's lost is a name in
a backtrace, and a stripped build has none. A build that keeps them names each closure after the function it's in, for a backtrace and a debugger.
*/
@(private = "file")
lambda_environment :: proc(e: ^Expr, id: string, res: Res_Lambda, capture_cts: []^C_Type, lab_entry: bool) -> (string, string) {
	if g.no_text {
		// Reachability can diagnose an unbounded type, and visits can
		// request the concrete layouts of fields. Keep both in order.
		for b, i in res.captures {
			value := mono(b.type)
			if reaches_anything(value) && !b.boxed do _ = visit_of(capture_cts[i], value, "", "")
		}
		return "", "drop"
	}
	// Merged, see "Closures": its struct is named for what's in it, so closures that hold the same things are one struct.
	env := aprintf("Env_%s", id)
	fields := strings.builder_make(context.temp_allocator)
	for ct, i in capture_cts do sbprintf(&fields, "  %s sl_c%d;\n", ct.name, i)
	if merge_closures {
		env = aprintf("Env_%d", stable_id(tprintf("env %s", strings.to_string(fields))))
	} else if lab_entry {
		// Share by exact field types. A leading zero keeps this private
		// id space apart from adapted functions' unpadded Env_<stable_id>
		// within the same reserved family of C names.
		env = aprintf("Env_0%d", stable_id_in(strings.to_string(fields), &g.lab_env_ids))
	}
	if env not_in g.closures_made {
		g.closures_made[env] = true
		sbprintf(&g.types, "typedef struct {{\n  SlClosure c;\n%s}} %s;\n", strings.to_string(fields), env)
	}
	if debug_lines {
		sbprintf(&g.debug_types, "'Env_%s':('env','',[", id)
		for b in res.captures do sbprintf(&g.debug_types, "'%s',", b.name)
		strings.write_string(&g.debug_types, "]),\n")
	}
	drop := strings.builder_make(context.temp_allocator)
	sbprintf(&drop, "\n  %s *x = (%s *)o;\n", env, env)
	for ct, i in capture_cts {
		if rel := release_of(ct, tprintf("x->sl_c%d", i)); rel != "" do sbprintf(&drop, "  %s\n", rel)
	}
	// A closure is only reached through a `fn`, so it can only be on a cycle through what it captured if that could lead to one too.
	trace := strings.builder_make(context.temp_allocator)
	slots := make([]Lab_Mem_Slot, len(capture_cts), context.temp_allocator)
	for b, i in res.captures {
		value := mono(b.type)
		slots[i] = {capture_cts[i], value, tprintf("sl_c%d", i), tprintf(" captures %s%s", b.boxed ? "var " : "", b.name), capture_cts[i].rc, .None}
		if !reaches_anything(value) do continue
		slots[i].visit = b.boxed ? .Object : lab_mem_slot_of(capture_cts[i], value, "", "").visit
		label := c_string(tprintf(" captures %s%s", b.boxed ? "var " : "", b.name))
		if b.boxed {
			sbprintf(&trace, "  visit((SlObj *)x->sl_c%d, %s);\n", i, label)
		} else if v := visit_of(capture_cts[i], value, tprintf("x->sl_c%d", i), label); v != "" {
			sbprintf(&trace, "  %s\n", v)
		}
	}
	shared := make([dynamic]Share_Field, context.temp_allocator)
	layout := strings.builder_make(context.temp_allocator)
	strings.write_string(&layout, "closure")
	for ct, i in capture_cts {
		append(&shared, Share_Field{ct, tprintf("x->sl_c%d", i), ""})
		sbprintf(&layout, ", %s", place_of(ct))
	}
	env_drop := define_drop({
		own = tprintf("env_%s", id),
		plain_header = 24,
		plain_fields = capture_cts,
		struct_name = env,
		body = strings.to_string(drop),
		share = {struct_name = env, fields = shared[:], plain_header = 24}, // SlClosure
		trace = strings.to_string(trace),
		shape = {kind = .Fields, header = 24, slots = slots},
		label = position_string(c_string(tprintf("closure at %s:%d", path_at(gf.file, e.pos.offset), e.pos.line))),
		layout = strings.to_string(layout),
	})
	return env, env_drop
}

@(private = "file")
gen_lambda :: proc(e: ^Expr, v: Lambda) -> string {
	res := e.res.(Res_Lambda)
	t := canon(mono(e.type))
	reached_from := max(g.reached_from, len(g.reached) - 1) // `reach` leaves out one that's the same as the last
	at := next_id()
	id := aprintf("%s_%d", gf.fc.name, at) // named after the function it's in, and its place there
	ret_ct := ctype(t.ret)

	// What it captures: copies of immutable values, and for a `var` the box it lives in.
	capture_cts := make([]^C_Type, len(res.captures))
	for b, i in res.captures {
		value_ct := ctype(mono(b.type))
		capture_cts[i] = b.boxed ? box_ct(value_ct) : value_ct
	}
	lab_entry := lab_enabled && !g.no_text && !merge_closures && !test_cover && !debug_lines
	env, env_drop := lambda_environment(e, id, res, capture_cts, lab_entry)

	// What it takes, after its name. A merged one's name is only known once its C is.
	takes := strings.builder_make(context.temp_allocator)
	by_pointer := closure_takes_pointer(t.params)
	fn_name: string
	if !g.no_text {
		strings.write_string(&takes, "(SlClosure *self")
		for p, i in t.params do sbprintf(&takes, by_pointer[i] ? ", const %s *sl_p%d" : ", %s sl_a%d", declared_ctype(p), i)
		strings.write_string(&takes, ")")
		fn_name = aprintf("lambda_%s", id)
		if !merge_closures && !lab_entry do sbprintf(&g.protos, "static %s %s%s;\n", ret_ct.name, fn_name, strings.to_string(takes))
	}

	// The function itself, in its own context.
	outer := gf.fc
	ctx := Fn_Ctx {
		from   = outer.from,
		to     = outer.to,
		ret    = t.ret,
		parent = outer,
		name   = id,
		debug  = outer.debug,
		shown  = outer.shown != "" ? tprintf("closure in %s", strings.trim_prefix(outer.shown, "closure in ")) : "",
		since_part = outer.since_part,
	}
	scratch := g.lambda_scratch
	if scratch == nil {
		scratch = new(Fn_Ctx)
		scratch.b = strings.builder_make()
	} else {
		g.lambda_scratch = scratch.parent
	}
	borrow_walk(&ctx, scratch)
	ctx.b = scratch.b
	strings.builder_reset(&ctx.b)
	gf.fc = &ctx
	push_frame()
	if !g.no_text {
		if !lab_entry || len(res.captures) != 0 do sbprintf(&ctx.b, "%s *env = (%s *)self;\n", env, env)
		for p, i in t.params {
			if by_pointer[i] do sbprintf(&ctx.b, "%s sl_a%d = *sl_p%d;\n", declared_ctype(p), i, i)
		}
	}
	for b, i in res.captures {
		ctx.names[b] = b.boxed ? aprintf("env->sl_c%d->v", i) : aprintf("env->sl_c%d", i)
	}
	before_fold := strings.builder_len(ctx.b)
	unasked_captures(&ctx, res.captures, v.body)
	prologue := strings.builder_len(ctx.b)
	for b, i in res.params do declare_owned(b, tprintf("sl_a%d", i))

	if block, is_block := v.body.v.(Block_Expr); is_block {
		discard := canon(t.ret).kind == .Void
		if discard {
			if lab_entry && len(block.block.stmts) != 0 {
				if stmt, ok := block.block.stmts[len(block.block.stmts)-1].v.(Expr_Stmt); ok do ctx.lab_tail = stmt.expr
			}
			emit_block(block.block)
			pop_frame()
			write_boundary("return 0;\n")
		} else {
			result := local_name("r")
			w("%s %s = %s;", ret_ct.name, result, ret_ct.zero)
			emit_block_value(block.block, result, t.ret)
			pop_frame()
			w("return %s;", result)
		}
	} else if canon(t.ret).kind == .Void {
		if lab_entry do ctx.lab_tail = v.body
		mark_line(v.body.pos)
		emit_discarded(v.body)
		flush_temps()
		pop_frame()
		write_boundary("return 0;\n")
	} else {
		mark_line(v.body.pos)
		value := value_as(v.body, t.ret)
		take(value)
		flush_temps()
		result := local_name("r")
		w("%s %s = %s;", ret_ct.name, result, value)
		pop_frame()
		w("return %s;", result)
	}
	write_it := !g.no_text
	lowered_as := "" // the IR function that C enters
	pending: Lab_Callback_Entry
	if lab_entry {
		g.lab_lambda_total += 1
		gap: Lab_Gap
		size := strings.builder_len(ctx.b)
		kept_key: u64
		if g.lab_keeping != nil {
			kept_key = lab_body_key(&ctx, lab_kept_source(g.lab_keeping, gf.file, e.pos, e.end), t.params, t.ret, reached_from)
			for b in res.captures do kept_key = lab_kept_word(kept_key, lab_kept_deep(g.lab_keeping, mono(b.type)) ~ (b.boxed ? 1 : 0))
			// Whether enough C has been written decides how it's entered: see `lab_callback_entry`.
			split := g.lab_split_size > 0 && (strings.builder_len(g.protos) + strings.builder_len(g.funcs)) / g.lab_split_size >= 2
			kept_key = lab_kept_word(kept_key, u64(prologue) << 2 | (v.on_stack ? 1 : 0) | (split ? 2 : 0))
		}
		entry, direct, reused := lab_reuse_lambda(&ctx, kept_key, prologue, &pending)
		if !reused {
			if g.lab_saving != nil do lab_save_begin(&g)
			callbacks := len(g.lab_callbacks)
			entry, direct = lab_lower_lambda(&g, e, v, res, t, by_pointer, prologue, fn_name, capture_cts, &pending, lab_gaps ? &gap : nil)
			if g.lab_saving != nil {
				callback, entered := pending, u8(pending.name != "" ? 1 : 0)
				if len(g.lab_callbacks) > callbacks do callback, entered = g.lab_callbacks[callbacks], 2
				lab_save_end(&g, kept_key, entry != "", direct || entry == "" ? "" : strings.to_string(ctx.b)[prologue:], entry, direct, callback, entered)
			}
		}
		if g.lab_keeping != nil do lab_keep_body(g.lab_keeping, fn_name, kept_key, entry, direct ? "direct" : "typed", tprintf("%v", pending), strings.to_string(ctx.b))
		if entry != "" {
			g.lab_lambda_bodies += 1
			if !direct do lowered_as = entry
			if direct {
				if entry != fn_name do g.lab_lambda_direct += 1
				fn_name, write_it = entry, false
			}
		} else if lab_gaps {
			if gap.pos.line == 0 do gap.pos = e.pos
			if gap.reason == "" do gap.reason = "fallthrough"
			append(&g.lab_fallbacks, Lab_Fallback{fn_name, path_at(gf.file, gap.pos.offset), int(gap.pos.line), size, aprintf("lambda %s", gap.reason), strings.clone(gap.detail)})
		}
		sbprintf(&g.protos, "%s %s %s%s;\n", write_it ? "static" : "extern", ret_ct.name, fn_name, strings.to_string(takes))
	}
	if merge_closures && !g.no_text {
		key := strings.builder_make(context.temp_allocator)
		sbprintf(&key, "lambda %s%s\x00", ret_ct.name, strings.to_string(takes))
		strings.write_string(&key, strings.to_string(ctx.b))
		fn_name = aprintf("lambda_%d", stable_id(strings.to_string(key)))
		write_it = fn_name not_in g.closures_made
		if write_it {
			g.closures_made[fn_name] = true
			sbprintf(&g.protos, "static %s %s%s;\n", ret_ct.name, fn_name, strings.to_string(takes))
		}
	}
	if write_it {
		start := strings.builder_len(g.funcs)
		write_function(tprintf("static %s %s%s", ret_ct.name, fn_name, strings.to_string(takes)), &ctx, e.pos)
		if pending.name != "" {
			append(&g.lab_pending_callbacks, Lab_Pending_Callback{pending, {start, strings.builder_len(g.funcs)}})
		}
		// A place to cut too, as nothing else is half written now, so a function with many closures doesn't make one file much bigger than the rest.
		cut := Cut{reached = {g.reached_from, len(g.reached)}, end = strings.builder_len(g.funcs), name = fn_name}
		indirect := false
		for p in by_pointer do indirect ||= p
		if lowered_as != "" && pending.name == "" && !indirect {
			body: ^Lab_Function
			#reverse for &fn in g.lab do if fn.name == lowered_as {
				body = &fn
				break
			}
			types := make([]^Type, len(res.captures), context.temp_allocator)
			for b, i in res.captures do types[i] = mono(b.type)
			cut.memory = lab_con_lambda(&g, fn_name, body, t, res.captures, capture_cts, ctx.names, types)
		} else if lab_entry && lowered_as == "" && pending.name == "" && !indirect && !test_cover {
			cut.memory = lab_con_idle(&g, fn_name, strings.to_string(ctx.b), t.params, ret_ct)
		}
		if cut.memory != nil {
			// C's text has the closure before it, and what that needed.
			if len(g.cuts) == 0 || g.cuts[len(g.cuts)-1].end < start do append(&g.cuts, Cut{reached = cut.reached, end = start, name = fn_name})
			cut.only_function, cut.kept = fn_name, true
		}
		append(&g.cuts, cut)
	}
	gf.fc = outer
	recycle_walk(&ctx, scratch)
	scratch.b, scratch.parent = ctx.b, g.lambda_scratch
	g.lambda_scratch = scratch
	if discard_temps() {
		_ = ctype(t)
		for b in res.captures do _ = local_place(outer, b)
		return "temp"
	}

	capture_place :: proc(ctx: ^Fn_Ctx, b: ^Binding) -> string {
		place := local_place(ctx, b)
		// Capture the box itself, including inside another closure.
		return b.boxed ? strings.trim_suffix(place, "->v") : place
	}
	// Only a guaranteed split links the optimized reference runtime. For
	// empty and scalar-only captures there's no retain to offset another call.
	compact, refs := false, false
	if lab_entry && !v.on_stack && g.lab_split_size > 0 && g.lab_ref_runtime != .Inline &&
	   (strings.builder_len(g.protos) + strings.builder_len(g.funcs)) / g.lab_split_size >= 2 {
		n := 0
		for ct in capture_cts do if ct.heap && ct.rc && ct.drop == "" do n += 1
		compact = n > 0
		refs = compact && n == len(capture_cts) && n <= 4
	}

	// Making the closure. One that can't outlive the call goes on the stack, immortal so nothing frees it, and releasing what it captured is left for later.
	// Merged, its name is from its place in the function alone, so that function's C is the same wherever it is.
	start := strings.builder_len(outer.b)
	name: string
	// The ordinary C fallback can also keep small, uncounted environments
	// locally. No drop or pending temporary is needed, even on failure.
	local_child := lab_entry && outer.lab_child == e && !v.on_stack && len(capture_cts) <= 8
	if local_child {
		for ct in capture_cts do if ct.rc || ct.drop != "" || ct.name != "bool" && !lab_slot_word(ct) do local_child = false
	}
	if local_child {
		name = local_name("t")
		sbprintf(&outer.b, "%s e%s = {{{{%s, (void *)%s}}", env, name, IMMORTAL_HEADER, fn_name)
		for b in res.captures do sbprintf(&outer.b, ", %s", capture_place(outer, b))
		w("}};\nSlClosure *%s = &e%s.c;", name, name)
	} else if v.on_stack {
		local := merge_closures ? aprintf("env_%d", at) : aprintf("env_%s", id)
		w("%s %s;", env, local)
		w("%s.c.h.rc = 1; %s.c.h.flags = SL_IMMORTAL; %s.c.h.size_class = 0; %s.c.h.drop = NULL;", local, local, local, local)
		stack_ct := new(C_Type)
		stack_ct^ = ctype(t)^
		stack_ct.drop = env_drop
		name = new_temp(stack_ct, tprintf("(%s)&%s", stack_ct.name, local))
	} else if compact {
		lab_env_helpers(&g)
		if refs {
			args := strings.builder_make(context.temp_allocator)
			for b in res.captures do sbprintf(&args, ", %s", capture_place(outer, b))
			name = new_temp(ctype(t), tprintf("fn_0_env%d(%s, (void *)%s%s)", len(capture_cts), env_drop, fn_name, strings.to_string(args)))
		} else {
			name = new_temp(ctype(t), tprintf("fn_0_env(sizeof(%s), %s, (void *)%s)", env, env_drop, fn_name))
		}
	} else {
		name = new_temp(ctype(t), tprintf("sl_alloc(sizeof(%s), %s)", env, env_drop))
	}
	if lab_enabled && !g.no_text && lab_closure_type(t) {
		// Record the physical layout here, where even a captured var has
		// already been replaced by its actual box pointer.
		closure := Lab_Closure{entry = fn_name, env = env, drop = env_drop, captures = len(capture_cts)}
		for ct, i in capture_cts {
			if i == len(closure.slots) do break
			switch ct.name {
			case "bool", "uint8_t", "int8_t":    closure.slots[i] = 1
			case "uint16_t", "int16_t":          closure.slots[i] = 2
			case "uint32_t", "int32_t", "float": closure.slots[i] = 4
			case: closure.slots[i] = lab_slot_word(ct) ? 8 : g.lab_word_unions[ct] ? 16 : 0
			}
		}
		outer.lab_lambdas[e] = closure
		outer.lab_lambdas_by_type[strings.clone(tprintf("%p|%s", e, lab_signature_key(t)))] = closure
	}
	if refs || local_child do return name
	if !compact do w("%s->fn = (void *)%s;", name, fn_name)
	for b, i in res.captures {
		place := capture_place(outer, b)
		if compact && capture_cts[i].heap && capture_cts[i].rc && capture_cts[i].drop == "" {
			w("((%s *)%s)->sl_c%d = lab_ref_get_obj(%s);", env, name, i, place)
			continue
		}
		w("((%s *)%s)->sl_c%d = %s;", env, name, i, place)
		if r := retain_of(capture_cts[i], place); r != "" do w("%s", r)
	}
	return name
}

@(private = "file")
arithmetic :: proc(op: Binary_Op, a, b: string, t: ^Type, pos: Pos, own := 0) -> string {
	ct := ctype(t)
	n := held_number(t)
	is_float := n.kind == .Prim && is_float_prim(n.prim)
	where_at := where_text(pos)
	if n.kind == .Prim && n.prim == .Decimal {
		// The checker made `/` a multiplication by the reciprocal of what it divides by, which it wrote out. `own` says which sides the
		// operation lets go of itself: see `take_operand`.
		#partial switch op {
		case .Add: return aprintf("SL_DEC_ADD(%s, %s, %d, %s)", a, b, own, where_at)
		case .Sub: return aprintf("SL_DEC_SUB(%s, %s, %d, %s)", a, b, own, where_at)
		case .Mul, .Div: return aprintf("SL_DEC_MUL(%s, %s, %d, %s)", a, b, own, where_at)
		case .Rem: return aprintf("SL_DEC_REM(%s, %s, %d, %s)", a, b, own, where_at)
		}
	}
	#partial switch op {
	case .Add: return is_float ? aprintf("(%s + %s)", a, b) : aprintf("SL_ADD(%s, %s, %s, %s)", ct.name, a, b, where_at)
	case .Sub: return is_float ? aprintf("(%s - %s)", a, b) : aprintf("SL_SUB(%s, %s, %s, %s)", ct.name, a, b, where_at)
	case .Mul: return is_float ? aprintf("(%s * %s)", a, b) : aprintf("SL_MUL(%s, %s, %s, %s)", ct.name, a, b, where_at)
	case .Div: return is_float ? aprintf("(%s / %s)", a, b) : aprintf("SL_DIV(%s, %s, %s, %s)", ct.name, a, b, where_at)
	case .Rem: return is_float ? aprintf("fmod(%s, %s)", a, b) : aprintf("SL_REM(%s, %s, %s, %s)", ct.name, a, b, where_at)
	case .Add_Wrap, .Sub_Wrap, .Mul_Wrap:
		// Unsigned arithmetic wraps by definition, and casting back to the signed type does what's wanted.
		symbol := op == .Add_Wrap ? "+" : (op == .Sub_Wrap ? "-" : "*")
		return aprintf("((%s)((uint64_t)%s %s (uint64_t)%s))", ct.name, a, symbol, b)
	case .Bit_And: return aprintf("((%s)(%s & %s))", ct.name, a, b)
	case .Bit_Or: return aprintf("((%s)(%s | %s))", ct.name, a, b)
	case .Bit_Xor: return aprintf("((%s)(%s ^ %s))", ct.name, a, b)
	case .Shl: return aprintf("SL_SHL(%s, %s, %s, %s)", ct.name, a, b, where_at)
	case .Shr: return aprintf("SL_SHR(%s, %s, %s, %s)", ct.name, a, b, where_at)
	}
	return "0"
}

// The check of sloppy.h's that `arithmetic` writes for `op` on whole numbers, or "" for one that can't panic, or a float's or a `Decimal`'s.
@(private = "file")
checked_arithmetic :: proc(op: Binary_Op, t: ^Type) -> string {
	n := held_number(t)
	if n.kind == .Prim && (is_float_prim(n.prim) || n.prim == .Decimal) do return ""
	#partial switch op {
	case .Add: return "SL_ADD"
	case .Sub: return "SL_SUB"
	case .Mul: return "SL_MUL"
	case .Div: return "SL_DIV"
	case .Rem: return "SL_REM"
	case .Shl: return "SL_SHL"
	case .Shr: return "SL_SHR"
	}
	return ""
}

@(private = "file")
gen_binary :: proc(e: ^Expr, v: Binary) -> string {
	switch v.op {
	case .And, .Or:
		left := gen_expr(v.left)
		result := local_name("t")
		w("bool %s = %s;", result, left)
		w("if (%s%s) {{", v.op == .And ? "" : "!", result)
		push_frame()
		right := gen_expr(v.right)
		w("%s = %s;", result, right)
		pop_frame()
		write_boundary("}\n")
		return result
	case .Coalesce:
		t := canon(mono(e.type))
		ct := ctype(t)
		left := borrow(v.left)
		left_type := canon(mono(v.left.type))
		result := local_name("t")
		w("%s %s = %s;", ct.name, result, ct.zero)
		w("if (%s.tag == 0) {{", left)
		// `a ?? b` where `b` might be empty too keeps `a` as it is, still optional.
		if type_key(t) == type_key(left_type) {
			w("%s = %s;", result, left)
		} else {
			w("%s = %s.as.%s.sl_p0;", result, left, left_type.info == result_info ? "v_f_Ok" : "v_f_Some")
		}
		if r := retain_of(ct, result); r != "" do w("%s", r)
		w("}} else {{")
		push_frame()
		emit_into(v.right, result, t)
		pop_frame()
		w("}}")
		pend(result, ct)
		return result
	case .Eq, .Ne, .Lt, .Gt, .Le, .Ge:
		return gen_comparison(e, v)
	case .Add, .Sub, .Mul, .Div, .Rem, .Add_Wrap, .Sub_Wrap, .Mul_Wrap, .Bit_And, .Bit_Or, .Bit_Xor, .Shl, .Shr:
		t := canon(mono(e.type))
		left, right: string
		own := 0
		if held := held_number(t); held.kind == .Prim && held.prim == .Decimal {
			// Only read, as a comparison's sides are, so a heap form isn't counted up and down again for it. A temporary, as `price * qty`
			// is in `total + price * qty`, is the operation's to let go, which only its cold path has to do.
			left = decimal_of(borrow(v.left), mono(v.left.type))
			// A `T: Arithmetic` made for one divides by a number written out of 2s and 5s, which the checker allows, by multiplying.
			if reciprocal, negative, exact := exact_divisor(v.right); v.op == .Div && exact {
				right = decimal_literal_c(reciprocal, negative)
			} else {
				right = decimal_of(borrow(v.right), mono(v.right.type))
			}
			if take_operand(left) do own |= 1
			if take_operand(right) do own |= 2
		} else {
			left = gen_expr(v.left)
			right = gen_expr(v.right)
		}
		name: string
		if checked := checked_arithmetic(v.op, t); checked != "" {
			name = checked_temp(ctype(t), checked, tprintf("%s, %s", left, right), where_text(e.pos))
		} else {
			name = new_temp(ctype(t), arithmetic(v.op, left, right, t, e.pos, own))
			n := held_number(t)
			// A `Decimal`'s can panic too, and its result is let go on the way out.
			if n.kind == .Prim && n.prim == .Decimal do emit_unwind_check()
		}
		// `Quantity(1) - Quantity(1)` breaks `Quantity`'s rule, which is a panic, as an overflow is.
		if t.kind == .Named do gen_rule_check(e, t.info, name, ctype(t))
		return name
	}
	return "0"
}

@(private = "file")
gen_comparison :: proc(e: ^Expr, v: Binary) -> string {
	result, _, _, _, _ := gen_comparison_sides(e, v)
	return result
}

// The answer, and what was compared, which stays readable until the end of the statement.
@(private = "file")
gen_comparison_sides :: proc(e: ^Expr, v: Binary) -> (answer, left, right: string, left_type, right_type: ^Type) {
	// Comparing two values only reads them, so neither needs owning. Variants compare as their union.
	left_type = canon(mono(v.left.type))
	right_type = canon(mono(v.right.type))
	left = borrow(v.left)
	right = borrow(v.right)
	ct := ctype(left_type)
	if ctype(right_type) != ct {
		// One side is wider, like an error set. Compare as the wider one.
		if f := conversion(right_type, left_type); f != "" {
			r := retain_of(ctype(right_type), right)
			if r != "" do w("%s", r)
			right = new_temp(ct, tprintf("%s(%s)", f, right))
			right_type = left_type
		}
	}
	symbol := ""
	#partial switch v.op {
	case .Eq: symbol = "=="
	case .Ne: symbol = "!="
	case .Lt: symbol = "<"
	case .Gt: symbol = ">"
	case .Le: symbol = "<="
	case .Ge: symbol = ">="
	}
	// Worked out here, not left as text for wherever it's used: `make().n > 0` borrows from a temporary that the end of a statement releases,
	// and a `return` or `let` is written after that release.
	result: string
	can_panic := false
	switch {
	case ct.type.kind == .Prim && ct.type.prim == .Decimal:
		result = v.op == .Eq || v.op == .Ne ? tprintf("%ssl_dec_eq(%s, %s)", v.op == .Ne ? "!" : "", left, right) : tprintf("sl_dec_cmp(%s, %s) %s 0", left, right, symbol)
	case v.op == .Eq || v.op == .Ne:
		if ct.type.kind == .Prim && !is_string_ct(ct) {
			result = tprintf("%s %s %s", left, symbol, right)
		} else {
			need_eq(ct)
			result = tprintf("%seq_%d(%s, %s)", v.op == .Ne ? "!" : "", ct.id, left, right)
		}
	case is_string_ct(ct):
		result = tprintf("sl_string_cmp(%s, %s) %s 0", left, right, symbol)
	case ct.type.kind != .Prim || order_method(left_type) != nil:
		result = tprintf("%s(%s, %s) %s 0", cmp_fn(left_type), left, right, symbol)
		can_panic = true
	case:
		result = tprintf("%s %s %s", left, symbol, right)
	}
	answer = new_temp(ctype(t_bool), result)
	if can_panic do emit_unwind_check()
	return
}

@(private = "file")
gen_unary :: proc(e: ^Expr, v: Unary) -> string {
	t := canon(mono(e.type))
	switch v.op {
	case .Not:
		value := gen_expr(v.value)
		result := aprintf("(!%s)", value)
		return result
	case .Bit_Not:
		return aprintf("((%s)~%s)", ctype(t).name, gen_expr(v.value))
	case .Neg:
		if lit, is_int := v.value.v.(Int_Lit); is_int do return checked_literal(e, int_literal(lit.text, t, true), t)
		n := held_number(t)
		// `-12.50` is a literal of its own, so it can go in a constant's data.
		if lit, is_float := v.value.v.(Float_Lit); is_float && n.kind == .Prim && n.prim == .Decimal do return checked_literal(e, decimal_literal_c(lit.text, true), t)
		if n.kind == .Prim && n.prim == .Decimal {
			// `sl_dec_neg` gives a value of its own, so what it negates is only read.
			name := new_temp(ctype(t), tprintf("sl_dec_neg(%s)", borrow(v.value)))
			if t.kind == .Named do gen_rule_check(e, t.info, name, ctype(t))
			return name
		}
		value := gen_expr(v.value)
		name: string
		if n.kind == .Prim && is_float_prim(n.prim) {
			// Written where it's used, so it can go in a constant's data.
			if t.kind != .Named || rule_of(t.info) == nil do return aprintf("(-%s)", value)
			name = new_temp(ctype(t), tprintf("(-%s)", value))
		} else {
			name = checked_temp(ctype(t), "SL_NEG", value, where_text(e.pos))
		}
		if t.kind == .Named do gen_rule_check(e, t.info, name, ctype(t))
		return name
	}
	return "0"
}

@(private = "file")
gen_try :: proc(e: ^Expr, v: Try_Expr) -> string {
	result_type := canon(mono(v.value.type))
	ct := ctype(result_type)
	value := gen_expr(v.value)
	take(value)
	name := local_name("t")
	w("%s %s = %s;", ct.name, name, value)
	w("if (%s.tag != 0) {{", name)
		if gf.fc.in_fixture {
		// Any error type, as a test's `try` takes any error: this says what went wrong, and fails the test that asked.
		err_ct := ctype(result_type.args[1])
		b := local_name("b")
		w("SlBuilder %s; sl_b_init(&%s);", b, b)
		w("%s", interpolate_call(result_type.args[1], tprintf("&%s", b), tprintf("%s.as.v_f_Err.sl_p0", name)))
		if rel := release_of(err_ct, tprintf("%s.as.v_f_Err.sl_p0", name)); rel != "" do w("%s", rel)
		out := local_name("t")
		w("%s %s = {{.tag = 1}};", ctype(canon(gf.fc.ret)).name, out)
		w("%s.as.v_f_Err.sl_p0 = sl_b_finish(&%s);", out, b)
		emit_unwind_all()
		w("return %s;", out)
	} else if gf.fc.in_test {
		err_ct := ctype(result_type.args[1])
		b := local_name("b")
		w("SlBuilder %s; sl_b_init(&%s);", b, b)
		w("%s", interpolate_call(result_type.args[1], tprintf("&%s", b), tprintf("%s.as.v_f_Err.sl_p0", name)))
		w("{{ SlString *s = sl_b_finish(&%s); %sfprintf(stderr, \"%%s: test failed with an error: %%.*s\\n\", %s, (int)s->len, s->bytes); sl_release(s); }}", b, c.fixtures_used ? "if (!sl_skip_reason) " : "", where_text(e.pos))
		if rel := release_of(err_ct, tprintf("%s.as.v_f_Err.sl_p0", name)); rel != "" do w("%s", rel)
		emit_unwind_all()
		w("return false;")
	} else {
		ret := canon(gf.fc.ret)
		ret_ct := ctype(ret)
		err_conv := conversion(result_type.args[1], ret.args[1])
		out := local_name("t")
		w("%s %s = {{.tag = 1}};", ret_ct.name, out)
		w("%s.as.v_f_Err.sl_p0 = %s(%s.as.v_f_Err.sl_p0);", out, err_conv, name)
		emit_unwind_all()
		w("return %s;", out)
	}
	w("}}")
	ok_ct := ctype(result_type.args[0])
	return new_temp(ok_ct, tprintf("%s.as.v_f_Ok.sl_p0", name))
}

@(private = "file")
emit_branch :: proc(e: ^Expr, result: string, type: ^Type) {
	if block, is_block := e.v.(Block_Expr); is_block {
		if result == "" {
			emit_block(block.block)
		} else {
			emit_block_value(block.block, result, type)
		}
		return
	}
	mark_line(e.pos)
	if result == "" {
		emit_discarded(e)
		flush_temps()
		return
	}
	emit_into(e, result, type)
	flush_temps()
}

// Each clause nests in the last, and a failing one falls out to the `else`, so when they all hold, the way out has to jump over it.
@(private = "file")
emit_if_clauses :: proc(v: If_Expr, result: string, type: ^Type) {
	id := next_id()
	w("{{")
	push_frame()
	outer := len(gf.fc.frames)
	for clause in if_clauses(v) {
		if clause.pattern == nil {
			w("if (%s) {{", gen_expr(clause.value))
			push_frame()
			continue
		}
		subject := canon(mono(clause.value.type))
		place := borrow(clause.value)
		w("if (%s) {{", pattern_test(clause.pattern, place, subject))
		push_frame()
		emit_pattern_bindings(clause.pattern, place, subject)
	}
	if result == "" {
		emit_block(v.then)
	} else {
		emit_block_value(v.then, result, type)
	}
	for i := len(gf.fc.frames) - 1; i >= outer; i -= 1 do emit_release_frame(&gf.fc.frames[i], i)
	w("goto if_%d;", id)
	discard_frame()
	w("}}")
	for _ in 1 ..< len(if_clauses(v)) {
		pop_frame()
		w("}}")
	}
	if v.otherwise != nil do emit_otherwise(v, "{", result, type)
	w("if_%d:;", id)
	pop_frame()
	w("}}")
}

@(private = "file")
emit_if :: proc(e: ^Expr, v: If_Expr, result: string, type: ^Type) {
	if len(if_clauses(v)) > 0 {
		emit_if_clauses(v, result, type)
		return
	}
	// A statement that branches on what a `T` is, as `if $isType<In, string>() { ... }`, is decided here, so only the branch taken is written. The other
	// costs nothing, not even the call.
	if v.let_name == "" && result == "" {
		if taken, known := known_condition(v.cond); known {
			if lab_enabled && !g.no_text do gf.fc.lab_taken[e] = taken
			if taken {
				w("{{")
				push_frame()
				emit_block(v.then)
				pop_frame()
				w("}}")
			} else if v.otherwise != nil {
				emit_otherwise(v, "{", result, type)
			}
			return
		}
	}
	// The map writers use both !$isType in a statement and $isType in a
	// value. Record the concrete branch for IR, keeping ordinary discovery.
	if lab_enabled && !g.no_text && v.let_name == "" && v.cond != nil {
		cond := v.cond
		unary, negated := cond.v.(Unary)
		if negated && unary.op == .Not do cond = unary.value
		if res, call := cond.res.(Res_Call); call && res.f != nil && res.f.name == "$isType" {
			if taken, known := known_condition(cond); known do gf.fc.lab_taken[e] = cond == v.cond ? taken : !taken
		}
	}
	// `if let x = p` on a parameter the function was made without, which is `None`: only what's done otherwise, and an `else if` as if
	// it were written where this is.
	if v.let_name != "" && reads_dropped(v.cond) {
		if lab_enabled && !g.no_text do gf.fc.lab_taken[e] = false
		if v.otherwise == nil do return
		if nested, is_if := v.otherwise.v.(If_Expr); is_if {
			emit_if(v.otherwise, nested, result, type)
		} else {
			emit_otherwise(v, "{", result, type)
		}
		return
	}
	write_boundary("{\n")
	push_frame()
	if v.let_name != "" {
		value := borrow(v.cond)
		w("if (%s.tag == 0) {{", value)
		push_frame()
		b := c.bindings[e]
		ct := ctype(mono(b.type))
		place := tprintf("%s.as.v_f_Some.sl_p0", value)
		if r := retain_of(ct, place); r != "" do w("%s", r)
		declare_owned(b, place)
	} else {
		cond := gen_expr(v.cond)
		w("if (%s) {{", cond)
		push_frame()
	}
	if result == "" {
		emit_block(v.then)
	} else {
		emit_block_value(v.then, result, type)
	}
	pop_frame()
	write_boundary("}\n")
	if v.otherwise != nil {
		emit_otherwise(v, "else {", result, type)
	}
	pop_frame()
	write_boundary("}\n")
}

// What `$isType<A, B>()` or `$isVoid<T>()` comes to once `T` is settled, if that's the whole condition.
@(private = "file")
known_condition :: proc(cond: ^Expr) -> (taken, known: bool) {
	if _, is_call := cond.v.(Call); !is_call do return false, false
	res, resolved := cond.res.(Res_Call)
	if !resolved || res.f == nil || res.f.owner != nil || res.f.pkg != c.prelude || res.f.decl.body != nil do return false, false
	switch res.f.name {
	case "$isType":
		return types_equal(canon(mono(res.to[0])), canon(mono(res.to[1]))), true
	case "$isVoid":
		return mono(res.to[0]).kind == .Void, true
	case "$marked":
		return marked_key(res.to) in marks_known, true
	}
	return false, false
}

@(private = "file")
emit_otherwise :: proc(v: If_Expr, open: string, result: string, type: ^Type) {
	if open == "else {" do write_boundary("else {\n")
	else do write_boundary("{\n")
	push_frame()
	if nested, is_if := v.otherwise.v.(If_Expr); is_if {
		emit_if(v.otherwise, nested, result, type)
	} else {
		emit_branch(v.otherwise, result, type)
	}
	pop_frame()
	write_boundary("}\n")
}

@(private = "file")
emit_match :: proc(e: ^Expr, v: Match_Expr, result: string, type: ^Type) {
	subject_type := canon(mono(v.subject.type))
	id := next_id()
	w("{{")
	push_frame()
	subject := borrow(v.subject)
	for arm, i in v.arms {
		if asks_for_no_type(arm.pattern, subject_type) {
			if lab_enabled && !g.no_text do gf.fc.lab_misses[arm.pattern] = true
			w("if (0) {{}}")
			continue
		}
		test := pattern_test(arm.pattern, subject, subject_type)
		if lab_enabled && !g.no_text && test == "0" do gf.fc.lab_misses[arm.pattern] = true
		w("if (%s) {{", test)
		push_frame()
		emit_pattern_bindings(arm.pattern, subject, subject_type)
		if arm.guard != nil {
			guard := gen_expr(arm.guard)
			name := local_name("t")
			w("bool %s = %s;", name, guard)
			flush_temps()
			w("if (%s) {{", name)
			emit_branch(arm.body, result, type)
			emit_release_frame(top_frame(), len(gf.fc.frames) - 1)
			frame_exit(id)
			w("}}")
			pop_frame()
		} else {
			emit_branch(arm.body, result, type)
			emit_release_frame(top_frame(), len(gf.fc.frames) - 1)
			discard_frame()
			frame_exit(id)
		}
		w("}}")
		_ = i
	}
	w("sl_panic(%s, \"no arm of this match applied\");", where_text(e.pos))
	emit_unwind_check()
	w("match_%d:;", id)
	pop_frame()
	w("}}")
}

@(private = "file")
frame_exit :: proc(id: int) {
	w("goto match_%d;", id)
}

@(private = "file")
Ctor_Access :: struct {
	cond:    string,
	base:    string, // the prefix before a field or payload's name
	fields:  []Field,
	payload: []^Type,
	owner:   ^Type,
	held:    bool, // a type of one value, whose one payload is `base` itself
}

// Which variant or record a constructor pattern means for this type, and how to test for it and reach inside.
@(private = "file")
ctor_access :: proc(v: Pat_Ctor, place: string, t: ^Type) -> (Ctor_Access, bool) {
	t := canon(t)
	if t.kind == .Variant do t = parent_of(t)
	name := v.parts[len(v.parts) - 1]
	#partial switch t.kind {
	case .Named:
		if v.info != nil && v.info != t.info do return {}, false
		if t.info.kind == .Record {
			if t.info.name != name do return {}, false
			return Ctor_Access{"1", aprintf("%s->", place), t.info.fields, nil, t, false}, true
		}
		if is_one_value(t) {
			if t.info.name != name do return {}, false
			payload := make([]^Type, 1)
			payload[0] = t.info.base
			return Ctor_Access{"1", place, nil, payload, t, true}, true
		}
		if t.info.kind != .Union do return {}, false
		by_value := is_by_value_union(t.info)
		arrow := by_value ? "." : "->"
		for variant, i in t.info.variants {
			if variant.name != name do continue
			cond := aprintf("%s%stag == %d", place, arrow, i)
			base := aprintf("%s%sas.%s.", place, arrow, c_variant(variant.name))
			return Ctor_Access{cond, base, variant.fields, variant.payload, t, false}, true
		}
	case .Set:
		for m, i in type_members(t) {
			inner, ok := ctor_access(v, tprintf("%s.as.sl_m%d", place, i), m)
			if ok {
				inner.cond = aprintf("(%s.tag == %d && %s)", place, i, inner.cond)
				return inner, true
			}
		}
	}
	return {}, false
}

@(private = "file")
payload_place :: proc(access: Ctor_Access, i: int) -> string {
	return access.held ? access.base : tprintf("%ssl_p%d", access.base, i)
}

@(private = "file")
pattern_test :: proc(p: ^Pattern, place: string, t: ^Type) -> string {
	t := canon(t)
	switch v in p.v {
	case Pat_Wild, Pat_Bind:
		return "1"
	case Pat_Lit:
		ct := ctype(t)
		if is_string_ct(ct) {
			return aprintf("sl_string_eq(%s, %s)", place, gen_expr(v.value))
		}
		// A constant can be anything that `==` compares, as `LIMITS =>` is.
		if ct.type.kind != .Prim || ct.type.prim == .Decimal {
			need_eq(ct)
			return aprintf("eq_%d(%s, %s)", ct.id, place, gen_expr(v.value))
		}
		return aprintf("%s == %s", place, gen_expr(v.value))
	case Pat_Typed:
		target := canon(mono(c.pattern_types[p]))
		if asking_for_interface(target, t) {
			if t.kind != .Set {
				if implements_here(t, target) do return "1"
				return could_be_both(t, target) ? tprintf("%s(%s.vt) != 0", held_as(t, target), place) : "0"
			}
			b := strings.builder_make(context.temp_allocator)
			strings.write_string(&b, "(0")
			for m, i in type_members(t) {
				if implements_here(m, target) do sbprintf(&b, " || %s.tag == %d", place, i)
				// The table first, so that with no type that says both C sees a constant, and has nothing of the arm.
				else if could_be_both(m, target) do sbprintf(&b, " || (%s(%s.as.sl_m%d.vt) != 0 && %s.tag == %d)", held_as(canon(m), target), place, i, place, i)
			}
			strings.write_byte(&b, ')')
			return strings.clone(strings.to_string(b))
		}
		if t.kind == .Set {
			if !has_member(t, target) do return "0"
			at := member_index(t, target)
			return aprintf("%s.tag == %d", place, at)
		}
		if target.kind == .Variant {
			owner := t.kind == .Variant ? parent_of(t) : t
			if type_key(owner) != type_key(parent_of(target)) do return "0"
			return aprintf("%s->tag == %d", place, target.variant)
		}
		return type_key(t) == type_key(target) ? "1" : "0"
	case Pat_Range:
		if t.kind == .Prim && t.prim == .Decimal do return aprintf("(sl_dec_cmp(%s, %s) >= 0 && sl_dec_cmp(%s, %s) <= 0)", place, gen_expr(v.from), place, gen_expr(v.to))
		return aprintf("(%s >= %s && %s <= %s)", place, gen_expr(v.from), place, gen_expr(v.to))
	case Pat_Alt:
		b := strings.builder_make(context.temp_allocator)
		strings.write_byte(&b, '(')
		for option, i in v.options {
			if i > 0 do strings.write_string(&b, " || ")
			strings.write_string(&b, pattern_test(option, place, t))
		}
		strings.write_byte(&b, ')')
		return strings.clone(strings.to_string(b))
	case Pat_Ctor:
		access, ok := ctor_access(v, place, t)
		reach_type(t)
		if !ok do return "0"
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, access.cond)
		for a, i in v.args {
			inner := canon_in(access.payload[i], access.owner.info.params, access.owner.args)
			sbprintf(&b, " && %s", pattern_test(a, payload_place(access, i), inner))
		}
		for f in v.fields {
			if f.pattern == nil do continue
			for declared in access.fields {
				if declared.name != f.name do continue
				inner := canon_in(declared.type, access.owner.info.params, access.owner.args)
				sbprintf(&b, " && %s", pattern_test(f.pattern, tprintf("%s%s", access.base, c_field(f.name)), inner))
			}
		}
		return strings.clone(strings.to_string(b))
	}
	return "0"
}

// Patterns copy what they bind, because the subject still owns its contents.
@(private = "file")
bind_copy :: proc(b: ^Binding, place: string) {
	ct := ctype(mono(b.type))
	if r := retain_of(ct, place); r != "" do w("%s", r)
	if filling_alt {
		w("%s = %s;", gf.fc.names[b], place)
	} else {
		declare_owned(b, place)
	}
}

// Set while the options of `A(x) | B(x)` fill in variables that have already been declared.
@(private = "file")
filling_alt: bool

@(private = "file")
emit_pattern_bindings :: proc(p: ^Pattern, place: string, t: ^Type) {
	t := canon(t)
	switch v in p.v {
	case Pat_Wild, Pat_Lit, Pat_Range:
	case Pat_Alt:
		if !pattern_binds(p) do return
		if !filling_alt {
			keys := make([dynamic]rawptr, context.temp_allocator)
			pattern_binding_keys(v.options[0], &keys)
			declared := make(map[^Binding]bool, context.temp_allocator)
			for key in keys {
				b := c.bindings[key]
				if b in declared do continue
				declared[b] = true
				declare_owned(b, zero_literal(ctype(mono(b.type))))
			}
		}
		saved := filling_alt
		filling_alt = true
		for option, i in v.options {
			w("%sif (%s) {{", i > 0 ? "else " : "", pattern_test(option, place, t))
			emit_pattern_bindings(option, place, t)
			w("}}")
		}
		filling_alt = saved
	case Pat_Bind:
		bind_copy(c.bindings[p], place)
	case Pat_Typed:
		target := canon(mono(c.pattern_types[p]))
		binding := c.bindings[p]
		// Save the actual lookup chosen here, including a dispatcher that
		// ends up with no cases. Its definition waits for all the tables.
		lab: Lab_Interface_Match
		if lab_enabled && !g.no_text && lab_interface(target) do lab.target = target
		switch {
		case asking_for_interface(target, t):
			// Each member that implements it gets there its own way. If none does, this arm's test is false, and it only has to compile.
			declare_owned(binding, zero_literal(ctype(target)))
			name := gf.fc.names[binding]
			if t.kind == .Set {
				for m, i in type_members(t) {
					if implements_here(m, target) {
						convert := conversion(m, target)
						w("if (%s.tag == %d) {{ %s }}", place, i, bind_as_interface(name, tprintf("%s.as.sl_m%d", place, i), m, target, convert))
						if lab.target != nil do append(&lab.cases, Lab_Interface_Case{i, convert, false})
					} else if could_be_both(m, target) {
						through := held_as(canon(m), target)
						w("if (%s.tag == %d) {{ %s }}", place, i, bind_held_as(name, tprintf("%s.as.sl_m%d", place, i), target, through))
						if lab.target != nil do append(&lab.cases, Lab_Interface_Case{i, through, true})
					}
				}
			} else if implements_here(t, target) {
				w("%s", bind_as_interface(name, place, t, target, conversion(t, target)))
			} else if could_be_both(t, target) {
				through := held_as(t, target)
				w("%s", bind_held_as(name, place, target, through))
				if lab.target != nil do append(&lab.cases, Lab_Interface_Case{-1, through, true})
			} else {
				lab.target = nil
			}
		case t.kind == .Set && has_member(t, target):
			bind_copy(binding, tprintf("%s.as.sl_m%d", place, member_index(t, target)))
		case t.kind == .Set:
			declare_owned(binding, zero_literal(ctype(target)))
		case target.kind == .Variant || type_key(t) == type_key(target):
			if target.kind == .Variant && type_key(t.kind == .Variant ? parent_of(t) : t) != type_key(parent_of(target)) {
				declare_owned(binding, zero_literal(ctype(target)))
			} else if binding.lent_item && !filling_alt {
				declare_lent(binding, place) // see `lend_typed_clause`
			} else {
				bind_copy(binding, place)
			}
		case:
			declare_owned(binding, zero_literal(ctype(target)))
		}
		if lab.target != nil do gf.fc.lab_matches[p] = lab
	case Pat_Ctor:
		access, ok := ctor_access(v, place, t)
		reach_type(t)
		if !ok do return
		for a, i in v.args {
			inner := canon_in(access.payload[i], access.owner.info.params, access.owner.args)
			emit_pattern_bindings(a, payload_place(access, i), inner)
		}
		for &f in v.fields {
			field_place_text := tprintf("%s%s", access.base, c_field(f.name))
			if f.pattern == nil {
				bind_copy(c.bindings[&f], field_place_text)
				continue
			}
			for declared in access.fields {
				if declared.name != f.name do continue
				inner := canon_in(declared.type, access.owner.info.params, access.owner.args)
				emit_pattern_bindings(f.pattern, field_place_text, inner)
			}
		}
	}
}

// Which locals are still needed, walking backwards through a function: a read of one that isn't is its last use. It's a bit for each local, by
// the number `live_slot` gives it, so a branch's copy is a few words and joining two is an OR.
@(private = "file")
Live :: [dynamic]u64

// Which walk through a function the numbers are for, and how many it's given out. A local is numbered when first seen, as a function's
// declarations aren't listed anywhere, and its number holds only for that walk.
@(private = "file")
live_walk: int
@(private = "file")
live_slots: int

@(private = "file")
live_start :: proc() {
	live_walk += 1
	live_slots = 0
}

@(private = "file")
live_slot :: proc(b: ^Binding) -> (word: int, bit: u64) {
	if b.live_walk != live_walk {
		b.live_walk = live_walk
		b.live_slot = live_slots
		live_slots += 1
	}
	return b.live_slot >> 6, 1 << u64(b.live_slot & 63)
}

@(private = "file")
live_has :: proc(live: Live, b: ^Binding) -> bool {
	word, bit := live_slot(b)
	return word < len(live) && live[word] & bit != 0
}

@(private = "file")
live_add :: proc(live: ^Live, b: ^Binding) {
	word, bit := live_slot(b)
	for len(live) <= word do append(live, 0)
	live[word] |= bit
}

@(private = "file")
live_remove :: proc(live: ^Live, b: ^Binding) {
	if b == nil do return
	word, bit := live_slot(b)
	if word < len(live) do live[word] &~= bit
}

// How many are live, which only grows as a loop's body is walked again.
@(private = "file")
live_count :: proc(live: Live) -> int {
	n := 0
	for word in live do n += int(intrinsics.count_ones(word))
	return n
}

@(private = "file")
live_copy :: proc(live: Live) -> Live {
	out := make(Live, len(live))
	copy(out[:], live[:])
	return out
}

@(private = "file")
live_union :: proc(into: ^Live, other: Live) {
	for len(into) < len(other) do append(into, 0)
	for word, i in other do into[i] |= word
}

analyze_fn :: proc(f: ^Fn_Info) {
	if f.analyzed do return
	lab_tree_write("analysis", f)
	f.analyzed = true
	if f.decl.body == nil do return
	param_borrowed(f, 0) // so that it knows, before this looks, which of its parameters can't be moved
	gf.current_depth = 0
	live_start()
	live := make(Live)
	analyze_block(f.decl.body, &live)
}

@(private = "file")
analyze_test_loop :: proc(s: ^Stmt) -> bool {
	if !gf.test_loops.analyzing || gf.current_depth != 0 do return false
	append(&gf.test_loops.around, s)
	return true
}

@(private = "file")
analyze_block :: proc(b: ^Block, live: ^Live) {
	// First, because the walk backwards reaches what comes after a `defer` before the `defer`.
	for s in b.stmts {
		d, is_defer := s.v.(Defer_Stmt)
		if !is_defer do continue
		saved := gf.reading_defer
		gf.reading_defer = true
		ignored := make(Live)
		analyze_expr(d.expr, &ignored)
		gf.reading_defer = saved
	}
	for i := len(b.stmts) - 1; i >= 0; i -= 1 do analyze_stmt(b.stmts[i], live)
}

// Whether `borrow` hands this back as text to read later, after the rest of the expression has run, so its locals have to survive that.
@(private = "file")
borrows_in_place :: proc(e: ^Expr) -> bool {
	#partial switch v in e.v {
	case Ident:
		_, is_local := e.res.(Res_Local)
		return is_local
	case Field_Expr:
		if field_optional(v) || chain_is_optional(e) do return false
		#partial switch _ in e.res {
		case Res_Unit, Res_Fn, Res_Const:
			return false
		}
		return borrows_in_place(v.base)
	}
	return false
}

// `first` is borrowed, and `then` is worked out before it's read. Walking backwards, what's read last comes first.
@(private = "file")
analyze_borrowed :: proc(first, then: ^Expr, live: ^Live) {
	if borrows_in_place(first) {
		analyze_expr(first, live)
		analyze_expr(then, live)
	} else {
		analyze_expr(then, live)
		analyze_expr(first, live)
	}
}

// Twice, as what the second iteration needs is only known from the first. `live` holds what's needed at the top of the loop.
@(private = "file")
analyze_loop :: proc(body: ^Block, binding: ^Binding, cond: ^Expr, live: ^Live) {
	saved := gf.current_loop
	after := live_copy(live^)
	for _ in 0 ..< 2 {
		before := live_count(live^)
		gf.current_loop = {after, live^}
		inner := live_copy(live^)
		analyze_block(body, &inner)
		live_remove(&inner, binding)
		// The condition can go either way, and its last use isn't the last if the loop ends there, however sure the body is to assign it again.
		live_union(&inner, after)
		analyze_expr(cond, &inner)
		live_union(live, inner)
		// Going around again would see the same thing. Nothing is asked twice, or nested loops would take twice as long for each level deeper.
		if live_count(live^) == before do break
	}
	gf.current_loop = saved
}

@(private = "file")
analyze_stmt :: proc(s: ^Stmt, live: ^Live) {
	switch v in s.v {
	case Let_Stmt:
		if b, ok := c.bindings[s]; ok do live_remove(live, b)
		if let_pattern(v) != nil do forget_pattern(let_pattern(v), live)
		if v.otherwise != nil {
			branch := make(Live)
			analyze_block(v.otherwise, &branch)
			live_union(live, branch)
		}
		analyze_expr(v.value, live)
	case Assign_Stmt:
		#partial switch target in v.target.v {
		case Ident:
			if res, ok := v.target.res.(Res_Local); ok && v.op == .Set && !res.binding.boxed do live_remove(live, res.binding)
			if v.op != .Set do analyze_expr(v.target, live)
		case Field_Expr:
			// A base that isn't a place, like `app.tab()` in `app.tab().n = app.tab().n - 1`, runs before the value, so it's the value that
			// has the last use of `app`.
			analyze_borrowed(target.base, v.value, live)
			return
		case Index_Expr:
			// In the order gen_assign reads them, backwards.
			if borrows_in_place(target.base) do analyze_expr(target.base, live)
			analyze_expr(v.value, live)
			analyze_expr(target.index, live)
			if !borrows_in_place(target.base) do analyze_expr(target.base, live)
			return
		}
		analyze_expr(v.value, live)
	case Expr_Stmt:
		analyze_expr(v.expr, live)
	case Return_Stmt:
		clear(live)
		if v.value != nil do analyze_expr(v.value, live)
	case Jump_Stmt:
		clear(live)
		live_union(live, v.is_continue ? gf.current_loop.head : gf.current_loop.after)
	case While_Stmt:
		pushed := analyze_test_loop(s)
		analyze_loop(v.body, c.bindings[s], v.cond, live)
		if pushed do pop(&gf.test_loops.around)
	case For_Stmt:
		lend_loop_item(c.bindings[s], v)
		pushed := analyze_test_loop(s)
		analyze_loop(v.body, c.bindings[s], nil, live)
		if pushed do pop(&gf.test_loops.around)
		analyze_expr(v.iterable, live)
	case Defer_Stmt:
		analyze_expr(v.expr, live)
	case Assert_Stmt:
		around := gf.test_loops.around[:]
		if gf.test_loops.analyzing && gf.current_depth == 0 && len(around) > 0 {
			if _, in_for := around[len(around) - 1].v.(For_Stmt); in_for {
				gf.test_loops.asserted = true
				names := make([dynamic]^Binding, context.temp_allocator)
				for l in around do if _, is_for := l.v.(For_Stmt); is_for do loop_bindings(l, &names)
				for b in names do live_add(live, b)
			}
		}
		analyze_expr(v.cond, live)
	case Scope_Stmt:
		analyze_block(v.body, live)
	}
}

@(private = "file")
forget_pattern :: proc(p: ^Pattern, live: ^Live) {
	keys := make([dynamic]rawptr, context.temp_allocator)
	pattern_binding_keys(p, &keys)
	for key in keys {
		if b, ok := c.bindings[key]; ok do live_remove(live, b)
	}
}

@(private = "file")
analyze_exprs_reversed :: proc(exprs: []^Expr, live: ^Live) {
	for i := len(exprs) - 1; i >= 0; i -= 1 {
		if exprs[i] != nil do analyze_expr(exprs[i], live)
	}
}

@(private = "file")
analyze_expr :: proc(e: ^Expr, live: ^Live) {
	if e == nil do return
	switch v in e.v {
	case Int_Lit, Char_Lit, Float_Lit, Bool_Lit, Dot_Name, Path_Expr, Into_Expr: // a path is a `FieldPath` literal by now, and `into` a literal
	case String_Lit:
		for i := len(v.parts) - 1; i >= 0; i -= 1 do analyze_expr(v.parts[i], live)
	case List_Lit:
		analyze_exprs_reversed(v.items, live)
	case Ident:
		if res, ok := e.res.(Res_Local); ok {
			b := res.binding
			if gf.reading_defer do b.no_move = true
			e.moves = b.lambda_depth == gf.current_depth && !b.boxed && !b.no_move && !live_has(live^, b)
			live_add(live, b)
		}
	case Field_Expr:
		analyze_expr(v.base, live)
	case Call:
		switch res in e.res {
		case Res_Call:
			// An optional call's arguments only run if there's a value, so they're a branch.
			callee, _ := v.callee.v.(Field_Expr)
			optional := res.receiver != nil && (field_optional(callee) || chain_is_optional(res.receiver))
			if optional {
				branch := live_copy(live^)
				analyze_exprs_reversed(res.slots, &branch)
				live_union(live, branch)
				if res.receiver != nil do analyze_expr(res.receiver, live)
				break
			}
			// What's lent in place is read at the call, after everything else here, so it comes first walking backwards.
			offset := res.f.has_self ? 1 : 0
			if res.receiver != nil && lends_in_place(v, res, 0) do analyze_expr(res.receiver, live)
			for i := len(res.slots) - 1; i >= 0; i -= 1 {
				if lends_in_place(v, res, i + offset) do analyze_expr(res.slots[i], live)
			}
			for i := len(res.slots) - 1; i >= 0; i -= 1 {
				if res.slots[i] != nil && !lends_in_place(v, res, i + offset) do analyze_expr(res.slots[i], live)
			}
			if res.receiver != nil && !lends_in_place(v, res, 0) do analyze_expr(res.receiver, live)
		case Res_Variant_Call:
			analyze_exprs_reversed(res.slots, live)
		case Res_Value_Call:
			// As with an optional method call, the arguments of `a?.run(x)` are a branch.
			if chain_is_optional(v.callee) {
				branch := live_copy(live^)
				analyze_exprs_reversed(res.slots, &branch)
				live_union(live, branch)
				analyze_expr(v.callee, live)
				break
			}
			if borrows_in_place(v.callee) do analyze_expr(v.callee, live)
			analyze_exprs_reversed(res.slots, live)
			if !borrows_in_place(v.callee) do analyze_expr(v.callee, live)
		case Res_Conversion:
			if len(v.args) > 0 do analyze_expr(v.args[0].value, live)
		case Res_Local, Res_Const, Res_Fn, Res_Unit, Res_Record, Res_Lambda:
		}
	case Record_Lit:
		for i := len(v.fields) - 1; i >= 0; i -= 1 do analyze_expr(v.fields[i].value, live)
	case With_Expr:
		for i := len(v.fields) - 1; i >= 0; i -= 1 do analyze_expr(v.fields[i].value, live)
		analyze_expr(v.base, live)
	case Lambda:
		// The closure copies what it captures, and its body is analyzed on its own: a capture can run any number of times.
		res := e.res.(Res_Lambda)
		saved := gf.current_depth
		gf.current_depth = saved + 1
		inner := make(Live)
		analyze_expr(v.body, &inner)
		gf.current_depth = saved
		for b in res.captures do live_add(live, b)
	case Binary:
		#partial switch v.op {
		case .And, .Or, .Coalesce:
			branch := live_copy(live^)
			analyze_expr(v.right, &branch)
			live_union(live, branch)
			analyze_expr(v.left, live)
		case .Eq, .Ne, .Lt, .Gt, .Le, .Ge:
			analyze_borrowed(v.left, v.right, live)
		case:
			analyze_expr(v.right, live)
			analyze_expr(v.left, live)
		}
	case Unary:
		analyze_expr(v.value, live)
	case Try_Expr:
		analyze_expr(v.value, live)
	case If_Expr:
		if len(if_clauses(v)) > 0 {
			lend_typed_clause(v)
			// Each clause that fails goes to the `else`, and what it binds has only just been made.
			otherwise := live_copy(live^)
			if v.otherwise != nil do analyze_expr(v.otherwise, &otherwise)
			current := live_copy(live^)
			analyze_block(v.then, &current)
			for i := len(if_clauses(v)) - 1; i >= 0; i -= 1 {
				if if_clauses(v)[i].pattern != nil do forget_pattern(if_clauses(v)[i].pattern, &current)
				live_union(&current, otherwise)
				analyze_expr(if_clauses(v)[i].value, &current)
			}
			live_union(live, current)
			return
		}
		then := live_copy(live^)
		analyze_block(v.then, &then)
		if v.let_name != "" do live_remove(&then, c.bindings[e])
		if v.otherwise != nil {
			otherwise := live_copy(live^)
			analyze_expr(v.otherwise, &otherwise)
			live_union(live, otherwise)
		}
		live_union(live, then)
		analyze_expr(v.cond, live)
	case Match_Type: // never generated: see comptime.odin
	case Match_Expr:
		// Later arms run if an earlier arm's guard fails, so what they need is live during that guard.
		exit := live_copy(live^)
		accumulated := make(Live)
		for i := len(v.arms) - 1; i >= 0; i -= 1 {
			arm := v.arms[i]
			branch := live_copy(exit)
			analyze_expr(arm.body, &branch)
			if arm.guard != nil {
				live_union(&branch, accumulated)
				// The next arm's test reads the subject too, so the guard can't be what uses it up.
				if borrows_in_place(v.subject) do analyze_expr(v.subject, &branch)
				analyze_expr(arm.guard, &branch)
			}
			live_union(&accumulated, branch)
		}
		live_union(live, accumulated)
		analyze_expr(v.subject, live)
	case Is_Expr:
		analyze_expr(v.value, live)
	case Block_Expr:
		analyze_block(v.block, live)
	case Range_Expr:
		analyze_expr(v.to, live)
		analyze_expr(v.from, live)
	case Index_Expr:
		analyze_borrowed(v.base, v.index, live)
	}
}

/*
Borrowing: a parameter a function only reads needs no reference of its own, because whoever called it holds one until it returns. That saves a retain and
a release per call, and for something like `text.byteAt(i)` in a loop it's most of what the loop costs.

Why it's safe:
- Any parameter can be borrowed, whatever the function does with it. The function holds no reference, so a read that needs one (returning it, storing it,
  passing it to something that keeps it) retains first. So the inference here only decides speed, never correctness, and getting it wrong copies at worst.
- A function holding a lent reference never sees it as unique, because the only way to get something to pass to `List.add` or `with` is to retain
  it. So nothing is updated in place while a caller relies on it staying as it was.
- The caller's side needs care. It has to hold what it lends for the whole call, and `lends_in_place` decides when it can do that without making a
  reference for the purpose. Anything else is evaluated as usual into an owned temporary, lent, and released straight after.
*/

// Built-ins that only read their arguments, as a mask by position with self first. `leaf` says it runs no Sloppy code, so nothing can change while it runs:
// these don't call back, and have no `toString`, `compare` or `==` of a program's own to run.
@(private = "file")
builtin_lends :: proc(f: ^Fn_Info) -> (mask: u8, leaf: bool) {
	if f.decl.body != nil || f.decl.is_extern do return 0, false
	switch tprintf("%s.%s", f.owner != nil ? f.owner.name : "", f.name) {
	case "string.byteAt", "string.charAt", "string.checkOffset", "string.peek", "string.toInt", "string.toFloat", "string.words", "string.lines", "string.slice", "Bytes.at", "Bytes.slice", "Bytes.toMut", "Bytes.join":
		return 1, true
	case "string.$asciiTrim", "string.$asciiTrimStart", "string.$asciiTrimEnd", "string.$unicodeTrim", "string.$unicodeTrimStart", "string.$unicodeTrimEnd", "string.$normalize":
		return 1, true
	case "string.equalsIgnoringCase":
		return 3, true
	case "MutBytes.$push2", "MutBytes.$push4", "MutBytes.$push8", "MutBytes.push", "MutBytes.truncate", "MutBytes.at", "MutBytes.set", "MutBytes.slice", "Decimal.$read", "Decimal.round", "Decimal.movePoint", "Decimal.normalized", "Decimal.abs":
		return 1, true
	case "Decimal.divide":
		return 3, true
	case "string.contains", "string.startsWith", "string.endsWith", "string.indexOf", "string.lastIndexOf", "string.split", "MutBytes.pushAll":
		return 3, true
	case "List.get", "MutList.get", "MutList.push", "MutList.set", "MutList.pop", "MutList.insert", "MutList.remove", "MutList.clear", "MutMap.clear", "Map.keys", "MutMap.keys", "Map.values", "MutMap.values", "Map.entries", "MutMap.entries", "Set.toList", "MutSet.toList":
		return 1, true
	case "List.join", "List.sortedBy", "Map.get", "MutMap.get", "Map.has", "MutMap.has", "Set.has", "MutSet.has", "MutMap.remove", "MutSet.remove":
		return 3, false
	case "MutMap.put", "MutSet.add":
		return 1, false
	case "Weak.new", "Weak.get":
		return 1, true
	case ".$isAbsent": // only its address is looked at
		return 1, true
	case ".$holdStill": // the runtime calls what it's given and keeps none of it, so a closure written in the call goes on the stack: see `gen_call`
		return 1, false
	case ".debug": // with limits, which runtime/cut.c is lent; without, it's the one `as_it_was` makes, and its C is as it was
		if len(f.params) > 1 do return 1, false
	}
	return 0, false
}

// Whether this parameter of this function is lent, with self first.
param_borrowed :: proc(f: ^Fn_Info, index: int) -> bool {
	f := f.taken != nil ? f.taken : f // a default a type took is lent what the default is
	if f.borrow_state == .Unchecked {
		// Analysis, which a strict pass does for what a function's body names before lowering it (`lab_ir_analyze_ahead`). One that
		// lowering comes to that its body doesn't name, as the `toString` a `${}` calls in a nested template, is worked out behind a door.
		lab_door(.Borrows)
		defer lab_door_close()
		infer_borrows(f)
	}
	// Still being worked out means recursion through another function, which then treats it as owned. That's only slower.
	return f.borrow_state == .Done && index < len(f.borrows) && f.borrows[index]
}

@(private = "file")
Read_Walk :: struct {
	f:        ^Fn_Info,
	id:       int, // which walk this is, as a parameter's binding says it's one of this walk's with it: see `walk_param`
	consumed: []bool,
	captures: ^[dynamic]^Expr,
	weak:     ^Lab_Lowering,
}

// A last use at a call can make a weak reference expire before the end
// of the block. Reserve a movable slot before lowering either branch.
lab_ir_weak_slots :: proc(l: ^Lab_Lowering, block: ^Block, body: ^Expr = nil) {
	walk := Read_Walk{id = NO_READ_WALK, weak = l}
	if block != nil do walk_block(&walk, block)
	else do walk_expr(&walk, body, true)
}

// In source order, including reads which only lend their argument.
lab_defer_reads :: proc(block: ^Block) -> [dynamic]^Expr {
	reads: [dynamic]^Expr
	walk := Read_Walk{id = NO_READ_WALK, captures = &reads}
	walk_block(&walk, block)
	return reads
}

// A number for each walk, as one walk can start another, for a function the first one calls.
@(private = "file")
read_walks: int

// The number of a walk with no parameters, which no binding is stamped with, so it needs none of its own. Lowering walks only so, for
// what a body reads (`lab_ir_weak_slots`, `lab_defer_reads`), and writes nothing of the checker's while it does: a walk that stamps
// bindings (`infer_borrows`, `lend_loop_item`, `lend_typed_clause`) is analysis, done once for each function.
@(private = "file")
NO_READ_WALK :: -1

// Makes this binding the walk's parameter at this index.
@(private = "file")
walk_param :: proc(walk: ^Read_Walk, b: ^Binding, index: int) {
	b.read_walk = walk.id
	b.read_index = index
}

@(private = "file")
infer_borrows :: proc(f: ^Fn_Info) {
	lab_tree_write("borrows", f)
	f.borrow_state = .Checking
	defer f.borrow_state = .Done
	count := len(f.params) + (f.has_self ? 1 : 0)
	f.borrows = make([]bool, count)
	if f.decl.is_extern || (f.owner != nil && f.owner.kind == .Interface) do return
	if f.decl.body == nil {
		mask, _ := builtin_lends(f)
		for i in 0 ..< count do f.borrows[i] = mask & (1 << u8(i)) != 0
		return
	}
	read_walks += 1
	walk := Read_Walk{f = f, id = read_walks, consumed = make([]bool, count)}
	params := make([]^Binding, count, context.temp_allocator)
	offset := f.has_self ? 1 : 0
	if f.has_self do params[0] = f.self_binding
	for b, i in f.bindings do params[i + offset] = b
	for b, i in params {
		if b == nil do continue
		walk_param(&walk, b, i)
		// One that a closure can reassign, or one that changes, isn't something to read all the way through the call.
		if b.is_var || b.boxed do walk.consumed[i] = true
	}
	walk_block(&walk, f.decl.body)
	for b, i in params {
		if b == nil do continue
		f.borrows[i] = !walk.consumed[i]
		if f.borrows[i] do b.no_move = true // it's not this function's to move
	}
}

// A loop over a `List` holds the list, which can't change while it does, so it holds every item too. A body that only reads its item needs no reference of its own.
@(private = "file")
lend_loop_item :: proc(b: ^Binding, v: For_Stmt) {
	t := prune(v.iterable.type)
	if b.is_var || b.boxed || t == nil || t.kind != .Named || !t.info.is_prelude || t.info.name != "List" do return
	read_walks += 1
	walk := Read_Walk{id = read_walks, consumed = make([]bool, 1)}
	walk_param(&walk, b, 0)
	walk_block(&walk, v.body)
	if walk.consumed[0] do return
	b.lent_item = true
	b.no_move = true
}

// `if let x: Shape.Circle = shape` names what `shape` holds, as that variant. If the block only reads `x`, and doesn't give `shape` away,
// `shape` holds it for as long as `x` is there, so `x` needs no reference of its own. It's what a union's JSON writer asks of each variant.
@(private = "file")
lend_typed_clause :: proc(v: If_Expr) {
	if len(if_clauses(v)) != 1 || if_clauses(v)[0].pattern == nil do return
	if _, is_typed := if_clauses(v)[0].pattern.v.(Pat_Typed); !is_typed do return
	x := c.bindings[if_clauses(v)[0].pattern]
	res, is_local := if_clauses(v)[0].value.res.(Res_Local)
	if x == nil || !is_local || x.boxed do return
	if _, is_name := if_clauses(v)[0].value.v.(Ident); !is_name do return
	held := res.binding
	if held.is_var || held.boxed do return
	read_walks += 1
	walk := Read_Walk{id = read_walks, consumed = make([]bool, 2)}
	walk_param(&walk, x, 0)
	walk_param(&walk, held, 1)
	walk_block(&walk, v.then)
	if walk.consumed[0] || walk.consumed[1] do return
	x.lent_item = true
	x.no_move = true
}

@(private = "file")
walk_block :: proc(walk: ^Read_Walk, b: ^Block) {
	for s in b.stmts do walk_stmt(walk, s)
}

@(private = "file")
walk_stmt :: proc(walk: ^Read_Walk, s: ^Stmt) {
	switch v in s.v {
	case Let_Stmt:
		walk_expr(walk, v.value, true)
		if v.otherwise != nil do walk_block(walk, v.otherwise)
	case Assign_Stmt:
		#partial switch target in v.target.v {
		case Ident:
			walk_expr(walk, v.target, true)
		case Field_Expr:
			walk_expr(walk, target.base, false)
		case Index_Expr:
			walk_expr(walk, target.base, false)
			walk_expr(walk, target.index, true)
		}
		walk_expr(walk, v.value, true)
	case Expr_Stmt:
		walk_expr(walk, v.expr, true)
	case Return_Stmt:
		if v.value != nil do walk_expr(walk, v.value, true)
	case Jump_Stmt:
	case While_Stmt:
		walk_expr(walk, v.cond, true)
		walk_block(walk, v.body)
	case For_Stmt:
		walk_expr(walk, v.iterable, false) // the loop holds a copy
		walk_block(walk, v.body)
	case Defer_Stmt:
		walk_expr(walk, v.expr, true)
	case Assert_Stmt:
		walk_expr(walk, v.cond, true)
	case Scope_Stmt:
		walk_block(walk, v.body)
	}
}

// `keeps` says this expression's value must be owned by whatever receives it. Anything not known to be only a read counts as that.
@(private = "file")
walk_expr :: proc(walk: ^Read_Walk, e: ^Expr, keeps: bool) {
	if e == nil do return
	switch v in e.v {
	case Int_Lit, Char_Lit, Float_Lit, Bool_Lit, Dot_Name, Path_Expr, Into_Expr: // a path is a `FieldPath` literal by now, and `into` a literal
	case Lambda:
		// It copies what it captures, which is a read like any other from here.
		if walk.captures != nil do walk_expr(walk, v.body, true)
	case Ident:
		if walk.captures != nil do append(walk.captures, e)
		if res, ok := e.res.(Res_Local); ok && keeps {
			if b := res.binding; b.read_walk == walk.id do walk.consumed[b.read_index] = true
		}
	case String_Lit:
		// What's only the call of an interface's `toString` gives the value to that call, as any call of an interface's method does: see
		// `shown_by_call`. A type's own only reads it, as showing it would.
		if call, shown := shown_by_call(e, v); shown && call.res.(Res_Call).f.owner.kind == .Interface {
			walk_expr(walk, call, keeps)
			return
		}
		for part in v.parts do walk_expr(walk, part, false)
	case List_Lit:
		for item in v.items do walk_expr(walk, item, true)
	case Field_Expr:
		walk_expr(walk, v.base, is_held_read(e) && keeps)
	case Index_Expr:
		walk_expr(walk, v.base, false)
		walk_expr(walk, v.index, true)
	case Is_Expr:
		walk_expr(walk, v.value, false)
	case Call:
		switch res in e.res {
		case Res_Call:
			if walk.weak != nil && res.f.pkg == c.prelude && res.f.owner != nil &&
			   res.f.owner.name == "Weak" && res.f.name == "new" && len(res.slots) == 1 && res.slots[0] != nil {
				if local, ok := res.slots[0].res.(Res_Local); ok && !local.binding.boxed && !local.binding.no_move {
					walk.weak.move_bindings[local.binding] = true
				}
			}
			callee, _ := v.callee.v.(Field_Expr)
			offset := res.f.has_self ? 1 : 0
			lent :: proc(walk: ^Read_Walk, res: Res_Call, index: int) -> bool {
				return res.f.decl.is_extern || res.f == walk.f || lends_param(res, index)
			}
			if res.receiver != nil {
				optional := field_optional(callee) || chain_is_optional(res.receiver)
				walk_expr(walk, res.receiver, !optional && !lent(walk, res, 0))
			}
			for slot, i in res.slots do walk_expr(walk, slot, !lent(walk, res, i + offset))
		case Res_Variant_Call:
			for slot in res.slots do walk_expr(walk, slot, true)
		case Res_Value_Call:
			walk_expr(walk, v.callee, false)
			for slot in res.slots {
				if walk.weak != nil do lab_ir_callback_owner(walk.weak, slot)
				walk_expr(walk, slot, true)
			}
		case Res_Conversion:
			// `int(d)` and `float(d)` only read a `Decimal`: see `gen_conversion`.
			if len(v.args) > 0 do walk_expr(walk, v.args[0].value, !(is_decimal(v.args[0].value.type) && res.info.kind == .Prim && !is_decimal(res.info.self_type)))
		case Res_Local, Res_Const, Res_Fn, Res_Unit, Res_Record, Res_Lambda:
		}
	case Record_Lit:
		for field in v.fields do walk_expr(walk, field.value, true)
	case With_Expr:
		walk_expr(walk, v.base, true)
		for field in v.fields do walk_expr(walk, field.value, true)
	case Binary:
		#partial switch v.op {
		case .Eq, .Ne, .Lt, .Gt, .Le, .Ge:
			walk_expr(walk, v.left, false)
			walk_expr(walk, v.right, false)
		case .Coalesce:
			walk_expr(walk, v.left, false)
			walk_expr(walk, v.right, true)
		case:
			// `Decimal` arithmetic only reads its sides: see `gen_binary`.
			keeps := !is_decimal(e.type)
			walk_expr(walk, v.left, keeps)
			walk_expr(walk, v.right, keeps)
		}
	case Unary:
		walk_expr(walk, v.value, !is_decimal(e.type))
	case Try_Expr:
		walk_expr(walk, v.value, true)
	case If_Expr:
		for clause in if_clauses(v) do walk_expr(walk, clause.value, clause.pattern == nil)
		walk_expr(walk, v.cond, v.let_name == "")
		walk_block(walk, v.then)
		walk_expr(walk, v.otherwise, true)
	case Match_Type: // never generated: see comptime.odin
	case Match_Expr:
		walk_expr(walk, v.subject, false)
		for arm in v.arms {
			walk_expr(walk, arm.guard, true)
			walk_expr(walk, arm.body, true)
		}
	case Block_Expr:
		walk_block(walk, v.block)
	case Range_Expr:
		walk_expr(walk, v.from, true)
		walk_expr(walk, v.to, true)
	}
}

// Whether `borrow` can name this without making anything, and no closure can replace what it starts from.
@(private = "file")
is_place :: proc(e: ^Expr) -> bool {
	#partial switch v in e.v {
	case Ident:
		res, is_local := e.res.(Res_Local)
		return is_local && !res.binding.boxed
	case Field_Expr:
		return borrows_in_place(e) && is_place(v.base)
	case Index_Expr:
		return is_place(v.base) && is_simple(v.index)
	}
	return false
}

// Whether a function only works out its result from what it's given, with numbers and other functions like it: it calls nothing else, so
// nothing it runs can change a `MutList` or a `var` field that a caller lends it something from. As `lineTotal(total, prices[i], qtys[i])`.
@(private = "file")
changes_nothing :: proc(f: ^Fn_Info) -> bool {
	if f.decl.body == nil || f.decl.is_extern do return false
	if known, ok := g.changes_nothing_of[f]; ok do return known
	g.changes_nothing_of[f] = false // while it's worked out, as for recursion
	answer := block_only_reads(f.decl.body)
	g.changes_nothing_of[f] = answer
	return answer
}

@(private = "file")
block_only_reads :: proc(b: ^Block) -> bool {
	for s in b.stmts {
		#partial switch v in s.v {
		case Let_Stmt:
			if v.otherwise != nil || !only_reads(v.value) do return false
		case Return_Stmt:
			if v.is_skip || v.is_provide || !only_reads(v.value) do return false
		case Expr_Stmt:
			if !only_reads(v.expr) do return false
		case:
			return false
		}
	}
	return true
}

// For `changes_nothing`: numbers, reads and calls of functions like it. A literal of a ruled type, or arithmetic on one, runs its rule, and a
// type of a program's own can have its own `==` and `<`, so those have to be built in.
@(private = "file")
only_reads :: proc(e: ^Expr) -> bool {
	if e == nil do return true
	prim :: proc(t: ^Type) -> bool {
		t := prune(t)
		return t != nil && t.kind == .Prim
	}
	#partial switch v in e.v {
	case Int_Lit, Char_Lit, Float_Lit, Bool_Lit:
		return prim(e.type)
	case String_Lit:
		return len(v.parts) == 0
	case Ident:
		#partial switch _ in e.res {
		case Res_Local, Res_Const:
			return true
		}
	case Field_Expr:
		if field_optional(v) do return false
		#partial switch _ in e.res {
		case Res_Fn, Res_Unit, Res_Const:
			return false
		}
		return only_reads(v.base)
	case Binary:
		return prim(v.left.type) && prim(v.right.type) && v.op != .Coalesce && only_reads(v.left) && only_reads(v.right)
	case Unary:
		return prim(v.value.type) && only_reads(v.value)
	case Call:
		for arg in v.args do if !only_reads(arg.value) do return false
		#partial switch res in e.res {
		case Res_Conversion:
			return res.info.kind == .Prim
		case Res_Call:
			for slot in res.slots do if !only_reads(slot) do return false
			return only_reads(res.receiver) && changes_nothing(res.f)
		}
	case If_Expr:
		if len(if_clauses(v)) > 0 || v.let_name != "" do return false
		return only_reads(v.cond) && block_only_reads(v.then) && only_reads(v.otherwise)
	case Block_Expr:
		return block_only_reads(v.block)
	}
	return false
}

// Whether reading this runs nothing that could change anything else.
@(private = "file")
is_simple :: proc(e: ^Expr) -> bool {
	#partial switch v in e.v {
	case Int_Lit, Char_Lit, Float_Lit, Bool_Lit:
		return true
	case String_Lit:
		return len(v.parts) == 0
	case Ident:
		_, is_local := e.res.(Res_Local)
		return is_local
	case Field_Expr:
		return borrows_in_place(e) && is_simple(v.base)
	case Index_Expr:
		return is_simple(v.base) && is_simple(v.index)
	case Binary:
		#partial switch v.op {
		case .Eq, .Ne, .Lt, .Gt, .Le, .Ge, .And, .Or, .Coalesce:
			return false // `==` and `<` can be a program's own
		}
		return is_simple(v.left) && is_simple(v.right)
	case Unary:
		return is_simple(v.value)
	}
	return false
}

// Whether what this names stays what it is as long as the local it starts from is held: nothing can replace a field that isn't `var`, and a `List` isn't
// changed in place while something still holds it.
stays_put :: proc(e: ^Expr) -> bool {
	#partial switch v in e.v {
	case Ident:
		return true
	case Field_Expr:
		return !field_can_change(v.base.type, v.name) && stays_put(v.base)
	case Index_Expr:
		t := prune(v.base.type)
		return t != nil && t.kind == .Named && t.info.is_prelude && t.info.name == "List" && stays_put(v.base)
	}
	return false
}

@(private = "file")
field_can_change :: proc(t: ^Type, name: string) -> bool {
	t := prune(t)
	if t == nil || (t.kind != .Named && t.kind != .Variant) do return true
	for f in t.info.fields {
		if f.name == name do return f.is_var
	}
	for variant in t.info.variants {
		for f in variant.fields {
			if f.name == name && f.is_var do return true
		}
	}
	return false
}

// Whether reading this can come out differently once what's beside it has run: it starts at a `var`, or it has an index, which panics at the point it's read.
@(private = "file")
order_matters :: proc(e: ^Expr) -> bool {
	#partial switch v in e.v {
	case Ident:
		res, is_local := e.res.(Res_Local)
		return is_local && res.binding.is_var
	case Field_Expr:
		return order_matters(v.base)
	}
	return true
}

// Whether a call can pass this argument without making a reference for it: it's held by something that goes on holding it through the call, and it can't
// come to mean something else first. By position, with self first.
//
// Who holds it: the local at the start of the chain. That's why `analyze_expr` counts it as read at the call, so nothing before then moves it away.
lends_in_place :: proc(v: Call, res: Res_Call, index: int) -> bool {
	f := res.f
	offset := f.has_self ? 1 : 0
	if index < offset && res.receiver == nil do return false
	if index >= offset && index - offset >= len(res.slots) do return false
	arg := index < offset ? res.receiver : res.slots[index - offset]
	if arg == nil || !lends_param(res, index) do return false
	callee, _ := v.callee.v.(Field_Expr)
	if res.receiver != nil && (field_optional(callee) || chain_is_optional(res.receiver)) do return false
	if !is_place(arg) do return false
	// While the function runs. One that runs no Sloppy can't change a thing, and otherwise it has to be something that can't change.
	steady := stays_put(arg)
	if !steady {
		if _, leaf := builtin_lends(f); !leaf && !changes_nothing(f) do return false
	}
	if steady && !order_matters(arg) do return true
	// While what's beside it is worked out, since what's lent is read after that.
	if res.receiver != nil && index >= offset && !is_simple(res.receiver) do return false
	for slot, i in res.slots {
		if slot != nil && i + offset != index && !is_simple(slot) do return false
	}
	return true
}

// Whether a call only lends what it passes in this place. A call of a bound's method on a `T` is decided once for every instance, before
// it's known whose method it'll be, and lends everything, as a method usually only reads what it's given. Then an instance costs what
// calling that method directly would, and one whose method keeps something pays for its own reference, in `lend_owned`.
@(private = "file")
lends_param :: proc(res: Res_Call, index: int) -> bool {
	if is_bound_call(res) do return true
	// `debug` with no limit given is `as_it_was`'s, which isn't lent anything.
	if is_debug(res.f) && !gives_past(res.slots, 1) do return false
	return param_borrowed(res.f, index)
}

// A call of a method of what a `T` is bound by, on a `T`.
@(private = "file")
is_bound_call :: proc(res: Res_Call) -> bool {
	return res.f.owner != nil && res.f.owner.kind == .Interface && res.receiver != nil && res.receiver.type != nil && prune(res.receiver.type).kind == .Param
}

// What `lends_in_place` said could be read in place, given to a callee that keeps it (a bound's method can): it gets a reference of its own.
@(private = "file")
lend_owned :: proc(e: ^Expr, want: ^Type, owned: bool, after: ^[dynamic]Local) -> string {
	value := lend_in_place(e, want, after)
	if !owned || conversion(mono(e.type), want) != "" do return value // a conversion made a copy already
	return new_owned_copy(ctype(want), value)
}

// Reads what `lends_in_place` said could be read in place. If this was the local's last use, it's released after the call.
@(private = "file")
lend_in_place :: proc(e: ^Expr, want: ^Type, after: ^[dynamic]Local) -> string {
	place: string
	#partial switch v in e.v {
	case Ident:
		res := e.res.(Res_Local)
		t := mono(res.binding.type)
		ct := ctype(t)
		db := lab_enabled && !g.no_text && lab_movable_owner(t)
		if db do gf.fc.lab_db_lent[e] = true
		place = local_place(gf.fc, res.binding)
		// While an assert is noting what it's made of, the local stays where it is to the end of its block, so a failure can show it.
		if ct.rc && e.moves && !(res.binding in gf.fc.dropped) && !(gf.fc.parts != nil && len(gf.fc.frames) == gf.fc.parts_depth) {
			if lab_enabled && !g.no_text {
				gf.fc.lab_moves[e] = true
				if db do gf.fc.lab_db_moves[e] = true
			}
			append(after, Local{place, ct})
		}
	case Field_Expr:
		place = field_place(borrow(v.base), canon(mono(v.base.type)), v.name)
	case Index_Expr:
		length, items := list_parts(v.base, borrow(v.base))
		index := local_name("i")
		w("int64_t %s = %s;", index, gen_expr(v.index))
		if !loop_in_range(v.base, v.index) do emit_index_check(length, index, e.pos)
		place = tprintf("%s[%s]", items, index)
	}
	if gf.fc.parts != nil do note_part(e, place, true)
	from := mono(e.type)
	if conversion(from, want) != "" do return convert(new_owned_copy(ctype(from), place), from, want)
	return place
}

@(private = "file")
release_last_loan :: proc(a: Local) {
	w("{{ %s old = %s; %s = %s; %s }}", a.ct.name, a.name, a.name, zero_literal(a.ct), release_of(a.ct, "old"))
}

// `$marshal<T>` and `$unmarshal<T>` are the same call for any `T`, and this is where each goes once `T` is known. It's the one thing
// marshalling needs from here: the rest is Sloppy, in the prelude and generated by marshal_lower.odin. The checker has made sure of `T`.
@(private = "file")
marshal_target :: proc(inst: ^Instance, name: string) -> ^Instance {
	return marshal_target_of(canon(inst.to[0]), name)
}

@(private = "file")
marshal_target_of :: proc(t: ^Type, name: string) -> ^Instance {
	if t.kind == .Named && !t.info.is_prelude do make_wire_methods(t.info)
	// A `json.Format`'s writer and reader are a type's own, or `Option`'s, `List`'s and `Map`'s, and whatever has no keys of its own uses the plain ones.
	if name == "$writeJsonSpelled" || name == "$readJsonSpelled" {
		if t.kind == .Named && t.info.is_prelude {
			helper := tprintf("%s%s", name, t.info == option_info ? "Option" : t.info.name)
			if helper in c.prelude.fns {
				f := marshal_helper(helper)
				return instance(f, f.tparams, t.args)
			}
		} else if t.kind == .Named {
			if f, ok := t.info.methods[name]; ok do return instance(f, t.info.params, t.args)
		}
		return marshal_target_of(t, name == "$writeJsonSpelled" ? "$writeJson" : "$readJson")
	}
	// `never` is what's settled on for a generic's `T` that's only in a parameter that was left out, as in `json: T? = None`. Nothing can reach it, but it must be valid C.
	if t.kind == .Void || t.kind == .Never do return instance(marshal_helper(tprintf("%s_void", name)), nil, nil)
	if is_decimal(t) do return decimal_wire(name)
	if t.kind == .Prim {
		helper := tprintf("%s_%s", name, type_name(t))
		if name == "$writeJson" && helper not_in c.prelude.fns do return json_via(t)
		if name == "$readJson" && helper not_in c.prelude.fns do return json_read_none(t)
		return instance(marshal_helper(helper), nil, nil)
	}
	if name == "$readJson" && t.kind != .Named do return json_read_none(t)
	if t.kind != .Named {
		gen_error(aprintf("`%s` can't be encoded here", type_name(t)))
		return instance(marshal_helper(tprintf("%s_void", name)), nil, nil)
	}
	if t.info.is_prelude {
		suffix := t.info == option_info ? "Option" : t.info.name
		helper := tprintf("%s%s", name, suffix)
		// A record or a union the prelude declares as `Marshal`, as `Rule` and `Literal` are, with no helper of its own, is a program's: the
		// prelude's template, made for it.
		if tprintf("$marshal%s", suffix) not_in c.prelude.fns && helper not_in c.prelude.fns && t.info.type_decl != nil && (t.info.kind == .Record || t.info.kind == .Union) {
			kind := "Record"
			if t.info.kind == .Union {
				only_names := true
				for v in t.info.variants do only_names = only_names && len(v.fields) == 0 && len(v.payload) == 0
				kind = only_names ? "Names" : "Union"
			}
			if made := tprintf("%s%s", name, kind); made in c.prelude.fns {
				f := marshal_helper(made)
				return instance(f, f.tparams, []^Type{t})
			}
		}
		if name == "$writeJson" && helper not_in c.prelude.fns do return json_via(t)
		if name == "$readJson" && helper not_in c.prelude.fns do return json_read_none(t)
		f := marshal_helper(helper)
		return instance(f, f.tparams, t.args)
	}
	if name == "$writeJson" && name not_in t.info.methods {
		// A record's is the prelude's `$writeJsonRecord`, made for it, and a union's `$writeJsonNames` or `$writeJsonUnion`. One whose
		// `Marshal` was refused was already reported at its declaration, and its `$marshal` has no body, so nothing is made that would
		// report it again from inside the prelude.
		if m, ok := t.info.methods["$marshal"]; ok && m.decl.is_generated && m.decl.body != nil && (t.info.kind == .Record || t.info.kind == .Union) {
			writer := "$writeJsonRecord"
			if t.info.kind == .Union {
				only_names := true
				for v in t.info.variants do only_names = only_names && len(v.fields) == 0 && len(v.payload) == 0
				writer = only_names ? "$writeJsonNames" : "$writeJsonUnion"
			}
			f := marshal_helper(writer)
			return instance(f, f.tparams, []^Type{t})
		}
		return json_via(t) // an interface, which has only `$marshal`
	}
	// A plain record's readers are the prelude's `$unmarshalRecord` and `$readJsonRecord`, made for it, and a union's `$unmarshalNames`
	// and `$readJsonNames` or `$unmarshalUnion` and `$readJsonUnion`. A view's and a change's are still its own.
	if (name == "$unmarshal" || name == "$readJson") && name not_in t.info.methods && reads_as_fields(t.info) {
		kind := "Record"
		if t.info.kind == .Union {
			only_names := true
			for v in t.info.variants do only_names = only_names && len(v.fields) == 0 && len(v.payload) == 0
			kind = only_names ? "Names" : "Union"
		}
		f := marshal_helper(tprintf("%s%s", name, kind))
		return instance(f, f.tparams, []^Type{t})
	}
	if name == "$readJson" && name not_in t.info.methods do return json_read_none(t)
	// A record's or a union's generated tree is a call of the prelude's template, which this calls directly, so the method is only what
	// an interface's table holds.
	if name == "$marshal" {
		if made := delegated_template(t.info.methods[name]); made != nil do return instance(made, made.tparams, []^Type{t})
	}
	return instance(t.info.methods[name], t.info.params, t.args)
}

// A `Decimal`'s `$marshal` and the rest are the `decimal` package's, as `$marshalDecimal`, since the prelude can't name it.
@(private = "file")
decimal_wire :: proc(name: string) -> ^Instance {
	f, ok := t_decimal.info.pkg.fns[tprintf("%sDecimal", name)]
	if !ok do fmt.panicf("the decimal package has no `%sDecimal`", name)
	return instance(f, nil, nil)
}

// Whether a type is read with the prelude's readers: a record or union of the program's that's on the wire as itself, whose generated
// `$marshal` is there to say so, and which isn't a view or a change.
@(private = "file")
reads_as_fields :: proc(info: ^Named_Info) -> bool {
	if info.kind != .Record && info.kind != .Union || info.type_decl == nil || (info.type_decl.derived != nil && !view_reads_as_itself(info.type_decl)) do return false
	m, ok := info.methods["$marshal"]
	return ok && m.decl.is_generated && m.decl.body != nil
}

// The template a generated method is nothing but a call of, as `fn Line.$marshal(self): $Wire { return $marshalRecord(self) }` is.
@(private = "file")
delegated_template :: proc(m: ^Fn_Info) -> ^Fn_Info {
	ready_wire_method(m)
	if m == nil || !m.decl.is_generated || m.decl.body == nil || len(m.decl.body.stmts) != 1 do return nil
	ret, is_return := m.decl.body.stmts[0].v.(Return_Stmt)
	if !is_return || ret.value == nil do return nil
	call, is_call := ret.value.res.(Res_Call)
	if !is_call || !call.f.decl.reads_types || call.f.library != "prelude" do return nil
	return call.f
}

// What has no reader of its own gives up, and goes the long way.
@(private = "file")
json_read_none :: proc(t: ^Type) -> ^Instance {
	f := marshal_helper("$readJsonNo")
	return instance(f, f.tparams, []^Type{t})
}

// What has no writer of its own goes through `$marshal`, as it did before there were writers.
@(private = "file")
json_via :: proc(t: ^Type) -> ^Instance {
	f := marshal_helper("$writeJsonVia")
	return instance(f, f.tparams, []^Type{t})
}

// An unnamed union is whichever member it holds, with nothing on the wire to say so, so reading one goes by what's there: `$unionKind` looks, and each member takes what it can be read from.
// The checker has made sure that's only one of them.
@(private = "file")
marshal_union :: proc(t: ^Type, choice: ^Builtin_Choice) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "  switch (sl_a0.tag) {\n")
	arms := make([dynamic]Builtin_Arm)
	for m, i in type_members(t) {
		append(&arms, Builtin_Arm{i, i, marshal_target_of(m, "$marshal"), ""})
		sbprintf(&b, "  case %d: return %s(sl_a0.as.sl_m%d);\n", i, arms[i].target.name, i)
	}
	choice.arms = arms[:]
	strings.write_string(&b, "  }\n  __builtin_unreachable();\n")
	return strings.clone(strings.to_string(b))
}

@(private = "file")
unmarshal_union :: proc(inst: ^Instance, t: ^Type, choice: ^Builtin_Choice) -> string {
	b := strings.builder_make(context.temp_allocator)
	wire_ct, decoding_ct := ctype(inst.params[0]), ctype(inst.params[1])
	takes: bit_set[Wire_Kind]
	seen := make(map[^Named_Info]bool, context.temp_allocator)
	for m in type_members(t) do takes += wire_kinds(m, &seen)
	choice.asks, choice.takes = instance(marshal_helper("$unionKind"), nil, nil).name, int(transmute(u8)takes)
	sbprintf(&b, "  %s\n  %s\n  switch (%s(sl_a0, sl_a1, %d)) {{\n", retain_of(wire_ct, "sl_a0"), retain_of(decoding_ct, "sl_a1"), choice.asks, choice.takes)
	arms := make([dynamic]Builtin_Arm)
	for m in type_members(t) {
		kinds := wire_kinds(m, &seen)
		for kind in kinds do sbprintf(&b, "  case %d:\n", int(kind))
		member := marshal_target_of(m, "$unmarshal")
		convert := conversion(member.ret, inst.ret)
		for kind in kinds do append(&arms, Builtin_Arm{int(kind), -1, member, convert})
		sbprintf(&b, "    return %s(%s(sl_a0, sl_a1));\n", convert, member.name)
	}
	choice.arms = arms[:]
	sbprintf(&b, "  }}\n  %s\n  %s\n  return (%s)%s;\n", release_of(wire_ct, "sl_a0"), release_of(decoding_ct, "sl_a1"), ctype(inst.ret).name, "{.tag = 1}")
	return strings.clone(strings.to_string(b))
}

// Whether a type can be written. Every record and union is generated for it, but only some can be: one that holds a function can't.
@(private = "file")
can_be_written :: proc(t: ^Type) -> bool {
	whole := t.kind == .Variant ? named_type(t.info, t.args) : t
	seen := make(map[^Named_Info]bool, context.temp_allocator)
	return marshal_reason(whole, &seen, {.Write}) == ""
}

// What a type is called from outside the program: `time.Instant`, `Page<User>`, `(int, string)`. It's the same text for the same type, and
// different text for different ones, so `shape` keeps each named type under it.
described_name :: proc(t: ^Type) -> string {
	t := canon(t)
	if t.kind != .Named && t.kind != .Variant do return type_name(t)
	if t.info == option_info do return tprintf("%s?", described_name(t.args[0]))
	b := strings.builder_make(context.temp_allocator)
	if t.info.is_tuple {
		strings.write_byte(&b, '(')
		for a, i in t.args do sbprintf(&b, "%s%s", i == 0 ? "" : ", ", described_name(a))
		strings.write_byte(&b, ')')
		return strings.to_string(b)
	}
	if qualifier := described_qualifier(t.info); qualifier != "" do sbprintf(&b, "%s.", qualifier)
	strings.write_string(&b, t.info.name)
	for a, i in t.args do sbprintf(&b, "%s%s", i == 0 ? "<" : ", ", described_name(a))
	if len(t.args) > 0 do strings.write_string(&b, ">")
	return strings.to_string(b)
}

// What a type's name starts with: its package's, as an import names it, `http` for what `http` shows as its own, or nothing for the program's
// own and the prelude's. Where two packages would be called the same, as `a/thing` and `b/thing` are, each is its whole path, but for one of the
// project being built beside a library's, which keeps its name: see `package_qualifier`. A prelude type a library names, as `shape.Rule`, is that
// library's where a program's own type has its name too.
@(private = "file")
described_qualifier :: proc(info: ^Named_Info) -> string {
	if info.is_prelude {
		if library := prelude_qualifier(info); library != "" do return library_written(library)
		if !needs_import(info) do return ""
		for pkg in c.packages do if pkg.lib == nil && info.name in pkg.types do return library_written(prelude_library(info.name))
		if c.root != nil && info.name in c.root.types do return library_written(prelude_library(info.name))
		return ""
	}
	return package_qualifier(info.pkg)
}

// Whether a package is of the project being built, the one whose `main` this is, and not a library's or a project's its `deps` name.
@(private = "file")
is_own_package :: proc(p: ^Package) -> bool {return p.lib == nil && p.project == c.project}

// A library's name as a type's name starts with it, as `http` for `httpstatus` or `shape` for the prelude's `Rule`: its whole path, as `std/http`,
// where the project being built has a package of that name, whose own it is.
@(private = "file")
library_written :: proc(library: string) -> string {
	for pkg in c.packages do if pkg != c.root && pkg.name == library && is_own_package(pkg) do return strings.concatenate({STD, library}, context.temp_allocator)
	return library
}

// What `nameOf` writes before the name of a type declared in this package: see `described_qualifier`. Where another package has its name, each
// is written by its path, and a standard library's as `std/queue/http` where a project's has its path too. One of the project being built beside
// only libraries' keeps its name, so adding a library never renames what the program's own are called, and the library's is written by its path,
// with `std/` where that's the name it keeps; unless a project in `deps` has a package whose path is that name, which nothing can be told from.
@(private = "file")
package_qualifier :: proc(p: ^Package) -> string {
	if p == nil || p == c.root do return ""
	if p.lib != nil && p.lib.shown_as != "" do return library_written(p.lib.shown_as)
	ours, theirs, same_path, unpathed := false, false, false, false
	for pkg in c.packages do if pkg != p && pkg != c.root && pkg.name == p.name {
		if is_own_package(pkg) do ours = true
		else do theirs = true
		if pkg.path == p.path do same_path = true
		if !is_own_package(pkg) && pkg.lib == nil && pkg.path == pkg.name do unpathed = true
	}
	if !ours && !theirs do return p.name
	if is_own_package(p) do return ours || unpathed ? p.path : p.name
	if same_path || ours && p.path == p.name do return import_path(p)
	return p.path
}

// `shape.ownPackages()`: what `nameOf` writes before the names of the types of the project being built, the one whose `main` this is, the main package's
// "" first. A standard library's packages aren't its, and neither are those of a project it names in `deps` or of a package a build function made,
// which is a project of its own.
own_packages :: proc() -> []string {
	names := make([dynamic]string, context.temp_allocator)
	append(&names, "")
	for pkg in c.packages {
		if pkg == c.root || pkg.lib != nil || pkg.project != c.project do continue
		if q := package_qualifier(pkg); !slice.contains(names[:], q) do append(&names, q)
	}
	return names[:]
}

// A part of a `StringTemplate`: `T`'s wire form if it has one, and otherwise the text it shows as, so what isn't `Marshal` or is `Redacted` is only ever shown.
@(private = "file")
wire_target :: proc(inst: ^Instance) -> ^Instance {
	t := inst.to[0]
	if t.kind == .Prim && is_float_prim(t.prim) {
		f := marshal_helper("$wireFloat")
		return instance(f, f.tparams, inst.to)
	}
	marshals := t.kind == .Prim ? is_decimal(t) || tprintf("$marshal_%s", type_name(t)) in c.prelude.fns : t.kind == .Named
	if marshals do marshals = can_be_written(t)
	if marshals {
		// `Bytes` anywhere in what's shown is shown as `<3 bytes>` here: a log line has no use for a base64 payload, which can be large or secret.
		seen := make(map[^Named_Info]bool, context.temp_allocator)
		if holds_type(t, &seen, lab_bytes) {
			f := marshal_helper("$wireShown")
			return instance(f, f.tparams, inst.to)
		}
		return marshal_target(inst, "$marshal")
	}
	f := marshal_helper("$shownWire")
	return instance(f, f.tparams, inst.to)
}

// Look through the stored values, including fields a custom marshal omits.
@(private = "file")
holds_type :: proc(t: ^Type, seen: ^map[^Named_Info]bool, matches: proc(^Type) -> bool) -> bool {
	t := canon(t)
	#partial switch t.kind {
	case .Set:
		for m in type_members(t) do if holds_type(m, seen, matches) do return true
	case .Named, .Variant:
		info := t.info
		if matches(t) do return true
		for a in t.args do if holds_type(a, seen, matches) do return true
		if info in seen do return false
		seen[info] = true
		for f in info.fields do if holds_type(subst(f.type, info.params, t.args), seen, matches) do return true
		for v in info.variants {
			for f in v.fields do if holds_type(subst(f.type, info.params, t.args), seen, matches) do return true
			for p in v.payload do if holds_type(subst(p, info.params, t.args), seen, matches) do return true
		}
		if info.kind == .Distinct && info.base != nil do return holds_type(subst(info.base, info.params, t.args), seen, matches)
	}
	return false
}

// A `List<string>` laid out once, as a constant one is, for a builtin that returns one.
@(private = "file")
constant_strings :: proc(inst: ^Instance, names: []string) -> string {
	ret_ct := ctype(inst.ret)
	items := strings.builder_make(context.temp_allocator)
	made := make([]Lab_Const, len(names))
	for name, i in names {
		literal := string_literal(name)
		made[i] = lab_const_leaf(literal)
		sbprintf(&items, "%s, ", literal)
	}
	item_ct := ctype(canon(inst.ret.args[0]))
	id := content_id("items", tprintf("%s[%d]%s", item_ct.name, len(names), strings.to_string(items)))
	sbprintf(&g.protos, "static %s items_%d[%d]%s;\n", item_ct.name, id, max(len(names), 1), len(names) > 0 ? tprintf(" = {{%s}}", strings.to_string(items)) : "")
	list := content_id("const", tprintf("%s {%d items_%d", ret_ct.name, len(names), id))
	sbprintf(&g.protos, "static %s const_%d = {{%s, .f_length = %d, .cap = %d, .items = items_%d}};\n", strings.trim_suffix(ret_ct.name, " *"), list, IMMORTAL_HEADER, len(names), len(names), id)
	held := aprintf("items_%d", id)
	lab_const_note(&g, {name = held, kind = .Items, ct = item_ct, items = made})
	lab_const_note(&g, {name = aprintf("const_%d", list), kind = .List, ct = ret_ct, count = len(names), value = {name = held}})
	return aprintf("  return (&const_%d);\n", list)
}

// What a function of no parameters returns, laid out as constant data, where its body is only `return` of literal data that's been checked: or "".
@(private = "file")
returned_data :: proc(f: ^Fn_Info) -> string {
	if f.decl == nil || f.decl.body == nil || len(f.decl.body.stmts) != 1 || len(f.decl.args) != 0 || f.state != .Done do return ""
	r, is_return := f.decl.body.stmts[0].v.(Return_Stmt)
	if !is_return || r.value == nil || r.value.type == nil || !is_literal_data(r.value) || !resolved_data(r.value) do return ""
	// Its text is written where it's used, as nothing in it is made at run time, so it needs no function of its own to be in.
	if laid, ok := g.laid_out[f]; ok do return laid
	fc: Fn_Ctx
	saved := gf.fc
	if gf.fc == nil do gf.fc = &fc
	defer gf.fc = saved
	laid := constant_data(r.value, r.value.type)
	g.laid_out[f] = laid
	return laid
}

// Whether literal data has been checked where it's written, as a generic type's method is checked for each type instead, and only literals,
// variants and lists are in it.
resolved_data :: proc(e: ^Expr) -> bool {
	if e == nil || e.type == nil do return false
	#partial switch v in e.v {
	case Int_Lit, Float_Lit, Bool_Lit, Char_Lit:
		return true
	case String_Lit:
		return len(v.parts) == 0
	case List_Lit:
		for item in v.items do if !resolved_data(item) do return false
		return true
	case Record_Lit:
		if _, ok := e.res.(Res_Record); !ok do return false
		for field in v.fields do if !resolved_data(field.value) do return false
		return true
	case Call:
		res, ok := e.res.(Res_Variant_Call)
		if !ok do return false
		for slot in res.slots do if !resolved_data(slot) do return false
		return true
	case Ident, Field_Expr, Dot_Name:
		_, is_unit := e.res.(Res_Unit)
		return is_unit
	}
	return false
}

constant_record_key :: proc(t: ^Type, e: ^Expr) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, type_key(t))
	literal_key(&b, e)
	return strings.to_string(b)
}

// What literal data that `resolved_data` allows is, as text that two are the same by when they're the same value of the same type.
@(private = "file")
literal_key :: proc(b: ^strings.Builder, e: ^Expr) {
	#partial switch v in e.v {
	case Int_Lit: sbprintf(b, "i%s;", v.text)
	case Float_Lit: sbprintf(b, "f%s;", v.text)
	case Bool_Lit: sbprintf(b, "b%v;", v.value)
	case Char_Lit: sbprintf(b, "c:%d;", v.value)
	case String_Lit: sbprintf(b, "s:%d:%s;", len(v.segments[0]), v.segments[0])
	case List_Lit:
		strings.write_byte(b, '[')
		for item in v.items do literal_key(b, item)
		strings.write_byte(b, ']')
	case Record_Lit:
		sbprintf(b, "{{%d", e.res.(Res_Record).variant)
		for field in v.fields {
			sbprintf(b, "%s=", field.name)
			literal_key(b, field.value)
		}
		strings.write_byte(b, '}')
	case Call:
		res := e.res.(Res_Variant_Call)
		sbprintf(b, "(%d", res.index)
		for slot in res.slots do literal_key(b, slot)
		strings.write_byte(b, ')')
	case Ident, Field_Expr, Dot_Name:
		sbprintf(b, "u:%d;", e.res.(Res_Unit).index)
	}
}

// A declared type's own comment, as `sloppy doc` reads it, or nothing for a type nobody declared, as `int` or `A | B`. A variant is its union, as in `nameOf`.
type_doc :: proc(t: ^Type) -> string {
	if t.kind != .Named && t.kind != .Variant || t.info == nil do return ""
	info := t.info
	if info.pkg == nil || info.pkg.file == nil do return ""
	if info.type_decl == nil do return ""
	return comment_at(info.pkg.file.text, info.type_decl.pos.offset)
}

@(private = "file")
marshal_helper :: proc(name: string) -> ^Fn_Info {
	f, ok := c.prelude.fns[name]
	if !ok do fmt.panicf("the prelude has no `%s`", name)
	return f
}

// The checker makes these declaration facts lazily. Both walks must
// choose the same generated method, or the same empty prelude answer.
declaration_fact :: proc(t: ^Type, name: string) -> ^Fn_Info {
	method, none := name == "ruleOf" ? "$rule" : "$literals", name == "ruleOf" ? "$noRule" : "$noLiterals"
	if (t.kind == .Named || t.kind == .Variant) && (!t.info.is_prelude || prelude_qualifier(t.info) != "") {
		make_fact_methods(t.info)
		if m, ok := t.info.methods[method]; ok && m.decl != nil && m.decl.is_generated do return m
	}
	return marshal_helper(none)
}

declared_interfaces :: proc(t: ^Type) -> []string {
	names := make([dynamic]string, context.temp_allocator)
	if (t.kind == .Named || t.kind == .Variant) && t.info != nil {
		for target in t.info.conforms {
			// By its name alone, as `Marshal` for `Marshal<string>`.
			it := prune(target)
			if it.kind != .Named || it.info == nil do continue
			qualifier := described_qualifier(it.info)
			append(&names, qualifier == "" ? it.info.name : tprintf("%s.%s", qualifier, it.info.name))
		}
	}
	return names[:]
}

// What `$mark<Tag, T>()` and `$marked<Tag, T>()` are known by: their two types.
@(private = "file")
mark_key :: proc(inst: ^Instance) -> string {return marked_key(inst.to)}

marked_key :: proc(types: []^Type) -> string {
	return tprintf("%s|%s", type_key(canon(mono(types[0]))), type_key(canon(mono(types[1]))))
}

// An explicit batch, not a rewrite of successive pushes: if any byte doesn't fit, none are written.
// Check the space by subtraction, then take the address only after reserve may have moved it.
@(private = "file")
push_bytes_body :: proc(n: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 1 ..= n {
		sbprintf(&b, "  if ((uint64_t)sl_a%d > 255) {{ sl_byte_unfit(sl_where, sl_a%d);%s return 0; }}\n", i, i, never_back())
	}
	sbprintf(&b, "  if (*sl_mutbytes_room(sl_a0) - sl_a0->len < %d && !sl_mutbytes_reserve(sl_a0, %d)) return 0;\n", n, n)
	strings.write_string(&b, "  unsigned char *start = (unsigned char *)sl_a0->bytes + sl_a0->len;\n")
	for i in 0 ..< n do sbprintf(&b, "  start[%d] = (unsigned char)sl_a%d;\n", i, i + 1)
	sbprintf(&b, "  sl_a0->len += %d;\n  return 0;\n", n)
	return strings.to_string(b)
}

// Preserve a concrete target or type comparison for split generation.
Builtin_Choice :: struct {
	forward: ^Instance,
	truth: bool,
	arms: []Builtin_Arm, // what each member of an unnamed union goes to
	asks: string, // what says which, or nothing for the tag
	takes: int, // what it's asked with
}

Builtin_Arm :: struct {
	at: int, // the tag or the answer
	member: int, // which member is passed, or -1 for what was given
	target: ^Instance,
	convert: string,
}

// C bodies for what the prelude declares without one. Every parameter is owned, so each releases what it doesn't keep.
@(private = "file")
builtin_body :: proc(inst: ^Instance, choice: ^Builtin_Choice) -> (string, bool) {
	f := inst.f
	owner := f.owner != nil ? f.owner.name : ""
	key := tprintf("%s.%s", owner, f.name)
	ret_ct := ctype(inst.ret)
	r := ret_ct.name

	// A value held as an interface that says `: Marshal`, written by what its table holds for the type that's there: see `wire_thunk`.
	if f.owner != nil && f.owner.kind == .Interface && f.decl.is_generated && is_wire_method(f.name) {
		index := 0
		for name, i in sorted_methods(f.owner) do if name == f.name do index = i
		b := strings.builder_make(context.temp_allocator)
		sbprintf(&b, "((%s (*)(SlObj *", r)
		for p in inst.params[1:] do sbprintf(&b, ", %s", ctype(p).name)
		sbprintf(&b, "))sl_a0.vt[%d])(sl_a0.self", index)
		for _, i in inst.params[1:] do sbprintf(&b, ", sl_a%d", i + 1)
		strings.write_string(&b, ")")
		return aprintf("  %s%s;\n", r == "void" ? "" : "return ", strings.to_string(b)), true
	}

	switch key {
	case ".$as":
		// Only a `TaskLocal`'s frames hold one type as another, and then it takes a cast.
		if ctype(inst.to[0]) != ret_ct do return aprintf("  return (%s)sl_a0;\n", r), true
		return "  return sl_a0;\n", true
	case ".debug":
		if len(inst.params) > 1 do return debug_cut_body(inst), true
		shown := ctype(inst.to[0])
		if debug_both() {
			return debug_checked_body(inst, interpolate_call(inst.to[0], "&b", "sl_a0", inside = true)), true
		}
		release := release_of(shown, "sl_a0")
		return aprintf("  SlBuilder b;\n  sl_b_init(&b);\n  %s\n%s  return sl_b_finish(&b);\n", interpolate_call(inst.to[0], "&b", "sl_a0", inside = true), release != "" ? tprintf("  %s\n", release) : ""), true
	case ".$isVoid", ".$isType":
		choice.truth = f.name == "$isVoid" ? inst.to[0].kind == .Void : types_equal(canon(inst.to[0]), canon(inst.to[1]))
		return choice.truth ? "  return 1;\n" : "  return 0;\n", true
	case ".$asSame":
		if types_equal(canon(inst.to[0]), canon(inst.to[1])) do return "  return sl_a0;\n", true
		return aprintf("  sl_panic(\"__asSame\", \"`%s` isn't `%s`\");\n", type_name(inst.to[0]), type_name(inst.to[1])), true
	case ".$wireOf":
		choice.forward = wire_target(inst)
		return aprintf("  return %s(sl_a0);\n", choice.forward.name), true
	case ".$locals":
		// One slot, per task if there are tasks. Without them it's here, so a program that uses this and no tasks doesn't link the scheduler.
		if !g.tasks && !g.locals_declared {
			g.locals_declared = true
			strings.write_string(&g.protos, "static SlObj *sl_locals;\n")
			lab_const_note(&g, {name = "sl_locals", kind = .Let, ct = &lab_con_pointer})
		}
		return aprintf("  SlObj *held = %s;\n  %s r = {{.tag = held ? 0 : 1}};\n  if (held) {{\n    sl_retain(held);\n    r.as.v_f_Some.sl_p0 = (void *)held;\n  }}\n  return r;\n", g.tasks ? "sl_task_locals()" : "sl_locals", r), true
	case ".$setLocals":
		if !g.tasks && !g.locals_declared {
			g.locals_declared = true
			strings.write_string(&g.protos, "static SlObj *sl_locals;\n")
			lab_const_note(&g, {name = "sl_locals", kind = .Let, ct = &lab_con_pointer})
		}
		if g.tasks && !g.locals_declared {
			g.locals_declared = true
			frames_for_core()
		}
		offered := g.tasks && g.lab_split_size > 0 ? "sl_offer_frames_for_core(frames_for_core);\n  " : "" // instead of as the program starts, which only C can say
		return aprintf("  SlObj *next = sl_a0.tag == 0 ? (SlObj *)sl_a0.as.v_f_Some.sl_p0 : NULL;\n  %s%s\n  return 0;\n", offered, g.tasks ? "sl_task_set_locals(next);" : "SlObj *was = sl_locals;\n  sl_locals = next;\n  sl_release(was);"), true
	case ".$shownDepth":
		// The task's own, as a type's `marshal` can wait while another task writes JSON. Without tasks there's only one, in a slot here.
		if g.tasks do return "  return sl_task_shown(sl_a0);\n", true
		if !g.shown_declared {
			g.shown_declared = true
			strings.write_string(&g.protos, "static int64_t sl_shown_depth;\n")
			lab_const_note(&g, {name = "sl_shown_depth", kind = .Let, ct = ctype(t_int)})
		}
		return "  sl_shown_depth += sl_a0;\n  return sl_shown_depth;\n", true
	case ".$absent", ".$isAbsent":
		// A `Null` of the tree at an address of its own, which `$isAbsent` tells from the `Null` by. `Null` is `Value`'s first variant.
		if !g.absent_declared {
			g.absent_declared = true
			tree := f.name == "$absent" ? ret_ct : ctype(inst.params[0])
			sbprintf(&g.protos, "static %s sl_absent = {{%s, .tag = 0}};\n", strings.trim_suffix(tree.name, " *"), IMMORTAL_HEADER)
			lab_const_note(&g, {name = "sl_absent", kind = .Variant, ct = tree})
		}
		if f.name == "$absent" do return "  return &sl_absent;\n", true
		return "  return sl_a0 == &sl_absent;\n", true // it only reads it: see `builtin_lends`
	case ".$same":
		return "  bool same = sl_a0 == sl_a1;\n  sl_release(sl_a0);\n  sl_release(sl_a1);\n  return same;\n", true
	case ".$marshal":
		if t := canon(inst.to[0]); t.kind == .Set do return marshal_union(t, choice), true
		choice.forward = marshal_target(inst, "$marshal")
		return aprintf("  return %s(sl_a0);\n", choice.forward.name), true
	case ".$unmarshal":
		if t := canon(inst.to[0]); t.kind == .Set do return unmarshal_union(inst, t, choice), true
		choice.forward = marshal_target(inst, "$unmarshal")
		return aprintf("  return %s(sl_a0, sl_a1);\n", choice.forward.name), true
	case ".$readJson":
		if t := canon(inst.to[0]); t.kind == .Set {
			choice.forward = json_read_none(t)
			return aprintf("  return %s(sl_a0);\n", choice.forward.name), true
		}
		choice.forward = marshal_target(inst, "$readJson")
		return aprintf("  return %s(sl_a0);\n", choice.forward.name), true
	case ".$writeJson", ".$writeJsonSpelled":
		name := f.name
		if t := canon(inst.to[0]); t.kind == .Set {
			b := strings.builder_make(context.temp_allocator)
			strings.write_string(&b, "  switch (sl_a0.tag) {\n")
			arms := make([dynamic]Builtin_Arm)
			for m, i in type_members(t) {
				append(&arms, Builtin_Arm{i, i, marshal_target_of(m, name), ""})
				sbprintf(&b, "  case %d: return %s(sl_a0.as.sl_m%d, sl_a1);\n", i, arms[i].target.name, i)
			}
			choice.arms = arms[:]
			strings.write_string(&b, "  }\n  __builtin_unreachable();\n")
			return strings.clone(strings.to_string(b)), true
		}
		choice.forward = marshal_target(inst, name)
		return aprintf("  return %s(sl_a0, sl_a1);\n", choice.forward.name), true
	case ".$readJsonSpelled":
		if t := canon(inst.to[0]); t.kind == .Set {
			choice.forward = json_read_none(t)
			return aprintf("  return %s(sl_a0);\n", choice.forward.name), true
		}
		choice.forward = marshal_target(inst, "$readJsonSpelled")
		return aprintf("  return %s(sl_a0);\n", choice.forward.name), true
	case ".nameOf":
		return aprintf("  return %s;\n", string_literal(described_name(inst.to[0]))), true
	case ".nameOfValue":
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, "  SlString *out = NULL;\n")
		value_named(&b, inst.to[0], "sl_a0", "  ")
		if release := release_of(ctype(inst.to[0]), "sl_a0"); release != "" do sbprintf(&b, "  %s\n", release)
		strings.write_string(&b, "  return out;\n")
		return strings.clone(strings.to_string(b)), true
	case ".docOf":
		return aprintf("  return %s;\n", string_literal(type_doc(canon(inst.to[0])))), true
	case ".ruleOf", ".literalsOf":
		// What only a type's declaration says, made for it the first time it's asked: see `make_fact_methods`. A type with nothing to say gets the prelude's.
		t := canon(inst.to[0])
		answer := declaration_fact(t, f.name)
		answer_inst: ^Instance
		if answer.owner != nil do answer_inst = instance(answer, t.info.params, t.args)
		else do answer_inst = instance(answer, nil, nil)
		// What's returned is literal data, so it's laid out once, as a top-level `let` of it is, and asking makes and counts nothing.
		if laid := returned_data(answer); laid != "" do return aprintf("  return %s;\n", laid), true
		return aprintf("  return %s();\n", answer_inst.name), true
	case ".ownPackages":
		return constant_strings(inst, own_packages()), true
	case ".interfacesOf":
		// What its declaration says it implements, named as `nameOf` would name each, as a list laid out once.
		names := declared_interfaces(canon(inst.to[0]))
		// The same names are one list, however many types give them.
		same := strings.join(names[:], "\x00")
		if laid, ok := g.interfaces_laid_out[same]; ok do return laid, true
		laid := constant_strings(inst, names[:])
		g.interfaces_laid_out[strings.clone(same)] = laid
		return laid, true
	case ".$mark":
		// Its being in the program is all it does: made only when something reached calls it.
		key := strings.clone(mark_key(inst))
		g.marks[key] = true
		if key not_in marks_known do g.retry_known = true
		return "  return 0;\n", true
	case ".$marked":
		return aprintf("  return %s;\n", mark_key(inst) in marks_known ? "true" : "false"), true
	case ".$variantNames":
		t := canon(inst.to[0])
		names := make([dynamic]string, context.temp_allocator)
		if t.kind == .Named do for v in t.info.variants do append(&names, v.name)
		// A long list, as ISO 4217's currencies are, is said by its count and ends, as a client's error shouldn't be a page.
		if len(names) > 12 do return aprintf("  return %s;\n", string_literal(fmt.tprintf("%d names, from %s to %s", len(names), names[0], names[len(names) - 1]))), true
		return aprintf("  return %s;\n", string_literal(strings.join(names[:], ", ", context.temp_allocator))), true
	case ".$ruleCode", ".$ruleMessage":
		// What a reader says when a record breaks its rule, which only the declaration knows: its `else`.
		t := canon(inst.to[0])
		d := t.kind == .Named ? t.info.type_decl : nil
		text := ""
		if d != nil && d.rule != nil {
			if f.name == "$ruleCode" do text = d.rule_code != "" ? d.rule_code : "invalid"
			else do text = d.rule_message != "" ? d.rule_message : "this value isn't valid"
		}
		return aprintf("  return %s;\n", string_literal(text)), true
	case ".$anyRefused", ".$anySize", ".$anyDraw", ".$anyDrawAs", ".$anyLabel", ".$anyTelling", ".$anyTell", ".$anyGaveUp":
		g.any_used = true
		switch f.name {
		case "$anyRefused": return "  return sl_any_refused();\n", true
		case "$anySize": return "  return sl_any_size();\n", true
		case "$anyDraw": return "  return sl_any_draw(sl_a0);\n", true
		case "$anyDrawAs": return "  return sl_any_draw_as(sl_a0, sl_a1);\n", true
		case "$anyLabel": return "  return sl_any_label();\n", true
		case "$anyTelling": return "  return sl_any_telling();\n", true
		case "$anyGaveUp": return "  sl_any_gave_up();\n  return 0;\n", true
		}
		return "  sl_any_tell(sl_a0, sl_a1);\n  sl_release(sl_a1);\n  sl_release(sl_a0);\n  return 0;\n", true
	case ".$anyNearest":
		return aprintf("  return %d;\n", any_nearest(canon(inst.to[0]))), true
	case ".$ruleBound":
		// One answer for each field, by its position, and each of its bounds: a type with no rule has none, and gets what having none says.
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, "  switch (sl_a0 * 8 + sl_a1) {\n")
		for bounds, i in fields_bounds(canon(inst.to[0])) {
			for n, which in rule_bound_words(bounds) do if n != rule_bound_words(no_bounds())[which] do sbprintf(&b, "  case %d: return %s;\n", i * 8 + which, int64_text(n))
		}
		strings.write_string(&b, "  }\n  switch (sl_a1) {\n")
		for n, which in rule_bound_words(no_bounds()) do sbprintf(&b, "  case %d: return %s;\n", which, int64_text(n))
		strings.write_string(&b, "  }\n  return 0;\n")
		return strings.clone(strings.to_string(b)), true
	case ".$ruleWritten":
		return aprintf("  return %s;\n", string_literal(rule_written(canon(inst.to[0])))), true
	case ".$ruleReads":
		// And the fields the rule reads, as a list laid out once, as a constant one is.
		t := canon(inst.to[0])
		names: []string
		if t.kind == .Named && t.info.type_decl != nil && t.info.type_decl.rule != nil {
			if reads, simple := rule_reads(t.info.type_decl); simple do names = reads
		}
		return constant_strings(inst, names), true
	case ".print":
		return "  sl_print(sl_a0);\n  return 0;\n", true
	case "string.$asciiLower":
		return "  return sl_string_lower(sl_a0);\n", true
	case "string.$asciiUpper":
		return "  return sl_string_upper(sl_a0);\n", true
	case "string.$asciiTrim":
		return "  return sl_string_trim(sl_a0);\n", true
	case "string.$asciiTrimStart":
		return "  return sl_string_trim_ends(sl_a0, true, false);\n", true
	case "string.$asciiTrimEnd":
		return "  return sl_string_trim_ends(sl_a0, false, true);\n", true
	// Unicode's, which link sl_unicode.c. The public case and trim functions are written in Sloppy, and call these on their `ascii:` parameter.
	case "string.$unicodeLower", "string.$unicodeUpper", "string.caseFold", "string.$unicodeTrim", "string.$unicodeTrimStart", "string.$unicodeTrimEnd", "string.equalsIgnoringCase", "string.$normalize", "Char.$unicode", "Char.$unicodeCase", "Char.isWhitespace":
		g.needs_unicode = true
		switch f.name {
		case "$unicodeLower":
			return "  return sl_unicode_lower(sl_a0);\n", true
		case "$unicodeUpper":
			return "  return sl_unicode_upper(sl_a0);\n", true
		case "caseFold":
			return "  return sl_unicode_fold(sl_a0);\n", true
		case "$unicodeTrim", "$unicodeTrimStart", "$unicodeTrimEnd":
			return aprintf("  return sl_unicode_trim(sl_a0, %s, %s);\n", f.name == "$unicodeTrimEnd" ? "false" : "true", f.name == "$unicodeTrimStart" ? "false" : "true"), true
		case "equalsIgnoringCase":
			return "  return sl_unicode_equal_folded(sl_a0, sl_a1);\n", true
		case "$normalize":
			return "  return sl_unicode_normalize(sl_a0, sl_a1);\n", true
		case "$unicode":
			return "  return sl_unicode_props(sl_a0);\n", true
		case "$unicodeCase":
			return "  return sl_unicode_char_case(sl_a0, sl_a1);\n", true
		case:
			return "  return sl_unicode_white(sl_a0);\n", true
		}
	case "string.lastIndexOf":
		return aprintf("  int64_t at = sl_string_last_index_of(sl_a0, sl_a1);\n  %s r = {{.tag = at < 0 ? 1 : 0}};\n  if (at >= 0) r.as.v_f_Some.sl_p0 = at;\n  return r;\n", r), true
	case "float.floor":
		return "  return __builtin_floor(sl_a0);\n", true
	case "float.ceil":
		return "  return __builtin_ceil(sl_a0);\n", true
	case "float.round":
		return "  return __builtin_round(sl_a0);\n", true
	case "float.roundToInt":
		lo, hi := float_to_int_range(.Int)
		return aprintf("  return SL_FLOAT_TO_INT(int64_t, __builtin_round(sl_a0), %s, %s, \"int\", sl_where);\n", lo, hi), true
	case ".exit":
		return "  sl_exit(sl_a0);\n  return 0;\n", true
	case "stdout.write":
		return "  sl_stdout_write(sl_a0);\n  return 0;\n", true
	case "stdout.flush":
		return "  sl_stdout_flush();\n  return 0;\n", true
	case "stderr.write":
		return "  sl_stderr_write(sl_a0, false);\n  return 0;\n", true
	case "stderr.print":
		return "  sl_stderr_write(sl_a0, true);\n  return 0;\n", true
	case "stdin.readLine":
		return aprintf("  SlString *line = sl_stdin_line(%s);\n  %s r = {{.tag = line ? 0 : 1}};\n  if (line) r.as.v_f_Some.sl_p0 = line;\n  return r;\n", g.tasks ? "sl_stdin_read" : "NULL", r), true
	case "stdin.readFromC":
		return g.tasks ? "  sl_stdin_wait_hook = sl_stdin_wait;\n  sl_stdin_read_hook = sl_stdin_read;\n  return 0;\n" : "  return 0;\n", true
	case "stdin.readAll", "stdin.readBytes":
		return aprintf("  SlFileResult x = sl_stdin_all(%s, %s);\n  %s r = {{.tag = x.text ? 0 : 1}};\n  if (x.text) r.as.v_f_Ok.sl_p0 = x.text;\n  else r.as.v_f_Err.sl_p0 = x.error;\n  return r;\n", f.name == "readAll" ? "true" : "false", g.tasks ? "sl_stdin_read" : "NULL", r), true
	case "fs.rename", "fs.remove", "fs.mkdir":
		call := f.name == "rename" ? "sl_fs_rename(sl_a0, sl_a1, %s)" : (f.name == "remove" ? "sl_fs_remove(sl_a0, %s)" : "sl_fs_mkdir(sl_a0, %s)")
		return aprintf("  SlString *e = %s;\n  %s r = {{.tag = e ? 1 : 0}};\n  if (e) r.as.v_f_Err.sl_p0 = e;\n  return r;\n", tprintf(call, fs_runner()), r), true
	case "fs.mtime", "fs.size":
		return aprintf("  int64_t at = 0;\n  SlString *e = sl_fs_%s(sl_a0, &at, %s);\n  %s r = {{.tag = e ? 1 : 0}};\n  if (e) r.as.v_f_Err.sl_p0 = e;\n  else r.as.v_f_Ok.sl_p0 = at;\n  return r;\n", f.name, fs_runner(), r), true
	case "fs.sync":
		return aprintf("  SlString *e = sl_fs_sync(sl_a0, %s);\n  %s r = {{.tag = e ? 1 : 0}};\n  if (e) r.as.v_f_Err.sl_p0 = e;\n  return r;\n", fs_runner(), r), true
	case "fs.$run":
		// Between two steps a task yields, and a cancelled one stops, as at any other wait. Not where yielding is a panic: there C holds everything up as it always has.
		job := release_of(ctype(inst.params[0]), "sl_a0")
		if g.tasks do return aprintf("  if (sl_fs_job_begun(sl_a0->handle) && !sl_task_held()) {{\n    sl_yield();\n    if (sl_unwinding) {{\n      %s\n      return false;\n    }}\n  }}\n  bool more = sl_fs_job_run(sl_a0->handle, sl_blocking_fs);\n  %s\n  return more;\n", job, job), true
		return aprintf("  bool more = sl_fs_job_run(sl_a0->handle, NULL);\n  %s\n  return more;\n", job), true
	case "fs.readAt":
		return aprintf("  SlFileResult x = sl_read_range(sl_a0, sl_a1, sl_a2, %s);\n  %s r = {{.tag = x.text ? 0 : 1}};\n  if (x.text) r.as.v_f_Ok.sl_p0 = x.text;\n  else r.as.v_f_Err.sl_p0 = x.error;\n  return r;\n", fs_runner(), r), true
	case "Option.expect":
		// Copied first: in a program with tasks, showing an error can run a `toString` that lets another task call something else.
		return aprintf("  const char *at = sl_where;\n  if (sl_a0.tag == 0) {{\n    sl_release(sl_a1);\n    return sl_a0.as.v_f_Some.sl_p0;\n  }}\n  sl_panic_string(at, sl_a1);\n  return %s;\n", zero_literal(ret_ct)), true
	case "Result.expect":
		err := inst.params[0].args[1]
		giving_up := g.tasks ? tprintf("  if (sl_unwinding) {{\n    sl_b_free(&b);\n    %s\n    sl_release(sl_a1);\n    return %s;\n  }}\n", release_of(ctype(err), "sl_a0.as.v_f_Err.sl_p0"), zero_literal(ret_ct)) : ""
		return aprintf("  const char *at = sl_where;\n  if (sl_a0.tag == 0) {{\n    sl_release(sl_a1);\n    return sl_a0.as.v_f_Ok.sl_p0;\n  }}\n  SlBuilder b;\n  sl_b_init(&b);\n  sl_b_string(&b, sl_a1);\n  sl_b_text(&b, \": \");\n  %s\n%s  %s\n  sl_release(sl_a1);\n  sl_panic_string(at, sl_b_finish(&b));\n  return %s;\n", interpolate_call(err, "&b", "sl_a0.as.v_f_Err.sl_p0"), giving_up, release_of(ctype(err), "sl_a0.as.v_f_Err.sl_p0"), zero_literal(ret_ct)), true
	case "string.contains":
		return "  return sl_string_contains(sl_a0, sl_a1);\n", true
	case "string.startsWith":
		return "  return sl_string_starts_with(sl_a0, sl_a1);\n", true
	case "string.endsWith":
		return "  return sl_string_ends_with(sl_a0, sl_a1);\n", true
	case "string.replace":
		return "  return sl_string_replace(sl_a0, sl_a1, sl_a2);\n", true
	case "string.slice":
		return "  return sl_string_slice(sl_a0, sl_a1, sl_a2.tag == 0 ? sl_a2.as.v_f_Some.sl_p0 : INT64_MAX);\n", true
	case "float.fixed":
		return "  return sl_float_fixed(sl_a0, sl_a1);\n", true
	case "Decimal.$read":
		return aprintf("  SlDecimal d = {{0, 0}};\n  const char *why = sl_dec_read(&d, sl_a0->bytes, sl_a0->len, sl_a1);\n  %s r = {{.tag = why ? 1 : 0}};\n  if (why) r.as.v_f_Err.sl_p0 = sl_string_copy(why, (int64_t)strlen(why));\n  else r.as.v_f_Ok.sl_p0 = d;\n  return r;\n", r), true
	case "Decimal.fromFloat":
		return aprintf("  %s r = {{.tag = 1}};\n  if (isfinite(sl_a0)) {{\n    SlDecimal d = {{0, 0}};\n    const char *why = sl_dec_from_double(&d, sl_a0);\n    if (why) sl_panic(sl_where, why);\n    r.tag = 0;\n    r.as.v_f_Some.sl_p0 = d;\n  }}\n  return r;\n", r), true
	case "Decimal.round", "Decimal.movePoint", "Decimal.divide":
		call := f.name == "round" ? "sl_dec_round(&r, sl_a0, sl_a1, sl_a2->tag)" : f.name == "movePoint" ? "sl_dec_move_point(&r, sl_a0, sl_a1)" : ""
		if f.name == "divide" {
			// `by` is a `Decimal | int`, and an `int` is made one, which is exact.
			by := canon(inst.params[1])
			whole, exact := "0", "0"
			for m, i in type_members(by) {
				if is_decimal(m) do exact = tprintf("sl_a1.as.sl_m%d", i)
				else do whole = tprintf("sl_a1.as.sl_m%d", i)
			}
			for m, i in type_members(by) do if is_decimal(m) do call = tprintf("sl_dec_divide(&r, sl_a0, sl_a1.tag == %d ? %s : sl_dec_from_int(%s), sl_a2, sl_a3->tag)", i, exact, whole)
		}
		return aprintf("  SlDecimal r = {{0, 0}};\n  const char *why = %s;\n  if (why) sl_panic(sl_where, why);\n  return r;\n", call), true
	case "Decimal.normalized":
		return "  return sl_dec_normalized(sl_a0);\n", true
	case "Decimal.abs":
		return "  return sl_dec_abs(sl_a0);\n", true
	case "float.bits":
		return "  int64_t bits;\n  memcpy(&bits, &sl_a0, sizeof bits);\n  return bits;\n", true
	case "float.fromBits":
		return "  double v;\n  memcpy(&v, &sl_a0, sizeof v);\n  return v;\n", true
	case "float.bits32":
		return "  float narrow = (float)sl_a0;\n  uint32_t bits;\n  memcpy(&bits, &narrow, sizeof bits);\n  return (int64_t)bits;\n", true
	case "float.fromBits32":
		return "  if ((uint64_t)sl_a0 > 0xFFFFFFFFu) {\n    char why[96];\n    snprintf(why, sizeof why, \"%lld isn't the bits of a binary32, which go from 0 to 4294967295\", (long long)sl_a0);\n    sl_panic(sl_where, why);\n  }\n  uint32_t bits = (uint32_t)sl_a0;\n  float narrow;\n  memcpy(&narrow, &bits, sizeof narrow);\n  return (double)narrow;\n", true
	case ".$intRadix":
		return "  return sl_int_radix(sl_a0, sl_a1);\n", true
	case "string.byteAt":
		if !g.tasks do return "  if ((uint64_t)sl_a1 < (uint64_t)sl_a0->len) return (unsigned char)sl_a0->bytes[sl_a1];\n  sl_string_byte_at(sl_a0, sl_a1);\n  __builtin_unreachable();\n", true
		return "  if ((uint64_t)sl_a1 < (uint64_t)sl_a0->len) return (unsigned char)sl_a0->bytes[sl_a1];\n  return sl_string_byte_at(sl_a0, sl_a1);\n", true
	case "string.charAt":
		return "  if ((uint64_t)sl_a1 < (uint64_t)sl_a0->len && (unsigned char)sl_a0->bytes[sl_a1] < 0x80) return (unsigned char)sl_a0->bytes[sl_a1];\n  return sl_string_char_at(sl_a0, sl_a1);\n", true
	case "string.checkOffset":
		return "  if (sl_a1 != sl_a0->len) sl_string_char_at(sl_a0, sl_a1);\n  return 0;\n", true
	case "string.peek":
		return aprintf("  %s r = {{.tag = 1}};\n  if ((uint64_t)sl_a1 < (uint64_t)sl_a0->len && ((unsigned char)sl_a0->bytes[sl_a1] & 0xC0) != 0x80) {{\n    int64_t next;\n    r.tag = 0;\n    r.as.v_f_Some.sl_p0 = sl_char_at(sl_a0, sl_a1, &next);\n  }}\n  return r;\n", r), true
	case "Bytes.new":
		return "  SlString *out = sl_bytes_of(sl_a0->items, sl_a0->f_length);\n  sl_release(sl_a0);\n  return out;\n", true
	case "Bytes.at", "MutBytes.at":
		return aprintf("  if ((uint64_t)sl_a1 < (uint64_t)sl_a0->len) return (unsigned char)sl_a0->bytes[sl_a1];\n  sl_bytes_index_unfit(sl_where, sl_a1, sl_a0->len);%s\n  return 0;\n", never_back()), true
	case "Bytes.toMut":
		return "  return sl_mutbytes_of(sl_a0->bytes, sl_a0->len);\n", true
	case "Bytes.join": // each part's bytes, one after another, as `List<string>.join("")` does a string's
		return "  SlBuilder b;\n  sl_b_init(&b);\n  for (int64_t i = 0; i < sl_a0->f_length; i++) sl_b_string(&b, sl_a0->items[i]);\n  return sl_b_finish(&b);\n", true
	// A `MutBytes` is a string's object with how much room its bytes have in the word after it: see sl_mutbytes_of.
	case "MutBytes.empty":
		return "  return sl_mutbytes_of(NULL, 0);\n", true
	case "MutBytes.$withCapacity":
		return "  return sl_mutbytes_capacity(sl_a0);\n", true
	case "MutBytes.$push2", "MutBytes.$push4", "MutBytes.$push8":
		return push_bytes_body(len(f.params)), true // f.params excludes self
	case "MutBytes.zeroed":
		return "  return sl_mutbytes_zeroed(sl_a0);\n", true
	case "MutBytes.truncate":
		return "  sl_mutbytes_truncate(sl_a0, sl_a1);\n  return 0;\n", true
	case "MutBytes.push":
		return aprintf("  if ((uint64_t)sl_a1 > 255) {{\n    sl_byte_unfit(sl_where, sl_a1);%s\n    return 0;\n  }}\n  if (sl_a0->len == *sl_mutbytes_room(sl_a0) && !sl_mutbytes_reserve(sl_a0, 1)) return 0;\n  ((char *)sl_a0->bytes)[sl_a0->len++] = (char)sl_a1;\n  return 0;\n", never_back()), true
	case "MutBytes.pushAll":
		return "  if (!sl_mutbytes_reserve(sl_a0, sl_a1->len)) return 0;\n  if (sl_a1->len > 0) memcpy((char *)sl_a0->bytes + sl_a0->len, sl_a1->bytes, (size_t)sl_a1->len);\n  sl_a0->len += sl_a1->len;\n  return 0;\n", true
	case "MutBytes.set":
		return aprintf("  if ((uint64_t)sl_a1 >= (uint64_t)sl_a0->len) {{\n    sl_bytes_index_unfit(sl_where, sl_a1, sl_a0->len);%s\n    return 0;\n  }}\n  if ((uint64_t)sl_a2 > 255) {{\n    sl_byte_unfit(sl_where, sl_a2);%s\n    return 0;\n  }}\n  ((char *)sl_a0->bytes)[sl_a1] = (char)sl_a2;\n  return 0;\n", never_back(), never_back()), true
	case "MutBytes.slice":
		return "  return sl_bytes_slice(sl_a0, sl_a1, sl_a2.tag == 0 ? sl_a2.as.v_f_Some.sl_p0 : INT64_MAX);\n", true
	case "MutBytes.freeze":
		return "  return sl_mutbytes_freeze(sl_a0);\n", true
	case "Bytes.slice":
		return "  return sl_bytes_slice(sl_a0, sl_a1, sl_a2.tag == 0 ? sl_a2.as.v_f_Some.sl_p0 : INT64_MAX);\n", true
	case "Bytes.toText":
		return aprintf("  %s r = {{.tag = 1}};\n  if (sl_utf8_valid(sl_a0->bytes, sl_a0->len)) {{\n    r.tag = 0;\n    r.as.v_f_Some.sl_p0 = sl_a0;\n  }} else {{\n    sl_release(sl_a0);\n  }}\n  return r;\n", r), true
	case "Bytes.toTextLossy":
		return "  return sl_string_make_valid(sl_a0);\n", true
	case "Char.code":
		return "  return (int64_t)sl_a0;\n", true
	case "Char.fromCode":
		return aprintf("  %s r = {{.tag = 1}};\n  if (sl_a0 >= 0 && sl_a0 <= 0x10FFFF && (sl_a0 < 0xD800 || sl_a0 > 0xDFFF)) {{\n    r.tag = 0;\n    r.as.v_f_Some.sl_p0 = (uint32_t)sl_a0;\n  }}\n  return r;\n", r), true
	case "string.indexOf":
		return aprintf("  int64_t at = sl_string_index_of(sl_a0, sl_a1, sl_a2);\n  %s r = {{.tag = at < 0 ? 1 : 0}};\n  if (at >= 0) r.as.v_f_Some.sl_p0 = at;\n  return r;\n", r), true
	case "string.toInt", "string.toFloat":
		call := f.name == "toInt" ? "int64_t value = 0;\n  bool ok = sl_string_to_int(sl_a0, sl_a1, &value);" : "double value = 0;\n  bool ok = sl_string_to_float(sl_a0, &value);"
		return aprintf("  %s\n  %s r = {{.tag = ok ? 0 : 1}};\n  if (ok) r.as.v_f_Some.sl_p0 = value;\n  return r;\n", call, r), true
	case "string.words", "string.lines", "string.split":
		call: string
		switch f.name {
		case "words": call = "sl_string_split(sl_a0, false, "
		case "lines": call = "sl_string_split(sl_a0, true, "
		case "split": call = "sl_string_split_on(sl_a0, sl_a1, "
		}
		return aprintf("  sl_T%d *out = list_new_%d(8);\n  %s(SlStringList *)out);\n  return out;\n", ret_ct.id, ret_ct.id, call), true
	case "fs.list", "fs.$entries":
		list := ctype(canon(inst.ret.args[0]))
		return aprintf("  sl_T%d *out = list_new_%d(8);\n  SlString *e = sl_list_dir(sl_a0, %s, (SlStringList *)out, %s);\n  %s r = {{.tag = e ? 1 : 0}};\n  if (e) {{\n    sl_release(out);\n    r.as.v_f_Err.sl_p0 = e;\n  }} else {{\n    r.as.v_f_Ok.sl_p0 = out;\n  }}\n  return r;\n", list.id, list.id, key == "fs.$entries" ? "true" : "false", fs_runner(), r), true
	case "fs.exists":
		return aprintf("  return sl_path_exists(sl_a0, %s);\n", fs_runner()), true
	case "fs.isFile":
		return aprintf("  return sl_path_is_file(sl_a0, %s);\n", fs_runner()), true
	case "fs.isDir":
		return aprintf("  return sl_path_is_dir(sl_a0, %s);\n", fs_runner()), true
	case "fs.realPath":
		return aprintf("  SlString *e = NULL;\n  SlString *out = sl_fs_real_path(sl_a0, &e, %s);\n  %s r = {{.tag = e ? 1 : 0}};\n  if (e) r.as.v_f_Err.sl_p0 = e;\n  else r.as.v_f_Ok.sl_p0 = out;\n  return r;\n", fs_runner(), r), true
	case "env.get":
		return aprintf("  SlString *value = sl_env_get(sl_a0);\n  %s r = {{.tag = value ? 0 : 1}};\n  if (value) r.as.v_f_Some.sl_p0 = value;\n  return r;\n", r), true
	// Here and not in the runtime, so only a program that asks for every variable has this. It's the C library's, so it isn't hidden as what a
	// split build's files declare is.
	case "env.$name":
		return aprintf("  extern __attribute__((visibility(\"default\"))) char **environ;\n  %s r = {{.tag = 1}};\n  for (int64_t i = 0; sl_a0 >= 0 && environ && environ[i]; i++) {{\n    if (i < sl_a0) continue;\n    const char *equals = strchr(environ[i], '=');\n    r.tag = 0;\n    r.as.v_f_Some.sl_p0 = sl_string_copy(environ[i], equals ? (int64_t)(equals - environ[i]) : 0);\n    break;\n  }}\n  return r;\n", r), true
	case ".sleep":
		g.needs_tasks = true
		return "  sl_sleep_ns(sl_a0);\n  return 0;\n", true
	case ".yield":
		g.needs_tasks = true
		return "  sl_yield();\n  return 0;\n", true
	case ".$clockNanos":
		g.needs_tasks = true
		return "  return (int64_t)sl_now_ns();\n", true
	case "program.stopping":
		g.needs_tasks = true
		return "  return sl_program_stopping();\n", true
	case "program.$waitForStop":
		g.needs_tasks = true
		return "  return sl_program_wait_for_stop(sl_a0);\n", true
	case "program.$stopSignal":
		g.needs_tasks = true
		return "  return sl_program_stop_signal();\n", true
	case "program.stop":
		g.needs_tasks = true
		return "  sl_program_stop();\n  return 0;\n", true
	case ".$holdStill":
		g.needs_tasks = true
		return "  sl_hold_still(sl_a0);\n  return 0;\n", true
	case ".hashOf":
		key_ct := ctype(inst.params[0])
		need_hash(key_ct)
		return aprintf("  int64_t h = (int64_t)(hash_%d(sl_a0) & 0x7fffffffffffffffULL);\n  %s\n  return h;\n", key_ct.id, release_of(key_ct, "sl_a0")), true
	case ".$isShared":
		return "  bool shared = (((SlObj *)sl_a0)->flags & SL_SHARED) != 0;\n  sl_release(sl_a0);\n  return shared;\n", true
	case ".$markShared":
		// Only a program that sends something to another core can have anything shared. The runtime sets this pointer when it does, so a program that
		// doesn't never calls it, and doesn't link the code it points to.
		return "  void (*share)(SlObj *) = __atomic_load_n(&sl_share_loudly, __ATOMIC_RELAXED);\n  if (share) share(&sl_a0->h);\n  sl_release(sl_a0);\n  return 0;\n", true
	case ".$atomRead":
		return "  if (SL_UNLIKELY(((SlObj *)sl_a0)->flags & SL_SHARED)) sl_atom_value_lock(sl_a0);\n  sl_release(sl_a0);\n  return 0;\n", true
	case ".$atomReadDone":
		return "  if (SL_UNLIKELY(((SlObj *)sl_a0)->flags & SL_SHARED)) sl_atom_value_unlock(sl_a0);\n  sl_release(sl_a0);\n  return 0;\n", true
	case ".$atomWriteBegin":
		return "  sl_atom_write_begin(sl_a0);\n  sl_release(sl_a0);\n  return 0;\n", true
	case ".$atomWriteEnd":
		return "  sl_atom_write_end(sl_a0);\n  sl_release(sl_a0);\n  return 0;\n", true
	case ".$atomMakeLeaf":
		return "  sl_atom_make_leaf(sl_a0);\n  sl_release(sl_a0);\n  return 0;\n", true
	case ".$parallelStart":
		g.needs_tasks = true
		g.needs_shares = true
		return aprintf("  %s running = sl_parallel_start(sl_a0, sl_a1, sl_a2);\n  sl_release(sl_a0);\n  return running;\n", r), true
	case ".$parallelWait":
		g.needs_tasks = true
		return "  sl_parallel_wait(sl_a0);\n  sl_release(sl_a0);\n  return 0;\n", true
	case ".$askedInABuild":
		return g.asked_in_a_build ? "  return true;\n" : "  return false;\n", true
	case ".$notOnOtherCore":
		g.needs_tasks = true
		return "  if (sl_worker_thread) sl_panic_string_soft(sl_where, sl_a0);\n  else sl_release(sl_a0);\n  return 0;\n", true
	case ".$parallelFor":
		g.needs_tasks = true
		g.needs_shares = true
		return "  sl_parallel_for(sl_a2, sl_a0, sl_a1);\n  sl_release(sl_a2);\n  return 0;\n", true
	case ".$panicHeld":
		g.needs_tasks = true
		return "  sl_panic_held(sl_a0);\n  return 0;\n", true
	// What a `Cancel` holds is the runtime's, behind an `$Erased`, so it's freed like anything else once nothing holds it.
	case ".$cancelNew":
		g.needs_tasks = true
		return aprintf("  return (%s)sl_cancel_new(sl_a0);\n", r), true
	case ".$cancelCancel":
		g.needs_tasks = true
		return "  sl_cancel_cancel((SlCancel *)sl_a0);\n  sl_release(sl_a0);\n  return 0;\n", true
	case ".$cancelState":
		g.needs_tasks = true
		return "  int64_t state = sl_cancel_state((SlCancel *)sl_a0);\n  sl_release(sl_a0);\n  return state;\n", true
	case ".$cancelRun":
		g.needs_tasks = true
		return "  int64_t why = sl_cancel_run((SlCancel *)sl_a0, sl_a1);\n  sl_release(sl_a1);\n  sl_release(sl_a0);\n  return why;\n", true
	case ".$cancelWatch":
		g.needs_tasks = true
		return "  sl_fd_watch_gone((int)sl_a1, (SlCancel *)sl_a0);\n  sl_release(sl_a0);\n  return 0;\n", true
	case ".$cancelUnwatch":
		g.needs_tasks = true
		return "  sl_fd_unwatch_gone((int)sl_a0);\n  return 0;\n", true
	case ".$cancelHeld":
		g.needs_tasks = true
		return "  return (int64_t)(intptr_t)sl_a0;\n", true
	case ".$cancelDue":
		g.needs_tasks = true
		return "  int64_t due = sl_cancel_due((SlCancel *)sl_a0);\n  sl_release(sl_a0);\n  return due;\n", true
	case ".$fixtureUse":
		g.needs_tasks = true
		return aprintf("  SlString *said = NULL;\n  int kind = sl_fixture_ask(sl_a0, &said);\n  sl_release(sl_a0);\n  %s r = {{.tag = kind ? 1 : 0}};\n  if (kind) r.as.v_f_Err.sl_p0 = said; else r.as.v_f_Ok.sl_p0 = said;\n  return r;\n", ret_ct.name), true
	case ".$fixtureHostGive":
		g.needs_tasks = true
		return aprintf("  sl_host_say(\"ok\", sl_a0->bytes, (size_t)sl_a0->len);\n  sl_host_wait();\n  sl_release(sl_a0);\n  %s r = {{.tag = 0}};\n  return r;\n", ret_ct.name), true
	case ".$fixtureHostSkip":
		g.needs_tasks = true
		return aprintf("  sl_host_skipped = true;\n  sl_host_say(\"skip\", sl_a0->bytes, (size_t)sl_a0->len);\n  %s r = {{.tag = 1}};\n  r.as.v_f_Err.sl_p0 = sl_a0;\n  return r;\n", ret_ct.name), true
	case ".catchPanic":
		g.needs_tasks = true
		value := ctype(inst.ret.args[0])
		return aprintf("  %s v = ((%s (*)(SlClosure *))sl_a0->fn)(sl_a0);\n  sl_release(sl_a0);\n  %s r = {{.tag = 0}};\n  if (sl_unwinding == SL_UNWIND_PANIC) {{\n    %s\n    r.tag = 1;\n    r.as.v_f_Err.sl_p0 = sl_take_panic();\n  }} else {{\n    r.as.v_f_Ok.sl_p0 = v;\n  }}\n  return r;\n", value.name, value.name, r, release_of(value, "v")), true
	case ".snapshot":
		return "  sl_snapshot_differs = !sl_snapshot(sl_a0, sl_a1);\n  sl_release(sl_a1);\n  sl_release(sl_a0);\n  return 0;\n", true
	case ".bench":
		// Once, as a test, unless the program is `sloppy test --bench`'s, where it's runtime/counters.c's loop. What a run gives is kept from being
		// optimised away, so a run that only works something out isn't measured as nothing.
		value := ctype(canon(inst.params[1]).ret)
		run := aprintf("%s v = ((%s (*)(SlClosure *))sl_a1->fn)(sl_a1);", value.name, value.name)
		release := release_of(value, "v")
		if !test_bench do return aprintf("  %s\n  %s\n  sl_release(sl_a1);\n  sl_release(sl_a0);\n  return 0;\n", run, release), true
		stop := g.tasks ? aprintf("\n    if (sl_unwinding) {{\n      %s\n      finished = false;\n      break;\n    }}", release) : ""
		return aprintf("  SlBench *b = sl_bench_start(sl_a0->bytes, sl_a0->len);\n  bool finished = true;\n  while (sl_bench_more(b)) {{\n    %s%s\n    sl_bench_keep(&v);\n    %s\n  }}\n  sl_bench_end(b, finished);\n  sl_release(sl_a1);\n  sl_release(sl_a0);\n  return 0;\n", run, stop, release), true
	case "Channel.bounded":
		return aprintf("  return sl_chan_new(sl_a0, sizeof(%s), %s);\n", ctype(inst.ret.args[0]).name, drop_of(ret_ct)), true
	case "fs.readText", "fs.readBytes":
		return aprintf("  SlFileResult x = sl_read_file(sl_a0, %s, %s);\n  %s r = {{.tag = x.text ? 0 : 1}};\n  if (x.text) r.as.v_f_Ok.sl_p0 = x.text;\n  else r.as.v_f_Err.sl_p0 = x.error;\n  return r;\n", f.name == "readText" ? "true" : "false", fs_runner(), r), true
	case "fs.writeText", "fs.create", "fs.append":
		how := f.name == "create" ? "SL_WRITE_CREATE" : f.name == "append" ? "SL_WRITE_APPEND" : "SL_WRITE_OVER"
		write := aprintf("sl_write_file(sl_a0, sl_a1, %s, %s)", how, fs_runner())
		// In a release build, a call without `atomic: true` is inlined with its `false`, so sl_write_atomic isn't linked.
		if f.name == "writeText" {
			g.needs_atomic_or_temp = true
			write = aprintf("sl_a2 ? sl_write_atomic(sl_a0, sl_a1, %s) : %s", fs_runner(), write)
		}
		return aprintf("  SlString *e = %s;\n  %s r = {{.tag = e ? 1 : 0}};\n  if (e) r.as.v_f_Err.sl_p0 = e;\n  return r;\n", write, r), true
	case "fs.$makeTemp":
		g.needs_atomic_or_temp = true
		return aprintf("  SlString *e = NULL;\n  SlString *out = sl_fs_temp(sl_a0, sl_a1, sl_a2, &e, %s);\n  %s r = {{.tag = e ? 1 : 0}};\n  if (e) r.as.v_f_Err.sl_p0 = e;\n  else r.as.v_f_Ok.sl_p0 = out;\n  return r;\n", fs_runner(), r), true
	}

	self_type := len(inst.params) > 0 ? inst.params[0] : inst.ret
	self_ct := ctype(self_type)
	id := self_ct.id
	switch key {
	case "Scope.spawn":
		// Given `on:`, and on this core when that's `None`. Without it, it's `as_it_was`'s, which never links `sl_spawn_on`.
		if len(inst.params) > 2 do return "  if (sl_a2.tag == 0) sl_spawn_on(sl_a0, sl_a1, sl_a2.as.v_f_Some.sl_p0);\n  else sl_scope_spawn(sl_a0, sl_a1);\n  sl_release(sl_a0);\n  return 0;\n", true
		return "  sl_scope_spawn(sl_a0, sl_a1);\n  sl_release(sl_a0);\n  return 0;\n", true
	case "Scope.cancel":
		return "  sl_scope_cancel(sl_a0);\n  sl_release(sl_a0);\n  return 0;\n", true
	case "Scope.onEnd":
		return "  sl_scope_on_end(sl_a0, sl_a1);\n  sl_release(sl_a0);\n  return 0;\n", true
	case "Channel.$trySend":
		return aprintf("  bool ok = sl_chan_try_send(sl_a0, &sl_a1);\n  if (!ok) {{ %s }}\n  sl_release(sl_a0);\n  return ok;\n", release_of(ctype(self_type.args[0]), "sl_a1")), true
	case "Channel.$recvWithin":
		return aprintf("  %s r = {{.tag = 1}};\n  if (sl_chan_recv_within(sl_a0, &r.as.v_f_Some.sl_p0, sl_a1)) r.tag = 0;\n  sl_release(sl_a0);\n  return r;\n", r), true
	case "Channel.$isClosed":
		return "  bool closed = sl_chan_is_closed(sl_a0);\n  sl_release(sl_a0);\n  return closed;\n", true
	case "Channel.$send", "Channel.$sendIfOpen":
		item := ctype(self_type.args[0])
		return aprintf("  bool ok = sl_chan_send(sl_a0, &sl_a1);\n  if (!ok) {{ %s }}\n  sl_release(sl_a0);\n  return %s;\n", release_of(item, "sl_a1"), f.name == "$send" ? "0" : "ok"), true
	case "Channel.recv":
		return aprintf("  %s r = {{.tag = 1}};\n  if (sl_chan_recv(sl_a0, &r.as.v_f_Some.sl_p0)) r.tag = 0;\n  sl_release(sl_a0);\n  return r;\n", r), true
	case "Channel.close":
		return "  sl_chan_close(sl_a0);\n  sl_release(sl_a0);\n  return 0;\n", true
	case "Weak.new":
		return aprintf("  return (%s)sl_weak_new((SlObj *)sl_a0);\n", r), true
	case "Weak.get":
		return aprintf("  %s r = {{.tag = 1}};\n  void *o = sl_weak_get(sl_a0);\n  if (o) {{\n    r.tag = 0;\n    r.as.v_f_Some.sl_p0 = o;\n  }}\n  return r;\n", r), true
	case "List.empty", "MutList.empty":
		return aprintf("  return list_new_%d(0);\n", ret_ct.id), true
	case "List.get", "MutList.get":
		item := ctype(self_type.args[0])
		return aprintf("  %s r = {{.tag = 1}};\n  if (sl_a1 >= 0 && sl_a1 < sl_a0->f_length) {{\n    r.tag = 0;\n    r.as.v_f_Some.sl_p0 = sl_a0->items[sl_a1];\n    %s\n  }}\n  return r;\n", r, retain_of(item, "r.as.v_f_Some.sl_p0")), true
	case "List.add":
		return aprintf("  if (!sl_is_unique(sl_a0)) {{\n    sl_T%d *c = list_copy_%d(sl_a0);\n    sl_release(sl_a0);\n    sl_a0 = c;\n  }}\n  list_push_%d(sl_a0, sl_a1);\n  return sl_a0;\n", id, id, id), true
	case "MutList.push":
		return aprintf("  list_push_%d(sl_a0, sl_a1);\n  return 0;\n", id), true
	case "MutList.freeze":
		// If nothing else can see it, it becomes the immutable list in place, since they have the same layout.
		return aprintf("  if (sl_is_unique(sl_a0)) return (%s)sl_a0;\n  sl_T%d *c = list_copy_%d(sl_a0);\n  c->h.drop = sl_a0->h.drop;\n  sl_release(sl_a0);\n  return (%s)c;\n", r, id, id, r), true
	case "List.toMut":
		// The copy is made as the immutable list, so if a mutable one is registered, this one has to take the mutable drop and be registered too.
		registered := ret_ct.root ? tprintf("  c->h.drop = %s;\n  sl_cycle_root(c);\n", drop_of(ret_ct)) : ""
		return aprintf("  sl_T%d *c = list_copy_%d(sl_a0);\n%s  sl_release(sl_a0);\n  return (%s)c;\n", id, id, registered, r), true
	case "List.join":
		return aprintf("  SlBuilder b;\n  sl_b_init(&b);\n  for (int64_t i = 0; i < sl_a0->f_length; i++) {{\n    if (i > 0) sl_b_string(&b, sl_a1);\n    %s\n  }}\n  return sl_b_finish(&b);\n", interpolate_call(self_type.args[0], "&b", "sl_a0->items[i]")), true
	case "List.sortedBy":
		key_ct := ctype(inst.to[len(inst.to) - 1])
		compare := cmp_fn(inst.to[len(inst.to) - 1])
		if compare == "" do return "  return sl_a0;\n", true // already reported where it's called
		item := ctype(self_type.args[0])
		return aprintf(`  int64_t n = sl_a0->f_length;
  %s *keys = sl_buf_alloc((sizeof(%s) + 2 * sizeof(int64_t)) * (size_t)(n + 1));
  if (!keys) abort();
  int64_t *order = (int64_t *)(keys + n + 1);
  int64_t *scratch = order + n + 1;
  for (int64_t i = 0; i < n; i++) {{
    %s
    keys[i] = ((%s (*)(SlClosure *, %s))sl_a1->fn)(sl_a1, sl_a0->items[i]);
    order[i] = i;%s
  }}
  for (int64_t width = 1; width < n; width *= 2) {{
    for (int64_t lo = 0; lo < n; lo += 2 * width) {{
      int64_t mid = lo + width < n ? lo + width : n, hi = lo + 2 * width < n ? lo + 2 * width : n;
      int64_t i = lo, j = mid, k = lo;
      while (i < mid && j < hi) scratch[k++] = %s(keys[order[j]], keys[order[i]]) < 0 ? order[j++] : order[i++];
      while (i < mid) scratch[k++] = order[i++];
      while (j < hi) scratch[k++] = order[j++];
    }}
    int64_t *swap = order; order = scratch; scratch = swap;
  }}
  sl_T%d *out = list_new_%d(n);
  for (int64_t i = 0; i < n; i++) {{
    %s
    list_push_%d(out, sl_a0->items[order[i]]);
    %s
  }}
  sl_buf_free(keys);
  return out;
`, key_ct.name, key_ct.name, retain_of(item, "sl_a0->items[i]"), key_ct.name, item.name, sorted_by_unwind(key_ct), compare, id, id, retain_of(item, "sl_a0->items[order[i]]"), id, release_of(key_ct, "keys[i]")), true

	case "MutList.set":
		return aprintf("  if ((uint64_t)sl_a1 >= (uint64_t)sl_a0->f_length) {{\n    sl_index_unfit(sl_where, sl_a1, sl_a0->f_length);%s\n    %s\n  }} else {{\n    %s old = sl_a0->items[sl_a1];\n    sl_a0->items[sl_a1] = sl_a2;\n    %s\n  }}\n  return 0;\n", never_back(), release_of(ctype(self_type.args[0]), "sl_a2"), ctype(self_type.args[0]).name, release_of(ctype(self_type.args[0]), "old")), true
	case "MutList.pop":
		return aprintf("  %s r = {{.tag = 1}};\n  if (sl_a0->f_length > 0) {{\n    r.tag = 0;\n    r.as.v_f_Some.sl_p0 = sl_a0->items[--sl_a0->f_length];\n  }}\n  return r;\n", r), true
	case "MutList.insert":
		item := ctype(self_type.args[0])
		return aprintf("  if (sl_a1 < 0 || sl_a1 > sl_a0->f_length) {{\n    sl_index_unfit(sl_where, sl_a1, sl_a0->f_length);%s\n    %s\n  }} else {{\n    list_push_%d(sl_a0, sl_a2);\n    memmove(sl_a0->items + sl_a1 + 1, sl_a0->items + sl_a1, sizeof(%s) * (size_t)(sl_a0->f_length - 1 - sl_a1));\n    sl_a0->items[sl_a1] = sl_a2;\n  }}\n  return 0;\n", never_back(), release_of(item, "sl_a2"), id, item.name), true
	case "MutList.remove":
		item := ctype(self_type.args[0])
		return aprintf("  %s out = %s;\n  if ((uint64_t)sl_a1 >= (uint64_t)sl_a0->f_length) {{\n    sl_index_unfit(sl_where, sl_a1, sl_a0->f_length);%s\n  }} else {{\n    out = sl_a0->items[sl_a1];\n    sl_a0->f_length--;\n    memmove(sl_a0->items + sl_a1, sl_a0->items + sl_a1 + 1, sizeof(%s) * (size_t)(sl_a0->f_length - sl_a1));\n  }}\n  return out;\n", item.name, item.zero, never_back(), item.name), true
	case "MutList.clear":
		return aprintf("  while (sl_a0->f_length > 0) {{\n    sl_a0->f_length--;\n    %s\n  }}\n  return 0;\n", release_of(ctype(self_type.args[0]), "sl_a0->items[sl_a0->f_length]")), true

	case "Map.empty", "MutMap.empty", "Set.empty", "MutSet.empty":
		return aprintf("  return table_new_%d();\n", ret_ct.id), true
	case "Map.get", "MutMap.get":
		k := ctype(self_type.args[0])
		v := ctype(self_type.args[1])
		return aprintf("  %s r = {{.tag = 1}};\n  int64_t at = table_find_%d(sl_a0, sl_a1, table_hash_%d(sl_a0, sl_a1));\n  if (at >= 0) {{\n    r.tag = 0;\n    r.as.v_f_Some.sl_p0 = sl_a0->entries[at].v;\n    %s\n  }}\n  return r;\n", r, id, id, retain_of(v, "r.as.v_f_Some.sl_p0")), true
	case "Set.has", "MutSet.has", "Map.has", "MutMap.has":
		k := ctype(self_type.args[0])
		return aprintf("  return table_find_%d(sl_a0, sl_a1, table_hash_%d(sl_a0, sl_a1)) >= 0;\n", id, id), true
	case "Map.put":
		if g.lab_split_size > 0 do g.lab_table_uses[id] += {.Put, .Copy}
		return aprintf("  if (!sl_is_unique(sl_a0)) {{\n    sl_T%d *c = table_copy_%d(sl_a0);\n    sl_release(sl_a0);\n    sl_a0 = c;\n  }}\n  table_put_%d(sl_a0, sl_a1, sl_a2);\n  return sl_a0;\n", id, id, id), true
	case "Set.add":
		if g.lab_split_size > 0 do g.lab_table_uses[id] += {.Put, .Copy}
		return aprintf("  if (!sl_is_unique(sl_a0)) {{\n    sl_T%d *c = table_copy_%d(sl_a0);\n    sl_release(sl_a0);\n    sl_a0 = c;\n  }}\n  table_put_%d(sl_a0, sl_a1, 0);\n  return sl_a0;\n", id, id, id), true
	case "MutMap.put":
		if g.lab_split_size > 0 do g.lab_table_uses[id] += {.Put}
		return aprintf("  table_put_%d(sl_a0, sl_a1, sl_a2);\n  return 0;\n", id), true
	case "MutSet.add":
		if g.lab_split_size > 0 do g.lab_table_uses[id] += {.Put}
		return aprintf("  table_put_%d(sl_a0, sl_a1, 0);\n  return 0;\n", id), true
	case "Map.remove", "Set.remove":
		if g.lab_split_size > 0 do g.lab_table_uses[id] += {.Put, .Copy, .Take}
		return aprintf("  if (!sl_is_unique(sl_a0)) {{\n    sl_T%d *c = table_copy_%d(sl_a0);\n    sl_release(sl_a0);\n    sl_a0 = c;\n  }}\n  int64_t at = table_find_%d(sl_a0, sl_a1, table_hash_%d(sl_a0, sl_a1));\n  %s\n  if (at >= 0) {{\n    %s\n    %s\n  }}\n  return sl_a0;\n", id, id, id, id, release_of(ctype(self_type.args[0]), "sl_a1"), table_entry_release(self_type, "at"), table_remove(self_type, "at")), true
	case "MutMap.remove":
		value := ctype(self_type.args[1])
		if g.lab_split_size > 0 do g.lab_table_uses[id] += {.Take}
		return aprintf("  %s r = {{.tag = 1}};\n  int64_t at = table_find_%d(sl_a0, sl_a1, table_hash_%d(sl_a0, sl_a1));\n  if (at >= 0) {{\n    r.tag = 0;\n    r.as.v_f_Some.sl_p0 = sl_a0->entries[at].v;\n    %s\n    %s\n  }}\n  return r;\n", r, id, id, release_of(ctype(self_type.args[0]), "sl_a0->entries[at].k"), table_remove(self_type, "at")), true
	case "MutSet.remove":
		if g.lab_split_size > 0 do g.lab_table_uses[id] += {.Take}
		return aprintf("  int64_t at = table_find_%d(sl_a0, sl_a1, table_hash_%d(sl_a0, sl_a1));\n  if (at >= 0) {{\n    %s\n    %s\n  }}\n  return at >= 0;\n", id, id, table_entry_release(self_type, "at"), table_remove(self_type, "at")), true
	case "MutMap.clear":
		return aprintf("  for (int64_t i = 0; i < sl_a0->used; i++) {{\n    if (sl_a0->entries[i].hash & SL_ENTRY_DEAD) continue;\n    %s\n  }}\n  sl_a0->used = sl_a0->f_length = 0;\n  memset(sl_a0->index, sl_a0->keyed ? 0xfe : 0xff, sizeof(int32_t) * (size_t)sl_a0->index_cap);\n  if (sl_a0->fill) memset(sl_a0->fill, 0, SL_TABLE_FILL_BYTES(sl_a0->index_cap));\n  return 0;\n", table_entry_release(self_type, "i")), true
	case "Map.keys", "MutMap.keys", "Map.values", "MutMap.values", "Set.toList", "MutSet.toList":
		field, item := "k", ctype(self_type.args[0])
		if f.name == "values" do field, item = "v", ctype(self_type.args[1])
		return aprintf("  sl_T%d *out = list_new_%d(sl_a0->f_length);\n  for (int64_t i = 0; i < sl_a0->used; i++) {{\n    if (sl_a0->entries[i].hash & SL_ENTRY_DEAD) continue;\n    %s\n    list_push_%d(out, sl_a0->entries[i].%s);\n  }}\n  return out;\n", ret_ct.id, ret_ct.id, retain_of(item, tprintf("sl_a0->entries[i].%s", field)), ret_ct.id, field), true
	case "MutSet.freeze":
		if g.lab_split_size > 0 do g.lab_table_uses[id] += {.Put, .Copy}
		return aprintf("  if (sl_is_unique(sl_a0)) return (%s)sl_a0;\n  sl_T%d *c = table_copy_%d(sl_a0);\n  sl_release(sl_a0);\n  return (%s)c;\n", r, id, id, r), true
	case "MutMap.freeze":
		if g.lab_split_size > 0 do g.lab_table_uses[id] += {.Put, .Copy}
		return aprintf("  if (sl_is_unique(sl_a0)) return (%s)sl_a0;\n  sl_T%d *c = table_copy_%d(sl_a0);\n  sl_release(sl_a0);\n  return (%s)c;\n", r, id, id, r), true
	case "Map.entries", "MutMap.entries":
		entry_type := canon(inst.ret.args[0])
		entry := ctype(entry_type)
		k := ctype(self_type.args[0])
		v := ctype(self_type.args[1])
		struct_name := strings.trim_suffix(entry.name, " *")
		return aprintf(`  sl_T%d *out = list_new_%d(sl_a0->f_length);
  for (int64_t i = 0; i < sl_a0->used; i++) {{
    if (sl_a0->entries[i].hash & SL_ENTRY_DEAD) continue;
    %s e = sl_alloc(sizeof(%s), %s);
    e->f_key = sl_a0->entries[i].k;
    e->f_value = sl_a0->entries[i].v;
    %s
    %s
    list_push_%d(out, e);
  }}
  return out;
`, ret_ct.id, ret_ct.id, entry.name, struct_name, drop_of(entry), retain_of(k, "e->f_key"), retain_of(v, "e->f_value"), ret_ct.id), true
	}
	return "", false
}

// What work on another core inherits of a task's `TaskLocal` frames when one holds what can't go there, as a `Weak`: the same frames without that one,
// made anew down to it, for tasks.c to hand on. It's only in a program that holds one, and only called when that happens.
@(private = "file")
frames_for_core :: proc() {
	t := intern(Type{kind = .Named, info = option_info.pkg.types["$LocalFrame"]})
	ct := ctype(t)
	struct_name := strings.trim_suffix(ct.name, " *")
	key, value, rest := t.info.fields[0], t.info.fields[1], t.info.fields[2]
	key_ct, value_ct, rest_ct := field_ctype(t, key.type), field_ctype(t, value.type), field_ctype(t, rest.type)
	strings.write_string(&g.protos, "static SlObj *frames_for_core(SlObj *at, bool (*crosses)(SlObj *));\n")
	start := strings.builder_len(g.funcs)
	sbprintf(&g.funcs, `static SlObj *frames_for_core(SlObj *at, bool (*crosses)(SlObj *)) {{
  if (!at) return NULL;
  %s f = (%s)at;
  SlObj *rest = frames_for_core(f->%s.tag == 0 ? (SlObj *)f->%s.as.v_f_Some.sl_p0 : NULL, crosses);
  if (!crosses((SlObj *)f->%s)) return rest;
  %s n = %s;
  n->%s = f->%s;
  %s
  n->%s = f->%s;
  %s
  n->%s = (%s){{.tag = rest ? 0 : 1}};
  if (rest) n->%s.as.v_f_Some.sl_p0 = (void *)rest;
  return (SlObj *)n;
}}

`, ct.name, ct.name, c_field(rest.name), c_field(rest.name), c_field(value.name), ct.name, object_alloc(ct, tprintf("sl_alloc(sizeof(%s), %s)", struct_name, drop_of(ct))),
		c_field(key.name), c_field(key.name), retain_of(key_ct, tprintf("n->%s", c_field(key.name))),
		c_field(value.name), c_field(value.name), retain_of(value_ct, tprintf("n->%s", c_field(value.name))),
		c_field(rest.name), rest_ct.name, c_field(rest.name))
	if g.lab_split_size == 0 {
		strings.write_string(&g.funcs, "__attribute__((constructor)) static void frames_for_core_offered(void) { sl_frames_for_core = frames_for_core; }\n\n")
	} else do lab_con_cut(start, "frames_for_core", lab_con_frames(&g, t, "frames_for_core"))
}

@(private = "file")
table_entry_release :: proc(t: ^Type, at: string) -> string {
	v := ctype(len(t.args) > 1 ? t.args[1] : t_void)
	return aprintf("%s %s", release_of(ctype(t.args[0]), tprintf("sl_a0->entries[%s].k", at)), release_of(v, tprintf("sl_a0->entries[%s].v", at)))
}

@(private = "file")
table_remove :: proc(t: ^Type, at: string) -> string {
	return aprintf("table_take_%d(sl_a0, %s);", ctype(t).id, at)
}

// If the key function panicked, the keys so far have to be released, and the rest can't be compared.
@(private = "file")
sorted_by_unwind :: proc(key_ct: ^C_Type) -> string {
	if !g.tasks do return ""
	return aprintf("\n    if (sl_unwinding) {{\n      for (int64_t j = 0; j <= i; j++) {{ %s }}\n      sl_buf_free(keys);\n      return NULL;\n    }}", release_of(key_ct, "keys[j]"))
}

Generate_Mode :: enum {
	Program,
	Tests,
	Check, // what's reached from `main` and then from the tests, for their messages, with no C
	Check_Tests, // the same for a package with tests but no `main`
	Rules, // the program a build asks rules of: see `rule_runner.odin`
}

// What a `Rules` pass is to make callable, and what C calls each, which is also what it's asked for by.
Rule_Root :: struct {
	f:    ^Fn_Info,
	args: []^Type, // what a generic type's parameters are for the value that's asked about
}
rule_roots: []Rule_Root
rule_root_names: [dynamic]string

// In a fork of the finished rules pass only. Lower after the full walk,
// and keep the dispatch names the parent already put into its requests.
generate_lab_rules :: proc() -> (string, bool) {
	names := rule_root_names[:]
	lab_enabled, positions_apart = true, true
	source, made := generate_rules_c(gf.file, rule_roots)
	if !made || !c_layout.lab || len(names) != len(rule_root_names) do return "", false
	for name, i in names do if name != rule_root_names[i] do return "", false
	return source, true
}

// The C of a program that reads a line for each value, `name<tab>part<tab>part`, and answers with what `$ruleSaid` made of what its rule gave. Nothing if it can't be
// made: a rule that needs tasks is left for when the program runs.
generate_rules_c :: proc(file: ^Source_File, roots: []Rule_Root) -> (text: string, ok: bool) {
	rule_roots = roots
	said := make(map[^Source_File]int, context.temp_allocator)
	for source in files_with_errors(file) do said[source] = len(source.diagnostics)
	// Again for each mark it reaches, as a build does, from the marks the program's own passes found, which are left as they were after.
	kept, kept_ways := marks_known, kept_both_ways
	marks_known, kept_both_ways = make(map[string]bool), make(map[string]u64)
	for mark in kept do marks_known[mark] = true
	for key, ways in kept_ways do kept_both_ways[key] = ways
	for {
		text = generate_pass(file, .Rules, false)
		if !marks_grew() do break
		for source in files_with_errors(file) do resize(&source.diagnostics, said[source] or_else 0)
	}
	marks_known, kept_both_ways = kept, kept_ways
	// What was said before is only values that broke a rule, which `run_pending_rules` makes sure of, and leaves this program as it is.
	grew := false
	for source in files_with_errors(file) do grew = grew || len(source.diagnostics) > (said[source] or_else 0)
	ok = !g.needs_tasks && !grew
	// Whatever it found wrong is the program's to be told once, when it's generated for itself.
	for source in files_with_errors(file) do resize(&source.diagnostics, said[source] or_else 0)
	return
}

// What a rule is kept from while a build asks it: any network, and changing any file. It can still read, as a rule may be about what a file holds.
// `sl_rules_limited` gives NULL once that's so, or what's missing. Then the rules program answers `!` to everything, and the rules wait for when
// the program runs, and `run --limited` refuses to start.
// On Linux it's a seccomp filter that refuses new sockets, and a Landlock ruleset that allows no writing. Neither needs privilege, and Docker's
// default profile allows both, so it's the same in a container. On a Mac it's the system's sandbox, with a profile that denies both. In a page
// there's neither to keep it from.
// What `RULES_LIMITS` and `LIMITED_READS` include from the system, for the top of the C: where they are, a program split into files has everything hidden.
@(private = "file")
LIMITS_INCLUDES :: "#ifndef __wasi__\n#include <fcntl.h>\n#include <sys/stat.h>\n#include <time.h>\n#include <unistd.h>\n#endif\n#ifdef __linux__\n#include <errno.h>\n#include <sys/prctl.h>\n#include <sys/syscall.h>\n#endif\n#ifdef __APPLE__\n#include <sandbox.h>\n#endif\n"

RULES_LIMITS := #load("../runtime/sl_rules_limits.h", string)

@(private = "file")
emit_rules_main :: proc(b: ^strings.Builder) {
	rule_root_names = make([dynamic]string)
	if len(rule_roots) == 0 do return
	list := ctype(rule_roots[0].f.params[0].type)
	strings.write_string(b, RULES_LIMITS)
	// Before anything of the program's runs, a top-level value included.
	// An answer goes out where the questions came in, and whatever a rule prints goes with what it says when it panics. What it printed is sent on
	// before its answer, so the compiler can drop what a rule that answered printed, and not take it for the next one's. A rule that reads stdin
	// reads nothing, as the questions come in on a copy of it. Where that can't be
	// arranged, as in a page, both are one stream, so an answer also starts with a byte nothing prints, for whoever reads them to go by.
	strings.write_string(b, "int main(void) {\n  int limited = sl_rules_limited() == NULL;\n  FILE *answers = stdout, *questions = stdin;\n#ifndef __wasi__\n  answers = fdopen(dup(1), \"w\");\n  dup2(2, 1);\n  questions = fdopen(dup(0), \"r\");\n  int nothing = open(\"/dev/null\", O_RDONLY);\n  if (nothing >= 0) {\n    dup2(nothing, 0);\n    close(nothing);\n  }\n#endif\n" + LETS_GO_HERE)
	strings.write_string(b, "  char *line = NULL;\n  size_t room = 0;\n  ssize_t n;\n  while ((n = getline(&line, &room, questions)) > 0) {\n    if (!limited) {\n      fputs(\"\\x1e!\\n\", answers);\n      fflush(answers);\n      continue;\n    }\n    if (line[n - 1] == '\\n') line[--n] = 0;\n")
	sbprintf(b, "    sl_T%d *leaves = list_new_%d(4);\n", list.id, list.id)
	strings.write_string(b, "    char *name = line, *at = strchr(line, '\\t');\n    while (at) {\n      *at++ = 0;\n      char *end = strchr(at, '\\t');\n      size_t length = end ? (size_t)(end - at) : strlen(at), kept = 0;\n")
	strings.write_string(b, "      for (size_t i = 0; i < length; i++) {\n        char ch = at[i];\n        if (ch == '\\\\' && i + 1 < length) {\n          ch = at[++i];\n          ch = ch == 'n' ? '\\n' : ch == 't' ? '\\t' : ch == 'r' ? '\\r' : ch;\n        }\n        at[kept++] = ch;\n      }\n")
	sbprintf(b, "      list_push_%d(leaves, sl_string_copy_valid(at, (int64_t)kept));\n      at = end;\n    }\n    SlString *said;\n    if (0) {{\n    }}", list.id)
	for root in rule_roots {
		inst := instance(root.f, root.f.tparams, root.args)
		append(&rule_root_names, strings.clone(inst.name))
		sbprintf(b, " else if (strcmp(name, \"%s\") == 0) {{\n      said = %s(leaves);\n    }}", inst.name, inst.name)
	}
	strings.write_string(b, " else {\n      fputs(\"\\x1e?\\n\", answers);\n      fflush(answers);\n      continue;\n    }\n    fflush(stdout);\n    fputc(0x1e, answers);\n    fwrite(said->bytes, 1, (size_t)said->len, answers);\n    fputc('\\n', answers);\n    fflush(answers);\n  }\n  return 0;\n}\n")
}

// Turns a checked program into C, or reports what's in the way.
generate_c :: proc(file: ^Source_File, mode: Generate_Mode) -> string {
	// Whether a program uses tasks is only known once everything it reaches has been generated. Programs that do are generated again
	// with the checks in, so those that don't pay nothing, not even a branch.
	// The first pass stops as soon as it's known, as everything after would be generated again, and its messages are taken back so
	// the second pass reports them once, in full.
	// The same for `$marked`: a pass takes only what an earlier one found to be marked, so a program with no `$mark` has nothing of what a
	// branch on one holds, not even its types, and in one pass. One that has a mark is generated again knowing it.
	lab_saving_anew = false
	// What's wrong in what it reaches is found first, by the checker, and the C made of it says nothing more.
	if mode == .Program || mode == .Tests do walk_concrete(file, mode == .Program, mode == .Tests)
	said := make(map[^Source_File]int, context.temp_allocator)
	for source in files_with_errors(file) do said[source] = len(source.diagnostics)
	marks_known = make(map[string]bool)
	kept_both_ways = make(map[string]u64)
	// A test program always has them, so it's never generated without them first, unless it measures: see `emit_test_main`.
	tasks := mode == .Tests && !test_measures()
	ahead := mode == .Program && passes_path != ""
	for {
		text: string
		taken: bool
		if ahead {
			ahead = false
			text, tasks, taken = generate_ahead(file)
			for source in files_with_errors(file) do if !taken do resize(&source.diagnostics, said[source])
		}
		if !taken do text = generate_pass(file, mode, tasks)
		// Take this pass's marks even on a restart for tasks, so a server with a mark needn't have a third pass.
		grew := marks_grew()
		if retry_for_tasks(file) {
			tasks = true
		} else if !grew {
			if mode == .Program && !program_has_errors(file) {
				remember_passes(tasks)
				lab_keep_finish(g.lab_keeping)
				if s := g.lab_saving; s != nil {
					if os.get_env("SLOPPY_LAB_KEEP_SAY", context.temp_allocator) == "1" do lab_saving_say(s)
					if !lab_saving_stands(s, g.shifted_ids) {
						lab_saving_anew = true
						for source in files_with_errors(file) do resize(&source.diagnostics, said[source])
						continue
					}
					lab_saving_finish(&g, lab_kept_path)
				}
			}
			return text
		}
		for source in files_with_errors(file) do resize(&source.diagnostics, said[source])
	}
}

retry_for_tasks :: proc(file: ^Source_File) -> bool {
	return !g.tasks && g.needs_tasks && (g.stopped_for_tasks || !program_has_errors(file))
}

// What the pass before found to be marked, which a pass takes `$marked` to say: see `generate_c`.
marks_known: map[string]bool

// Whether this pass reached a mark the one before didn't, and if so, takes it for the next. Marks only ever grow, so passes come to an end.
marks_grew :: proc() -> bool {
	grew := kept_grew() // and a function called both with a parameter and without it, which the next pass makes once: see `Called_Ways`
	for mark in g.marks {
		if mark in marks_known do continue
		marks_known[strings.clone(mark)] = true
		grew = true
	}
	assert(g.retry_known == grew)
	return grew
}

// What makes an `fs` call: with tasks it's the blocking pool, so a slow disk parks the task that asked and not the thread they share. Without tasks it's made in place.
fs_runner :: proc() -> string {return g.tasks ? "sl_blocking_fs" : "NULL"}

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
program_uses_tls :: proc() -> bool {return g.needs_tls}
program_uses_fetch_tls :: proc() -> bool {return g.needs_fetch_tls}
program_uses_net_tls :: proc() -> bool {return g.needs_net_tls}
program_uses_http_h2 :: proc() -> bool {return g.needs_http_h2}
program_uses_fetch_h2 :: proc() -> bool {return g.needs_fetch_h2 || g.needs_fetch_tls} // TLS brings it, as ALPN can choose it
program_uses_openssl_crypto :: proc() -> bool {return g.needs_openssl_crypto}
program_uses_argon2 :: proc() -> bool {return g.needs_argon2}
program_uses_atomic_or_temp :: proc() -> bool {return g.needs_atomic_or_temp}
program_uses_unicode :: proc() -> bool {return g.needs_unicode}
// A strict build's walk over graphemes, whose ends are sl_unicode.c's.
program_needs_unicode :: proc() {g.needs_unicode = true}
program_uses_decimal :: proc() -> bool {return g.uses_decimal}

// What a call passes as a zstd level, as the program's C is made. Written out from 1 to 4, or left to the default, the encoder can be built without the match
// finders for higher levels. Anything else builds them, except a function's own `level` passed on, as `http.zstd` passes its own to `zstd.compressor`: that one
// is decided where that function is called, which `program_zstd_all_levels` checks was here too.
note_zstd_level :: proc(res: Res_Call) {
	i := zstd_level_param(res.f)
	if i < 0 do return
	append(&g.zstd_level_takers, res.f)
	slot := i < len(res.slots) ? res.slots[i] : nil
	if slot == nil do slot = res.f.decl.args[i].default
	if level, written := written_level(slot); written {
		if level < 1 || level > 4 do g.zstd_all_levels = true
		return
	}
	if local, is_local := slot.res.(Res_Local); is_local {
		append(&g.zstd_levels_passed_on, local.binding)
		return
	}
	g.zstd_all_levels = true
}

// One of those functions used as a value, where what it's called with can't be seen.
note_zstd_level_value :: proc(f: ^Fn_Info) {
	if zstd_level_param(f) >= 0 do g.zstd_all_levels = true
}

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

program_uses_zstd_encoder :: proc() -> bool {return g.needs_zstd_encoder}


// What `build` and `test` would say, for `check`, short of running a C compiler. A generic function is only really checked once it's
// generated, and a file with no `main` is fine: it just isn't a program yet.
// It's one pass, with no C kept: what's reached from `main` first, and then what only the tests reach, as a build and a test run would
// generate it. Tasks change the C but not the messages, so there's no second pass for them.
check_generated_code :: proc(file: ^Source_File) {
	f, ok := c.root.fns["main"]
	has_main := ok && f.decl.body != nil && f.owner == nil
	if !has_main && len(c.user_ast.tests) == 0 do return
	walk_concrete(file)
	// Again for each mark found, as a build does, so what a branch on one holds is checked once there's a mark for it.
	marks_known = make(map[string]bool)
	kept_both_ways = make(map[string]u64)
	for {
		// A test program has tasks from the start, as it does when it's built.
		generate_pass(file, has_main ? .Check : .Check_Tests, !has_main)
		if program_has_errors(file) || !marks_grew() do break
	}
	ask_instance_rules(file)
}

// Select the same concrete checked body as a Marshal intrinsic, before
// publishing the caller. Its logical signature is verified with the module.
lab_ir_codec_target :: proc(inst: ^Instance) -> ^Instance {
	if inst.f.name == "$wireOf" do return wire_target(inst)
	return marshal_target(inst, inst.f.name)
}

// A codec held in a table or chosen by a tag consumes the stored value,
// even when its ordinary checked body borrows a parameter.
lab_ir_wire_method :: proc(t: ^Type, name, node: string) -> ^Instance {
	saved := enter_node(node)
	defer gf.node = saved
	return marshal_target_of(t, name)
}

// The wire carries no tag for a closed set. Writers select on the stored
// tag, readers on the same wire-kind test used by unmarshal_union.
lab_ir_union_codec :: proc(gen: ^Gen, inst: ^Instance, t: ^Type) -> bool {
	p := gen.ir_only
	if inst in p.choices do return true
	owned :: proc(p: ^Lab_IR_Program, target: ^Instance) -> string {
		name := aprintf("lab_method_%s", target.name)
		p.methods[name] = target
		return name
	}
	choice: Builtin_Choice
	reading := inst.f.name == "$unmarshal"
	seen := make(map[^Named_Info]bool, context.temp_allocator)
	takes: bit_set[Wire_Kind]
	if reading {
		choice.asks = owned(p, instance(marshal_helper("$unionKind"), nil, nil))
	}
	arms: [dynamic]Builtin_Arm
	for m, i in type_members(t) {
		if lab_interface(m) || !lab_ir_require(gen, m) do return false
		target := marshal_target_of(m, inst.f.name)
		if target == nil || target.f.decl.body == nil || !lab_ir_require(gen, target.ret) do return false
		entry := new_clone(target^)
		entry.name = owned(p, target)
		if !reading {
			append(&arms, Builtin_Arm{i, i, entry, ""})
			continue
		}
		convert := lab_ir_conversion(gen, target.ret, inst.ret)
		if convert == "" do return false
		kinds := wire_kinds(m, &seen)
		takes += kinds
		for k in kinds do append(&arms, Builtin_Arm{int(k), -1, entry, convert})
	}
	if len(arms) == 0 do return false
	choice.arms, choice.takes = arms[:], int(transmute(u8)takes)
	p.choices[inst] = choice
	return true
}

lab_ir_widen_handed :: proc(to: []^Type, asks: u64) {
	widen_handed(to, asks)
}

lab_ir_method_types :: proc(res: Res_Call) -> (to: []^Type, ok: bool) {
	to = make([]^Type, len(res.to))
	for t, i in res.to {
		to[i] = mono(t)
		if !lab_result_closed(to[i]) do return
	}
	widen_handed(to, res.asks)
	return to, true
}

// A default's Self or a bounded type parameter may now be concrete.
// As in finish_call, preserve the checked call for other specializations.
lab_ir_bound_call :: proc(res: Res_Call, iface: ^Named_Info = nil, said: ^^Type = nil) -> Res_Call {
	if res.receiver == nil do return nil
	to, ok := lab_ir_method_types(res)
	if !ok do return nil
	own, from, args := bound_method(res.f, res.receiver, res.from, to)
	if own == nil || own.owner == nil || len(own.params) < len(res.slots) do return nil
	if iface != nil {
		if own.owner != iface || len(own.params) != len(res.slots) do return nil
		if said != nil do said^ = canon_in(res.f.ret, res.from, to)
	} else if own.owner.kind == .Interface do return nil
	slots := res.slots
	if len(own.params) > len(res.slots) {
		slots = make([]^Expr, len(own.params))
		copy(slots, res.slots)
	}
	// The interface's asks were applied before remapping type positions.
	return res_call_with(own, from, args, slots, res.receiver, 0)
}

// A slot belongs to one specialization, even when no argument or result
// carries the method's type parameter. Keep variants distinct as in dispatch.
lab_ir_method_args :: proc(res: Res_Call) -> (given: []^Type, key: string, ok: bool) {
	to, closed := lab_ir_method_types(res)
	if !closed do return
	given = method_args(res.f, res.from, to)
	key = res.f.name
	for t in given {
		key = aprintf("%s,%s", key, key_telling_variants(t))
		// Representation keys collapse every callback to `fn`. As in
		// find_instance, the body can observe the full signature.
		if has_a_fn_type(t) do key = aprintf("%s;%s", key, described_name(t))
	}
	return given, key, true
}

lab_ir_method_instance :: proc(own: ^Fn_Info, args, given: []^Type, node: string) -> ^Instance {
	saved := enter_node(node)
	defer gf.node = saved
	body := own.taken != nil ? own.taken : own
	ready_body(body)
	if body.state != .Done || own.taken != nil && body.decl.reads_types do return nil
	if len(given) == 0 do return lab_ir_instance(own, own_params(own), args)
	from := slice.concatenate([][]^Type{own_params(own), own.tparams})
	to := slice.concatenate([][]^Type{args, own_type_args(own, args, given)})
	return lab_ir_instance(own, from, to)
}

lab_ir_dispatch_need :: proc(node: string) {
	if c.started_lets > 0 do needs(node)
}

// A typed arm in a generic body can be impossible in this instance.
// Use the same conformance queries as pattern_test, without emitting a test.
lab_ir_pattern_miss :: proc(p: ^Pattern, subject: ^Type) -> bool {
	if _, typed := p.v.(Pat_Typed); !typed do return false
	t, target := canon(subject), canon(mono(c.pattern_types[p]))
	if asking_for_interface(target, t) {
		ask := Lab_Interface_Match{target = target}
		items := t.kind == .Set ? lab_result_members(t) : []^Type{t}
		for m, index in items {
			i := t.kind == .Set ? index : -1
			if types_equal(m, target) {
				append(&ask.cases, Lab_Interface_Case{i, "", true})
			} else if lab_interface(m) && (implements_here(m, target) || could_be_both(m, target)) {
				name := lab_ir_lookup(&g, m, target)
				if name == "" do return false
				append(&ask.cases, Lab_Interface_Case{i, name, true})
			} else if implements_here(m, target) {
				if i < 0 {
					gf.fc.lab_matches[p] = ask
					return false
				}
				name := lab_ir_conversion(&g, m, target)
				if name == "" do return false
				append(&ask.cases, Lab_Interface_Case{i, name, false})
			}
		}
		if len(ask.cases) == 0 do return true
		gf.fc.lab_matches[p] = ask
		return false
	}
	if lab_interface(target) && types_equal(t, target) do gf.fc.lab_matches[p] = {target = target}
	if t.kind == .Set do return !has_member(t, target)
	if target.kind == .Variant do return type_key(t.kind == .Variant ? parent_of(t) : t) != type_key(parent_of(target))
	return type_key(t) != type_key(target)
}

lab_ir_condition :: proc(e: ^Expr) -> (taken, known: bool) {
	return known_condition(e)
}

lab_ir_mark :: proc(res: Res_Call) {
	g.marks[strings.clone(marked_key(res.to))] = true
}

// `--time` on a strict build: wall time of each stage since the previous one.
lab_stage_on: bool
lab_stage_at: time.Tick

lab_stage :: proc(name: string, detail := "") {
	if !lab_stage_on do return
	now := time.tick_now()
	fmt.eprintfln("strict: %-10s %6.1f ms%s%s", name, time.duration_milliseconds(time.tick_diff(lab_stage_at, now)), detail == "" ? "" : "  ", detail)
	lab_stage_at = now
}

// Where a strict build remembers the state its last pass started from: see `lab_ir_build`.
lab_ir_passes_path: string

// Where discovery starts and how far it goes. With `once`, a single pass from `tasks` and
// `marks`, and `stable` says whether it was the last one. With `until`, the passes in turn,
// stopping before the pass that would start from exactly that state, and `reached` says so.
// `state` is what the last pass started from.
Lab_IR_Start :: struct {
	tasks:   bool,
	marks:   []string,
	once:    bool,
	until:   string,
	stable:  bool,
	reached: bool,
	state:   string,
}

// What a pass starts from, the same however it got there.
lab_ir_state :: proc(tasks: bool) -> string {
	lines := make([dynamic]string, context.temp_allocator)
	for mark in marks_known do append(&lines, aprintf("mark %s\n", mark))
	slice.sort(lines[:])
	return strings.concatenate({tasks ? "tasks true\n" : "tasks false\n", strings.concatenate(lines[:], context.temp_allocator)})
}

// The checked tree is the input. Discover callees as their calls are
// lowered, without asking for prototypes, C layouts or wrapper bodies.
lab_ir_program :: proc(file: ^Source_File, program: ^Lab_IR_Program, roots: []Rule_Root = nil, start: ^Lab_IR_Start = nil) -> string {
	kept := marks_known
	marks_known = make(map[string]bool)
	defer marks_known = kept
	tasks := false
	if start != nil {
		tasks = start.tasks
		for key in start.marks do marks_known[key] = true
	}
	for {
		if start != nil && start.until != "" && lab_ir_state(tasks) == start.until {
			start.reached = true
			return ""
		}
		state := start != nil ? lab_ir_state(tasks) : ""
		problem := lab_ir_pass(file, program, tasks, roots)
		if len(roots) > 0 && g.needs_tasks do return "build-time evaluator needs tasks"
		retry := !tasks && g.needs_tasks
		why := retry ? "tasks" : ""
		tasks ||= g.needs_tasks
		// A newly reachable $mark selects another branch, which may
		// introduce marks of its own. Keep only a stable walk.
		for key in g.marks {
			if key in marks_known do continue
			marks_known[key] = true
			if !retry do why = aprintf("mark %s", key)
			retry = true
		}
		if lab_stage_on do lab_stage("pass", aprintf("%d bodies%s%s", len(g.lab), why == "" ? "" : ", again for ", why))
		if start != nil {
			start.state, start.stable = state, !retry
			if start.once do return problem
			// Only a walk that gets there without a question or a diagnostic counts.
			if start.until != "" && (len(pending_rules) != 0 || len(comptime_uses) != 0 || program_has_errors(file)) do return problem
		}
		if !retry do return problem
		program^ = {imports = program.imports, facts = program.facts} // what the headers say holds for the retry too
	}
}

// Analyzes each function the walk made an instance of that a strict pass would, in the order the walk made them, which starts at `main` as a
// pass does, or at the tests. A strict build that guesses where discovery ends forks a copy to make sure (see `lab_ir_ahead`), and every page of the tree that
// analysis writes to after that is copied first; done before, it's written once, and the passes find it done.
lab_ir_analyze_walked :: proc(file: ^Source_File) {
	kept := keep_gen()
	defer restore_gen(kept)
	walk_gen_fresh(file)
	// A test program's pass starts from its tests' bodies, taking the last first, which the walk walks in place rather than as instances.
	if lab_testing {
		#reverse for root in lab_test_roots do if root.f.decl.body != nil do analyze_fn(root.f)
	}
	for inst in c.walked {
		f := inst.f
		if f.decl.body == nil || f.decl.is_generated && !lab_generated_body(f) && !lab_sql_entry(inst) || f.pkg == c.prelude && !lab_ir_prelude(f) ||
		   f.taken != nil || f.default_of != nil && (len(inst.from) == 0 || inst.from[0] != f.default_self) ||
		   f.decl.reads_types && f.specialization == nil || f.decl.is_fixture || f.decl.fixture_host {continue}
		analyze_fn(f)
	}
}

// For `check` without the C generator: what `main` reaches, lowered as a build lowers it and thrown away, for what's only said then. False
// with no `main` to start from. A body that can't be lowered is passed over, so what comes after it is still come to.
lower_to_check :: proc(file: ^Source_File) -> bool {
	f, ok := c.root.fns["main"]
	if !ok || f.decl.body == nil || f.owner != nil do return false
	walk_concrete(file)
	lowering_to_check = true
	defer lowering_to_check = false
	p: Lab_IR_Program
	_ = lab_ir_program(file, &p)
	// What the last pass kept to say, as a build's last pass says it. Nothing's being made after, which a report would point at.
	say_gen_errors()
	gf = &g.fn_state
	gf.emitting, gf.fc, gf.at = nil, nil, nil
	return true
}

// Set while `lower_to_check` walks, which goes on past what it can't lower.
@(private = "file")
lowering_to_check: bool

@(private = "file")
lab_ir_pass :: proc(file: ^Source_File, program: ^Lab_IR_Program, tasks: bool, roots: []Rule_Root) -> string {
	main := c.root.fns["main"]
	if len(roots) > 0 do main = roots[0].f
	if !lab_testing && (main == nil || main.decl.body == nil || main.owner != nil || len(main.params) > 1) do return "expected a main function"
	g = Gen{no_text = true, ir_only = program, lab_ref_runtime = .Shared, tasks = tasks}
	gen_fn_start(file)
	program.gen = &g
	c.generating = true
	defer c.generating = false
	check: Lab_State_Check
	asked := os.get_env("SLOPPY_LAB_STATE_CHECK", context.temp_allocator)
	lab_state_check = asked == "1" || asked == "2"
	check.counts = asked == "2"
	if lab_state_check do lab_state_start(&check)
	defer if lab_state_check do lab_state_end(&check)
	redo := lab_redo_mode()
	entry: ^Instance
	if len(roots) > 0 {
		g.asked_in_a_build = true
		program.rule_entries = make([]string, len(roots))
		for root, i in roots {
			inst := instance(root.f, root.f.tparams, root.args)
			if len(inst.params) != 1 || !types_equal(inst.ret, t_string) do return "bad evaluator signature"
			if i == 0 do entry = inst
			else if !types_equal(inst.params[0], entry.params[0]) do return "bad evaluator input"
			program.rule_entries[i] = aprintf("lab_%s", inst.name)
		}
	} else if lab_testing {
		entry = lab_ir_test_seed(&g)
	} else do entry = instance(main, nil, nil)
	if entry != nil && len(roots) == 0 && entry.ret.kind != .Void {
		if !lab_ir_result(&g, entry.ret, true) || entry.ret.args[0].kind != .Void do return aprintf("unsupported main result: %s", type_name(entry.ret))
		program.main_result = lab_ir_layout(&g, entry.ret)
	}
	if entry != nil && len(entry.params) == 1 {
		key, ok := lab_ir_list(&g, entry.params[0])
		if !ok || !types_equal(entry.params[0].args[0], t_string) do return "expected main(args: List<string>)"
		program.argv = g.lab_list_layouts[key].owner
	}
	program.entry = entry != nil ? aprintf("lab_%s", entry.name) : ""
	for len(g.work) != 0 || len(g.let_work) != 0 {
		// Each function starts from nothing of the one before, and leaves nothing behind. With SLOPPY_LAB_STATE_CHECK=1 that's checked, and
		// nothing between functions or after the last has a `gf` to read.
		state := Gen_Fn{file = g.fn_state.file, worker = g.fn_state.worker, check = lab_state_check ? &check : nil}
		state.log = &state.worker.log
		state.log.gen = &g
		gf = &state
		inst: ^Instance
		if lab_state_check do lab_state_before(&check, &g)
		defer {
			if lab_state_check && inst != nil do lab_state_after(&check, &g, &state, inst)
			gf = lab_state_check ? nil : &g.fn_state
		}
		if len(g.work) != 0 {
			inst = pop(&g.work)
			if inst.name in program.builtins do continue
			gf.node = inst.name
		} else {
			b := pop(&g.let_work)
			gf.node = g.lets[b]
			inst = let_instance(b, gf.node, canon(b.type))
		}
		f := inst.f
		evaluator := g.asked_in_a_build && slice.contains(program.rule_entries, aprintf("lab_%s", inst.name))
		if f.decl.body == nil || f.decl.is_generated && !lab_generated_body(f) && !evaluator && !lab_sql_entry(inst) || f.pkg == c.prelude && !lab_ir_prelude(f) ||
		   f.taken != nil || f.default_of != nil && (len(inst.from) == 0 || inst.from[0] != f.default_self) ||
		   f.decl.reads_types && f.specialization == nil ||
		   (f.decl.is_fixture || f.decl.fixture_host) && !lab_test_fixture(&g, inst) {
			if lowering_to_check do continue
			return aprintf("unsupported function `%s`", f.name)
		}
		lab_ir_analyze_ahead(f)
		ctx: Fn_Ctx
		gap: Lab_Gap
		lowered: bool
		node := gf.node
		for attempt in 0 ..< 2 {
			if attempt == 1 {
				// Stopped ahead: lowered again from nothing, in its turn.
				state = Gen_Fn{file = g.fn_state.file, worker = g.fn_state.worker, check = lab_state_check ? &check : nil, node = node}
				state.log = &state.worker.log
			}
			gf.emitting, gf.file = inst, f.pkg.file
			gf.written_at = f.decl.written_at
			// Generated decoders ask the predicate themselves to collect
			// field diagnostics instead of trapping at the construction.
			gf.in_decoder = f.decl.is_generated && asks_rules_itself(f.name)
			// The prelude's `Duration.seconds` and the like name their caller's line, as keeps_callers_place has them in C: their one multiply
			// is fn_duration_scale, which reads where the call said it was.
			ctx = Fn_Ctx{from = inst.from, to = inst.to, ret = inst.ret, name = inst.name, fn_info = f, callers_place = about_caller(f) || lab_duration_location(f)}
			lab_ir_test_ctx(&ctx, f)
			gf.fc = &ctx
			gap = Lab_Gap{pos = f.decl.pos}
			if lab_state_check {
				lab_state_track(&check, f)
				lab_state_mark(&check, &g)
			}
			lab_log_reset(gf.log)
			gf.lowering = true
			if attempt == 0 && redo.ahead {
				gf.ahead, gf.forced = true, lab_redo_forced(redo, inst.name)
				if lab_state_check do check.ahead += 1
				done := lab_lower_ahead(&g, inst, &gap, &lowered)
				gf.lowering, gf.ahead = false, false
				if done do break
				// Nothing it made was published, and the checker's tree is as it was: see `lab_abandon`.
				if lab_state_check {
					lab_state_published(&check, &g, inst)
					lab_state_compare(&check, &g, inst)
				}
				lab_log_discard(gf.log)
				continue
			}
			_, lowered = lab_lower(&g, inst, "", gap = &gap)
			gf.lowering = false
			break
		}
		// What it made is added now, in the order functions are taken from the worklist: see `Lab_Fn_Log`.
		if lab_state_check do lab_state_published(&check, &g, inst)
		lab_log_publish(gf.log)
		if lab_state_check do lab_state_compare(&check, &g, inst)
		if !tasks && g.needs_tasks {
			// The first reachable scheduler call changes every caller's
			// cleanup edges, including bodies already verified.
			return ""
		}
		if !lowered && lowering_to_check do continue
		if !lowered {
			row := lab_fallback(gf.file, inst, 0, gap)
			return aprintf("%s:%d: can't lower `%s`: %s %s", row.file, row.line, f.name, row.reason, row.detail)
		}
		if (len(pending_rules) != 0 || len(comptime_uses) != 0) && !lowering_to_check {
			return "compile-time evaluations need IR"
		}
	}
	program.starts = slice.clone(ordered_lets())
	program.module = {version = 2, tasks = tasks, functions = g.lab[:], data = g.lab_data[:]}
	return ""
}

lab_ir_global :: proc(b: ^Binding) -> string {return started_let(b)}

// The checked syntax excludes synthetic arguments and the inside of a
// lambda. Intersect it with the values evaluated on this failing edge.
lab_ir_assert_parts :: proc(l: ^Lab_Lowering, e, whole: ^Expr, lefts: []^Expr) -> []^Expr {
	// One check of several that isn't a comparison, as `on` in `on && x == 2`, is a piece itself, as stock notes it (emit_assert_parts leaves
	// out only the whole condition and a comparison's sides; a comparison's own value is never noted).
	itself := e == whole
	if v, binary := e.v.(Binary); binary {
		#partial switch v.op {
		case .Eq, .Ne, .Lt, .Gt, .Le, .Ge: itself = true
		}
	}
	clear(&gf.fc.written)
	// Only failed alternatives dominate this failure. In particular,
	// successful earlier && checks aren't part of this explanation.
	for left in lefts do note_written(left)
	note_written(e)
	start := len(lefts) > 0 ? lefts[0].pos.offset : e.pos.offset
	parts := make([dynamic]^Expr, context.temp_allocator)
	for part in gf.fc.written {
		if part == e && itself || part not_in l.assert_values^ || !worth_showing(part) do continue
		if part.pos.offset < start || part.end > e.end do continue
		append(&parts, part)
	}
	slice.stable_sort_by(parts[:], proc(a, b: ^Expr) -> bool {
		if a.pos.offset != b.pos.offset do return a.pos.offset < b.pos.offset
		return a.end > b.end
	})
	return parts[:]
}

lab_ir_instance :: proc(f: ^Fn_Info, from, to: []^Type) -> ^Instance {
	// Both direct calls and table slots need the checked body with Self,
	// the interface arguments and the method arguments in that order.
	f, from, to := f, from, to
	if f.taken != nil do f, from, to = taken_instance(f, from, to)
	inst := find_instance(f, from, to)
	if c.started_lets > 0 do needs(inst.name, f)
	return inst
}

// What a template's instances made of their types' rules, asked once code is generated, as that's when their types are known. Making the program
// of rules starts the code generator again, so what compiling this program reads of it is kept.
ask_instance_rules :: proc(file: ^Source_File) {
	if len(pending_rules) == 0 && len(comptime_uses) == 0 do return
	kept, kept_fn, layout, embeds := g, gf, c_layout, program_embeds
	run_pending_rules(file)
	g, gf, c_layout, program_embeds = kept, kept_fn, layout, embeds
}

// The C types a cut's code can reach into without naming them: `a.b.c` is `a->f_b->f_c`, which names the type of `a` where `a` is declared,
// and nothing in it says what `f_b` points at. Every member that's read is read from an expression, or from a local, whose type C has
// to be told, so these are the types of the expressions generated since the cut's work item started, a closure's with those of the
// function it's in. A type that's a value in C holds what its arguments are, which is read from it with no expression between, so
// those count too. split_c gives a file the whole of each of these, and only the name of a struct it does no more than point at.
@(private = "file")
needs_of :: proc(cut: Cut, seen: []u32, mark: u32) -> []string {
	out := make([dynamic]string)
	add :: proc(t: ^Type, seen: []u32, mark: u32, out: ^[dynamic]string) {
		t := t
		if t == nil do return
		if t.kind == .Variant do t = parent_of(t)
		if !is_interned(t) || seen[t.canon_id - 1] == mark do return
		seen[t.canon_id - 1] = mark
		ct := g.ctype_of[t.canon_id - 1]
		if ct == nil do ct = g.ctypes[type_key(t)] or_else nil
		if ct == nil do return
		end := 0
		for end < len(ct.name) && ct.name[end] != ' ' do end += 1
		append(out, ct.name[:end])
		if ct.heap do return
		for arg in t.args do add(arg, seen, mark, out)
		for member in type_members(t) do add(member, seen, mark, out)
	}
	for id in g.reached[cut.reached[0]:cut.reached[1]] do add(g.interned[id - 1], seen, mark, &out)
	return out[:]
}

// `sloppy test --only text`: the tests with this in their names.
test_filter: string

// `sloppy test --counters` and `--bench`: a test program with runtime/counters.c in it, which no other program has. See emit_test_main.
test_counters: bool
test_bench: bool
// Whether this test program is for `--bench` or `--counters`, which measure the program as it ships.
test_measures :: proc() -> bool {return test_bench || test_counters}

// `sloppy test --repeat N`, which the program is built for when N is more than 1, and told N when it runs. See emit_repeat_runtime.
test_repeat: int
COUNTERS_H :: #load("../runtime/counters.h", string)
COUNTERS_C :: #load("../runtime/counters.c", string)
SNAPSHOT_C :: #load("../runtime/snapshot.c", string)

// One of the runtime's or a library's headers, which `-I` finds in the cache, named first. A file of the same name in the program's directory would be
// found before it, through the `-iquote` that's there for the program's own headers, so then it's included as `<...>`, which `-iquote` isn't for.
// The same for `sloppy.c`, which a one-file release build includes.
runtime_include :: proc(out: ^strings.Builder, name: string) {
	strings.write_string(out, runtime_include_line(name))
}

runtime_include_line :: proc(name: string) -> string {
	return path_exists(tprintf("%s/%s", root_package_dir(), name)) ? tprintf("#include <%s>\n", name) : tprintf("#include \"%s\"\n", name)
}

generate_pass :: proc(file: ^Source_File, mode: Generate_Mode, tasks: bool) -> string {
	if ir_only_build {
		fmt.eprintln("IR-only build: attempted to generate C")
		os.exit(1)
	}
	before := enter_phase(.Generate)
	defer enter_phase(before)
	c.generating = true
	defer c.generating = false
	g = Gen {
		tasks = tasks,
		testing = mode == .Tests || mode == .Check_Tests,
		no_text = mode == .Check || mode == .Check_Tests,
		asked_in_a_build = mode == .Rules,
	}
	gen_fn_start(file)
	if lab_enabled && mode == .Program && !debug_lines && !test_cover {
		size := c_split_size()
		g.lab_split_size = size > 0 ? size : SPLIT_BYTES
		// These wide arrays grow together on large programs. Reserve
		// address space for roughly one body per declaration. A sparse
		// build touches only the pages it actually publishes.
		when ODIN_OS == .Linux {
			if context.allocator.procedure == bump_allocator(nil).procedure {
				n := 0
				for pkg in c.packages do if pkg.ast != nil do n += len(pkg.ast.fns)
				if n >= 1024 {
					non_zero_reserve(&g.lab, n + n / 8)
					non_zero_reserve(&g.cuts, n + n / 4)
				}
			}
		}
	}
	if lab_enabled && mode == .Program && !g.no_text {
		g.lab_keeping = lab_keep_start()
		if lab_keep == .Reuse && !lab_gaps do g.lab_saving = lab_saving_start(lab_kept_path, lab_saving_settings())
	}
	if lab_enabled && mode == .Rules do g.lab_split_size = 1 // compile always splits these, even with only one code bucket
	g.types = strings.builder_make()
	g.protos = strings.builder_make()
	g.funcs = strings.builder_make()
	g.traces = strings.builder_make()
	g.trace_protos = strings.builder_make()
	g.cycle_types = strings.builder_make()
	g.debug_types = strings.builder_make()
	g.debug_functions = strings.builder_make()
	g.debug_typedefs = strings.builder_make()

	main_body := strings.builder_make()
	drain :: proc(file: ^Source_File, mode: Generate_Mode) {
		checking := mode == .Check || mode == .Check_Tests
		// Each function leaves its frame stack empty and its locals out of scope. Reuse the space.
		scratch := Fn_Ctx{b = strings.builder_make()}
		for {
			if len(g.work) == 0 && len(g.let_work) == 0 {
				// What a `dispatch` calls for the tables made so far can reach more, until it reaches nothing new.
				if !cover_dispatches() do break
				if len(g.work) == 0 && len(g.let_work) == 0 do continue
			}
			// Only `check` walks past this point. Even without text a build must restart here:
			// the next function might reach a mark it wouldn't see with this pass's marks in effect.
			if g.needs_tasks && !g.tasks && !checking {
				g.stopped_for_tasks = true
				return
			}
			// Finish discovery without writing more bodies, switching only between work items.
			if mode == .Program && g.retry_known do g.no_text = true
			if len(g.work) == 0 {
				emit_let_start(pop(&g.let_work))
				continue
			}
			inst := pop(&g.work)
			emit_instance(inst, &scratch)
			end := strings.builder_len(g.funcs)
			if !g.no_text && (len(g.cuts) == 0 || g.cuts[len(g.cuts)-1].end < end) {
				if g.lab_split_size > 0 && !inst.f.decl.is_fixture && !inst.f.decl.is_extern {
					g.lab_forwards.targets[inst.name] = {inst, len(g.cuts)}
				}
				append(&g.cuts, Cut{reached = {g.reached_from, len(g.reached)}, end = end, name = inst.name})
			}
		}
		write_dispatches()
		gf.file = file
		say_gen_errors()
	}
	switch mode {
	case .Program:
		emit_program_main(file, &main_body)
	case .Tests, .Check_Tests:
		emit_test_main(file, &main_body)
		if since_everything do since_roots()
	case .Rules:
		emit_rules_main(&main_body)
	case .Check:
		emit_program_main(file, &main_body)
		drain(file, mode)
		if program_has_errors(file) || len(c.user_ast.tests) == 0 {
			start_lets()
			return ""
		}
		emit_test_main(file, &main_body)
	}
	drain(file, mode)
	if g.stopped_for_tasks do return ""
	starting := start_lets()
	if g.no_text do return ""
	// The last item can itself have made another pass necessary. Keep the diagnostics above but skip assembly.
	if mode == .Program && (g.retry_known || retry_for_tasks(file)) do return ""

	out := strings.builder_make()
	// Before any header, as `sloppy_pg.h` waits differently in a program with tasks.
	if g.tasks do strings.write_string(&out, "#define SLOPPY_USES_TASKS\n")
	if c.sqlite_decimal do strings.write_string(&out, "#define SL_SQLITE_DECIMAL\n") // see sl_sqlite_open
	if c.libraries_imported["notify"] do strings.write_string(&out, "#define SLOPPY_USES_NOTIFY\n") // what only `import std/notify` calls, at the end of each engine's header
	strings.write_string(&out, "#include <math.h>\n#include <stdio.h>\n#include <stdlib.h>\n#include <string.h>\n")
	runtime_include(&out, "sloppy.h")
	if g.uses_decimal do runtime_include(&out, "sl_decimal.h")
	// The program's own headers are found through `-iquote`, which the build names its directory with, and which `#include "..."` looks in before the
	// runtime's and the libraries' headers, so a `tasks.h` of its own is its own. A package's is named by its path from there, since each might have a
	// `util.h`. One that isn't beside it is the system's, or one a `-I` finds.
	written := make(map[string]bool, context.temp_allocator)
	// What SQL's engines share goes after the engines' own, as it calls whichever the program has. The program's own come first.
	packages := make([dynamic]^Package, context.temp_allocator)
	append(&packages, c.root)
	for pkg in c.packages do if pkg != c.sql_pkg && pkg != c.root do append(&packages, pkg)
	if c.sql_pkg != nil do append(&packages, c.sql_pkg)
	for pkg in packages {
		if pkg.lib != nil do continue
		ast := pkg == c.root ? c.user_ast : pkg.ast
		dir := pkg == c.root ? root_package_dir() : pkg.dir
		for header in ast.includes {
			text := header
			if local := tprintf("%s/%s", dir, header); pkg != c.root && !filepath.is_abs(header) && path_exists(local) {
				whole, _ := filepath.clean(local, context.temp_allocator)
				text, _ = filepath.rel(root_package_dir(), whole, context.temp_allocator)
			}
			if text in written do continue
			written[strings.clone(text)] = true
			sbprintf(&out, "#include \"%s\"\n", text)
		}
	}
	for lib in c.libraries {
		if !program_reaches_library(lib.lib) do continue
		// `sloppy.h` is above already, and a library's extern block can name it, as `json`'s does for what its reader of a `Value` adds to the prelude's.
		for header in lib.ast.includes do if header != "sloppy.h" do runtime_include(&out, header)
	}
	// `main` is written before what it reaches is, so what it calls as it ends is a macro, defined here, where what was reached is known.
	strings.write_string(&out, "#define SL_LIBRARY_ENDS() do {")
	for lib in c.libraries {
		if lib.lib.at_end != "" && program_reaches_library(lib.lib) do sbprintf(&out, " extern void %s(void); %s();", lib.lib.at_end, lib.lib.at_end)
	}
	strings.write_string(&out, " } while (0)\n")
	if g.tasks {
		runtime_include(&out, "tasks.h")
		strings.write_string(&out, "#define sl_panic sl_panic_soft\n#define sl_panic_string sl_panic_string_soft\n")
	}
	// Here and not with what uses them, as what's after this is hidden when the C is split into files, and what's declared in a system header has to stay visible.
	if mode == .Rules || program_limited do strings.write_string(&out, LIMITS_INCLUDES)
	if mode == .Tests && test_cover do strings.write_string(&out, "#include <fcntl.h>\n#include <fnmatch.h>\n#include <sys/mman.h>\n#include <unistd.h>\n")
	// MACHINE_TESTS's, which a program big enough to be split would otherwise declare hidden, and then not link to the C library's.
	if mode == .Tests && machine do strings.write_string(&out, "#include <time.h>\n#include <unistd.h>\n")
	if mode == .Tests && (test_counters || test_bench) do strings.write_string(&out, COUNTERS_H)
	// WASI has no signals, sockets or other processes, and its test `main` asks whatever runs it for what those are for.
	// With the includes, as what's after them is hidden when the C is split into files, and each file that uses these has its own.
	if g.cut_used do strings.write_string(&out, CUT_C)
	if g.test_includes do strings.write_string(&out, "#include <errno.h>\n#include <fcntl.h>\n#include <limits.h>\n#include <time.h>\n#include <unistd.h>\n#ifndef __wasi__\n#include <signal.h>\n#include <sys/mman.h>\n#include <sys/socket.h>\n#include <sys/un.h>\n#include <sys/wait.h>\n#endif\n")
	strings.write_string(&out, "\n")
	layout := C_Layout{includes_end = strings.builder_len(out), entry = g.entry, lab = len(g.lab) > 0}
	main_apart := false
	if len(g.lab) > 0 {
		g.lab_in_bridges = true
		lab_bridges(&g, &out, &layout)
		lab_prune_tables()
		lab_commit_builtins(&g, &layout)
		lab_con_callers(&g)
		if mode == .Program do main_apart = lab_write_main(&main_body, starting)
	}
	// Leave room after the functions for the tail, so appending it doesn't copy the whole program again.
	size := strings.builder_len(out) + strings.builder_len(g.debug_typedefs) + strings.builder_len(g.types) + strings.builder_len(g.protos) + strings.builder_len(g.funcs)
	non_zero_reserve(&out.buf, size + size / 8)
	strings.write_string(&out, strings.to_string(g.debug_typedefs))
	strings.write_string(&out, order_types(strings.to_string(g.types)))
	strings.write_string(&out, "\n")
	layout.protos = strings.builder_len(out)
	strings.write_string(&out, strings.to_string(g.protos))
	settle_unasked()
	for inst in g.folded {
		for i in 0 ..< uint(64) do if inst.says & (1 << i) != 0 do sbprintf(&out, "enum {{ %s_given%d = %d }};\n", inst.name, i, inst.given & (1 << i) != 0 ? 1 : 0)
	}
	strings.write_string(&out, "\n")
	layout.funcs = strings.builder_len(out)
	if len(g.lab_forwards.omit) > 0 {
		lab_write_forwards(&out, strings.to_string(g.funcs), g.cuts[:], &g.lab_forwards)
	} else {
		strings.write_string(&out, debug_lines ? mark_helpers(strings.to_string(g.funcs), g.cuts[:]) : strings.to_string(g.funcs))
	}
	layout.tail = strings.builder_len(out)
	if len(g.lab_loads) + len(g.lab_variant_refs) + len(g.lab_makers) + len(g.lab_updates) + len(g.lab_walks) + len(layout.lab_lifetimes) + len(g.lab_tags) + len(g.lab_stores) > 0 do strings.write_string(&out, LAB_FIELD_ABI)
	if len(g.lab_callbacks) + len(g.lab_walks) > 0 || g.lab_ref_envs do strings.write_string(&out, LAB_CALLBACK_ABI)
	needs_seen := make([]u32, len(g.interned), context.temp_allocator)
	layout.deferred = g.lab_deferred
	layout.cuts = g.cuts
	for &cut, i in layout.cuts {
		// If no body lowered, split_c won't walk helper-to-helper edges
		// (e.g. a live list_copy calling list_new). Keep the cuts as roots.
		if g.lab_split_size > 0 && !layout.lab do cut.only_function = ""
		cut.end += layout.funcs
		cut.needs = needs_of(cut, needs_seen, u32(i) + 1)
	}
	c_layout = layout
	program_embeds = g.embeds
	lab_split := layout.lab && g.lab_split_size > 0 && layout.tail / g.lab_split_size >= 2
	// Only where something could close a cycle, so a program where nothing can has none of the collector.
	if g.has_roots && strings.builder_len(g.cycle_types) > 0 {
		if !lab_split do strings.write_string(&out, strings.to_string(g.trace_protos))
		strings.write_string(&out, "\n")
		if lab_split do lab_write_traces(&out)
		else do strings.write_string(&out, strings.to_string(g.traces))
		sbprintf(&out, "%sconst SlCycleType sl_cycle_types[] = {{\n%s}};\n\n", main_apart ? "" : "static ", strings.to_string(g.cycle_types))
		if !main_apart do strings.write_string(&out, "__attribute__((constructor)) static void sl_cycles_start(void) { sl_cycles_use(sl_cycle_types, sizeof sl_cycle_types / sizeof *sl_cycle_types); }\n\n")
	}
	if g.needs_shares do write_shares(&out, lab_split, main_apart)
	body := strings.to_string(main_body)
	body, _ = strings.replace(body, LETS_GO_HERE, starting, 1)
	if mode == .Tests {
		body, _ = strings.replace(body, ANY_GOES_HERE, g.any_used ? "#pragma GCC visibility push(default)\n" + ANY_C + "#pragma GCC visibility pop\n" : "", 1)
		body, _ = strings.replace(body, ANY_DEADLINE_GOES_HERE, g.any_used ? "    sl_any_deadline_ms = sl_timed_now() + limit_ms;\n" : "", 1)
		body, _ = strings.replace_all(body, SIM_TEST_GOES_HERE, g.any_used ? "sl_any_test" : "sl_sim_test")
	}
	if mode == .Tests && len(c.run_fixtures) > 0 do body, _ = strings.replace(body, FIXTURE_HASHES_GO_HERE, fixture_hashes(strings.to_string(out)), 1)
	if mode == .Tests && test_cover do test_cover_hashes = cover_hashes(strings.to_string(out))
	if mode == .Tests && test_since {
		since_slot_names = g.cover_taken
		// A test program needs each function's number only for what a host says it ran.
		if since_everything || len(c.run_fixtures) > 0 do since_hashes = function_hashes(strings.to_string(out))
		if len(c.run_fixtures) > 0 do body, _ = strings.replace(body, SINCE_NAMES_GO_HERE, since_names_table(), 1)
	}
	if debug_lines do write_debug_script(&out)
	strings.write_string(&out, extern_checks(lab_split && lab_forward_native_supported() && !debug_lines && mode == .Program))
	if !main_apart do strings.write_string(&out, body)
	if debug_lines {
		tail := mark_helpers(strings.clone(strings.to_string(out)[layout.tail:]), nil)
		resize(&out.buf, layout.tail)
		strings.write_string(&out, tail)
	}
	// A slip in one of this file's format strings shows up as `%!(...)`. Better a clear failure than confusing C errors.
	text := strings.to_string(out)
	for at := 0; at < len(text); at += 1 {
		next := strings.index_byte(text[at:], '%')
		if next < 0 do break
		at += next
		if !strings.has_prefix(text[at:], "%!(") do continue
		fmt.panicf("the code generator wrote a garbled format string, near:\n%s", text[max(at - 80, 0):min(at + 80, len(text))])
	}
	return text
}

// `sloppy test --machine`: what a test prints and its failure message go in a file while it runs, and come out as its message, on one line.
// A crash or an exit can end the whole run, which counts as failing, so that test's line is written on the way out.
MACHINE_TESTS :: `#include <time.h>
#include <unistd.h>
static FILE *sl_machine_out;
static FILE *sl_machine_capture;
static const char *sl_machine_name;
static struct timespec sl_machine_began;
static bool sl_machine_says_start; /* so that a report knows which test was running if the run ends during one */
static bool sl_machine_flaky; /* with --repeat, the test failed some of its runs and not all */

static void sl_machine_text(const char *text, size_t length) {
  for (size_t i = 0; i < length; i++) {
    switch (text[i]) {
    case '\t': fputs("\\t", sl_machine_out); break;
    case '\n': fputs("\\n", sl_machine_out); break;
    case '\r': fputs("\\r", sl_machine_out); break;
    case '\\': fputs("\\\\", sl_machine_out); break;
    default: fputc(text[i], sl_machine_out);
    }
  }
}

static void sl_machine_end(bool passed) {
  if (!sl_machine_name) return;
  fflush(stdout);
  fflush(stderr);
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  const long long ms = (long long)(now.tv_sec - sl_machine_began.tv_sec) * 1000 + (now.tv_nsec - sl_machine_began.tv_nsec) / 1000000;
  fprintf(sl_machine_out, "test\t%s\t", !passed ? (sl_machine_flaky ? "flaky" : "fail") : sl_skip_reason ? "skip" : "pass");
  sl_machine_flaky = false;
  sl_machine_text(sl_machine_name, strlen(sl_machine_name));
  fprintf(sl_machine_out, "\t%lld\t", ms);
  if (!passed) {
    static char said[1 << 16];
    const ssize_t got = pread(fileno(sl_machine_capture), said, sizeof said, 0);
    size_t length = got > 0 ? (size_t)got : 0;
    while (length > 0 && (said[length - 1] == '\n' || said[length - 1] == ' ')) length--;
    sl_machine_text(said, length);
  } else if (sl_skip_reason) {
    sl_machine_text(sl_skip_reason, strlen(sl_skip_reason));
    free(sl_skip_reason);
    sl_skip_reason = NULL;
  }
  fputc('\n', sl_machine_out);
  fflush(sl_machine_out);
  sl_machine_name = NULL;
}

static void sl_machine_on_exit(void) { sl_machine_end(false); }

static void sl_machine_start(void) {
  fflush(stdout);
  sl_machine_out = fdopen(dup(1), "w");
  sl_machine_capture = tmpfile();
  sl_machine_says_start = getenv("SLOPPY_TEST_STARTS") != NULL;
  if (!sl_machine_out || !sl_machine_capture) { fprintf(stderr, "sloppy test: can't keep what tests print\n"); exit(1); }
  setvbuf(stdout, NULL, _IONBF, 0); /* so what a test prints and what it says on failing stay in order */
  dup2(fileno(sl_machine_capture), 1);
  dup2(fileno(sl_machine_capture), 2);
  atexit(sl_machine_on_exit);
}

static void sl_machine_begin(const char *name, const char *file, int line) {
  fflush(stdout);
  fflush(stderr);
  if (sl_machine_says_start) {
    fputs("start\t", sl_machine_out);
    sl_machine_text(name, strlen(name));
    fputc('\t', sl_machine_out);
    sl_machine_text(file, strlen(file));
    fprintf(sl_machine_out, "\t%d\n", line);
    fflush(sl_machine_out);
  }
  ftruncate(fileno(sl_machine_capture), 0);
  lseek(fileno(sl_machine_capture), 0, SEEK_SET);
  sl_machine_name = name;
  clock_gettime(CLOCK_MONOTONIC, &sl_machine_began);
}

`

// What a fixture is when it's running: a task of its own, parked at `provide` until the test that made it is over. A fixture that isn't reached has none of this.
FIXTURE_TYPE :: `typedef struct SlFixture {
  struct SlFixture *previous; /* the one that was ready before it, so they end the other way around */
  SlChan *ready, *finish;
  SlScope *scope;
  const char *name;
  void (*drop)(void);
  SlString *panic;
  char *skip;
  bool started, said_ready, has_value;
  bool tasks_panicked; /* one of the tasks of the scope it provides from panicked, while the test had it or as that scope ended */
  bool failed; /* and so the test has, or that scope didn't end in time */
} SlFixture;
`

FIXTURE_DECLARATIONS :: `static SlFixture *sl_fixtures_ready;
static void sl_fixture_start(SlFixture *f, const char *name, SlClosure *task, void (*drop)(void));
static void sl_fixture_ready(SlFixture *f, bool has_value);
static void sl_fixture_provide(SlFixture *f);
static void sl_fixture_hold(SlFixture *f);
static bool sl_fixture_returned(SlFixture *f);
static void sl_fixture_wait(SlFixture *f);
static bool sl_fixtures_ended(bool passed);
`

FIXTURE_RUNTIME :: `static void sl_fixture_drop_channel(SlObj *o) {
  char left;
  while (sl_chan_pop((SlChan *)o, &left)) {}
}

static void sl_fixture_start(SlFixture *f, const char *name, SlClosure *task, void (*drop)(void)) {
  f->started = true;
  f->name = name;
  f->drop = drop;
  f->ready = sl_chan_new(1, 1, sl_fixture_drop_channel);
  f->finish = sl_chan_new(1, 1, sl_fixture_drop_channel);
  f->scope = sl_scope_new();
  sl_scope_spawn(f->scope, task);
}

static void sl_fixture_ready(SlFixture *f, bool has_value) {
  f->said_ready = true;
  f->has_value = has_value;
  f->previous = sl_fixtures_ready;
  sl_fixtures_ready = f;
  sl_chan_close(f->ready);
}

/* Parks until the test that made it is over, and being cancelled comes out of this too. */
static void sl_fixture_provide(SlFixture *f) {
  char nothing;
  sl_fixture_ready(f, true);
  sl_chan_recv(f->finish, &nothing);
}

/* provide as the last statement of a scope: the same, but a panic among that scope's tasks doesn't end it while the test is still using what it gave. That panic
 * comes out at the scope's end, and fails the test. */
static void sl_fixture_hold(SlFixture *f) {
  char nothing;
  sl_fixture_ready(f, true);
  SlDefer held = sl_defer_begin();
  sl_chan_recv(f->finish, &nothing);
  sl_defer_end(held);
  if (sl_task_interrupted()) f->tasks_panicked = true;
}

/* Once its function has returned: whether what it returned is what it gives, because it ended without saying provide. */
static bool sl_fixture_returned(SlFixture *f) {
  if (sl_unwinding == SL_UNWIND_PANIC) {
    SlString *why = sl_take_panic();
    if (f->said_ready && f->tasks_panicked) {
      fprintf(stderr, "a task of the fixture %s panicked, so the test failed: %.*s\n", f->name, (int)why->len, why->bytes);
      f->failed = true;
      sl_release(why);
    } else if (f->said_ready) {
      fprintf(stderr, "the fixture %s panicked while ending, which doesn't change how the test went: %.*s\n", f->name, (int)why->len, why->bytes);
      sl_release(why);
    } else {
      f->panic = why;
      sl_fixture_ready(f, false);
    }
    return false;
  }
  if (sl_unwinding) {
    if (!f->said_ready) sl_fixture_ready(f, false);
    return false;
  }
  return !f->said_ready;
}

static void sl_fixture_wait(SlFixture *f) {
  char nothing;
  sl_chan_recv(f->ready, &nothing);
  if (f->panic) {
    sl_retain(f->panic);
    sl_panic_string_soft(f->name, f->panic);
  }
  if (f->skip) {
    free(sl_skip_reason);
    sl_skip_reason = strdup(f->skip);
  }
}

/* After each test, whichever way it went, the last to be ready going first, as it may be using the others. */
static bool sl_fixtures_ended(bool passed) {
  if (!sl_fixtures_ready) return passed;
  SlDefer held = sl_defer_begin();
  while (sl_fixtures_ready) {
    SlFixture *f = sl_fixtures_ready;
    sl_fixtures_ready = f->previous;
    f->scope->owner = sl_current_task();
    sl_chan_close(f->finish);
    sl_scope_end(f->scope, false);
    if (f->has_value) f->drop();
    sl_release(f->ready);
    sl_release(f->finish);
    sl_release(f->scope);
    if (f->panic) sl_release(f->panic);
    if (f->failed) passed = false;
    free(f->skip);
    *f = (SlFixture){0};
  }
  sl_defer_end(held);
  return passed;
}

`

// What a fixture for the whole run needs in the program: asking the broker, and being the host. This waits on the socket, as a test has nothing else to do while it does.
RUN_FIXTURE_TYPE :: `typedef struct SlAsked { struct SlAsked *next; char *key; char *line; } SlAsked;
`

RUN_FIXTURE_DECLARATIONS :: `static SlAsked *sl_asked;
static char *sl_fixture_self;
static const char *const *sl_fixture_hashes; /* each key, then its hash, and only under --watch */
static bool sl_host_said;
static bool sl_host_skipped;
static bool sl_host_tasks_panicked; /* one of the tasks of the scope it provides from panicked, while tests had it or as that scope ended */
static bool sl_host_failed; /* and so the run has, or the scope it provides from didn't end in time */
static int sl_fixture_ask(SlString *key, SlString **said);
static void sl_host_say(const char *word, const char *text, size_t length);
static void sl_host_wait(void);
static int sl_host_finished(SlString *error);
`

RUN_FIXTURE_RUNTIME :: `#ifdef __wasi__
/* As WebAssembly there's no socket and no other process. Whatever runs this module is the broker: it answers sloppy.fixture, having started the host as
 * another instance of the module, hears what a host provides through sloppy.tell, and says through sloppy.over when the run has ended. */
__attribute__((import_module("sloppy"), import_name("fixture"))) int sl_js_fixture(const char *key, char *line, int room);
__attribute__((import_module("sloppy"), import_name("tell"))) void sl_js_tell(const char *text, int length);
__attribute__((import_module("sloppy"), import_name("over"))) int sl_js_over(void);

/* It writes as much of the line as there's room for, and says how long the line is. */
static char *sl_broker_answer(const char *key) {
  int room = 4096;
  char *line = malloc((size_t)room);
  int length = sl_js_fixture(key, line, room - 1);
  if (length >= room) {
    room = length + 1;
    line = realloc(line, (size_t)room);
    length = sl_js_fixture(key, line, room - 1);
  }
  line[length] = 0;
  return line;
}
#else
static void sl_write_all(int fd, const char *text, size_t length) {
  while (length > 0) {
    ssize_t wrote = write(fd, text, length);
    if (wrote < 0 && errno == EINTR) continue;
    if (wrote <= 0) return;
    text += wrote;
    length -= (size_t)wrote;
  }
}

static char *sl_broker_answer(const char *key) {
  const char *where = getenv("SLOPPY_TEST_BROKER");
  if (!where) return strdup("err\tnothing is keeping fixtures for this run, as it's only started by sloppy test\n");
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  struct sockaddr_un address = {0};
  address.sun_family = AF_UNIX;
  strncpy(address.sun_path, where, sizeof address.sun_path - 1);
  if (fd < 0 || connect(fd, (struct sockaddr *)&address, sizeof address) != 0) return strdup("err\tthe fixtures for this run can't be reached\n");
  char *here = getcwd(NULL, 0);
  const char *hash = "";
  for (const char *const *at = sl_fixture_hashes; at && *at; at += 2) if (strcmp(*at, key) == 0) hash = at[1];
  size_t size = strlen(key) + strlen(sl_fixture_self) + strlen(here) + strlen(hash) + 16;
  char *ask = malloc(size);
  sl_write_all(fd, ask, (size_t)snprintf(ask, size, "use\t%s\t%s\t%s\t%s\n", key, sl_fixture_self, here, hash));
  free(ask);
  free(here);
  size_t have = 0, room = 4096;
  char *line = malloc(room);
  for (;;) {
    if (have + 1 >= room) line = realloc(line, room *= 2);
    ssize_t got = read(fd, line + have, room - have - 1);
    if (got < 0 && errno == EINTR) continue;
    if (got <= 0) break;
    have += (size_t)got;
    if (memchr(line, '\n', have)) break;
  }
  close(fd);
  line[have] = 0;
  return line;
}
#endif

/* The answer's text, undoing what the host did so that it would fit on one line. */
static SlString *sl_answer_text(const char *from) {
  size_t length = strcspn(from, "\n");
  char *text = malloc(length + 1);
  size_t out = 0;
  for (size_t i = 0; i < length; i++) {
    if (from[i] == '\\' && i + 1 < length) {
      i++;
      text[out++] = from[i] == 'n' ? '\n' : from[i] == 'r' ? '\r' : from[i] == 't' ? '\t' : from[i];
    } else {
      text[out++] = from[i];
    }
  }
  SlString *made = sl_string_copy(text, (int64_t)out);
  free(text);
  return made;
}

/* 0 with what it provided as JSON, or 1 with why not. */
static int sl_fixture_ask(SlString *key, SlString **said) {
  char *name = strndup(key->bytes, (size_t)key->len);
  SlAsked *asked = sl_asked;
  while (asked && strcmp(asked->key, name) != 0) asked = asked->next;
  if (asked) {
    free(name);
  } else {
    asked = malloc(sizeof *asked);
    asked->key = name;
    asked->line = sl_broker_answer(name);
    asked->next = sl_asked;
    sl_asked = asked;
  }
  char *tab = strchr(asked->line, '\t');
  *said = sl_answer_text(tab ? tab + 1 : asked->line);
  if (strncmp(asked->line, "ok\t", 3) == 0) return 0;
  if (strncmp(asked->line, "skip\t", 5) == 0) {
    free(sl_skip_reason);
    sl_skip_reason = strndup((*said)->bytes, (size_t)(*said)->len);
  } else if (strncmp(asked->line, "panic\t", 6) == 0) {
    sl_retain(*said);
    sl_panic_string_soft("a fixture for the whole run", *said);
  }
  return 1;
}

/* A word, then the text on one line. */
static void sl_host_say(const char *word, const char *text, size_t length) {
  char *line = malloc(length * 2 + 32);
  size_t out = (size_t)sprintf(line, "%s\t", word);
  for (size_t i = 0; i < length; i++) {
    char c = text[i];
    if (c == '\\' || c == '\n' || c == '\r' || c == '\t') {
      line[out++] = '\\';
      c = c == '\n' ? 'n' : c == '\r' ? 'r' : c == '\t' ? 't' : c;
    }
    line[out++] = c;
  }
  line[out++] = '\n';
#ifdef __wasi__
  sl_js_tell(line, (int)out);
#else
  sl_write_all(3, line, out);
#endif
  free(line);
  sl_host_said = true;
}

/* Until the broker closes its end, while the fixture's other tasks go on. As WebAssembly nothing can wait on a descriptor, so it's asked every so often. A panic
 * among those tasks ends it early: what it gave can't be used now, so the broker hears at once, fails the run, and under --watch sets it up again for the next. */
static void sl_host_waiting(void);
static void sl_host_wait(void) {
  sl_host_waiting();
  if (!sl_task_interrupted()) return;
  sl_host_tasks_panicked = true;
#ifndef __wasi__
  sl_host_say("failed", "", 0); /* as WebAssembly there's no watcher to tell, and the process's end says it */
#endif
}

#ifdef __wasi__
static void sl_host_waiting(void) {
  while (!sl_js_over() && !sl_unwinding) sl_sleep_ms(5);
}
#else
static void sl_host_waiting(void) {
  char drained[64];
  fcntl(0, F_SETFL, fcntl(0, F_GETFL) | O_NONBLOCK);
  sl_fd_register(0);
  for (;;) {
    ssize_t got = read(0, drained, sizeof drained);
    if (got == 0) break;
    if (got > 0) continue;
    if (errno == EINTR) continue;
    if (errno != EAGAIN && errno != EWOULDBLOCK) break;
    if (sl_fd_wait(0, false, 0) == SL_FD_CANCELLED) break;
  }
  sl_fd_forget(0);
}
#endif

/* What the host's process does once the fixture's function has returned. What it says about a failure is only heard if it hasn't already said what it provides. */
static int sl_host_finished(SlString *error) {
  if (sl_unwinding == SL_UNWIND_PANIC) {
    SlString *why = sl_take_panic();
    if (!sl_host_said) {
      sl_host_say("panic", why->bytes, (size_t)why->len);
    } else if (sl_host_tasks_panicked) {
      fprintf(stderr, "a task of a fixture for the whole run panicked, so the run failed: %.*s\n", (int)why->len, why->bytes);
      sl_host_failed = true;
    } else {
      fprintf(stderr, "a fixture for the whole run panicked while ending: %.*s\n", (int)why->len, why->bytes);
    }
    sl_release(why);
  } else if (error && !sl_host_said && sl_skip_reason && strlen(sl_skip_reason) == (size_t)error->len && memcmp(sl_skip_reason, error->bytes, (size_t)error->len) == 0) {
    /* A whole-run fixture it used was skipped, and its try passed that on: so is this one, as one for a test would be. */
    sl_host_skipped = true;
    sl_host_say("skip", error->bytes, (size_t)error->len);
  } else if (error && !sl_host_said) {
    sl_host_say("err", error->bytes, (size_t)error->len);
  } else if (error && !sl_host_skipped) {
    fprintf(stderr, "a fixture for the whole run failed while ending: %.*s\n", (int)error->len, error->bytes);
  }
  sl_tasks_finish();
  return sl_host_failed ? 3 : 0; /* HOST_FAILED in test_broker.odin, which fails the run */
}

`

// With `--no-skips`, what's skipped has failed, as something that has to run here didn't.
SKIP_CHECK :: `static bool sl_skip_checked(bool passed) {
  if (!sl_skip_reason) return passed;
  if (!getenv("SLOPPY_TEST_NO_SKIPS")) return true; /* one that a fixture skipped has failed its try, which is what skipping it looks like */
  fprintf(stderr, "skipped, which --no-skips makes a failure: %s\n", sl_skip_reason);
  free(sl_skip_reason);
  sl_skip_reason = NULL;
  return false;
}

`

// A test with a timeout runs in a child process of its own: it can't be stopped partway in the same process, and the tests after it still have to run.
TIMED_TEST_START :: `#else
static long long sl_timed_now(void) {
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  return (long long)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

static bool sl_timed_gone(pid_t child, int *status) {
  for (;;) {
    pid_t got = waitpid(child, status, WNOHANG);
    if (got == child) return true;
    if (got == 0) return false;
    if (errno != EINTR) { *status = 1; return true; }
  }
}

static void sl_timed_nap(void) {
  struct timespec pause = {0, 2000000};
  nanosleep(&pause, NULL);
}

static bool sl_timed_test(bool (*test)(void), long long limit_ms, const char *limit) {
  char *said = sl_said_page();
  said[0] = 0;
  fflush(stdout);
  fflush(stderr);
  pid_t child = fork();
  if (child < 0) { fprintf(stderr, "sloppy test: can't start this test: %s\n", strerror(errno)); return false; }
  if (child == 0) {
`

// What a skip says, which has to get back from a child a test runs in: memory the parent and its children share. A test with a timeout and each run of
// `--repeat` use it, the first inside the second, and the innermost writes last.
SAID_PAGE :: `#ifndef __wasi__
static char *sl_said_page(void) {
  static char *said;
  if (!said) said = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
  return said;
}
#endif
`

TIMED_TEST_WAIT :: `  long long began = sl_timed_now();
  int status = 0;
  while (!sl_timed_gone(child, &status)) {
    if (sl_timed_now() - began >= limit_ms) {
      fprintf(stderr, "this test took longer than its timeout of %s\n", limit);
      kill(child, SIGTERM);
      for (int i = 0; i < 1000 && !sl_timed_gone(child, &status); i++) {
        if (i == 999) kill(child, SIGKILL);
        sl_timed_nap();
      }
      while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
      return false;
    }
    sl_timed_nap();
  }
`

// WebAssembly has no fork. Whatever runs this module runs the test in another instance of it, started with `--timed` and the test (the same number
// in every instance), and gives up on that instance when its time is up. It returns 0 if the test passed, 1 if it failed, and 2 if it was still running.
TIMED_TEST_WASI :: `#ifdef __wasi__
__attribute__((import_module("sloppy"), import_name("timed"))) int sl_js_timed(int test, int limit_ms, char *said, int room);
__attribute__((import_module("sloppy"), import_name("tell"))) void sl_js_tell(const char *text, int length);

static bool sl_timed_test(bool (*test)(void), long long limit_ms, const char *limit) {
  char said[4096]; /* what a skip says, which has to get back from the other instance */
  said[0] = 0;
  fflush(stdout);
  fflush(stderr);
  int went = sl_js_timed((int)(uintptr_t)test, limit_ms > INT_MAX ? INT_MAX : (int)limit_ms, said, (int)sizeof said - 1);
  if (went == 2) fprintf(stderr, "this test took longer than its timeout of %s\n", limit);
`

// `sloppy test --repeat N`: each run of a test is a child of the test program, so a run that crashes or is killed is one failed run, and the next
// still starts. Each run asks for its fixtures again, so it gets new ones, and a fixture of the whole run is the broker's, as it is for every test.
// What a run prints goes to files of its own, and one run's is shown: the first that failed, or the first if none did.
@(private = "file")
emit_repeat_runtime :: proc(b: ^strings.Builder) {
	strings.write_string(b, REPEAT_TESTS_START)
	strings.write_string(b, "      sl_tasks_after_fork();\n")
	if machine do strings.write_string(b, "      sl_machine_name = NULL; /* this one's parent says how it went */\n")
	strings.write_string(b, "      bool passed = test();\n")
	if machine || g.test_skips do strings.write_string(b, "      if (sl_skip_reason) strncpy(said, sl_skip_reason, 4095);\n")
	// A run ends with `_exit`, which a program's own check for what's still alive never sees, nor LeakSanitizer's at exit. So each run is checked here, as the
	// whole run is at its end, and a leak fails that run: one that only happens sometimes is flaky.
	library_ends := strings.builder_make(context.temp_allocator)
	emit_library_ends(&library_ends)
	for line in strings.split_lines(strings.trim_right(strings.to_string(library_ends), "\n"), context.temp_allocator) do if line != "" do sbprintf(b, "    %s\n", line)
	strings.write_string(b, REPEAT_TESTS_LEAKS)
	strings.write_string(b, REPEAT_TESTS_WAIT)
	// A skip says why the test didn't run, which is only so if no run of it failed.
	if machine || g.test_skips do strings.write_string(b, "  if (said[0] && sl_repeat_failures == 0) sl_skip_reason = strdup(said);\n")
	// An editor gets the count with what the run said, where the console has it on the test's line.
	if machine do strings.write_string(b, "  if (sl_repeat_failures > 0) dprintf(2, \"failed %d of %d runs\\n\", sl_repeat_failures, sl_repeat_ran);\n")
	strings.write_string(b, REPEAT_TESTS_END)
}

REPEAT_TESTS_START :: `#ifdef SL_ASAN
int __lsan_do_recoverable_leak_check(void);
#endif
static int sl_repeats = 1;
static int sl_repeat_ran, sl_repeat_failures; /* of the test that ran last, which a skip can end early */

/* What a run printed, onto this process's descriptor. */
static void sl_repeat_copy(FILE *from, int to) {
  char block[8192];
  off_t at = 0;
  for (;;) {
    ssize_t got = pread(fileno(from), block, sizeof block, at);
    if (got < 0 && errno == EINTR) continue;
    if (got <= 0) return;
    at += got;
    for (ssize_t done = 0; done < got;) {
      ssize_t wrote = write(to, block + done, (size_t)(got - done));
      if (wrote < 0 && errno == EINTR) continue;
      if (wrote <= 0) return;
      done += wrote;
    }
  }
}

static bool sl_repeated(bool (*test)(void)) {
  char *said = sl_said_page();
  said[0] = 0;
  FILE *shown[2] = {NULL, NULL};
  sl_repeat_ran = sl_repeat_failures = 0;
  for (int run = 0; run < sl_repeats && !said[0]; run++, sl_repeat_ran++) {
    FILE *out[2] = {tmpfile(), tmpfile()};
    if (!out[0] || !out[1]) {
      fprintf(stderr, "sloppy test: can't keep what this test prints: %s\n", strerror(errno));
      return false;
    }
    fflush(stdout);
    fflush(stderr);
    pid_t child = fork();
    if (child < 0) {
      fprintf(stderr, "sloppy test: can't start this test: %s\n", strerror(errno));
      return false;
    }
    if (child == 0) {
      dup2(fileno(out[0]), 1);
      dup2(fileno(out[1]), 2);
`

REPEAT_TESTS_LEAKS :: `      if (getenv("SLOPPY_CHECK_LEAKS") && sl_live_objects() != 0) {
        sl_report_leaks();
        passed = false;
      }
#ifdef SL_ASAN
      if (__lsan_do_recoverable_leak_check()) passed = false;
#endif
`

REPEAT_TESTS_WAIT :: `      fflush(stdout);
      fflush(stderr);
      _exit(passed ? 0 : 1);
    }
    int status = 0;
    while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
    bool passed = WIFEXITED(status) && WEXITSTATUS(status) == 0;
    if (WIFSIGNALED(status)) {
      lseek(fileno(out[1]), 0, SEEK_END);
      dprintf(fileno(out[1]), "this run was ended by signal %d: %s\n", WTERMSIG(status), strsignal(WTERMSIG(status)));
    }
    if (!passed) sl_repeat_failures++;
    if (run == 0 || (!passed && sl_repeat_failures == 1)) {
      if (shown[0]) fclose(shown[0]), fclose(shown[1]);
      shown[0] = out[0], shown[1] = out[1];
    } else {
      fclose(out[0]), fclose(out[1]);
    }
  }
`

REPEAT_TESTS_END :: `  fflush(stdout);
  fflush(stderr);
  sl_repeat_copy(shown[0], 1);
  sl_repeat_copy(shown[1], 2);
  fclose(shown[0]), fclose(shown[1]);
  return sl_repeat_failures == 0;
}

/* Failed some of its runs, and not all, counting one that skipped as one that didn't fail. A test that a skip made a failure, with --no-skips, or that
 * never ran, as a scenario tagged @skip doesn't, failed none of them. */
static bool sl_repeat_flaky(bool passed) { return !passed && sl_repeat_failures > 0 && sl_repeat_failures < sl_repeat_ran; }

static void sl_repeat_said(const char *name, bool passed, int *failed, int *flaky) {
  if (passed) {
    printf("ok      %s (%d runs)\n", name, sl_repeat_ran);
  } else if (sl_repeat_flaky(passed)) {
    printf("FLAKY   %s (%d of %d runs failed)\n", name, sl_repeat_failures, sl_repeat_ran);
    (*flaky)++;
  } else {
    if (sl_repeat_failures > 0) printf("FAILED  %s (%d of %d runs failed)\n", name, sl_repeat_failures, sl_repeat_ran);
    else printf("FAILED  %s\n", name);
    (*failed)++;
  }
}

`

LEAK_CHECK :: `  if (getenv("SLOPPY_CHECK_LEAKS") && sl_live_objects() != 0) {
    sl_report_leaks();
    return 99;
  }
`

// What an imported library holds until the end, released before anything counts what's still alive.
@(private = "file")
emit_library_ends :: proc(b: ^strings.Builder) {
	for lib in c.libraries {
		if lib.lib.at_end != "" {
			strings.write_string(b, "  SL_LIBRARY_ENDS();\n")
			return
		}
	}
}

// `sloppy run --limited`: the program is kept from the network and from changing files, as a rule asked in a build is, and doesn't start
// where it can't be. It's how the compiler runs the function that makes a package from a file.
program_limited: bool

// And where the variable `MAPPER_READS_VARIABLE` names a file, each path the program looks at or reads is added to it, a line each and whole,
// so the compiler can tell when what it made is out of date. It's opened before the program is kept from writing, which leaves alone what's
// open already.
//
// Each line is what `stat` says of the path as it's about to be read, then a tab and the path: its size, modified and changed times to the
// nanosecond, inode and device, `-` where there's nothing, or `?` where it kept changing, as a file changed so lately that a change after
// the read could have the same times is waited for first. The compiler compares that with the path as it is once the program has ended,
// after hashing it, so a file saved while the program ran isn't kept as what it read: see `reads_as_they_are` in mapped.odin. What it
// can't follow is said with `!`: `!path` for a path too long for a line or with a line break in it, and `!start` for a process started,
// with a tab and the program when it's named with a `/`.
LIMITED_READS := #load("../runtime/sl_limited_reads.h", string)

// What a program's `main` failed with, after `error: `, as a server's log says an error (`whatFailed` in lib/http.slop): its type's name,
// as `nameOfValue` says it, then what `debug` writes of it, without the name that starts with, so its own `debug` or else its own text or
// its fields, a `Redacted` one as `***`, and what's held as an interface as that would be. A `url.Url` says no password. An `Error` and a
// primitive are said as they always were, without a name, which would say nothing `error: ` doesn't: `error: the file isn't there`.
@(private = "file")
failed_text :: proc(t: ^Type, b, value: string) -> string {
	if says_failed_as_text(t) do return interpolate_call(t, b, value)
	named := strings.builder_make(context.temp_allocator)
	failed_named(&named, t, value, "    ")
	return tprintf("{{\n    SlString *out = NULL;\n%s    SlBuilder shown;\n    sl_b_init(&shown);\n    %s\n    SlString *said = sl_b_finish(&shown);\n    sl_main_named(%s, out, said);\n    sl_release(said);\n    }}", strings.to_string(named), interpolate_call(t, "&shown", value, inside = true), b)
}

// Whether what `main` failed with is said as `${value}` says it, with no name: an `Error`, a primitive, or a union of only those.
@(private = "file")
says_failed_as_text :: proc(t: ^Type) -> bool {
	t := canon(t)
	if t.kind == .Set {
		for m in type_members(t) do if !says_failed_as_text(m) do return false
		return true
	}
	return t.kind == .Prim || t.kind == .Named && t.info == error_info
}

// C that sets `out` to the name `failed_text` puts first, as `value_named` does, or leaves it `NULL` for what has none.
@(private = "file")
failed_named :: proc(b: ^strings.Builder, t: ^Type, value, indent: string) {
	t := canon(t)
	if t.kind == .Set {
		sbprintf(b, "%sswitch (%s.tag) {{\n", indent, value)
		for m, i in type_members(t) {
			sbprintf(b, "%scase %d:\n", indent, i)
			failed_named(b, m, tprintf("%s.as.sl_m%d", value, i), tprintf("%s  ", indent))
			sbprintf(b, "%s  break;\n", indent)
		}
		sbprintf(b, "%s}}\n", indent)
		return
	}
	if says_failed_as_text(t) do return
	value_named(b, t, value, indent)
}

// The name `failed_text` puts first, then what `debug` wrote of the value, without the name if it starts with it as `debug` writes one,
// unqualified and without type arguments, followed by ` {`, `(` or nothing, and otherwise after `: `. As `sl_http_named` in lib/http.h.
MAIN_NAMED :: `static void sl_main_named(SlBuilder *b, SlString *name, SlString *text) {
  if (name) {
    const char *end = memchr(name->bytes, '<', (size_t)name->len), *bare;
    if (!end) end = name->bytes + name->len;
    for (bare = end; bare > name->bytes && bare[-1] != '.';) bare--;
    const size_t n = (size_t)(end - bare);
    sl_b_string(b, name);
    if ((size_t)text->len >= n && memcmp(text->bytes, bare, n) == 0 && ((size_t)text->len == n || text->bytes[n] == ' ' || text->bytes[n] == '(')) {
      sl_b_bytes(b, text->bytes + n, text->len - (int64_t)n);
      return;
    }
    sl_b_text(b, ": ");
  }
  sl_b_string(b, text);
}

`

@(private = "file")
emit_program_main :: proc(file: ^Source_File, b: ^strings.Builder) {
	f, ok := c.root.fns["main"]
	if !ok || f.decl.body == nil || f.owner != nil {
		report(file, Pos{0, 1, 1}, 1, "this program needs a `fn main()` to run", "`sloppy check` only checks it, and `sloppy test` runs its tests.")
		return
	}
	reached := len(g.reached)
	inst := instance(f, nil, nil)
	g.entry = inst.name
	defer g.lab_main = {inst, {reached, len(g.reached)}}
	ret := canon(inst.ret)
	if program_limited {
		strings.write_string(b, RULES_LIMITS)
		strings.write_string(b, LIMITED_READS)
	}
	if ret.kind == .Named && ret.info == result_info && !says_failed_as_text(ret.args[1]) do strings.write_string(b, MAIN_NAMED)
	strings.write_string(b, "int main(int argc, char **argv) {\n")
	if program_limited do strings.write_string(b, "  sl_limited_reads_start();\n  const char *unlimited = sl_rules_limited();\n  if (unlimited) {\n    fprintf(stderr, \"sloppy: --limited can't keep this program from the network and from changing files. %s\\n\", unlimited);\n    return 1;\n  }\n")
	strings.write_string(b, LETS_GO_HERE)
	args := ""
	if len(f.params) == 1 {
		list := ctype(f.params[0].type)
		sbprintf(b, "  sl_T%d *args = list_new_%d(argc);\n  for (int i = 1; i < argc; i++) list_push_%d(args, sl_string_copy_valid(argv[i], (int64_t)strlen(argv[i])));\n", list.id, list.id, list.id)
		args = "args" // the checker said if it's anything but a `List<string>`: see check_main_signature
	}
	if ret.kind == .Named && ret.info == result_info {
		ret_ct := ctype(ret)
		err := ctype(ret.args[1])
		shown := failed_text(ret.args[1], "&text", "result.as.v_f_Err.sl_p0")
		sbprintf(b, "  %s result = %s(%s);\n  if (result.tag != 0) {{\n    SlBuilder text;\n    sl_b_init(&text);\n    %s\n    SlString *s = sl_b_finish(&text);\n    fflush(stdout);%s\n    fprintf(stderr, \"error: %%.*s\\n\", (int)s->len, s->bytes);\n    sl_release(s);\n    %s\n    return 1;\n  }}\n  %s\n", ret_ct.name, inst.name, args, shown, g.tasks ? "\n    if (sl_unwinding) exit(101);" : "", release_of(err, "result.as.v_f_Err.sl_p0"), release_of(ctype(ret.args[0]), "result.as.v_f_Ok.sl_p0"))
	} else {
		ret_ct := ctype(ret)
		sbprintf(b, "  %s result = %s(%s);\n  %s\n", ret_ct.name, inst.name, args, release_of(ret_ct, "result"))
	}
	if g.tasks do strings.write_string(b, "  bool panicked = sl_tasks_finish();\n")
	emit_library_ends(b)
	strings.write_string(b, "  fflush(stdout);\n")
	strings.write_string(b, LEAK_CHECK)
	strings.write_string(b, g.tasks ? "  return panicked ? 101 : 0;\n}\n" : "  return 0;\n}\n")
}

// C's `main` among the functions, where IR can have its place, and not after them. It gives the runtime the tables that a constructor would.
@(private = "file")
lab_write_main :: proc(body: ^strings.Builder, starting: string) -> bool {
	inst := g.lab_main.inst
	if inst == nil || program_limited || debug_lines || g.lab_ref_runtime != .Shared do return false
	ends := make([dynamic]string, context.temp_allocator)
	for lib in c.libraries do if lib.lib.at_end != "" && program_reaches_library(lib.lib) do append(&ends, lib.lib.at_end)
	cycles := g.has_roots ? strings.count(strings.to_string(g.cycle_types), "\n") : 0
	memory := lab_con_main(&g, inst, starting != "", cycles, ends[:])
	if memory == nil do return false
	uses := cycles > 0 ? tprintf("  extern const SlCycleType sl_cycle_types[];\n  sl_cycles_use(sl_cycle_types, %d);\n", cycles) : ""
	if g.needs_shares do uses = tprintf("%s  extern const SlShareType sl_share_types[];\n  extern const int sl_share_count;\n  sl_shares_use(sl_share_types, sl_share_count);\n", uses)
	text, _ := strings.replace(strings.to_string(body^), LETS_GO_HERE, tprintf("%s%s", uses, starting), 1)
	start := strings.builder_len(g.funcs)
	if start > 0 && (len(g.cuts) == 0 || g.cuts[len(g.cuts)-1].end < start) do append(&g.cuts, Cut{reached = g.lab_main.reached, end = start, name = "before_main"})
	strings.write_string(&g.funcs, text)
	append(&g.cuts, Cut{reached = g.lab_main.reached, end = strings.builder_len(g.funcs), name = "main", only_function = "main", memory = memory})
	return true
}

@(private = "file")
emit_test_main :: proc(file: ^Source_File, b: ^strings.Builder) {
	// Every test program has tasks, whatever its tests do. A failed `assert`, a `snapshot` that differs or a panic in a function a test calls
	// then unwinds to the test and fails only that one, where without them it could only end the run. `generate_c` starts a test program
	// with them, so this only says so for `check`. A run that measures, with `--bench` or `--counters`, measures what the program ships with,
	// and has tasks only where that needs them, or a fixture, a `sim test` or a scenario does: there, a failure in a helper ends the run.
	if !test_measures() do g.needs_tasks = true
	if c.fixtures_used {
		g.needs_tasks = true
		g.test_skips = true
	}
	for d in c.user_ast.tests do g.needs_tasks = g.needs_tasks || d.is_sim || d.from_feature
	tag_skips := false
	for d in c.user_ast.tests do tag_skips = tag_skips || d.skipped != ""
	g.test_skips = g.test_skips || tag_skips
	names := make([dynamic]string)
	tests := make([dynamic]^Test_Decl)
	// All of them, whichever were asked for, as the choice is passed to the program when it runs: asking for others builds nothing.
	asked_for := 0
	for d in c.user_ast.tests {
		append(&tests, d)
		in_files := len(test_files) == 0
		for name in test_files do in_files = in_files || name == filepath.base(path_at(file, d.pos.offset))
		if in_files && strings.contains(d.name, test_filter) && tags_choose(d.tags) do asked_for += 1
	}
	if asked_for == 0 && (test_filter != "" || len(test_tags) + len(test_except_tags) > 0) {
		known := make(map[string]bool, context.temp_allocator)
		for d in c.user_ast.tests do for tag in d.tags do known[tag] = true
		message, help := nothing_chosen(known)
		report(file, Pos{0, 1, 1}, 1, message, help)
	}
	benches := make([dynamic]bool)
	for d in tests {
		name := aprintf("test_%d", content_id("test", d.name))
		append(&names, name)
		sbprintf(&g.protos, "static bool %s(void);\n", name)
		g.benched = false
		emit_test(d, name)
		append(&benches, g.benched)
		// Each test is a place to cut the C, as each function is, or a debug build's first file would hold all of them.
		append(&g.cuts, Cut{reached = {g.reached_from, len(g.reached)}, end = strings.builder_len(g.funcs), name = name})
	}
	// Only fixture hosts below can reach more code. Otherwise the rest is just the test runner.
	if g.no_text && len(c.run_fixtures) == 0 do return
	if machine || g.test_skips do strings.write_string(&g.protos, "static char *sl_skip_reason;\n")
	from_features := false
	for d in tests do from_features = from_features || d.from_feature
	if tag_skips do strings.write_string(b, "static bool sl_tag_skipped(const char *why) {\n  free(sl_skip_reason);\n  sl_skip_reason = strdup(why);\n  return true;\n}\n")
	if from_features {
		strings.write_string(&g.protos, "static const char *sl_step_at;\n")
		// A skip ends a test as a failure does, and isn't one.
		sbprintf(b, "static bool sl_step_said(bool passed) {{\n  if (!passed && sl_step_at%s) fprintf(stderr, \"%%s\\n\", sl_step_at);\n  sl_step_at = NULL;\n  return passed;\n}}\n", machine || g.test_skips ? " && !sl_skip_reason" : "")
	}
	test_call :: proc(name: string) -> string {
		ran := c.fixtures_used ? tprintf("sl_fixtures_ended(%s())", name) : tprintf("%s()", name)
		return g.tasks ? tprintf("%s & !sl_tasks_finish()", ran) : ran
	}
	if c.fixtures_used && g.tasks do ensure_fixture_runtime()
	for d in tests do g.test_includes = g.test_includes || d.timeout_ms > 0
	if len(c.run_fixtures) > 0 do g.test_includes = true
	if len(c.run_fixtures) > 0 && g.tasks {
		strings.write_string(&g.types, RUN_FIXTURE_TYPE)
		strings.write_string(&g.protos, RUN_FIXTURE_DECLARATIONS)
		strings.write_string(&g.funcs, RUN_FIXTURE_RUNTIME)
		append(&g.cuts, Cut{reached = {g.reached_from, len(g.reached)}, end = strings.builder_len(g.funcs), name = "sl_run_fixture_runtime"})
	}
	if machine do strings.write_string(b, MACHINE_TESTS)
	if g.test_skips do strings.write_string(b, SKIP_CHECK)
	// A `sim test` runs once per seed, and each run is the test plus its cleanup.
	seeded_call :: proc(d: ^Test_Decl, name: string) -> string {
		return d.is_sim && g.tasks ? tprintf("%s(%s_seed)", SIM_TEST_GOES_HERE, name) : test_call(name)
	}
	for d, i in tests {
		if d.is_sim && g.tasks do sbprintf(b, "static bool %s_seed(void) {{ return %s; }}\n", names[i], test_call(names[i]))
	}
	repeating := test_repeat > 1
	timed := false
	for d in tests do timed = timed || d.timeout_ms > 0
	if repeating || timed do strings.write_string(b, SAID_PAGE)
	any_timed := false
	for d, i in tests {
		if d.timeout_ms == 0 do continue
		if !any_timed {
			any_timed = true
			strings.write_string(b, TIMED_TEST_WASI)
			if g.test_skips do strings.write_string(b, "  if (said[0]) sl_skip_reason = strdup(said);\n")
			strings.write_string(b, "  return went == 0;\n}\n")
			strings.write_string(b, TIMED_TEST_START)
			if g.tasks do strings.write_string(b, "    sl_tasks_after_fork();\n")
			if machine do strings.write_string(b, "    sl_machine_name = NULL; /* this one's parent says how it went */\n")
			strings.write_string(b, ANY_DEADLINE_GOES_HERE + "    bool passed = test();\n")
			if g.test_skips do strings.write_string(b, "    if (sl_skip_reason) strncpy(said, sl_skip_reason, 4095);\n")
			strings.write_string(b, "    fflush(stdout);\n    fflush(stderr);\n    _exit(passed ? 0 : 1);\n  }\n")
			strings.write_string(b, TIMED_TEST_WAIT)
			if g.test_skips do strings.write_string(b, "  if (said[0]) sl_skip_reason = strdup(said);\n")
			strings.write_string(b, "  return WIFEXITED(status) && WEXITSTATUS(status) == 0;\n}\n#endif\n\n")
		}
		sbprintf(b, "static bool %s_limited(void) {{ return sl_snapshot_checked(%s); }}\n", names[i], seeded_call(d, names[i]))
	}
	// A panic ends the test it's in, and unwinds to here.
	// One whose snapshot differed where nothing looked, as when it was called through a function's value, has failed too.
	once_call :: proc(d: ^Test_Decl, name: string) -> string {
		call := tprintf("sl_snapshot_checked(%s)", seeded_call(d, name))
		if d.timeout_ms > 0 do call = tprintf("sl_timed_test(%s_limited, %d, %s)", name, d.timeout_ms, c_string(d.timeout_text))
		if d.from_feature do call = tprintf("sl_step_said(%s)", call)
		return call
	}
	if repeating {
		g.test_includes = true
		emit_repeat_runtime(b)
		for d, i in tests do sbprintf(b, "static bool %s_once(void) {{ return %s; }}\n", names[i], once_call(d, names[i]))
	}
	// `--only TEXT` and `--file NAME` choose tests, by name and by which of the package's files they're in, and `--shard 1/4` runs the second of every four of those,
	// for `sloppy test --jobs 4`.
	strings.write_string(b, TEST_CHOSEN)
	if test_cover do strings.write_string(b, TEST_COVER)
	if test_since && len(c.run_fixtures) > 0 do strings.write_string(b, SINCE_HOSTED)
	{
		// Every test program has this, as a call to `snapshot` can be in a function that's written after this, or behind a function's value.
		// As for the counters below: what it declares for the first time has to be visible to the linker.
		strings.write_string(b, "#pragma GCC visibility push(default)\n")
		strings.write_string(b, SNAPSHOT_C)
		strings.write_string(b, "#pragma GCC visibility pop\n")
		// And runtime/any.c, only once it's known that something reached calls `any`.
		strings.write_string(b, ANY_GOES_HERE)
	}

	counting := test_counters && !test_bench
	if test_counters || test_bench {
		code, _ := strings.replace(COUNTERS_C, "#include \"counters.h\"\n", "", 1)
		// The program's own C is hidden by now, and so would be what the system headers in this declare for the first time, which the linker then can't find
		// in libc. That's so when a library's C is compiled on its own, as with `import std/fetch`, and the program's file has fewer headers before it.
		strings.write_string(b, "#pragma GCC visibility push(default)\n")
		strings.write_string(b, code)
		strings.write_string(b, "#pragma GCC visibility pop\n")
		if counting do strings.write_string(b, "static bool sl_counters_test_ended(bool passed) { sl_counters_test_end(); return passed; }\n\n")
	}
	// Before the first test, and in a process for a fixture of the whole run. A `sim test` runs after, so these are made outside its clock and network.
	strings.write_string(b, "int main(int argc, char **argv) {\n")
	if test_cover do strings.write_string(b, "  sl_cover_start();\n")
	strings.write_string(b, LETS_GO_HERE + "  int failed = 0, ran = 0, chosen = 0, shard = 0, shards = 1;\n")
	if g.test_skips do strings.write_string(b, "  int skipped = 0;\n")
	strings.write_string(b, "  for (int i = 1; i + 1 < argc; i += 2) if (strcmp(argv[i], \"--shard\") == 0 && (sscanf(argv[i + 1], \"%d/%d\", &shard, &shards) != 2 || shards < 1 || shard < 0)) shard = 0, shards = 1;\n")
	if repeating do strings.write_string(b, "  int flaky = 0;\n  for (int i = 1; i + 1 < argc; i += 2) if (strcmp(argv[i], \"--repeat\") == 0 && atoi(argv[i + 1]) > 0) sl_repeats = atoi(argv[i + 1]);\n")
	if len(c.run_fixtures) > 0 {
		strings.write_string(b, "  static const char *const hashes[] = {" + FIXTURE_HASHES_GO_HERE + "NULL};\n  sl_fixture_hashes = hashes;\n")
		strings.write_string(b, "  sl_fixture_self = realpath(argv[0], NULL);\n  if (argc == 3 && strcmp(argv[1], \"--fixture\") == 0) {\n    bool hosted = false;\n    int failed = 0;\n")
		// A host ends as the tests do: what it failed with is released once it's been said, and so is what its libraries hold, before what's left is counted.
		for f in c.run_fixtures {
			host := instance(f.pkg.fns[strings.trim_prefix(f.name, "$fixture_use_")], nil, nil)
			ret := ctype(host.ret)
			sbprintf(b, "    if (strcmp(argv[2], %s) == 0) {{ %s r = %s(); failed = sl_host_finished(r.tag != 0 ? (SlString *)r.as.v_f_Err.sl_p0 : NULL); %s hosted = true;%s }}\n", c_string(f.decl.fixture_key), ret.name, host.name, release_of(ret, "r"), test_since ? tprintf(" sl_cover_hosted(argv[2], %s);", c_string(host.name)) : "")
		}
		strings.write_string(b, "    if (!hosted) {\n      fprintf(stderr, \"this program has no fixture %s\\n\", argv[2]);\n      return 1;\n    }\n")
		emit_library_ends(b)
		strings.write_string(b, LEAK_CHECK)
		strings.write_string(b, "    return failed;\n  }\n")
	}
	if any_timed {
		// The other instance, for one test with a timeout: its exit says how the test went, and nothing in it is counted here.
		strings.write_string(b, "#ifdef __wasi__\n  if (argc == 3 && strcmp(argv[1], \"--timed\") == 0) {\n    bool passed = ((bool (*)(void))(uintptr_t)strtoul(argv[2], NULL, 10))();\n")
		if g.test_skips do strings.write_string(b, "    if (sl_skip_reason) sl_js_tell(sl_skip_reason, (int)strlen(sl_skip_reason));\n")
		strings.write_string(b, "    fflush(stdout);\n    fflush(stderr);\n    return passed ? 0 : 1;\n  }\n#endif\n")
	}
	if machine do strings.write_string(b, "  sl_machine_start();\n")
	if machine && (test_counters || test_bench) do strings.write_string(b, "  sl_counters_out = sl_machine_out;\n  sl_counters_machine = true;\n")
	// What ran before the first test is what every test starts from.
	if test_cover do strings.write_string(b, "  for (int i = 1; i + 1 < argc; i += 2) if (strcmp(argv[i], \"--leave\") == 0) sl_cover_leave(argv[i + 1]);\n  sl_cover_dump(\"start\", \"\", true);\n")
	for d, i in tests {
		// `--bench` runs only what measures something.
		if test_bench && !benches[i] do continue
		call := repeating ? tprintf("sl_repeated(%s_once)", names[i]) : once_call(d, names[i])
		// A scenario tagged `@skip` is checked as any other, and said to be skipped rather than run.
		if d.skipped != "" do call = tprintf("sl_tag_skipped(%s)", c_string(d.skipped))
		if g.test_skips do call = tprintf("sl_skip_checked(%s)", call)
		// Counted from just before the test to just after, so what's said about it doesn't count.
		if counting do call = tprintf("(sl_counters_test_begin(), sl_counters_test_ended(%s))", call)
		count_skip := g.test_skips ? "if (passed && sl_skip_reason) skipped++; " : ""
		left := test_cover ? tprintf(" && !sl_cover_left(%s)", c_string(d.name)) : ""
		tags := len(d.tags) > 0 ? tprintf(" %s ", strings.join(d.tags, " ", context.temp_allocator)) : ""
		sbprintf(b, "  if (sl_test_chosen(argc, argv, %s, %s, %s)%s && chosen++ %% shards == shard) {{\n    ran++;\n", c_string(d.name), c_string(filepath.base(path_at(file, d.pos.offset))), c_string(tags), left)
		if test_counters || test_bench do sbprintf(b, "    sl_counters_test = %s;\n", c_string(d.name))
		{
			// Where its snapshots are kept, wherever the test program is run from.
			source := path_at(file, d.pos.offset)
			if whole, err := absolute_path(source, context.temp_allocator); err == nil do source = whole
			sbprintf(b, "    sl_test_source = %s;\n", c_string(source))
		}
		// A scenario tagged `@skip` never runs, and mustn't be said with the last test's runs.
		if repeating do strings.write_string(b, "    sl_repeat_ran = sl_repeat_failures = 0;\n")
		if test_cover do sbprintf(b, "    int failed_before = failed%s;\n", g.test_skips ? ", skipped_before = skipped" : "")
		if machine && repeating {
			sbprintf(b, "    sl_machine_begin(%s, %s, %d);\n    {{ bool passed = %s; %sbool was_flaky = sl_repeat_flaky(passed); sl_machine_flaky = was_flaky; sl_machine_end(passed); if (was_flaky) flaky++; else if (!passed) failed++; }}\n", c_string(d.name), c_string(path_at(file, d.pos.offset)), d.pos.line, call, count_skip)
		} else if machine {
			sbprintf(b, "    sl_machine_begin(%s, %s, %d);\n    {{ bool passed = %s; %ssl_machine_end(passed); if (!passed) failed++; }}\n", c_string(d.name), c_string(path_at(file, d.pos.offset)), d.pos.line, call, count_skip)
		} else if repeating {
			name := c_string(d.name)
			skip := g.test_skips ? tprintf("if (passed && sl_skip_reason) {{ printf(\"SKIP    %%s: %%s\\n\", %s, sl_skip_reason); free(sl_skip_reason); sl_skip_reason = NULL; skipped++; }} else ", name) : ""
			sbprintf(b, "    {{ bool passed = %s; %ssl_repeat_said(%s, passed, &failed, &flaky); }}\n    fflush(stdout);\n", call, skip, name)
		} else if g.test_skips {
			name := c_string(d.name)
			sbprintf(b, "    if (%s) {{ if (sl_skip_reason) {{ printf(\"SKIP    %%s: %%s\\n\", %s, sl_skip_reason); free(sl_skip_reason); sl_skip_reason = NULL; skipped++; }} else printf(\"ok      %%s\\n\", %s); }} else {{ printf(\"FAILED  %%s\\n\", %s); failed++; }}\n    fflush(stdout);\n", call, name, name, name)
		} else {
			// Flushed each time, or a test that hangs and gets killed takes the results of all the others with it.
			sbprintf(b, "    if (%s) {{ printf(\"ok      %%s\\n\", %s); }} else {{ printf(\"FAILED  %%s\\n\", %s); failed++; }}\n    fflush(stdout);\n", call, c_string(d.name), c_string(d.name))
		}
		if counting do strings.write_string(b, "    sl_counters_test_say();\n")
		// A `time.TestClock` holds the clock only for the test that made it, and a `program.stop()` applies only to the test that called it.
		if test_cover do sbprintf(b, "    sl_cover_dump(\"test\", %s, failed == failed_before%s);\n", c_string(d.name), g.test_skips ? " && skipped == skipped_before" : "")
		strings.write_string(b, g.tasks ? "    sl_clock_release();\n    sl_program_stop_release();\n  }\n" : "    sl_clock_release();\n  }\n")
	}
	// With `--repeat`, a test that failed some of its runs and not all is flaky, and counted apart from those that failed every time. The machine's
	// summary has that last, so what reads only the fields before it reads them as before.
	skipped := g.test_skips ? " - skipped" : ""
	if machine && repeating {
		sbprintf(b, "  fprintf(sl_machine_out, \"summary\\t%%d\\t%%d\\t1\\t0\\t%%d\\n\", ran - failed - flaky%s, failed, flaky);\n  fflush(sl_machine_out);\n", skipped)
	} else if machine {
		sbprintf(b, "  fprintf(sl_machine_out, \"summary\\t%%d\\t%%d\\t1\\t0\\n\", ran - failed%s, failed);\n  fflush(sl_machine_out);\n", skipped)
	} else if repeating {
		sbprintf(b, "  printf(\"%%d passed, %%d failed, %%d flaky\\n\", ran - failed - flaky%s, failed, flaky);\n  fflush(stdout);\n", skipped)
	} else {
		sbprintf(b, "  printf(\"%%d passed, %%d failed\\n\", ran - failed%s, failed);\n  fflush(stdout);\n", skipped)
	}
	emit_library_ends(b)
	strings.write_string(b, LEAK_CHECK)
	strings.write_string(b, repeating ? "  return failed || flaky ? 1 : 0;\n}\n" : "  return failed ? 1 : 0;\n}\n")
}

TEST_CHOSEN :: `/* Whether " NAME " is in a scenario's tags, which are written with a space before and after each. */
static bool sl_test_tagged(const char *tags, const char *name) {
  size_t length = strlen(name);
  for (const char *at = strstr(tags, name); at; at = strstr(at + 1, name)) {
    if (at > tags && at[-1] == ' ' && at[length] == ' ') return true;
  }
  return false;
}

static bool sl_test_chosen(int argc, char **argv, const char *name, const char *file, const char *tags) {
  bool files = false, in_one = false, tagged = false, has_tag = false;
  for (int i = 1; i + 1 < argc; i += 2) {
    if (strcmp(argv[i], "--only") == 0 && !strstr(name, argv[i + 1])) return false;
    if (strcmp(argv[i], "--file") == 0) {
      files = true;
      if (strcmp(argv[i + 1], file) == 0) in_one = true;
    }
    if (strcmp(argv[i], "--except-tag") == 0 && sl_test_tagged(tags, argv[i + 1])) return false;
    if (strcmp(argv[i], "--tag") == 0) {
      tagged = true;
      if (sl_test_tagged(tags, argv[i + 1])) has_tag = true;
    }
  }
  return (!files || in_one) && (!tagged || has_tag);
}

`

// A test program's fixtures for the whole run, each with a hash of the code it runs, so a watcher's broker can tell when one it keeps is out of date. The hash is over
// the C, as that's a function with everything that decides it, such as a schema's migrations, and it's only worked out for a watcher. Asking for a fixture only asks the
// broker, so what's done with the answer doesn't show that one depends on another, and that's said here.
FIXTURE_HASHES_GO_HERE :: "/*fixture hashes*/"

// Where `main` starts the top-level `let`s worked out at start, known only once everything's been generated. With none, it's empty.
LETS_GO_HERE :: "/*lets*/"

// Where runtime/any.c goes in a test program, and what runs a `sim test`'s seeds, which shrinks a failure if something reached calls `any`. Both are
// known only once everything's been generated, and a program that doesn't call it gets exactly what it would without them.
ANY_GOES_HERE :: "/*any*/"
SIM_TEST_GOES_HERE :: "/*sim test*/"
// And where a test with a timeout, in the process that's given it, says when that is, so shrinking stops in time to say what it found.
ANY_DEADLINE_GOES_HERE :: "/*any deadline*/"
ANY_C :: #load("../runtime/any.c", string)
CUT_C :: #load("../runtime/cut.c", string)

@(private = "file")
fixture_hashes :: proc(program: string) -> string {
	if watch_inputs_fd < 0 do return ""
	definitions := c_definitions(program)
	asks := make(map[string]string, context.temp_allocator)
	hosts := make(map[^Fn_Info]string, context.temp_allocator)
	for f in c.run_fixtures {
		hosts[f] = instance(f.pkg.fns[strings.trim_prefix(f.name, "$fixture_use_")], nil, nil).name
		if asked, ok := g.plain_instances[f]; ok do asks[asked.name] = hosts[f]
	}
	b := strings.builder_make()
	for f in c.run_fixtures do sbprintf(&b, "%s, \"%x\", ", c_string(f.decl.fixture_key), c_closure_hash(definitions, hosts[f], asks))
	return strings.to_string(b)
}

// For each function's coverage byte, a number that changes if the function does, or if anything it mentions that has no byte of its own does: a test would do the
// same again if that holds for every function it entered. A fixture of the whole run counts only as the request for it, as it runs elsewhere.
@(private = "file")
cover_hashes :: proc(program: string) -> []u64 {
	definitions := c_definitions(program)
	sums := make([]u64, COVER_SLOTS)
	for name, number in hashes_by_function(definitions, cover_functions) do sums[cover_functions[name]] += number
	return sums
}

// As `cover_hashes`, but a number for each function rather than each byte, without the line that sets its byte, as which byte it has can change
// with an edit elsewhere, and without where the repository is. For `--since`: what's written by someone and differs from the same program at another
// commit has changed. A function that's made for one someone wrote, as a query's or a rule's, has no number of its own here, as no report names it: it's
// part of every function that mentions it.
@(private = "file")
function_hashes :: proc(program: string) -> map[string]u64 {
	definitions := c_definitions(program)
	stripped := make(map[string]string, len(definitions))
	for name, text in definitions do stripped[name] = since_without_top(text)
	stops := make(map[string]int, len(g.cover_taken))
	for slot, name in g.cover_taken {
		if text, found := stripped[name]; found do stripped[name], _ = strings.replace(text, tprintf("sl_cover[%d] = 1;", slot), "", 1)
		if name not_in since_parts do stops[name] = slot
	}
	return hashes_by_function(stripped, stops)
}

// For each of `stops` that's in the program, a number that changes if its C does, or that of anything it mentions that isn't one of them. A fixture of the
// whole run counts as everything its host is made of, for the function that asks for it.
@(private = "file")
hashes_by_function :: proc(definitions: map[string]string, stops: map[string]int) -> map[string]u64 {
	asks := make(map[string]string, context.temp_allocator)
	for f in c.run_fixtures {
		host := instance(f.pkg.fns[strings.trim_prefix(f.name, "$fixture_use_")], nil, nil).name
		if asked, ok := g.plain_instances[f]; ok do asks[asked.name] = host
	}
	nodes := c_graph(definitions)
	for asked, host in asks do if node, found := nodes[asked]; found do node.more = c_closure_hash(definitions, host, asks)
	for name in stops do if node, found := nodes[name]; found do node.stop = true
	sums := make(map[string]u64, len(stops))
	asking := 0
	for name in stops {
		node := nodes[name] or_continue
		asking += 1
		sums[name] = c_graph_hash(node, asking)
	}
	return sums
}

since_instance :: proc(f: ^Fn_Info) {
	_ = instance(f, nil, nil)
}

// Whether the last pass made `f` for some types, which a generic function nothing calls never is.
since_was_made :: proc(f: ^Fn_Info) -> bool {
	if f in g.plain_instances do return true
	for _, inst in g.instances do if inst.f == f || inst.f.specialization != nil && inst.f.specialization.template == f do return true
	return false
}

// For a fixture of the whole run, whose host is a process of its own: each byte's function and its number from `function_hashes`, so the host can say by
// name what it ran, whichever package's program it's started from.
@(private = "file")
since_names_table :: proc() -> string {
	b := strings.builder_make()
	for slot, name in g.cover_taken do sbprintf(&b, "{{%d, %s, 0x%xull}}, ", slot, c_string(name), since_hashes[name])
	return strings.to_string(b)
}

@(private = "file")
emit_test :: proc(d: ^Test_Decl, name: string) {
	gf.current_depth = 0
	live_start()
	live := make(Live)
	// A new list each time and not the last one emptied: the last program's memory may be gone, as a test's or the language server's is after it.
	gf.test_loops = {analyzing = true, around = make([dynamic]^Stmt)}
	analyze_block(d.body, &live)
	gf.test_loops.analyzing = false
	ctx := Fn_Ctx {
		ret     = t_void,
		in_test = true,
		name    = name,
		debug   = debug_lines,
		test_name = d.name,
	}
	ctx.b = strings.builder_make()
	saved := gf.fc
	gf.fc = &ctx
	defer gf.fc = saved
	if gf.test_loops.asserted {
		ctx.failed = "sl_test_failed"
		w("bool sl_test_failed = false;")
	}
	push_frame()
	if d.from_feature {
		// Its tags and `@skip` change how it's called, and not what it does, so they're in its C too, for a watched run to see they changed. They're
		// a string, which is escaped, and never a comment, which what a tag holds could end.
		if len(d.tags) > 0 do w("(void)%s;", c_string(tprintf("%s%s", strings.join(d.tags, " ", context.temp_allocator), d.skipped != "" ? ", skipped" : "")))
		// Each statement of a scenario's test is a line of its `.feature` file, which a failure names: see `sl_step_said`.
		for s in d.body.stmts {
			text := gf.file.text[s.pos.offset:]
			if newline := strings.index_byte(text, '\n'); newline >= 0 do text = text[:newline]
			w("sl_step_at = %s;", c_string(tprintf("%s:%d: the scenario failed at `%s`", path_at(gf.file, s.pos.offset), s.pos.line, strings.trim_space(text))))
			emit_stmt(s)
			if gf.fc.cut {
				gf.fc.cut = false
				break
			}
		}
	} else {
		emit_block_stmts(d.body)
	}
	pop_frame()
	w("return %s;", ctx.failed != "" ? "!sl_test_failed" : "true")
	write_function(tprintf("static bool %s(void)", name), &ctx, d.pos)
}

// Where a value is in memory, as the C compiler lays out what was generated for it, for `sloppy loops`: see loops.odin. It's worked out from the
// choices `ctype` makes, after generating, and tests/loops checks it against the C compiler's own `sizeof` and `offsetof`.
Layout_Field :: struct {
	name:    string, // as the program calls it, or what the runtime keeps there, as `header`
	c_name:  string, // what `offsetof` takes, as `f_price` or `as.v_f_Some.p0`
	type:    string, // the program's name for its type, or what it is
	offset, size: int,
	pointer: bool, // it holds the address of something kept elsewhere
	variant: string, // for a union: whose field it is, as fields of different variants overlap
	holds:   bool, // it's a value held in place, such as a `Node?`, that can have an address in it
}

Type_Layout :: struct {
	name:     string, // the program's name for it
	c_name:   string, // the struct's name in C, as `T123`; empty for what isn't one, such as an `int` or a `string`
	object:   bool, // made on its own and reached through a pointer, as a record, a union and a list are, rather than held in place, as an `int?` is
	size, align: int, // `sizeof` and `_Alignof` of the struct: for an object, the object itself
	fields:   []Layout_Field,
	pointers: int, // how many of its fields hold an address, leaving out the header and a list's or map's own storage
	padding:  int, // bytes that hold nothing, between fields and at the end, with its largest variant
}

// How big a value of this C type is where it's held, and what it's aligned to.
@(private = "file")
value_size :: proc(ct: ^C_Type) -> (size, align: int) {
	if strings.has_suffix(ct.name, "*") do return 8, 8
	switch ct.name {
	case "int64_t", "uint64_t", "double": return 8, 8
	case "int32_t", "uint32_t", "float": return 4, 4
	case "int16_t", "uint16_t": return 2, 2
	case "int8_t", "uint8_t", "bool", "SlUnit": return 1, 1
	}
	t := ct.type
	if t == nil do return 8, 8
	if t.kind == .Set {
		body, body_align := 0, 1
		for m in type_members(t) {
			s, a := value_size(ctype(m))
			body, body_align = max(body, s), max(body_align, a)
		}
		return struct_size({{4, 4}, {align_up(body, body_align), body_align}})
	}
	if t.kind == .Named && t.info.kind == .Interface do return 16, 8
	if t.kind == .Named && is_by_value_union(t.info) {
		size, align, _ := by_value_layout(t)
		return size, align
	}
	return 8, 8
}

@(private = "file")
holds_address :: proc(ct: ^C_Type) -> bool {
	return strings.has_suffix(ct.name, "*") || ct.type != nil && ct.type.kind == .Named && ct.type.info.kind == .Interface
}

// Whether a value held in place, as an `Option` or a union of types is, can have an address in it.
@(private = "file")
address_inside :: proc(ct: ^C_Type) -> bool {
	t := ct.type
	if t == nil || holds_address(ct) do return false
	if t.kind == .Set {
		for m in type_members(t) {
			inner := ctype(m)
			if holds_address(inner) || address_inside(inner) do return true
		}
	}
	if t.kind == .Named && is_by_value_union(t.info) {
		for _, i in t.info.variants {
			for slot in variant_slots(t, i) do if holds_address(slot.ct) || address_inside(slot.ct) do return true
		}
	}
	return false
}

@(private = "file")
align_up :: proc(n, to: int) -> int {return (n + to - 1) / to * to}

// A struct of these sizes and alignments, in order, as C lays one out.
@(private = "file")
struct_size :: proc(parts: [][2]int) -> (size, align: int) {
	align = 1
	for p in parts {
		size = align_up(size, p[1]) + p[0]
		align = max(align, p[1])
	}
	return align_up(size, align), align
}

// The fields of one variant, as `write_union_body` makes its struct, placed from `at`, which is where the union of all of them starts.
@(private = "file")
place_slots :: proc(fields: ^[dynamic]Layout_Field, t: ^Type, index: int, at: int) -> (size, align: int) {
	variant := t.info.variants[index]
	offset := 0
	align = 1
	for slot, j in variant_slots(t, index) {
		s, a := value_size(slot.ct)
		offset = align_up(offset, a)
		name := j < len(variant.fields) ? variant.fields[j].name : (len(variant.payload) == 1 ? "value" : tprintf("value %d", j - len(variant.fields)))
		append(fields, Layout_Field{name, tprintf("as.%s.%s", c_variant(variant.name), slot.name), type_name(slot.type), at + offset, s, holds_address(slot.ct), variant.name, address_inside(slot.ct)})
		offset += s
		align = max(align, a)
	}
	return align_up(offset, align), align
}

// How big the union of a type's variants is, as `write_union_body` makes it.
@(private = "file")
variants_size :: proc(t: ^Type) -> (size, align: int) {
	align = 1
	for _, i in t.info.variants {
		scratch := make([dynamic]Layout_Field, context.temp_allocator)
		s, a := place_slots(&scratch, t, i, 0)
		size, align = max(size, s), max(align, a)
	}
	return align_up(size, align), align
}

// An `Option` or a `Result`: a tag of one byte, then the union of what its variants hold.
@(private = "file")
by_value_layout :: proc(t: ^Type) -> (size, align: int, fields: []Layout_Field) {
	out := make([dynamic]Layout_Field)
	append(&out, Layout_Field{"tag", "tag", "which variant it is", 0, 1, false, "", false})
	body, body_align := variants_size(t)
	if body == 0 do return 1, 1, out[:]
	for _, i in t.info.variants do place_slots(&out, t, i, align_up(1, body_align))
	size, align = struct_size({{1, 1}, {body, body_align}})
	return size, align, out[:]
}

// What a value of this type is in memory: an object's own layout, header and all, or what's held in place. It's only for a type the program's C has.
type_layout :: proc(type: ^Type) -> Type_Layout {
	ct := ctype(type)
	t := ct.type
	out := Type_Layout{name = type_name(type)}
	fields := make([dynamic]Layout_Field)
	header :: proc(fields: ^[dynamic]Layout_Field, root: bool) -> int {
		append(fields, Layout_Field{"header", "h", "its count, flags and how to free it", 0, 16, false, "", false})
		if !root do return 16
		append(fields, Layout_Field{"cycle root", "sl_root", "where it is on the cycle collector's list", 16, 8, false, "", false})
		return 24
	}
	place :: proc(fields: ^[dynamic]Layout_Field, at: ^int, name, c_name, type: string, ct: ^C_Type) {
		s, a := value_size(ct)
		at^ = align_up(at^, a)
		append(fields, Layout_Field{name, c_name, type, at^, s, holds_address(ct), "", address_inside(ct)})
		at^ += s
	}
	int_ct := ctype(t_int)
	switch {
	case t != nil && t.kind == .Set:
		// `int | string`: which one it is, then the union of them.
		out.c_name = ct.name
		append(&fields, Layout_Field{"tag", "tag", "which type it is", 0, 4, false, "", false})
		body, body_align := 0, 1
		for m in type_members(t) {
			s, a := value_size(ctype(m))
			body, body_align = max(body, s), max(body_align, a)
		}
		for m, i in type_members(t) {
			inner := ctype(m)
			s, _ := value_size(inner)
			append(&fields, Layout_Field{"value", tprintf("as.sl_m%d", i), type_name(m), align_up(4, body_align), s, holds_address(inner), type_name(m), address_inside(inner)})
		}
		out.size, out.align = struct_size({{4, 4}, {align_up(body, body_align), body_align}})
	case t == nil || t.kind != .Named || t.info.kind != .Record && t.info.kind != .Union || strings.has_prefix(ct.name, "Sl"):
		out.size, out.align = value_size(ct)
		out.object = strings.has_suffix(ct.name, "*")
		if t != nil && t.kind == .Named && t.info.kind == .Interface {
			out.c_name = ct.name
			append(&fields, Layout_Field{"object", "self", "the value", 0, 8, true, "", false}, Layout_Field{"methods", "vt", "its table of methods", 8, 8, true, "", false})
		}
	case is_by_value_union(t.info):
		out.c_name = ct.name
		size, align, placed := by_value_layout(t)
		out.size, out.align = size, align
		append(&fields, ..placed)
	case is_list(t.info):
		out.c_name, out.object = strings.trim_suffix(ct.name, " *"), true
		at := header(&fields, twin_is_root(t))
		place(&fields, &at, "length", "f_length", "int", int_ct)
		place(&fields, &at, "room", "cap", "int", int_ct)
		place(&fields, &at, "items", "items", tprintf("where its items are, each `%s`", type_name(t.args[0])), ctype_named("void *"))
		out.size, out.align = align_up(at, 8), 8
	case is_table(t.info):
		out.c_name, out.object = strings.trim_suffix(ct.name, " *"), true
		at := header(&fields, twin_is_root(t))
		place(&fields, &at, "length", "f_length", "int", int_ct)
		place(&fields, &at, "used", "used", "int", int_ct)
		place(&fields, &at, "room", "cap", "int", int_ct)
		place(&fields, &at, "entries", "entries", "where its entries are, each a key, a value and a hash", ctype_named("void *"))
		place(&fields, &at, "index room", "index_cap", "int", int_ct)
		place(&fields, &at, "index", "index", "where its hash index is", ctype_named("void *"))
		place(&fields, &at, "fill", "fill", "how full each part of its index is", ctype_named("void *"))
		if t.info.name == "Set" || t.info.name == "MutSet" do place(&fields, &at, "changes", "changes", "int", int_ct)
		place(&fields, &at, "keyed", "keyed", "whether it places keys by its hash keyed for the run", ctype_named("uint8_t"))
		out.size, out.align = align_up(at, 8), 8
	case t.info.kind == .Union:
		out.c_name, out.object = strings.trim_suffix(ct.name, " *"), true
		at := header(&fields, ct.root)
		place(&fields, &at, "tag", "tag", "which variant it is", ctype_named("int32_t"))
		body, body_align := variants_size(t)
		if body > 0 {
			for _, i in t.info.variants do place_slots(&fields, t, i, align_up(at, body_align))
			at = align_up(at, body_align) + body
		}
		out.size, out.align = align_up(at, 8), 8
	case:
		out.c_name, out.object = strings.trim_suffix(ct.name, " *"), true
		at := header(&fields, ct.root)
		for f in t.info.fields do place(&fields, &at, f.name, c_field(f.name), type_name(subst(f.type, t.info.params, t.args)), field_ctype(t, f.type))
		out.size, out.align = align_up(at, 8), 8
	}
	out.fields = fields[:]
	used := len(out.fields) == 0 ? out.size : 0
	if len(out.fields) > 0 {
		// Fields of different variants overlap, so what's used is what's always there and the largest variant's.
		by_variant := make(map[string]int, context.temp_allocator)
		for f in out.fields {
			by_variant[f.variant] += f.size
			if (f.pointer || f.holds) && f.c_name != "items" && f.c_name != "entries" && f.c_name != "index" && f.c_name != "fill" && f.c_name != "vt" do out.pointers += 1
		}
		most := 0
		for k, n in by_variant do if k != "" do most = max(most, n)
		used = by_variant[""] + most
	}
	out.padding = max(out.size - used, 0)
	return out
}

// A C type made only to be measured, as a struct's tag or a list's pointer to its items.
@(private = "file")
ctype_named :: proc(name: string) -> ^C_Type {
	ct := new(C_Type)
	ct.name = name
	return ct
}
