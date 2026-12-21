package sloppy

// The generator's state and the types the lowering shares with it, apart from codegen.odin so they outlive the C generator.

import "core:strings"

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

// A `for` in a test's own body, and the frame its `continue` leaves.
Test_Loop :: struct {
	s:     ^Stmt,
	frame: int,
	lab:   rawptr, // the strict lowering it's in: see lab_test_loop_push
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

// The generator's state, kept and put back by what uses it on the way to something else: `walk_concrete`, for the types it interns and the
// substitution `mono` reads while it walks an instance (see check_instances.odin), and a check that asks the rules strictly.
Kept_Gen :: struct {
	g:  ^Gen,
	fn: ^Gen_Fn,
}
// Late lowering needs the ordinary walk (including moves, lending, defers
// and discovery order), but usually throws away its C. Keep just the
// operands of common lines until we know we need the fallback. Names and
// initializers already live through emit_instance; never keep w's `any`
// arguments or references into the frame stack. Cap scratch per drain so
// one large function can't turn a short line into unbounded extra storage.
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

// The fields a variant holds, as (C name, type) pairs.
Slot :: struct {
	name: string,
	ct:   ^C_Type,
	type: ^Type,
}

// What leaving out `f`'s parameters turns on: those it can leave out as written, those a `let ... else` or an `if let` is on, and where it
// hands one as it is to a function.
Drop_Facts :: struct {
	allowed: u64,
	folds:   u64,
	handed:  []Handed_On,
}

// A function a program calls both with a parameter and without it would be two C functions, where it was one before, which only makes the
// program bigger. So each pass notes, for each function and the types it's made for, which of those parameters every call leaves out and
// which any does (`note_called_ways`), and one that's left out by some and not by others is kept by every call in the next pass
// (`kept_both_ways`, from `marks_grew`), which makes the one function it was: a program that never does has one pass.
Called_Ways :: struct {
	every, some: u64,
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

// What `instance` found for a function and its concrete types, remembered when there are few enough types and each is the one interned copy
// (see `intern`). Others are found by their keys, which this falls back to anyway.
Instance_Key :: struct {
	f:   ^Fn_Info,
	ids: [4]u32,
}

// A parameter, by its place in `Asks_Walk.of`, given as it is to a function's parameter, by its place among those written.
Handed_On :: struct {
	index: int,
	to:    ^Fn_Info,
	slot:  int,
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

Lab_Unit :: struct {
	name, entry: string,
	tag: int,
}

// A check as one line for lab_outside_settle to answer: the C name, what it can return, what frees something of it, and each parameter after how
// it's probed. These are what `extern_check` writes as C, which is still written for one that isn't plainly right.
Outside_Check :: struct {
	pkg:       ^Package,
	decl:      ^Fn_Decl,
	type_decl: ^Type_Decl,
	ask:       string, // empty for checks only the C compiler can answer
}

// Which locals are still needed, walking backwards through a function: a read of one that isn't is its last use. It's a bit for each local, by
// the number `live_slot` gives it, so a branch's copy is a few words and joining two is an OR.
Live :: [dynamic]u64

// Preserve a concrete target or type comparison for split generation.
Builtin_Choice :: struct {
	forward: ^Instance,
	truth: bool,
	arms: []Builtin_Arm, // what each member of an unnamed union goes to
	asks: string, // what says which, or nothing for the tag
	takes: int, // what it's asked with
}

// What a `Rules` pass is to make callable, and what C calls each, which is also what it's asked for by.
Rule_Root :: struct {
	f:    ^Fn_Info,
	args: []^Type, // what a generic type's parameters are for the value that's asked about
}
// Where discovery starts and how far it goes. With `once`, a single pass from `tasks` and
// `marks`, and `stable` says whether it was the last one. With `until`, the passes in turn,
// stopping before the pass that would start from exactly that state, and `reached` says so.
// `state` is what the last pass started from. With `walked`, the passes start from the marks
// `walk_concrete` found, which are those a pass from nothing would come to, and so save the
// pass that finds them; if the last pass doesn't come to each of them, they start again from nothing.
// `whole` says the last pass came to every mark it started from.
Lab_IR_Start :: struct {
	tasks:   bool,
	marks:   []string,
	walked:  bool,
	once:    bool,
	until:   string,
	stable:  bool,
	reached: bool,
	state:   string,
	whole:   bool,
}

// What's needed to mark something as shared with another thread: see `share_text`.
Share_Field :: struct {
	ct:    ^C_Type,
	value: string, // C, in terms of `x`
	when_: string, // C that says whether it's there, or nothing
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

// A piece of an assert's condition, and where its value is until the end of the statement.
Assert_Part :: struct {
	e:     ^Expr,
	value: string,
	type:  ^Type,
	place: bool, // read where it is, rather than a temporary of its own
}

// The interned copies of types `canon_in` and `intern` found last, by a hash of their shape: each a guess, checked before it's used, so
// one thread's are its own and any thread's would do. They're a pass's, like the types (`g.interned`), and start empty with it.
Type_Caches :: struct {
	prim_types: [Prim]^Type,
	named_leaves: [256]^Type,
	named_single: [256]^Type, // as above, with one interned type argument
	recent_shapes: [512]^Type, // other concrete shapes, checked in full before reuse
}

// What a strict pass found for one interned type: its number and the key
// and layout that number spells. The number of a type's identity doesn't
// change once given, so asking `stable_id` again would give the same.
Lab_IR_Id :: struct {
	id:     int, // plus one, or 0 for not yet asked
	key:    string,
	layout: ^C_Type,
}

Gen_Error :: struct {
	file:    ^Source_File,
	pos:     Pos,
	end:     int,
	message: string,
	taker:   Related, // where a type took the default this was found in, made for it: see `default_taker`
}

// What a number from `stable_id` was given to.
Taken_Id :: struct {
	hash:     u64,
	identity: string,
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

// A local someone named, which the C calls `sl_v7`, and the parameter it starts as a copy of, if it's one.
Named_Local :: struct {
	c, source, param: string,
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

Held_Shows :: enum u8 {
	None,
	Plain, // as `debug` with no limits shows it
	Cut, // as `debug` with limits does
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

Builtin_Arm :: struct {
	at: int, // the tag or the answer
	member: int, // which member is passed, or -1 for what was given
	target: ^Instance,
	convert: string,
}
