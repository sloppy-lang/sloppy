package core

import "base:intrinsics"

import "../abi"
import "../libc"

// `to` has room for all of `from`, which is somewhere else. musl's memcpy is a `rep movs`, which is slow to get going, and most of what's copied here is a word
// or two. glibc's does by itself what's done here.
@(private)
copy_bytes :: #force_inline proc "contextless" (to: [^]u8, from: []u8) {
	when MUSL && !ADDRESS_SANITIZER {
		// The two ends, which overlap if it's less than both.
		ends :: #force_inline proc "contextless" ($Word: typeid, to: [^]u8, from: []u8) {
			last := len(from) - size_of(Word)
			head, tail := intrinsics.unaligned_load((^Word)(&from[0])), intrinsics.unaligned_load((^Word)(&from[last]))
			intrinsics.unaligned_store((^Word)(to), head)
			intrinsics.unaligned_store((^Word)(&to[last]), tail)
		}
		switch len(from) {
		case 0 ..< 8: for b, i in from do to[i] = b
		case 8 ..< 16: ends(u64, to, from)
		case 16 ..= 32: ends(#simd[16]u8, to, from)
		case: intrinsics.mem_copy_non_overlapping(to, raw_data(from), len(from))
		}
	} else {
		intrinsics.mem_copy_non_overlapping(to, raw_data(from), len(from))
	}
}

// What a string is dropped with if its bytes are a buffer of their own. One that `sl_string_copy` made has them in its own allocation, and needs nothing.
@(private)
string_drop :: proc "c" (o: ^abi.Object) {
	sl_buf_free((^abi.String)(o).bytes)
}

// A string that owns these bytes, a buffer with a NUL after `len` of them.
@(export)
sl_string_take :: proc "c" (bytes: [^]u8, len: i64) -> ^abi.String {
	invariant(len >= 0)
	s := (^abi.String)(sl_alloc(size_of(abi.String), string_drop))
	s.bytes, s.len = bytes, len
	return s
}

// The builder, which interpolation, `debug` and C that makes a string add to a piece at a time.

@(export)
sl_b_init :: proc "c" (b: ^abi.Builder) {
	b.bytes, b.len, b.cap = raw_data(&b.small), 0, len(b.small)
	b.showing.word = 0
}

// Gives up what's been built.
@(export)
sl_b_free :: proc "c" (b: ^abi.Builder) {
	if b.bytes != raw_data(&b.small) do sl_buf_free(b.bytes)
}

// Starts with this text, which it takes: the same bytes, if nothing else holds them.
@(export)
sl_b_adopt :: proc "c" (b: ^abi.Builder, s: ^abi.String) {
	if unique(s) && s.drop == string_drop {
		b.bytes, b.len = s.bytes, s.len
		b.cap = i64(libc.malloc_usable_size(b.bytes)) // the builder that made it had doubled to this, so adding to it again and again stays linear
		b.showing.word = 0
		invariant(b.len >= 0 && b.len <= b.cap) // or the string said it was longer than the block its bytes are in
		s.drop = nil
	} else {
		sl_b_init(b)
		sl_b_string(b, s)
	}
	release(s)
}

@(export, link_name = "sl_b_bytes_plain" when RELEASE else "sl_b_bytes")
sl_b_bytes :: proc "c" (b: ^abi.Builder, bytes: [^]u8, count: i64) {
	invariant_slow(count >= 0) // a length that came out negative would move the end back, and the next thing written would start before the buffer does
	invariant_slow(b.len >= 0 && b.len <= b.cap) // a builder that was never started, or has been written over
	if b.len + count + 1 > b.cap do make_room(b, count)
	if count > 0 do copy_bytes(b.bytes[b.len:], bytes[:count])
	b.len += count
}

@(export, link_name = "sl_b_string_plain" when RELEASE else "sl_b_string")
sl_b_string :: proc "c" (b: ^abi.Builder, s: ^abi.String) {
	sl_b_bytes(b, s.bytes, s.len)
}

// Interpolation adds to a builder several times a value. So in a release what fits is copied in the program itself, and only growing is a call.
when RELEASE {
	@(export, link_name = "sl_b_bytes")
	bytes_in_place :: #force_inline proc "c" (b: ^abi.Builder, bytes: [^]u8, count: i64) {
		if intrinsics.expect(b.len + count + 1 > b.cap, false) {
			sl_b_bytes(b, bytes, count)
			return
		}
		if count > 0 do copy_bytes(b.bytes[b.len:], bytes[:count])
		b.len += count
	}

	@(export, link_name = "sl_b_string")
	string_in_place :: #force_inline proc "c" (b: ^abi.Builder, s: ^abi.String) {
		bytes_in_place(b, s.bytes, s.len)
	}
}

// Doubles it until there's room for `more`, and for the NUL a string ends with.
@(private = "file", cold)
make_room :: #force_no_inline proc "contextless" (b: ^abi.Builder, more: i64) {
	invariant(b.cap > 0) // doubling nothing never gets there
	for b.len + more + 1 > b.cap do b.cap *= 2
	inside := b.bytes == raw_data(&b.small)
	size := fit(uint, b.cap)
	grown := ([^]u8)(inside ? sl_buf_alloc(size) : sl_buf_grow(b.bytes, size))
	if grown == nil do libc.abort()
	if inside do copy_bytes(grown, b.small[:b.len])
	b.bytes = grown
}

// As `sl_b_bytes` of a text that's known here.
write_text :: #force_inline proc "contextless" (b: ^abi.Builder, text: string) {
	sl_b_bytes(b, raw_data(text), i64(len(text)))
}

// `debug` writes a record with these two, twice for each field. A release takes them into the program, so what they call stays a call: with its code in each
// place, a program with a record of 300 fields was 41 KB larger.

@(export)
sl_b_text :: proc "c" (b: ^abi.Builder, text: cstring) {
	#force_no_inline sl_b_bytes(b, ([^]u8)(text), i64(libc.strlen(text)))
}

@(export)
sl_b_bool :: proc "c" (b: ^abi.Builder, value: bool) {
	text := value ? "true" : "false"
	#force_no_inline sl_b_bytes(b, raw_data(text), i64(len(text)))
}

@(export)
sl_b_char :: proc "c" (b: ^abi.Builder, c: u32) {
	word, count := encode_char(c)
	sl_b_bytes(b, ([^]u8)(&word), i64(count))
}

// A character in UTF-8, as the first bytes of one word. Bytes that are written one at a time and then read as a word would have the CPU wait. What isn't a
// character, as half of a surrogate pair, has to be kept out before this.
encode_char :: #force_inline proc "contextless" (c: u32) -> (word: u32le, count: int) {
	rest :: #force_inline proc "contextless" (c: u32, place: uint) -> u32 {return (0x80 | c & 0x3F) << (8 * place)}
	switch {
	case c < 0x80: return u32le(c), 1
	case c < 0x800: return u32le(0xC0 | c >> 6 | rest(c, 1)), 2
	case c < 0x10000: return u32le(0xE0 | c >> 12 | rest(c >> 6, 1) | rest(c, 2)), 3
	}
	return u32le(0xF0 | c >> 18 | rest(c >> 12, 1) | rest(c >> 6, 2) | rest(c, 3)), 4
}

// Text inside another value, as a literal writes it, so a quote or a line break in it can't pass for where it ends.
@(export)
sl_b_quoted :: proc "c" (b: ^abi.Builder, s: ^abi.String) {
	text, written := bytes_of(s), 0
	hex: [4]u8 = ---
	write_text(b, `"`)
	for _, at in text {
		escape := literal_escape(text[at:], '"', &hex)
		if len(escape) == 0 do continue
		write_text(b, string(text[written:at]))
		write_text(b, escape)
		written = at + 1
	}
	write_text(b, string(text[written:]))
	write_text(b, `"`)
}

// A `Char` inside another value, as a literal writes it: `'\''`.
@(export)
sl_b_char_quoted :: proc "c" (b: ^abi.Builder, c: u32) {
	hex: [4]u8 = ---
	escape := ""
	if c < 0x80 do escape = literal_escape({u8(c)}, '\'', &hex)
	write_text(b, "'")
	if len(escape) > 0 do write_text(b, escape)
	else do sl_b_char(b, c)
	write_text(b, "'")
}

// How a literal between `quote`s writes the first of these bytes, or nothing if it's written as it is. `hex` is room for a `\x1B`.
@(private = "file")
literal_escape :: #force_inline proc "contextless" (text: []u8, quote: u8, hex: ^[4]u8) -> string {
	c := text[0]
	switch c {
	case '\\': return `\\`
	case '\n': return `\n`
	case '\t': return `\t`
	case '\r': return `\r`
	case 0: return `\0`
	case 0x1B: return `\e`
	case '"': return quote == '"' ? `\"` : ""
	case '\'': return quote == '\'' ? `\'` : ""
	case '$': return len(text) > 1 && text[1] == '{' ? `\$` : ""
	}
	if c >= 0x20 && c != 0x7F do return ""
	DIGITS := "0123456789ABCDEF"
	hex^ = {'\\', 'x', DIGITS[c >> 4], DIGITS[c & 15]}
	return string(hex[:])
}

// What's been built, as a string. That's the end of the builder. Every interpolation ends with this, and as two calls it's small enough for a release to have
// it in the program itself.
@(export)
sl_b_finish :: proc "c" (b: ^abi.Builder) -> ^abi.String {
	if b.bytes == raw_data(&b.small) do return sl_string_copy(b.bytes, b.len)
	b.bytes[b.len] = 0
	return #force_no_inline sl_string_take(b.bytes, b.len)
}
