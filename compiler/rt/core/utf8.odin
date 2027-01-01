package core

import "base:intrinsics"
import "core:simd"

import "../abi"

// A `string` is always valid UTF-8, so whatever comes from outside is checked here on its way in. Nearly all of it is ASCII, and this is on every request.

// Whether these bytes are valid UTF-8.
@(export)
sl_utf8_valid :: proc "c" (bytes: [^]u8, len: i64) -> bool {
	return utf8_valid(bytes[:len])
}

@(private)
utf8_valid :: proc "contextless" (bytes: []u8) -> bool {
	if short_ascii(bytes) do return true
	when VECTORS do if can_look_up() do return blocks_valid(bytes)
	return valid_until(bytes, 0) == len(bytes)
}

// Whether it's ASCII, and short enough to see that at once.
@(private = "file")
short_ascii :: #force_inline proc "contextless" (bytes: []u8) -> bool {
	n := len(bytes)
	if n < 16 {
		words := in_words(bytes)
		return (words[0] | words[1]) & 0x8080_8080_8080_8080 == 0
	}
	// Nothing of a longer one is read here: its end may not be in the CPU's cache yet, and then that would have to be waited for.
	when VECTORS do if n <= 64 {
		ends := simd.bit_or(block_at(bytes, 0), block_at(bytes, n - 16))
		if n <= 32 do return all_ascii(ends)
		return all_ascii(simd.bit_or(ends, simd.bit_or(block_at(bytes, 16), block_at(bytes, n - 32))))
	}
	return false
}

// The first byte from `from` on that isn't part of a character, or the end: a character at a time, with ASCII skipped 8 bytes at a time.
@(private)
valid_until :: proc "contextless" (bytes: []u8, from: int) -> int {
	at := from
	for at < len(bytes) {
		if len(bytes) - at >= 8 && intrinsics.unaligned_load((^u64)(&bytes[at])) & 0x8080_8080_8080_8080 == 0 {
			at += 8
			continue
		}
		_, size := first_character(bytes[at:])
		if size == 0 do break
		at += size
	}
	return at
}

// The character at the front and how many bytes it takes, or 0 bytes if it isn't one: as the standard has it, with no overlong forms, no surrogates and nothing past
// U+10FFFF.
@(private)
first_character :: #force_inline proc "contextless" (bytes: []u8) -> (c: u32, size: int) {
	rest :: #force_inline proc "contextless" (b: u8) -> u32 {return u32(b ~ 0x80)} // the 6 bits of a continuation, and more than that of anything else
	// This makes LLVM jump. Otherwise it works the size out from the checks, and the next character has to wait for them.
	unlikely :: #force_inline proc "contextless" (b: bool) -> bool {return intrinsics.expect(b, false)}
	NONE :: 0xFFFD
	lead := u32(bytes[0])
	if lead < 0x80 do return lead, 1
	if unlikely(lead < 0xC2 || lead > 0xF4 || len(bytes) < 2) do return NONE, 0
	second := rest(bytes[1])
	if lead < 0xE0 {
		if unlikely(second > 0x3F) do return NONE, 0
		return lead & 0x1F << 6 | second, 2
	}
	if unlikely(len(bytes) < 3) do return NONE, 0
	third := rest(bytes[2])
	if lead < 0xF0 {
		c = lead & 0x0F << 12 | second << 6 | third
		if unlikely(second | third > 0x3F || c < 0x800 || c - 0xD800 < 0x800) do return NONE, 0
		return c, 3
	}
	if unlikely(len(bytes) < 4) do return NONE, 0
	fourth := rest(bytes[3])
	c = lead & 0x07 << 18 | second << 12 | third << 6 | fourth
	if unlikely(second | third | fourth > 0x3F || c < 0x1_0000 || c > 0x10_FFFF) do return NONE, 0
	return c, 4
}

// The character that starts at `at`, and where the one after it does. A string is always valid, but `Bytes` go through code for strings, and this stops a mistake
// there from reading past the end.
@(export)
sl_char_decode :: proc "c" (s: ^abi.String, at: i64, next: ^i64) -> u32 {
	next^ = at + 1
	c, size := first_character(bytes_of(s)[at:])
	if size == 0 do return c
	next^ = at + i64(size)
	return c
}

// Bytes as text, with U+FFFD for each one that isn't part of a character.
@(export)
sl_string_copy_valid :: proc "c" (bytes: [^]u8, len: i64) -> ^abi.String {
	from := bytes[:len]
	return utf8_valid(from) ? sl_string_copy(bytes, len) : copy_replacing(from)
}

// Valid text is the same object, so `Bytes.toTextLossy` copies nothing then.
@(export)
sl_string_make_valid :: proc "c" (s: ^abi.String) -> ^abi.String {
	if utf8_valid(bytes_of(s)) do return s
	made := copy_replacing(bytes_of(s))
	release(s)
	return made
}

// It's written once, into room for the most it can be, and what's left over is given back if that's much. Room that isn't written to costs next to nothing.
@(private = "file", cold)
copy_replacing :: proc "contextless" (from: []u8) -> ^abi.String {
	REPLACEMENT := [3]u8{0xEF, 0xBF, 0xBD}
	s, to := new_string(fit(int, i64(len(from)) * len(REPLACEMENT)))
	written, at := 0, 0
	for {
		end := #force_inline valid_until(from, at)
		if end > at do copy_bytes(&to[written], from[at:end])
		written += end - at
		if end == len(from) do break
		(^[3]u8)(&to[written])^ = REPLACEMENT
		written += len(REPLACEMENT)
		at = end + 1
	}
	s.bytes[written] = 0
	if len(to) - written > 4096 {
		if smaller := (^abi.String)(sl_buf_grow(s, size_of(abi.String) + uint(written) + 1)); smaller != nil {
			s = smaller
			s.bytes = ([^]u8)(s)[size_of(abi.String):]
		}
	}
	s.len = i64(written)
	return s
}

// The check 16 bytes at a time, as Keiser and Lemire have it in "Validating UTF-8 In Less Than One Instruction Per Byte".

// What a byte and the one before it can have wrong between them. Both halves of the one before and the high half of the second are each looked up, and each says
// which of these it could be part of. What all three say is so.
@(private = "file")
Wrong :: enum u8 {
	Too_Short, // a lead byte, and then ASCII or another lead byte
	Too_Long, // ASCII, and then a continuation byte
	Overlong_2, // C0 or C1
	Overlong_3, // E0, and then 80 to 9F
	Surrogate, // ED, and then A0 to BF
	Overlong_4_Or_Too_Large, // F0, or F5 and up, and then 80 to 8F
	Too_Large, // F4 and up, and then 90 to BF
	Two_Continuations = 7, // one continuation byte after another. That's right where a lead byte asks for it, which comes out as a top bit, as this one is
}
@(private = "file")
Wrongs :: bit_set[Wrong; u8]

@(private = "file")
ANY_LOW :: Wrongs{.Too_Short, .Too_Long, .Two_Continuations} // the ones that the low half says nothing about
@(private = "file")
CONTINUES :: Wrongs{.Too_Long, .Overlong_2, .Two_Continuations} // the ones that any continuation byte could be part of

@(private = "file", rodata)
BY_FIRST_HIGH := [16]Wrongs {
	0x0 ..= 0x7 = {.Too_Long},
	0x8 ..= 0xB = {.Two_Continuations},
	0xC = {.Too_Short, .Overlong_2},
	0xD = {.Too_Short},
	0xE = {.Too_Short, .Overlong_3, .Surrogate},
	0xF = {.Too_Short, .Overlong_4_Or_Too_Large, .Too_Large},
}
@(private = "file", rodata)
BY_FIRST_LOW := [16]Wrongs {
	0x0 = ANY_LOW + {.Overlong_2, .Overlong_3, .Overlong_4_Or_Too_Large},
	0x1 = ANY_LOW + {.Overlong_2},
	0x2 ..= 0x3 = ANY_LOW,
	0x4 = ANY_LOW + {.Too_Large},
	0x5 ..= 0xC = ANY_LOW + {.Overlong_4_Or_Too_Large, .Too_Large},
	0xD = ANY_LOW + {.Overlong_4_Or_Too_Large, .Too_Large, .Surrogate},
	0xE ..= 0xF = ANY_LOW + {.Overlong_4_Or_Too_Large, .Too_Large},
}
@(private = "file", rodata)
BY_SECOND_HIGH := [16]Wrongs {
	0x0 ..= 0x7 = {.Too_Short},
	0x8 = CONTINUES + {.Overlong_3, .Overlong_4_Or_Too_Large},
	0x9 = CONTINUES + {.Overlong_3, .Too_Large},
	0xA ..= 0xB = CONTINUES + {.Surrogate, .Too_Large},
	0xC ..= 0xF = {.Too_Short},
}

// A block that ends in the middle of a character has a byte past one of these: a lead byte in the last place, one of 3 bytes or more in the one before, or one of 4
// in the one before that.
@(private = "file", rodata)
LAST_WHOLE := [16]u8{0 ..< 13 = 0xFF, 13 = 0xEF, 14 = 0xDF, 15 = 0xBF}

@(private = "file", enable_target_feature = LOOK_UP)
blocks_valid :: proc "contextless" (bytes: []u8) -> bool {
	table :: #force_inline proc "contextless" (from: ^$T) -> Block {return intrinsics.unaligned_load((^Block)(from))}
	high :: #force_inline proc "contextless" (b: Block) -> Block {return simd.shr(b, 4)}
	low :: #force_inline proc "contextless" (b: Block) -> Block {return simd.bit_and(b, Block(0x0F))}

	@(enable_target_feature = LOOK_UP)
	check :: #force_inline proc "contextless" (block, before: Block) -> Block {
		first := simd.shuffle(before, block, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30) // the byte before each
		second_last := simd.shuffle(before, block, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29)
		third_last := simd.shuffle(before, block, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28)
		wrong := simd.bit_and(simd.bit_and(look_up(table(&BY_FIRST_HIGH), high(first)), look_up(table(&BY_FIRST_LOW), low(first))), look_up(table(&BY_SECOND_HIGH), high(block)))
		// A lead byte of 3 or 4 two before, or of 4 three before, leaves the top bit here. Then there have to be two continuations, and otherwise there can't be.
		asked := simd.bit_or(simd.saturating_sub(second_last, Block(0xE0 - 0x80)), simd.saturating_sub(third_last, Block(0xF0 - 0x80)))
		return simd.bit_xor(wrong, simd.bit_and(asked, Block(0x80)))
	}

	// Not 0 if the next block has to begin with the rest of a character.
	cut_short :: #force_inline proc "contextless" (block: Block) -> Block {return simd.saturating_sub(block, table(&LAST_WHOLE))}

	wrong, before: Block
	at := 0
	// Two blocks at a time. Whether one alone is all ASCII is anyone's guess in most languages, and when the CPU guesses wrong that costs more than a check.
	for ; len(bytes) - at >= 2 * size_of(Block); at += 2 * size_of(Block) {
		a, b := block_at(bytes, at), block_at(bytes, at + size_of(Block))
		if all_ascii(simd.bit_or(a, b)) do wrong = simd.bit_or(wrong, cut_short(before))
		else do wrong = simd.bit_or(wrong, simd.bit_or(check(a, before), check(b, a)))
		before = b
	}
	rest := bytes[at:]
	if short_ascii(rest) do return simd.reduce_or(simd.bit_or(wrong, cut_short(before))) == 0
	for ; len(rest) >= size_of(Block); rest = rest[size_of(Block):] {
		block := block_at(rest, 0)
		wrong = simd.bit_or(wrong, check(block, before))
		before = block
	}
	// What's left has nothing but zeros after it, which are ASCII, so a character that's cut short at the end is seen as one that's cut short by another.
	wrong = simd.bit_or(wrong, check(transmute(Block)in_words(rest), before))
	return simd.reduce_or(wrong) == 0
}
