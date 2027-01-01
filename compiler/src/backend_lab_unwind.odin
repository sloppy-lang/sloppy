package sloppy

import "core:slice"
import "core:strings"

// In a program with tasks, a GUARD after a call asks whether it began a panic, or the task's cancellation, that has to be passed on. Most calls are of
// helpers the compiler makes, and most of those only make, read or move values. A call of one says `no_unwind` where it's lowered, and has no guard.
//
// The helper's body is made later, from the same call, and is held to it by what it calls: nothing but what's known here not to set the runtime's
// `sl_unwinding`. So a helper that begins to check something, or to call what could, is refused until its calls stop saying so.

// Whether a function is one of those made for a type that only compare, hash, copy or convert its values, or find a key or a table of methods. Each
// is held by its name to calling nothing but the others and what `lab_c_no_unwind` has, so what calls one needn't know its body.
lab_quiet_by_name :: proc(name: string) -> bool {
	if name == "" do return false
	switch name[0] {
	case 'c': return strings.has_prefix(name, "conv_") || strings.has_prefix(name, "clone_")
	case 'e': return strings.has_prefix(name, "eq_")
	case 'h': return strings.has_prefix(name, "hash_")
	case 'k': return strings.has_prefix(name, "khash_")
	case 'l': return strings.has_prefix(name, "lab_lookup_")
	case 't': return strings.has_prefix(name, "table_miss_") || strings.has_prefix(name, "table_khash_") || strings.has_prefix(name, "table_kfind_")
	}
	return false
}

// The C that can't set `sl_unwinding`, whatever it's given, with what's called most first. A test holds each to the C. A panic in one ends the
// process, as running out of memory does. `lab_release` can't either, but isn't here, as no helper that calls it says `no_unwind`. The optimizer finds
// out by itself which of those can't unwind.
LAB_C_NO_UNWIND := [?]string {
	"lab_retain", "sl_alloc", "sl_cycle_root", "sl_string_eq", "sl_list_grow", "sl_buf_alloc", "sl_alloc_more", "abort", "sl_retain_slow",
	"sl_b_init", "sl_b_adopt", "sl_b_string", "sl_b_int", "sl_b_bool", "sl_b_char", "sl_b_uint", "sl_b_f32", "sl_b_float", "sl_b_finish",
	"sl_string_copy", "sl_string_cmp", "sl_string_index_of", "sl_char_decode", "sl_grapheme_end", "strlen", "fmod",
	"sl_hash_int", "sl_hash_combine", "sl_string_hash", "sl_map_hash_int", "sl_map_hash_bytes", "sl_map_hash_unequal",
	"sl_sqlite_value", "sl_pg_value", "sl_string_copy_valid",
	// Not sl_json_raw, sl_json_key or sl_json_tag: what they begin can be nested too deep, which is a panic.
	"sl_json_text", "sl_json_int", "sl_json_none", "sl_json_take", "sl_json_spell", "sl_json_spells", "sl_json_numbers", "sl_json_sparse",
	"sl_json_decimal", "sl_json_base64",
	"sl_json_in_key", "sl_json_in_key_is", "sl_json_in_key_spelled", "sl_json_in_last_key", "sl_json_in_object", "sl_json_in_array",
	"sl_json_in_item", "sl_json_in_text", "sl_json_in_int", "sl_json_in_u64", "sl_json_in_float", "sl_json_in_bool", "sl_json_in_null",
	"sl_json_in_number_or_text", "sl_json_in_peek", "sl_json_in_mark", "sl_json_in_note", "sl_json_in_skip", "sl_json_in_leave",
	"sl_json_in_left", "sl_json_in_resume_list", "sl_json_in_finished", "sl_json_in_failed", "sl_json_in_spell", "sl_json_in_hidden",
	"sl_json_in_tag_is", "sl_json_in_tag_free",
	"sl_out_base64", "sl_out_base32", "sl_out_hex", "sl_out_unbase", "sl_out_unbase_fault", "sl_weak_new", "sl_weak_get",
	"sl_ir_dec_cmp", "sl_ir_dec_hash", "sl_ir_dec_map_hash", "sl_ir_dec_int", "sl_ir_dec_uint", "sl_ir_dec_to_float", "sl_ir_dec_neg",
	"sl_ir_dec_abs", "sl_ir_dec_normalized", "sl_ir_dec_scale", "sl_ir_dec_sign",
}

lab_c_no_unwind :: proc(symbol: string) -> bool {return slice.contains(LAB_C_NO_UNWIND[:], symbol)}

// What a body calls that could set `sl_unwinding`, if it's one that mustn't.
lab_may_unwind :: proc(f: ^Lab_Function) -> string {
	if !f.no_unwind && !lab_quiet_by_name(f.name) do return ""
	for &call in f.calls {
		if call.no_unwind || lab_quiet_by_name(call.symbol) || lab_c_no_unwind(call.symbol) do continue
		return call.symbol == "" ? "through a pointer" : aprintf("`%s`", call.symbol)
	}
	return ""
}
