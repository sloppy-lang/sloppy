package sloppy

// What the checked walk decided for one concrete body: callees, moves,
// lends, branches already taken. The native lowering reads these instead
// of deciding again. Key and refer by expression, binding or type, never by
// text. A name that becomes a symbol is fine.
Body_Facts :: struct {
	lab_calls: map[^Expr]^Instance, // the exact instance each call is of
	lab_dispatches: map[^Expr]Lab_Dispatch, // interface calls
	lab_rules: map[^Expr]Lab_Rule, // concrete record and one-value checks
	lab_extern_names: map[^Expr]string, // calls to C
	lab_db_moves: map[^Expr]bool, // last reads that actually clear a handle owner
	lab_db_lent: map[^Expr]bool, // immutable places read after the other operands
	lab_moves: map[^Expr]bool, // last-use reads that move out
	lab_lent: map[^Expr]bool, // places read in place at the call
	lab_kept: map[^Expr][]^Expr, // slots after resolving a bound or specializing absent defaults
	lab_taken: map[^Expr]bool, // branches already decided
	lab_matches: map[^Pattern]Lab_Interface_Match, // conformance and table lookups for this instance
	lab_parts: map[^Expr]bool, // parts with a formatter
}
