package core

import "../abi"

// What `sloppy.h` writes out where C calls it, for a program's code, which calls it here.

// Dividing by 0 and by -1 are seen to where these two are called from, as the first is a panic and the second can overflow.
@(export)
sl_out_div :: proc "c" (a, b: i64) -> i64 {
	return a / b
}

@(export)
sl_out_rem :: proc "c" (a, b: i64) -> i64 {
	return a % b
}

@(export)
sl_out_quoted :: proc "c" (s: ^abi.String) -> ^abi.String {
	b: abi.Builder = ---
	sl_b_init(&b)
	sl_b_quoted(&b, s)
	return sl_b_finish(&b)
}

// What `main` failed with, as `debug` wrote it, after the name of its type, if it has one. `debug` starts some with their type's own name, which isn't said twice.
// It takes `text`.
@(export)
sl_out_named :: proc "c" (b: ^abi.Builder, name, text: ^abi.String) {
	said := bytes_of(text)
	if name != nil {
		bare := bytes_of(name)
		if end, generic := find(bare, {'<'}); generic do bare = bare[:end]
		#reverse for c, at in bare {
			if c != '.' do continue
			bare = bare[at + 1:]
			break
		}
		sl_b_string(b, name)
		n := len(bare)
		if len(said) >= n && equal(said[:n], bare) && (len(said) == n || said[n] == ' ' || said[n] == '(') do said = said[n:]
		else do sl_b_text(b, ": ")
	}
	sl_b_bytes(b, raw_data(said), i64(len(said)))
	release(text)
}

// For a cell that's a header and one reference.
@(export)
sl_out_drop_cell :: proc "c" (cell: ^abi.Object) {
	release((^^abi.Object)(([^]abi.Object)(cell)[1:])^)
}
