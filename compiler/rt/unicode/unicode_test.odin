#+build !wasi
package unicode_text

import "core:strconv"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

import "../abi"
import "../core"

@(private)
made_of :: proc(text: string) -> ^abi.String {
	return core.sl_string_copy(raw_data(text), i64(len(text)))
}

// Holds a new string to what it should be, and lets go of it: its text, the NUL after it, and that nobody else has it.
@(private)
is_new :: proc(t: ^testing.T, made: ^abi.String, want: string, loc := #caller_location) {
	testing.expect_value(t, core.text_of(made), want, loc)
	testing.expect_value(t, made.bytes[made.len], 0, loc)
	testing.expect_value(t, made.refs, 1, loc)
	core.release(made)
}

// What a procedure that lends its text makes of one. `same` is whether the text itself should come back, held once more.
@(private)
lends :: proc(t: ^testing.T, s, made: ^abi.String, want: string, same: bool, loc := #caller_location) {
	testing.expect_value(t, made == s, same, loc)
	testing.expect_value(t, s.refs, same ? 2 : 1, loc)
	if made == s {
		testing.expect_value(t, core.text_of(made), want, loc)
		core.release(made)
	} else {
		is_new(t, made, want, loc)
	}
}

// The characters that one of the Unicode Character Database's tests writes in hex, as text.
@(private)
text_of_hex :: proc(column: string) -> string {
	out := strings.builder_make(context.temp_allocator)
	column := column
	for part in strings.split_iterator(&column, " ") {
		c, ok := strconv.parse_uint(part, 16)
		if ok do strings.write_rune(&out, rune(c))
	}
	return strings.to_string(out)
}

@(test)
trims_white_space :: proc(t: ^testing.T) {
	Case :: struct {
		text, both, start, end: string,
	}
	for c in ([]Case {
		{"", "", "", ""}, {"plain", "plain", "plain", "plain"}, {" \t\n\v\f\r ", "", "", ""}, {"\u00A0\u3000 hi\u2028\u0085\t", "hi", "hi\u2028\u0085\t", "\u00A0\u3000 hi"},
		{"\u00E9 \U0001F600 ", "\u00E9 \U0001F600", "\u00E9 \U0001F600 ", "\u00E9 \U0001F600"}, {"\u200Bx\u200B", "\u200Bx\u200B", "\u200Bx\u200B", "\u200Bx\u200B"},
		{"\u2000a\u205Fb\u1680", "a\u205Fb", "a\u205Fb\u1680", "\u2000a\u205Fb"}, {"\u202F", "", "", ""},
	}) {
		s := made_of(c.text)
		defer core.release(s)
		lends(t, s, sl_unicode_trim(s, true, true), c.both, c.both == c.text)
		lends(t, s, sl_unicode_trim(s, true, false), c.start, c.start == c.text)
		lends(t, s, sl_unicode_trim(s, false, true), c.end, c.end == c.text)
		lends(t, s, sl_unicode_trim(s, false, false), c.text, true)
	}
}

@(test)
knows_what_a_character_is :: proc(t: ^testing.T) {
	LETTER, UPPER, LOWER, DIGIT :: 1, 2, 4, 8
	for c in ([][2]i64 {
		{'a', LETTER | LOWER}, {'Z', LETTER | UPPER}, {'0', DIGIT}, {'-', 0}, {0x00E9, LETTER | LOWER}, {0x00DF, LETTER | LOWER}, {0x01C5, LETTER}, {0x0663, DIGIT}, {0x00B2, 0},
		{0x4E2D, LETTER}, {0x2160, UPPER}, {0x0301, 0}, {0x1_D7CE, DIGIT}, {0x1_E900, LETTER | UPPER}, {0x10_FFFF, 0}, {0x11_0000, 0}, {0xFFFF_FFFF, 0},
	}) {
		testing.expectf(t, sl_unicode_props(u32(c[0])) == c[1], "U+%4X: %d, not %d", c[0], sl_unicode_props(u32(c[0])), c[1])
	}
	white := 0
	for c in u32(0) ..= 0x10_FFFF do white += int(sl_unicode_white(c))
	testing.expect_value(t, white, 25)
	for c in ([]u32{'\t', '\r', ' ', 0x85, 0xA0, 0x1680, 0x2000, 0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000}) do testing.expect(t, sl_unicode_white(c))
}

// Each character is read as it was written, from either end, and comes out as it went in.
@(test)
reads_and_writes_every_character :: proc(t: ^testing.T) {
	for c in rune(0) ..= utf8.MAX_RUNE {
		if c >= 0xD800 && c <= 0xDFFF do continue
		encoded, size := utf8.encode_rune(c)
		text := [8]u8{0 ..< 8 = 'x'}
		copy(text[2:], encoded[:size])
		first, first_size := first_char(text[2:])
		last, last_size := last_char(text[:2 + size])
		if first != u32(c) || last != u32(c) || first_size != size || last_size != size do testing.expectf(t, false, "%v came out as U+%X and U+%X", c, first, last)
	}
}
