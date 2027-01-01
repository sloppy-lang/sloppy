#+build !wasi
package opt

import "core:testing"

// What's known of the functions outside of a program. That it's so is held to the runtime by src/waits_test.odin.

@(private = "file")
signature :: proc(name: cstring, result: Lab_Kind, params: ..Lab_Kind) -> ^Lab_Sig {
	sig := new_clone(Lab_Sig{name = name, result = result, count = u8(len(params))}, context.temp_allocator)
	copy(sig.params[:], params)
	return sig
}

@(test)
effects_of_the_runtimes_functions :: proc(t: ^testing.T) {
	testing.expect(t, effects_of(signature("sl_alloc", .Obj, .I64, .Obj)) == {.Runtime, .Fresh}, "an allocation makes something new, and only the runtime's variables change")
	testing.expect(t, effects_of(signature("sl_string_eq", .Bool, .Str, .Str)) == {.Reads_Memory}, "comparing two strings only reads them")
	testing.expect(t, .Unwinds not_in effects_of(signature("sl_list_grow", .Obj, .Obj, .Obj, .Obj, .I64)), "a list that grows doesn't unwind")
	testing.expect(t, effects_of(signature("lab_release", .Void, .Obj)) == ANYTHING - {.Unwinds}, "what goes with the last count can do anything but start to unwind")
	testing.expect(t, effects_of(signature("sl_string", .Void)) == ANYTHING, "it's not a name that only starts like one")
	testing.expect(t, effects_of(signature("theirs", .I64, .I64)) == ANYTHING, "a function nobody knows can do anything")
}

// A name that's in the lists twice would have what the later one says.
@(test)
each_known_function_is_listed_once :: proc(t: ^testing.T) {
	seen := make(map[string]bool, context.temp_allocator)
	for known in KNOWN_FUNCTIONS {
		testing.expectf(t, known.name not_in seen, "`%s` is there twice", known.name)
		seen[known.name] = true
	}
	for name in QUIET_FUNCTIONS {
		testing.expectf(t, name not_in seen, "`%s` is there twice", name)
		seen[name] = true
	}
}

// What ends the program doesn't come back, and what only starts a panic does.
@(test)
what_never_comes_back :: proc(t: ^testing.T) {
	for name in ([]cstring{"sl_panic", "sl_panic_string", "sl_exit", "sl_invariant_failed", "exit", "abort"}) {
		testing.expectf(t, !comes_back(signature(name, .Void, .I64)), "`%s` never comes back", name)
	}
	for name in ([]cstring{"sl_panic_soft", "sl_panic_string_soft", "sl_panic_quiet", "sl_index_unfit", "sl_exits", "sl", "lab_panic", "theirs", ""}) {
		testing.expectf(t, comes_back(signature(name, .Void, .I64)), "`%s` can come back, or nobody knows", name)
	}
}

// A program can have functions of its own by the same names.
@(test)
effects_of_cs_functions_of_floats :: proc(t: ^testing.T) {
	testing.expect(t, effects_of(signature("log", .F64, .F64)) == {}, "C's log only gives a number")
	testing.expect(t, effects_of(signature("pow", .F64, .F64, .F64)) == {}, "nor does pow do more")
	testing.expect(t, effects_of(signature("log", .Void, .Obj)) == ANYTHING, "this log writes a line somewhere")
	testing.expect(t, effects_of(signature("log", .F64, .F64, .I64)) == ANYTHING, "and C has none that takes a word")
}
