package lab

import opt ".."

// What a function outside of a random module may do, which its name says: what `opt.effects_elsewhere` is there for.
effects_by_name :: proc(name: string) -> opt.Effects {
	// Those that the world has under their own names. A module can have one of its own instead, which does the same.
	switch name {
	case "lab_ref_some_obj", "lab_ref_some_str", "lab_ref_none", "lab_ref_present": return {}
	case "lab_length", "lab_result_is_ok", "lab_result_is_err", "lab_result_get_i64", "lab_con_unique": return {.Reads_Memory}
	case "lab_ref_get_obj", "lab_ref_get_str", "lab_ref_cast": return {.Reads_Memory, .Counts}
	}
	of, is := read_name(name)
	if !is || of.prefix == .Own do return opt.ANYTHING // the module's own don't say it
	may: opt.Effects
	if is_quiet(of) {
		if .Only_Reads in of.flags do may += {.Reads_Memory}
		if .Fresh in of.flags do may += {.Runtime, .Fresh}
		return may
	}
	may = opt.ANYTHING
	if of.flags & {.Unwinds, .Calls} == {} do may -= {.Unwinds}
	if .Fresh in of.flags do may += {.Fresh}
	return may
}
