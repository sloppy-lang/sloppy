package opt

import "core:slice"
import "core:sync"

// What each function may do, and whether something can be on its way out where one is asked.

Known_Function :: struct {
	name:    string,
	effects: Effects,
	read:    u32, // or 0 for one of C's own
}

// What a check does that fails: it writes what's wrong to stderr, keeps a copy of the text for whoever catches it, and starts to unwind. Or it ends the
// program, where that has no tasks, or where what an object goes with is running.
@(private = "file")
FAILS :: Effects{.Reads_Memory, .Runtime, .Unwinds, .Stays}
// What one may do of which nothing is known but that it can't start to unwind.
@(private = "file")
QUIET :: ANYTHING - {.Unwinds}

// What the functions outside of a program may do, for those of the runtime's and of C's own that are known. One that's neither here nor among the
// QUIET_FUNCTIONS may do ANYTHING.
//
// A mistake here is a miscompile, and one that random programs don't show, as those call functions of their own. So each was read in runtime/, every way
// through it and all that it comes to, and a test in src/waits_test.odin holds it to that. One without Unwinds can't come to anything that sets
// sl_unwinding, but for what an object goes with, of which `lab_release` says more. And `read` is a number made of the C that it was read from, its own and
// all that it comes to. So once any of that changes the test fails, until somebody has read it again and has put the number here that it says.
//
// All of them may end the program when there's no memory, or when the runtime finds its own state to be wrong. And they may keep what only they look at, and
// what's the same whenever it was made, as whether the CPU has an instruction, or the key that the maps' hashes have in them. That isn't said of any, as
// nobody can tell by it whether one was called, or how often.
@(rodata)
KNOWN_FUNCTIONS := []Known_Function{
	// The block is the first on this thread's list of that size, the first of a batch from another thread, the next of a chunk that nothing has been made in
	// yet, or one from malloc. So nothing that's alive is in it, and nobody else has its address. Besides that they write to the lists, to where the chunk goes
	// on, and to the number of objects made. Of what they give, everything after the header is 0, for `sl_alloc_more` up to `size`. The count is 1, there are
	// no flags, and the drop is the one that was given.
	{"sl_alloc", {.Runtime, .Fresh}, 0x799a1bcc},
	{"sl_alloc_more", {.Runtime, .Fresh}, 0x7a8980c0},
	// The same for a buffer, but it can be null, which whoever calls it looks for. So it isn't always the address of something.
	{"sl_buf_alloc", {.Runtime}, 0x0ae3f67a},

	// One more of a count, and that's all. They look at the flags, which others can write. The compiler makes the first, and the second is where it goes with
	// an object that has flags.
	{"lab_retain", {.Reads_Memory, .Counts}, 0xd15229af},
	{"sl_retain_slow", {.Reads_Memory, .Counts}, 0xac1a9ed6},
	// One less. With the last of an object goes what it holds, and what closes that can be a package's own C, or can wait. So it may do anything but start to
	// unwind: a panic there ends the program, and a cancel is noticed at a wait after it. The number is made of what sees to that.
	{"lab_release", QUIET, 0x946eb99b},

	// They read what's in the strings that they're lent, or in the reader.
	{"sl_string_eq", {.Reads_Memory}, 0x05a172c6},
	{"sl_string_cmp", {.Reads_Memory}, 0x62b64494},
	{"sl_string_hash", {.Reads_Memory}, 0xc5cd1da7},
	{"sl_string_starts_with", {.Reads_Memory}, 0x26f925b9},
	{"sl_string_ends_with", {.Reads_Memory}, 0x9cda0066},
	{"sl_string_contains", {.Reads_Memory}, 0xfde008e5},
	{"sl_string_index_of", {.Reads_Memory}, 0xb59429ad},
	{"sl_string_last_index_of", {.Reads_Memory}, 0x536cfec6},
	{"sl_grapheme_end", {.Reads_Memory}, 0x8d5e2e9d},
	{"sl_utf8_valid", {.Reads_Memory}, 0x5ba4d733},
	{"sl_map_hash_bytes", {.Reads_Memory}, 0x30d5dd5a},
	{"sl_json_in_key_is", {.Reads_Memory}, 0xd8edde00},
	{"sl_json_in_key_spelled", {.Reads_Memory}, 0x95746dcf},
	{"sl_json_in_tag_is", {.Reads_Memory}, 0x06515234},
	{"sl_json_in_failed", {.Reads_Memory}, 0x19c2b36a},
	{"sl_json_in_left", {.Reads_Memory}, 0x09c34165},
	{"sl_json_in_mark", {.Reads_Memory}, 0x2eef68d8},
	{"sl_json_spells", {.Reads_Memory}, 0x25244f50},
	{"sl_table_long", {.Reads_Memory}, 0x093d4f1f},

	// What they give is made of what they're given and of tables that nobody writes to.
	{"sl_hash_int", {}, 0x5db07d31},
	{"sl_hash_combine", {}, 0xaabd3206},
	{"sl_map_hash_int", {}, 0xb3357530},
	{"sl_unicode_props", {}, 0x93d83232},
	{"sl_unicode_char_case", {}, 0xa97c6fbe},
	{"sl_unicode_white", {}, 0x8958a5c3},
	// `simplify` divides by itself in place of calling these two. So they have to go on doing just what a Div and a Rem do, and asking for no less.
	{"sl_out_div", {}, 0xd0056d06},
	{"sl_out_rem", {}, 0xe1a406ff},

	// They always make a new string, an empty one too, which nobody else has yet.
	{"sl_string_copy", {.Reads_Memory, .Runtime, .Fresh}, 0x78fbcf26},
	{"sl_string_copy_valid", {.Reads_Memory, .Runtime, .Fresh}, 0x7ccfe7e7},
	{"sl_string_trim", {.Reads_Memory, .Runtime, .Fresh}, 0x369c7cc0},
	{"sl_string_trim_ends", {.Reads_Memory, .Runtime, .Fresh}, 0xe7015852},
	// This does so where it fails too.
	{"sl_string_slice", FAILS + {.Fresh}, 0x2e8b2317},
	{"sl_string_byte_at", FAILS, 0x2b4894bc},
	{"sl_string_char_at", FAILS, 0xf68a4799},
	{"sl_index_unfit", FAILS, 0x20b99777},
	{"sl_bytes_index_unfit", FAILS, 0x030f00c2},
	{"sl_float_unfit", FAILS, 0xcab4a040},
	// These end what they take the text from, by a 0 after it or by taking it away, and then make a new string of it.
	{"sl_b_finish", QUIET + {.Fresh}, 0xbbeec2cc},
	{"sl_json_take", QUIET + {.Fresh}, 0xf1d3fe4b},

	// C's own.
	{"strlen", {.Reads_Memory}, 0},
	{"memchr", {.Reads_Memory}, 0},
	{"memcmp", {.Reads_Memory}, 0},
	{"memcpy", {.Reads_Memory, .Writes_Memory}, 0},
	{"memmove", {.Reads_Memory, .Writes_Memory}, 0},
	{"memset", {.Writes_Memory}, 0},
}

// Those that may do anything but start to unwind. That's all that the test holds of them, so there's no number for one.
@(rodata)
QUIET_FUNCTIONS := []string{
	"sl_free", "sl_release_slow",
	// These don't come back.
	"abort", "exit", "sl_panic", "sl_panic_string",

	"sl_buf_free", "sl_buf_grow", "sl_list_grow", "sl_sort_order", "sl_table_index", "sl_share_add",
	"sl_cycle_root", "sl_cycle_forget", "sl_weak_new", "sl_weak_get", "sl_chan_pop",
	"sl_b_init", "sl_b_free", "sl_b_adopt", "sl_b_string", "sl_b_text", "sl_b_quoted",
	"sl_b_int", "sl_b_uint", "sl_b_bool", "sl_b_char", "sl_b_f32", "sl_b_float",
	"sl_string_split", "sl_string_split_on", "sl_string_to_float", "sl_char_decode",
	"sl_string_replace", "sl_string_lower", "sl_string_upper", "sl_string_make_valid",
	"sl_unicode_trim", "sl_unicode_lower", "sl_unicode_upper",
	"sl_map_hash_unequal", "sl_sqlite_value", "sl_pg_value",
	"sl_scope_new", "sl_scope_cancel", "sl_cancel_new", "sl_cancel_cancel",
	"sl_chan_close", "sl_chan_is_closed", "sl_atom_value_lock", "sl_atom_value_unlock",
	"sl_env_get", "sl_fs_mkdir", "sl_fs_remove", "sl_stderr_write", "sl_out_cut_debug",
	"sl_json_new", "sl_json_free", "sl_json_text", "sl_json_int", "sl_json_none",
	"sl_json_spell", "sl_json_numbers", "sl_json_sparse", "sl_json_decimal", "sl_json_base64",
	"sl_json_in_new", "sl_json_in_free", "sl_json_in_key", "sl_json_in_last_key",
	"sl_json_in_object", "sl_json_in_array", "sl_json_in_item", "sl_json_in_text",
	"sl_json_in_int", "sl_json_in_u64", "sl_json_in_float", "sl_json_in_bool", "sl_json_in_null",
	"sl_json_in_number_or_text", "sl_json_in_peek", "sl_json_in_note", "sl_json_in_skip",
	"sl_json_in_leave", "sl_json_in_resume_list", "sl_json_in_finished", "sl_json_in_spell",
	"sl_json_in_hidden", "sl_json_in_tag_free",
	"sl_out_base64", "sl_out_base32", "sl_out_hex", "sl_out_unbase", "sl_out_unbase_fault",
	"sl_ir_dec_cmp", "sl_ir_dec_hash", "sl_ir_dec_map_hash", "sl_ir_dec_int", "sl_ir_dec_uint",
	"sl_ir_dec_to_float", "sl_ir_dec_neg", "sl_ir_dec_abs", "sl_ir_dec_normalized",
	"sl_ir_dec_scale", "sl_ir_dec_sign",
}

// C's functions of floats. All they do besides is to set errno, which nobody looks at after one of these. A program can have a `log` of its own, so it's only
// one of them where it's floats that it takes and gives.
@(private = "file", rodata)
OF_FLOATS := []string{
	"fmod", "floor", "ceil", "round", "trunc", "sqrt", "cbrt", "pow", "exp", "log", "log2", "log10",
	"sin", "cos", "tan", "asin", "acos", "atan", "atan2",
}

// The functions that never come back: the runtime's that sloppy.h says _Noreturn of, which the test sees to as well, and two of C's. C keeps those two names
// for itself, so no program can have one of its own that does.
@(rodata)
NEVER_BACK := []string{"sl_panic", "sl_panic_string", "sl_exit", "sl_invariant_failed", "abort", "exit"}

// What both lists say, by name. It's made the first time that somebody asks, which can be any thread.
@(private = "file")
known_effects: map[string]Effects
@(private = "file")
known_effects_made: sync.Once

// What a call of this function may do, which isn't the program's own: ANYTHING, but for those that are known.
effects_of :: proc(sig: ^Lab_Sig) -> Effects {
	sync.once_do(&known_effects_made, proc() {
		known_effects = make(map[string]Effects, 2 * (len(KNOWN_FUNCTIONS) + len(QUIET_FUNCTIONS)), heap())
		for known in KNOWN_FUNCTIONS do known_effects[known.name] = known.effects
		for name in QUIET_FUNCTIONS do known_effects[name] = QUIET
	})
	name := string(sig.name)
	if effects, known := known_effects[name]; known do return effects
	if is_of_floats(sig) && slice.contains(OF_FLOATS, name) do return {}
	return effects_elsewhere == nil ? ANYTHING : effects_elsewhere(name)
}

// Where the lab says that of functions which its random programs call. It's asked about those that nothing is known of here.
effects_elsewhere: proc(name: string) -> Effects

// Whether a call of this function can come back at all.
comes_back :: proc(sig: ^Lab_Sig) -> bool {
	return !slice.contains(NEVER_BACK, string(sig.name))
}

@(private = "file")
is_of_floats :: proc(sig: ^Lab_Sig) -> bool {
	if sig.count == 0 || sig.result != .F64 do return false
	for kind in sig.params[:sig.count] do if kind != .F64 do return false
	return true
}

// What a call of one of the program's own may do, by what's in it and by what each call there says of itself. It has to be tidy.
//
// A function does what its instructions do. One without a loop returns, if all that it calls does and none of that is itself, which doesn't show here.
effects_in :: proc(f: ^Function) -> (may: Effects) {
	// A room of the function's own, or an object that it made. Whoever calls it can't have known what was there, and a sum that makes an Address is of the same
	// thing as its a.
	is_own :: proc(f: ^Function, address: Id) -> bool {
		inst := get(f, address)
		for inst.kind == .Address && (inst.op == .Add || inst.op == .Sub) do inst = get(f, inst.a)
		return inst.op == .Room || inst.op == .Call && .Fresh in get_call(f, inst).effects
	}
	for b in f.order.items {
		block := get_block(f, b)
		if block.head do may += {.Stays}
		for id in block.code.items {
			inst := get(f, id)
			#partial switch inst.op {
			// What one that asks for the flag gives can be another after a call that writes to nothing, so it doesn't say that it only reads.
			case .Unwound: may += {.Reads_Memory, .Stays}
			case .Load:
				if .Atomic in inst.flags do may += QUIET
				else if !is_own(f, inst.a) do may += is_flag(f, inst.a) ? {.Reads_Memory, .Stays} : {.Reads_Memory}
			case .Store:
				if is_flag(f, inst.a) do may += ANYTHING
				else if !is_own(f, inst.a) do may += {.Writes_Memory}
			case .Swap, .Swap_Add, .Cas: may += is_flag(f, inst.a) ? ANYTHING : QUIET
			case .Trap: may += {.Stays}
			case .Call, .Call_Ptr: may += get_call(f, inst).effects - {.Fresh}
			}
		}
	}
	return may
}

// Whether something is being unwound, as far as can be told: the ways it can be, a bit for each.
Raising :: enum u8 {
	Calm, // nothing is
	Rising, // something is
	As_Entered, // it's as it was when the function was entered
}
Raised :: distinct bit_set[Raising;u8]

// How that is where each block starts, and before what ends it, in `context.allocator`.
raised_in :: proc(f: ^Function) -> (before, after: []Raised) {
	before, after = scratch(Raised, len(f.blocks.items), Raised{}), scratch(Raised, len(f.blocks.items), Raised{})
	before[0] = {.As_Entered}
	// Only a jump back to a loop's head can say something that wasn't known when the head was gone over, and what's said only grows.
	for again := true; again; {
		again = false
		for b in f.order.items {
			block := get_block(f, b)
			is := before[b]
			for id in block.code.items do is = raised_after(f, get(f, id), is)
			after[b] = is
			told := asks_raised(f, b)
			for side in 0 ..< out_count(f, b) {
				to := block.out[side].to
				out := !told ? is : side == 0 ? {.Rising} : {.Calm}
				if out <= before[to] do continue
				again ||= get_block(f, to).head
				before[to] += out
			}
		}
	}
	return before, after
}

// How it is after an instruction, from how it was before.
//
// A call that doesn't say Unwinds leaves it as it was, either way. And a function can write to the flag itself, though the compiler makes none that does.
raised_after :: proc(f: ^Function, inst: ^Inst, before: Raised) -> Raised {
	#partial switch inst.op {
	case .Call, .Call_Ptr: if .Unwinds in get_call(f, inst).effects do return {.Calm, .Rising}
	case .Store, .Swap, .Swap_Add, .Cas: if is_flag(f, inst.a) do return {.Calm, .Rising}
	}
	return before
}

// Whether a block ends in a branch on that.
asks_raised :: proc(f: ^Function, b: Block_Id) -> bool {
	end := end_of(f, b)
	return end.op == .Branch && get(f, end.a).op == .Unwound
}

// Goes straight on where the answer is known, and says whether it was anywhere. What it leaves is for `tidy`.
settle_raised :: proc(f: ^Function) -> (any: bool) {
	asked := false
	for b in f.order.items do asked ||= asks_raised(f, b)
	if !asked do return false
	_, after := raised_in(f)
	for b in f.order.items {
		if !asks_raised(f, b) || after[b] != {.Calm} && after[b] != {.Rising} do continue
		block, end := get_block(f, b), end_of(f, b)
		get(f, end.a).op = .Nothing
		end.op, end.a = .Jump, NONE
		if after[b] == {.Calm} do block.out[0] = block.out[1]
		block.out[1] = NO_EDGE
		any = true
	}
	return any
}
