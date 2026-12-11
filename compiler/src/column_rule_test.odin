#+build !wasi
package sloppy

import "core:testing"

// PostgreSQL's `varchar(n)` and `char(n)` count characters, and cut off what's past the nth if it's all spaces, which `column_witness` relies on to
// say a text the rule names can't be held. `"ééééé"` is 10 bytes, which a rule's `.length` counts, and 5 characters, which a `varchar(5)` holds.
@(test)
a_column_counts_characters_and_cuts_off_spaces :: proc(t: ^testing.T) {
	for c in ([]struct {
		text:    string,
		n:       int,
		refused: bool,
	} {
		{"aaaaa", 5, false},
		{"aaaaaa", 5, true},
		{"ééééé", 5, false},
		{"ééééé", 4, true},
		{"日本語", 3, false},
		{"日本語の", 3, true},
		{"abc   ", 3, false},
		{"abc  d", 3, true},
		{"ab ", 2, true}, // a no-break space isn't a space that's cut off
		{"", 0, false},
		{" ", 0, false},
		{"a", 0, true},
	}) {
		testing.expectf(t, column_refuses_text(c.text, c.n) == c.refused, "%q in %d characters: refused %v, and %v was wanted", c.text, c.n, column_refuses_text(c.text, c.n), c.refused)
	}
}
