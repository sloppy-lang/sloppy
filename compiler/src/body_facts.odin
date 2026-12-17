package sloppy

// What the checked walk decided for one concrete body: callees, moves,
// lends, branches already taken. The native lowering reads these instead
// of deciding again. Key and refer by expression, binding or type, never by
// the C text of a value. A name that becomes a symbol is fine.
Body_Facts :: struct {
	lab_calls: map[^Expr]^Instance, // exact targets chosen by finish_call for the backend experiment
	lab_dispatches: map[^Expr]Lab_Dispatch, // interface calls chosen by finish_call
	lab_rules: map[^Expr]Lab_Rule, // concrete record and one-value checks
	lab_extern_names: map[^Expr]string, // C calls reached by the ordinary walk
	lab_db_moves: map[^Expr]bool, // last reads that actually clear a handle owner
	lab_db_lent: map[^Expr]bool, // immutable places read after the other operands
	lab_moves: map[^Expr]bool, // last-use reads the ordinary walk actually moves out
	lab_lent: map[^Expr]bool, // places the ordinary walk reads in place at the call
	lab_kept: map[^Expr][]^Expr, // slots after resolving a bound or specializing absent defaults
	lab_taken: map[^Expr]bool, // branches already decided in emit_if
	lab_misses: map[^Pattern]bool, // impossible arms under this concrete substitution
	lab_matches: map[^Pattern]Lab_Interface_Match, // conformance and table lookups for this instance
	lab_names: map[^Expr]string, // nameOf, folded under this instance's substitutions
	lab_shown: map[^Expr]^Expr, // single-part interpolation rewritten to a method call
	lab_parts: map[^Expr]bool, // formatter discovered for this part
	lab_asserts: map[^Expr][]Lab_Assert_Line, // display order at each possible failure
	lab_paths: map[^Expr]struct {type: ^Type, name: string}, // @ paths for this instance
	lab_lambdas: map[^Expr]Lab_Closure, // concrete entry and environment chosen by gen_lambda
	lab_lambdas_by_type: map[string]Lab_Closure, // per-expression closure under a concrete signature
	lab_thunks: map[^Expr]string, // immortal named closures reached by fn_value_closure
}
