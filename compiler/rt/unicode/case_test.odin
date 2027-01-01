#+build !wasi
package unicode_text

import "core:strings"
import "core:testing"

import "../core"

@(test)
changes_case :: proc(t: ^testing.T) {
	Case :: struct {
		text, lower, upper, fold: string,
	}
	for c in ([]Case {
		{"", "", "", ""},
		{"Hello, World [`az@AZ{", "hello, world [`az@az{", "HELLO, WORLD [`AZ@AZ{", "hello, world [`az@az{"},
		{"Stra\u00DFe", "stra\u00DFe", "STRASSE", "strasse"}, // one that becomes two
		{"\u0149 \u01F0", "\u0149 \u01F0", "\u02BCN J\u030C", "\u02BCn j\u030C"},
		{"\u0390", "\u0390", "\u0399\u0308\u0301", "\u03B9\u0308\u0301"}, // and three
		{"\u0130", "i\u0307", "\u0130", "i\u0307"}, // no language's own rules
		{"\u0131", "\u0131", "I", "\u0131"},
		{"\u1E9E", "\u00DF", "\u1E9E", "ss"}, // in capitals it's itself, and folded it's what `\u00DF` is
		{"\u01C4\u01C5\u01C6", "\u01C6\u01C6\u01C6", "\u01C4\u01C4\u01C4", "\u01C6\u01C6\u01C6"}, // three cases
		{"\u212A\u2126", "k\u03C9", "\u212A\u2126", "k\u03C9"}, // to fewer bytes
		{"\u023A\u0250", "\u2C65\u0250", "\u023A\u2C6F", "\u2C65\u0250"}, // to more bytes
		{"\u13A0\uAB70", "\uAB70\uAB70", "\u13A0\u13A0", "\u13A0\u13A0"}, // folded to its capitals
		{"\U00010400\U00010428", "\U00010428\U00010428", "\U00010400\U00010400", "\U00010428\U00010428"}, // past the first plane
		{"\u03A3\u03C3\u03C2", "\u03C3\u03C3\u03C2", "\u03A3\u03A3\u03A3", "\u03C3\u03C3\u03C3"},
		{"\u4E2D\U0001F600", "\u4E2D\U0001F600", "\u4E2D\U0001F600", "\u4E2D\U0001F600"},
	}) {
		is_new(t, sl_unicode_lower(made_of(c.text)), c.lower)
		is_new(t, sl_unicode_upper(made_of(c.text)), c.upper)
		is_new(t, sl_unicode_fold(made_of(c.text)), c.fold)
	}
}

// It takes the text. If nothing else holds it and it's all ASCII, it's changed in place, and otherwise it's left as it is for whoever does.
@(test)
changes_ascii_in_place_if_it_can :: proc(t: ^testing.T) {
	mine := made_of("All of it is ASCII")
	testing.expect_value(t, sl_unicode_upper(mine), mine)
	is_new(t, mine, "ALL OF IT IS ASCII")
	for text in ([]string{"All of it is ASCII", "Not all of \u00CDT"}) {
		shared := made_of(text)
		core.retain(shared)
		is_new(t, sl_unicode_lower(shared), text[0] == 'A' ? "all of it is ascii" : "not all of \u00EDt")
		is_new(t, shared, text)
	}
}

// Wherever the one character that isn't ASCII is, and however long the text is.
@(test)
changes_case_at_every_place :: proc(t: ^testing.T) {
	for length in 0 ..= 150 do for at in 0 ..= length {
		given, want := strings.builder_make(context.temp_allocator), strings.builder_make(context.temp_allocator)
		for i in 0 ..< length {
			if i == at {
				strings.write_string(&given, "\u0390") // to three times as many bytes
				strings.write_string(&want, "\u0399\u0308\u0301")
			}
			strings.write_byte(&given, 'a' + u8(i % 26))
			strings.write_byte(&want, 'A' + u8(i % 26))
		}
		is_new(t, sl_unicode_upper(made_of(strings.to_string(given))), strings.to_string(want))
		free_all(context.temp_allocator)
	}
}

// A text that comes out longer than the room it was given at first gets more, as often as it takes. And one that comes out shorter ends where it should.
@(test)
changes_case_to_any_length :: proc(t: ^testing.T) {
	for count in 1 ..= 200 {
		for tail in ([]string{"", "b", "bcdefghijklmno"}) {
			grows := strings.concatenate({strings.repeat("\u0390", count, context.temp_allocator), tail}, context.temp_allocator)
			want := strings.repeat("\u0399\u0308\u0301", count, context.temp_allocator)
			is_new(t, sl_unicode_upper(made_of(grows)), strings.concatenate({want, strings.to_upper(tail, context.temp_allocator)}, context.temp_allocator))
			shrinks := strings.concatenate({strings.repeat("\u212A", count, context.temp_allocator), tail}, context.temp_allocator)
			is_new(t, sl_unicode_lower(made_of(shrinks)), strings.concatenate({strings.repeat("k", count, context.temp_allocator), tail}, context.temp_allocator))
		}
		free_all(context.temp_allocator)
	}
}

// A capital sigma is another letter in lower case at the end of a word.
@(test)
ends_a_word_with_its_own_sigma :: proc(t: ^testing.T) {
	for c in ([][2]string {
		{"\u039F\u0394\u039F\u03A3", "\u03BF\u03B4\u03BF\u03C2"}, {"A\u03A3", "a\u03C2"}, {"\u03A3", "\u03C3"}, {" \u03A3 ", " \u03C3 "}, {"\u03A3A\u03A3", "\u03C3a\u03C2"},
		{"A\u03A3 A", "a\u03C2 a"}, {"A\u03A3A", "a\u03C3a"}, {"A\u03A31", "a\u03C21"}, {"1\u03A3", "1\u03C3"}, {"A\u03A3\u03A3", "a\u03C3\u03C2"},
		// An accent and an apostrophe are neither before nor after it.
		{"A\u03A3'A", "a\u03C3'a"}, {"A\u03A3'", "a\u03C2'"}, {"A\u0301\u03A3", "a\u0301\u03C2"}, {"A\u03A3\u0301", "a\u03C2\u0301"}, {"\u0301\u03A3", "\u0301\u03C3"}, {"A'.\u03A3.'", "a'.\u03C2.'"},
		{"\U0001D49C\u03A3", "\U0001D49C\u03C2"}, {"\u4E2D\u03A3", "\u4E2D\u03C3"}, {"A\u03A3\U0010FFFF", "a\u03C2\U0010FFFF"}, {"\U0010FFFF\u03A3", "\U0010FFFF\u03C3"},
	}) {
		is_new(t, sl_unicode_lower(made_of(c[0])), c[1])
	}
	// Only in lower case. Folded it's the same letter as anywhere, or `\u03A3` and `\u03C2` wouldn't compare equal.
	is_new(t, sl_unicode_upper(made_of("a\u03A3")), "A\u03A3")
	is_new(t, sl_unicode_fold(made_of("A\u03A3")), "a\u03C3")
}

@(test)
compares_without_case :: proc(t: ^testing.T) {
	for c in ([][2]string {
		{"", ""}, {"Hello", "hELLO"}, {"Stra\u00DFe", "STRASSE"}, {"\u1E9E", "Ss"}, {"\u03A3\u0391\u03A3", "\u03C3\u03B1\u03C2"}, {"\u212Aelvin", "kelvin"}, {"\uFB03", "FFI"}, {"\uFB03x", "f\uFB01X"},
		{"\u0390", "\u03B9\u0308\u0301"}, {"[@`{", "[@`{"}, {"Gru\u00DF und \u212AU\u00DF", "GRUSS UND KUSS"}, {"ABCDEFGHIJKLMNOPQRSTUVWXYZ", "abcdefghijklmnopqrstuvwxyz"},
	}) {
		a, b := made_of(c[0]), made_of(c[1])
		testing.expectf(t, sl_unicode_equal_folded(a, b) && sl_unicode_equal_folded(b, a), "%q and %q", c[0], c[1])
		core.release(a)
		core.release(b)
	}
	for c in ([][2]string {
		{"", "a"}, {"Hello", "Hell"}, {"a", "b"}, {"\u00E9", "e\u0301"}, {"\u00DF", "s"}, {"\u00DF", "sst"}, {"\u00DF", "sz"}, {"\u00DFs", "ss"}, {"@", "`"}, {"[", "{"}, {"a\x00", "a"}, {"", "\x00"}, {"\u4E2D", "\u4E2E"},
		{"abc", "abc\u00E9"}, {"abc\u00E9", "abce"}, {"abc\u00E9", "abd\u00E9"}, {"\u00E9abc", "\u00E9abd"}, {"\u00E9abc", "\u00E9ab"}, {"1", "\x11"}, {"'", "\x07"},
	}) {
		a, b := made_of(c[0]), made_of(c[1])
		testing.expectf(t, !sl_unicode_equal_folded(a, b) && !sl_unicode_equal_folded(b, a), "%q and %q", c[0], c[1])
		core.release(a)
		core.release(b)
	}
}

// A `Char` only becomes another one.
@(test)
changes_the_case_of_one_character :: proc(t: ^testing.T) {
	for c in ([][3]u32 { // itself, in lower case and in capitals
		{'a', 'a', 'A'}, {'Z', 'z', 'Z'}, {'1', '1', '1'}, {0xDF, 0xDF, 0xDF}, {0x130, 'i', 0x130}, {0x131, 0x131, 'I'}, {0x1C5, 0x1C6, 0x1C4}, {0x3A3, 0x3C3, 0x3A3}, {0x3C2, 0x3C2, 0x3A3},
		{0x1E9E, 0xDF, 0x1E9E}, {0xA64B, 0xA64B, 0xA64A}, {0x1C88, 0x1C88, 0xA64A}, {0x1_0400, 0x1_0428, 0x1_0400}, {0x1_E943, 0x1_E943, 0x1_E921}, {0x10_FFFF, 0x10_FFFF, 0x10_FFFF},
	}) {
		testing.expectf(t, sl_unicode_char_case(c[0], false) == c[1] && sl_unicode_char_case(c[0], true) == c[2], "U+%4X", c[0])
	}
}
