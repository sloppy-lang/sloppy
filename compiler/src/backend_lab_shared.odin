package sloppy

// What lowering one function writes that isn't its own and isn't one of the program's tables in `Gen` (`LAB_SHARED_FIELDS`): the ways
// a function's lowering reaches into what every function shares. Each goes through a door, `lab_door`, named for what it writes, so that
// lowering functions side by side can make each a serial section or an entry in a function's log.
//
// While a door is open, a write into the checker's tree is allowed: see `lab_tree_write`. With SLOPPY_LAB_STATE_CHECK=1, the state
// check counts the doors each function's lowering goes through, and a field of an existing `Instance` or layout (`C_Type`) that changed
// while a function was lowered, other than through a door that names it, fails the check.
Lab_Door :: enum u8 {
	// A field of an `Instance` worked out once and kept, when it's first asked: `lab_simple` (`lab_simple_instance`), and `given` set to
	// all (`instance`), for an instance a function's value or an interface's table calls.
	Instance_Memo,
	// A field of a layout (`C_Type`) worked out once and kept: `lab_id` (`lab_numeric_layout`), what `lab_ir_require` fills in once a
	// layout is first needed (`rc`, `name`, `heap`, `drop_fn` and the rest), `held` (`lab_ir_vtable`) and `clone` (`lab_update_receiver`).
	Layout_Memo,
	// The checker, again: a template made for its types (`specialize`), a library's body checked when it's first called (`ready_body`),
	// and functions written as source and checked (`parse_generated`: what a `Marshal` type, an SQL query or a rule's evaluator is made into).
	// Each writes the checker's state, its tables and a tree of its own.
	Checker,
	// What a function lends (`infer_borrows`) for one that lowering comes to that the body being lowered doesn't name, which
	// `lab_ir_analyze_ahead` couldn't ask before: analysis, which writes the checker's tree.
	Borrows,
}

// Opens `kind`'s door: what's written until `lab_door_close` is shared with every function.
lab_door :: #force_inline proc(kind: Lab_Door, what: rawptr = nil) {
	if gf == nil do return
	if gf.ahead && gf.lowering && (kind == .Checker || kind == .Borrows) do lab_abandon(kind == .Checker ? .Checker : .Borrows)
	if gf.check != nil && gf.lowering do lab_state_door(gf.check, kind, what, gf.doors == 0)
	gf.doors += 1
}

lab_door_close :: #force_inline proc() {
	if gf == nil do return
	gf.doors -= 1
}
