package sloppy

// The lowering's state, and the types in it.

import "core:strings"

C_Type :: struct {
	key:     string,
	name:    string, // its name, in a symbol and to a debugger
	type:    ^Type,
	rc:      bool, // holds a reference, so it needs retains and releases
	heap:    bool, // a pointer to an object with a header
	id:      int,
	lab_id:  string, // T<id> when the lab needs the numeric layout key
	clone:   bool,
	drop:    string, // for a closure on the stack, which isn't freed: what releases what it captured
	drop_fn: string, // for an object: the function in its header, which is what the runtime knows its kind by
	root:    bool, // a mutable object that could be on a cycle, so it's registered while alive: see "Cycles"
	held:    string, // for a value that isn't an object: the box it goes in as a value of an interface's type, once made
	held_drop: string, // and that box's drop, if what it holds is counted
}

Fn_Ctx :: struct {
	using facts: Body_Facts, // what this body's checked walk decided, for the native lowering
	from:    []^Type,
	to:      []^Type,
	ret:     ^Type,
	in_test: bool,
	in_fixture: bool,
	run_host: bool,
	names:   map[^Binding]string,
	parent:  ^Fn_Ctx,
	name:    string, // the function's symbol, which what's only its own is named after
	lab_top: string, // in a lambda, the name of the instance it's in, which names it: see `lab_ir_lambda`
	written: map[^Expr]bool, // the assert condition's parts as written in it, not a default or a constant from elsewhere
	loops:   [dynamic]Test_Loop, // in a test's own body, the `for`s around what's being lowered, outermost first
	callers_place: bool, // a function whose panics name the line that called it, which it keeps in `sl_at`: see `keeps_callers_place`
	fn_info: ^Fn_Info, // the function this is, for `callerName`; a closure has its `parent`'s
	test_name: string, // or the test this is, as it's written, which is what `callerName` is in it
}

// A `for` in a test's own body, and the frame its `continue` leaves.
Test_Loop :: struct {
	s:     ^Stmt,
	lab:   rawptr, // the lowering it's in: see lab_test_loop_push
}

Instance :: struct {
	f:       ^Fn_Info,
	from:    []^Type,
	to:      []^Type,
	name:    string, // takes everything owned, for what calls through a pointer
	lent_name: string, // the function itself, if any parameter is only read
	lab_simple: [2]bool, // `lab_simple_instance` said yes: for a call, and for lowering the body
	params:  []^Type, // including self
	ret:     ^Type,
	// What first asked for it, so a template's error reached through generic functions is reported at the program's own call.
	asked_in:  ^Source_File,
	asked_at:  Pos,
	asked_end: int,
	asked_by:  ^Instance, // the instance whose body asked, if it was one
	// Which of its parameters something may give a value: every one, unless all that asks for it is calls that leave one out, or that pass on a
	// parameter of their own that's a constant (`passed`).
	given:     u64,
	let_of:    ^Binding, // a top-level `let` whose value this is, worked out at start
}

// What generating one function reads and writes of its own, as against the program's tables in `Gen`. It's reached through `gf`. A pass
// lowers each function with a fresh one (see `lab_ir_pass`), so nothing one function leaves here reaches the next. The work
// between functions uses the one in `g.fn_state`, which lasts the pass.
Gen_Fn :: struct {
	fc:       ^Fn_Ctx,
	emitting: ^Instance, // what's being generated, if it's a function: it asks for the instances it calls
	file:     ^Source_File, // the file it's in, which a pass starts each function from before it knows it
	at:       ^Expr, // what's being generated, for saying where something went wrong
	node:     string, // what's being generated, by its C name
	written_at: ^Pos, // what's being generated was made from this, as it has no file of its own
	in_decoder: bool, // generating a type's `$unmarshal`
	sees_cycle: bool, // `sees` met a function it's still working out, so what it found may not be all yet
	worker:   ^Lab_Worker, // the thread lowering it, with the storage a lowering takes and gives back empty, for the next to reuse
	log:      ^Lab_Fn_Log, // what its lowering adds to what every function shares, until it's published: see `Lab_Fn_Log`
	// The function's body is being lowered, which only reads the checker's tree: see `lab_tree_write`. `check` is the state check's,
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
}

Gen :: struct {
	fn_state: Gen_Fn, // what `gf` points at outside a pass's functions
	ir_only: ^Lab_IR_Program,
	lab: [dynamic]Lab_Function,
	worker: Lab_Worker, // the main thread, as it lowers and generates: see `Lab_Worker`
	lab_data: [dynamic]Lab_Data,
	lab_ids: map[string]int,
	lab_dispatches: map[string]Lab_Dispatch,
	lab_externs: map[string]Lab_Extern,
	lab_closed_by_hand: map[^Fn_Info]bool, // the functions that close a handle which the program calls itself: see lab_ir_resolve
	lab_handle_owners: map[^Type]bool,
	lab_same_panics: map[string]string,
	lab_lists: map[string]Lab_List,
	lab_list_layouts: map[string]Lab_List_Layout,
	lab_table_rooms: map[string]bool, // whether each has a place on the collector's list
	lab_mem_unions: map[^C_Type]Lab_Mem_Union,
	lab_mem_layouts: map[^C_Type]Lab_Mem_Layout,
	lab_mem_shapes: map[string]Lab_Mem_Shape, // by the struct's name
	lab_sums: map[string]Lab_Sum,
	lab_shown: map[string]^Type, // what each helper that shows a value for an assertion shows
	lab_fixtures: [dynamic]^Instance, // a test program's fixtures for a test, whose bodies are lowered as `lab_NAME_setup`
	lab_hosts: [dynamic]^Instance, // and the functions that host one for the whole run, with `--fixture KEY`
	lab_unions: map[string]Lab_Union,
	lab_closures: map[string]Lab_Closure,
	lab_blocking: map[^Fn_Info]string, // what calls one on the pool, where that's IR
	lab_boxes: map[string]Lab_Box,
	lab_units: [dynamic]Lab_Unit,
	lab_results: map[string]Lab_Result,
	grew_said: bool, // a function asked for at a type too deep to make has been reported, once
	types:     strings.Builder,
	ctypes:    map[^Type]^C_Type, // by concrete type: the same layout key can describe different function signatures
	instances: map[string]^Instance,
	interned:  [dynamic]^Type, // the one copy of each concrete type, by `canon_id`: see `intern`
	intern_slots: map[u64]u32, // which of those has a shape with this hash, or the next hash along on a collision
	interned_keys: [dynamic]string, // by `canon_id`: its `type_key`, once it's been asked for
	lab_ir_ids: [dynamic]Lab_IR_Id, // by `canon_id`: what `lab_ir_type_id` and `lab_ir_layout` found for it, in a pass
	plain_instances: map[^Fn_Info]^Instance, // no type arguments: the declaration alone identifies it
	instance_of: map[Instance_Key]^Instance, // what `instance` found, by the numbers of its concrete types
	made_of:   map[Instance_Key]^Specialization, // what `specialize` found, the same way: see `specialized_for`
	work:      [dynamic]^Instance,
	literals:  map[string]string,
	changes_nothing_of: map[^Fn_Info]bool, // what `changes_nothing` found
	sees_of:   map[^Fn_Info]Seen_Of, // what `sees` found
	droppable_of: map[^Fn_Info]u64, // what `droppable_params` found
	drop_facts: map[^Fn_Info]Drop_Facts, // and what it found it from
	cut_used:  bool, // `debug` was given a limit, so the program calls rt/cut
	marks:     map[string]bool, // each `$mark<Tag, T>()` this pass reached, by its types: see `marks_known`
	both_said:  map[[2]^Named_Info]bool, // whether any type says both interfaces: see `could_be_both`
	errors:    [dynamic]Gen_Error,
	// Top-level `let`s worked out at start.
	lets:      map[^Binding]string, // each that's reached, and its static
	let_of:    map[string]^Binding, // the other way around
	let_work:  [dynamic]^Binding, // what's still to be given the function that fills it
	lets_reached: [dynamic]^Binding, // in the order first reached, so the output doesn't depend on a map's order
	entry:     string, // the program's own main, for placing its debug C
	needs:     map[string][dynamic]string, // what each of those calls, uses and reads
	node_names: map[string]string, // the program's own functions, by their C names, for saying what a circle goes through
	tasks:     bool, // generating for the scheduler: panics unwind, so whatever can fail is followed by a check
	testing:   bool, // generating a test program, which always has tasks
	needs_tasks: bool, // something reached needs the scheduler
	cover_taken: map[int]string, // in a build for `--since`, which function has each coverage byte, so no two share one
	lab_cover: map[string]Lab_Cover_Fn, // in a build that records what tests enter, each function that has a byte, by its instance: see backend_lab_cover.odin
	lab_cover_keys: map[string]string, // and which instance has each name, so two with the same are told apart
	lab_cover_lambdas: map[string]int, // how many lambdas each of those has had lowered
	asked_in_a_build: bool, // this is the program a build asks rules of, which `$askedInABuild` says
	libraries_reached: map[string]bool, // the libraries whose C something reached calls, by name: see `program_reaches_library`
	locals_declared: bool, // what a `TaskLocal` uses when there are no tasks
	shown_declared:  bool, // what `$shownDepth` uses when there are no tasks
	absent_declared: bool, // the tree's `Null` that stands for a field that wasn't there
	on_cycle:  map[string]bool, // see "Cycles"
	reachable: map[string]map[string]^Type,
	has_roots: bool,
	needs_shares: bool,
	ids_taken: map[int]Taken_Id, // by `stable_id`, what each number was given to
	instance_ids: map[u64]u64, // by `instance_id`, the hashes that name instances, each with the other half of its instance's hash
	constants_laid_out: map[string]string, // each literal the checker made as a constant, as an `@` path, laid out once, by its type and contents
	refusals:  map[^Named_Info]string, // the `Refusal` each ruled type's make fails with, laid out once
	specializations_said: map[^Specialization]bool, // what checking each template's instance said, reported once per pass: see `specialized`
}

// What a thread that lowers functions works with, set up once on it by `lab_worker_start`: the state `gf` points at when it's between
// functions (`state`), the storage its lowerings take and give back empty, for the next to reuse (`scratch`), and, on a thread of its own,
// the arena it allocates from (`arena`). A pass's main thread is `g.worker`, and each function's `Gen_Fn` points at the worker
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

// The lowering's state, kept and put back by what uses it on the way to something else: `walk_concrete`, for the types it interns and the
// substitution `mono` reads while it walks an instance (see check_instances.odin), and a check that asks the rules.
Kept_Gen :: struct {
	g:  ^Gen,
	fn: ^Gen_Fn,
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

Lab_Unit :: struct {
	name: string,
	tag: int,
}

// What `share` does with a kind of object, by its drop.
Lab_Share_Row :: struct {
	drop, trace, refuse: string,
}

// Which locals are still needed, walking backwards through a function: a read of one that isn't is its last use. It's a bit for each local, by
// the number `live_slot` gives it, so a branch's copy is a few words and joining two is an OR.
Live :: [dynamic]u64

// Preserve a concrete target or type comparison for split generation.
Builtin_Choice :: struct {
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

// The interned copies of types `canon_in` and `intern` found last, by a hash of their shape: each a guess, checked before it's used, so
// one thread's are its own and any thread's would do. They're a pass's, like the types (`g.interned`), and start empty with it.
Type_Caches :: struct {
	prim_types: [Prim]^Type,
	named_leaves: [256]^Type,
	named_single: [256]^Type, // as above, with one interned type argument
	recent_shapes: [512]^Type, // other concrete shapes, checked in full before reuse
}

// What a pass found for one interned type: its number and the key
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

Sight :: enum u8 {
	Meant, // a variant matched out or written out, from its union
	Handed, // a variant only handed on, from its union
	Tells, // the one from the other
	Layout, // a variant inside a type argument, as `Box<Order.Paid>`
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
