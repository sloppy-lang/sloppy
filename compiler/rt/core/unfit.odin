package core

import "../libc"

// What a program calls when a check of its own has failed, to say why.

@(export, cold)
sl_index_unfit :: proc "c" (place: cstring, index, length: i64) {
	why: [128]u8
	libc.snprintf(raw_data(why[:]), len(why), "index %lld is out of range for a list of %lld item%s", index, length, cstring(length == 1 ? "" : "s"))
	fail(place, cstring(raw_data(why[:])))
}

@(export, cold)
sl_float_unfit :: proc "c" (place: cstring, value: f64, type: cstring) {
	why: [128]u8
	// A NaN from dividing has its sign bit set on x86, and it means nothing.
	libc.snprintf(raw_data(why[:]), len(why), "%g doesn't fit in `%s`", value != value ? abs(value) : value, type)
	fail(place, cstring(raw_data(why[:])))
}
