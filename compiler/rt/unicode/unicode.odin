// What Unicode says about characters and text: changes of case, white space, what a `Char` is, normalization and grapheme clusters. The tables are in tables.odin.
//
// A program carries only what it uses of this. Each procedure reaches the tables it needs and no others, so `lower` comes without normalization's. And text that's
// all ASCII is answered without any of them.
//
// Odin's own library has a `unicode`, and a program can't have two packages of one name.
package unicode_text

import "base:intrinsics"

import "../abi"
import "../core"

// Something about every character, in as little room as it takes. The top bits of a character say which part of `middle` is its, the bits after them where in that
// part, and there is which part of `last` has it. Parts that are alike are there once. What's past the end of `top` has 0.
@(private)
Table :: struct($Top, $Middle, $Last: typeid, $MIDDLE_BITS, $LAST_BITS: uint) {
	top:    Top,
	middle: Middle,
	last:   Last,
}

@(private)
look_up :: #force_inline proc "contextless" (table: ^$T/Table([$N]$A, $B, [$M]$Value, $MIDDLE_BITS, $LAST_BITS), c: u32) -> Value {
	c := uint(c)
	if c >= N << (MIDDLE_BITS + LAST_BITS) do return 0
	part := uint(table.top[c >> (MIDDLE_BITS + LAST_BITS)]) << MIDDLE_BITS
	part = uint(table.middle[part + c >> LAST_BITS & (1 << MIDDLE_BITS - 1)]) << LAST_BITS
	return table.last[part + c & (1 << LAST_BITS - 1)]
}

// What `Char` can be asked. The prelude has these as bits.
@(private)
Property :: enum {Letter, Upper, Lower, Digit}
@(private)
Properties :: bit_set[Property; u8]

@(export)
sl_unicode_props :: proc "c" (c: u32) -> i64 {
	return i64(look_up(&properties, c))
}

@(export)
sl_unicode_white :: proc "c" (c: u32) -> bool {
	return white(c)
}

// ASCII first, as nearly all that's asked about is.
@(private = "file")
white :: #force_inline proc "contextless" (c: u32) -> bool {
	return c < 0x80 ? core.is_space(u8(c)) : is_white(c)
}

// Without the white space at its start, its end or both. It lends the text, which comes back held once more if there's nothing to take off.
@(export)
sl_unicode_trim :: proc "c" (s: ^abi.String, start, end: bool) -> ^abi.String {
	text := core.bytes_of(s)
	if start do for len(text) > 0 {
		c, size := first_char(text)
		if !white(c) do break
		text = text[size:]
	}
	if end do for len(text) > 0 {
		c, size := last_char(text)
		if !white(c) do break
		text = text[:len(text) - size]
	}
	if len(text) == int(s.len) {
		core.retain(s)
		return s
	}
	return core.sl_string_copy(raw_data(text), i64(len(text)))
}

// The character at the front of some text, and how many bytes it takes. A `string` is always valid, so nothing about it is checked.
@(private)
first_char :: #force_inline proc "contextless" (text: []u8) -> (c: u32, size: int) {
	rest :: #force_inline proc "contextless" (b: u8) -> u32 {return u32(b & 0x3F)}
	lead := u32(text[0])
	switch {
	case lead < 0x80: return lead, 1
	case lead < 0xE0: return lead & 0x1F << 6 | rest(text[1]), 2
	case lead < 0xF0: return lead & 0x0F << 12 | rest(text[1]) << 6 | rest(text[2]), 3
	}
	return lead & 0x07 << 18 | rest(text[1]) << 12 | rest(text[2]) << 6 | rest(text[3]), 4
}

@(private)
last_char :: #force_inline proc "contextless" (text: []u8) -> (c: u32, size: int) {
	at := len(text) - 1
	for text[at] & 0xC0 == 0x80 do at -= 1
	return first_char(text[at:])
}

// What a character can become at most, in bytes: three others, of four each. So there's room for that before each one is written.
@(private)
MOST :: 3 * 4

// Writes a character at `at`, and says where the next one goes. All four bytes are written, whichever of them count.
@(private)
write_char :: #force_inline proc "contextless" (to: []u8, at: int, c: u32) -> int {
	word, size := core.encode_char(c)
	intrinsics.unaligned_store((^u32le)(&to[at]), word)
	return at + size
}

// Ends a text that was written into more room than it takes.
@(private)
end_text :: #force_inline proc "contextless" (s: ^abi.String, length: int) -> ^abi.String {
	s.bytes[length], s.len = 0, i64(length)
	return s
}
