#+build !wasi
package core

import "core:slice"
import "core:testing"
import "core:unicode/utf8"

import "../abi"
import "../libc"

// Checked both ways at once, against `core`'s own.
@(private = "file")
agrees :: proc(t: ^testing.T, text: []u8, loc := #caller_location) {
	want := utf8.valid_string(string(text))
	if utf8_valid(text) != want do testing.expectf(t, false, "%2x: it should be %v", text, want, loc = loc)
	if (valid_until(text, 0) == len(text)) != want do testing.expectf(t, false, "%2x: it should be %v, a character at a time", text, want, loc = loc)
}

// Every sequence of two bytes, and those of three and four from around each limit, at each place where a block ends in them, with ASCII around them, and with the
// text cut after each of their bytes.
@(test)
knows_valid_utf8_at_every_place :: proc(t: ^testing.T) {
	EDGES := [?]u8{0x00, 0x7F, 0x80, 0x8F, 0x90, 0x9F, 0xA0, 0xBF, 0xC0, 0xC1, 0xC2, 0xDF, 0xE0, 0xE1, 0xED, 0xEF, 0xF0, 0xF1, 0xF4, 0xF5, 0xFF}
	text: [40]u8
	for start in 12 ..= 16 {
		try :: proc(t: ^testing.T, text: ^[40]u8, start: int, bytes: []u8) {
			text^ = 'a'
			copy(text[start:], bytes)
			agrees(t, text[:])
			for i in 1 ..= len(bytes) do agrees(t, text[:start + i])
		}
		for a in 0 ..< 256 do for b in 0 ..< 256 do try(t, &text, start, {u8(a), u8(b)})
		for a in EDGES[10:] do for b in EDGES do for c in EDGES do try(t, &text, start, {a, b, c})
		for a in EDGES[16:] do for b in EDGES do for c in EDGES do for d in EDGES[1:9] do try(t, &text, start, {a, b, c, d})
	}
}

@(test)
knows_every_character :: proc(t: ^testing.T) {
	text: [24]u8
	for c in rune(0) ..= utf8.MAX_RUNE {
		if c >= 0xD800 && c <= 0xDFFF do continue // surrogates, which aren't characters
		encoded, size := utf8.encode_rune(c)
		start := 11 + int(c) % 6
		text = 'a'
		copy(text[start:], encoded[:size])
		if !utf8_valid(text[:]) || utf8_valid(text[:start + size - 1]) != (size == 1) do testing.expectf(t, false, "%v", c)
		s := abi.String{bytes = raw_data(text[:]), len = len(text)}
		next: i64
		got := sl_char_decode(&s, i64(start), &next)
		if got != u32(c) || next != i64(start + size) do testing.expectf(t, false, "%v came out as %v, and the next one at %d", c, rune(got), next)
	}
}

// Characters of every length, one after another, as they cross from one block to the next, and with one byte broken.
@(test)
knows_text_of_many_blocks :: proc(t: ^testing.T) {
	PATTERN :: "a\u00E9\u20AC\U0001F600b\uFFFD\U0010FFFFxyz"
	whole: [600]u8
	for i := 0; i < len(whole); i += len(PATTERN) do copy(whole[i:], PATTERN)
	for from in 0 ..< len(PATTERN) do for to in from ..< from + 120 do agrees(t, whole[from:to])
	for from in 0 ..< len(whole) do agrees(t, whole[from:])
	for broken in 0 ..< 200 {
		was := whole[broken]
		for with in ([?]u8{0x00, 0x80, 0xC3, 0xE2, 0xF0, 0xFF}) {
			whole[broken] = with
			agrees(t, whole[:200])
		}
		whole[broken] = was
	}
}

// One thing that doesn't belong, at each place in ASCII of each length. How it's looked at depends on how long it is and on which blocks are all ASCII.
@(test)
finds_one_thing_wrong_at_every_place :: proc(t: ^testing.T) {
	text: [140]u8
	for length in 1 ..= len(text) do for at in 0 ..< length do for wrong in ([?]string{"\x80", "\xC3", "\xE2\x82", "\xF0\x9F\x98"}) {
		text = 'a'
		copy(text[at:length], wrong)
		agrees(t, text[:length])
	}
}

// Up against a page that can't be read, where looking past the end would be a crash.
@(test)
reads_nothing_past_the_end :: proc(t: ^testing.T) {
	PAGE :: 65536 // a multiple of every system's
	pages := ([^]u8)(libc.mmap(nil, 2 * PAGE, {.READ, .WRITE}, {.PRIVATE, .ANONYMOUS}))[:2 * PAGE]
	defer libc.munmap(raw_data(pages), 2 * PAGE)
	testing.expect(t, libc.mprotect(raw_data(pages[PAGE:]), PAGE, {}) == .OK)
	for n in 0 ..= 100 {
		text := pages[PAGE - n:PAGE]
		slice.fill(text, 'a')
		testing.expect(t, utf8_valid(text))
		if n > 0 {
			text[n - 1] = 0xF0
			testing.expect(t, !utf8_valid(text))
			s := abi.String{bytes = raw_data(text), len = i64(n)}
			next: i64
			testing.expect_value(t, sl_char_decode(&s, i64(n - 1), &next), 0xFFFD)
			testing.expect_value(t, next, i64(n))
		}
	}
}

@(test)
replaces_what_is_not_part_of_a_character :: proc(t: ^testing.T) {
	Case :: struct {
		from, to: string,
	}
	for c in ([]Case {
		{"", ""}, {"plain", "plain"}, {"\xFF", "\uFFFD"}, {"a\xFFb", "a\uFFFDb"}, {"\xE2\x82", "\uFFFD\uFFFD"}, {"\xE2\x82\xAC\xAC", "\u20AC\uFFFD"},
		{"\xF0\x9F\x98x\xF0\x9F\x98\x80", "\uFFFD\uFFFD\uFFFDx\U0001F600"}, {"\xED\xA0\x80 is a surrogate", "\uFFFD\uFFFD\uFFFD is a surrogate"},
		{"a long text in ASCII, and \xC0\xAF, which is overlong", "a long text in ASCII, and \uFFFD\uFFFD, which is overlong"},
	}) {
		leave_ones(len(c.from) * 3)
		copied := sl_string_copy_valid(raw_data(c.from), i64(len(c.from)))
		testing.expect_value(t, text_of(copied), c.to)
		testing.expect_value(t, copied.bytes[copied.len], 0)
		release(copied)

		// It takes the one it's given, and gives it back if there was nothing to do.
		given := sl_string_copy(raw_data(c.from), i64(len(c.from)))
		retain(given)
		made := sl_string_make_valid(given)
		testing.expect_value(t, text_of(made), c.to)
		testing.expect_value(t, made == given, c.from == c.to)
		testing.expect_value(t, given.refs, made == given ? 2 : 1)
		release(made)
		release(given)
	}
}

// It's made in room for the most it could be, which is 3 times as much, and shouldn't be kept there.
@(test)
gives_back_the_room_that_replacing_left :: proc(t: ^testing.T) {
	LENGTH :: 100_000
	from := make([]u8, LENGTH)
	defer delete(from)
	slice.fill(from, 'a')
	from[LENGTH / 2] = 0xFF
	made := sl_string_copy_valid(raw_data(from), LENGTH)
	defer release(made)
	testing.expect_value(t, made.len, LENGTH + 2)
	testing.expect_value(t, text_of(made)[LENGTH / 2 - 1:][:5], "a\uFFFDa")
	testing.expect_value(t, made.bytes[made.len], 0)
	testing.expect(t, libc.malloc_usable_size(made) < LENGTH * 11 / 10)
}
