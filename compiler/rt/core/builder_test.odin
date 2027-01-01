#+build !wasi
package core

import "core:slice"
import "core:testing"
import "core:unicode/utf8"

import "../abi"

@(test)
copies_just_what_it_is_given :: proc(t: ^testing.T) {
	from: [80]u8
	for &b, i in from do b = u8(i + 1)
	for n in 0 ..= 70 {
		to: [80]u8
		copy_bytes(&to[1], from[:n])
		testing.expectf(t, to[0] == 0 && slice.equal(to[1:][:n], from[:n]) && slice.all_of(to[1 + n:], 0), "%d bytes: %v", n, to)
	}
}

// What one of the builder's procedures writes of a value.
@(private)
written :: proc(write: proc "c" (b: ^abi.Builder, value: $T), value: T) -> ^abi.String {
	b: abi.Builder
	sl_b_init(&b)
	write(&b, value)
	return sl_b_finish(&b)
}

// It starts with room in itself, and doubles that. The NUL after the text has to fit as well.
@(test)
builds_text_of_any_length :: proc(t: ^testing.T) {
	from: [500]u8
	for &b, i in from do b = 'a' + u8(i % 26)
	for size in 0 ..= len(from) do for step in ([]int{1, 7, 500}) {
		b: abi.Builder
		sl_b_init(&b)
		for at := 0; at < size; at += step do sl_b_bytes(&b, &from[at], i64(min(step, size - at)))
		is_new(t, sl_b_finish(&b), string(from[:size]))
	}
}

@(test)
goes_on_with_a_string_that_nobody_else_has :: proc(t: ^testing.T) {
	long := "more than a builder has room for in itself, which is a hundred and twelve bytes, so that what it makes is a buffer of its own."
	b: abi.Builder
	sl_b_init(&b)
	write_text(&b, long)
	made := sl_b_finish(&b)
	bytes := made.bytes
	sl_b_adopt(&b, made)
	testing.expect_value(t, b.bytes, bytes)
	made = sl_b_finish(&b)

	retain(made)
	sl_b_adopt(&b, made)
	testing.expect(t, b.bytes != bytes)
	sl_b_bool(&b, true)
	again := sl_b_finish(&b)
	testing.expect_value(t, text_of(again)[len(long):], "true")
	release(again)
	is_new(t, made, long)

	sl_b_adopt(&b, made_of("short"))
	sl_b_bool(&b, false)
	is_new(t, sl_b_finish(&b), "shortfalse")
}

@(test)
quotes_text_as_a_literal_does :: proc(t: ^testing.T) {
	for c in ([][2]string {
		{"", `""`},
		{"plain \u00E9 \U0001F600", "\"plain \u00E9 \U0001F600\""},
		{`a "b" \ 'c'`, `"a \"b\" \\ 'c'"`},
		{"\n\t\r\x00\x1b", `"\n\t\r\0\e"`},
		{"\x01\x1f\x7f", `"\x01\x1F\x7F"`},
		{"$ ${x} $", `"$ \${x} $"`},
	}) {
		s := made_of(c[0])
		is_new(t, written(sl_b_quoted, s), c[1])
		release(s)
	}
	quoted := []struct {
		c:    u32,
		want: string,
	}{{'a', "'a'"}, {'\'', `'\''`}, {'"', `'"'`}, {'\\', `'\\'`}, {'\n', `'\n'`}, {'$', "'$'"}, {0x7F, `'\x7F'`}, {0xE9, "'\u00E9'"}}
	for q in quoted do is_new(t, written(sl_b_char_quoted, q.c), q.want)
}

@(test)
writes_characters :: proc(t: ^testing.T) {
	for c in ([]u32{0, 0x7F, 0x80, 0x7FF, 0x800, 0xD7FF, 0xE000, 0xFFFF, 0x10000, 0x10FFFF}) {
		bytes, size := utf8.encode_rune(rune(c))
		is_new(t, written(sl_b_char, c), string(bytes[:size]))
	}
}
