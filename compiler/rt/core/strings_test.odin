#+build !wasi
package core

import "core:sync"
import "core:testing"

import "../abi"

@(private)
made_of :: proc(text: string) -> ^abi.String {
	return sl_string_copy(raw_data(text), i64(len(text)))
}

// Holds a new string to what it should be, and lets go of it: its text, the NUL after it, and that nobody else has it.
@(private)
is_new :: proc(t: ^testing.T, made: ^abi.String, want: string, loc := #caller_location) {
	testing.expect_value(t, text_of(made), want, loc)
	testing.expect_value(t, made.bytes[made.len], 0, loc)
	testing.expect_value(t, made.refs, 1, loc)
	release(made)
}

// Leaves ones where a string of this many bytes is made next, as new memory isn't always zeros.
@(private)
leave_ones :: proc(length: int) {
	s, bytes := new_string(length)
	for &b in bytes do b = 0xFF
	s.bytes[length] = 0xFF
	release(s)
}

// What a failure said last on this thread. In a program with tasks it comes back, as here, so what comes after it is tested too.
@(private)
said_on_failing :: proc(t: ^testing.T) -> string {
	return string(cstring(raw_data(failure[:])))
}
@(thread_local, private = "file")
failure: [256]u8

@(private)
catch_failures :: proc() {
	sync.atomic_store(&sl_panic_soft_hook, proc "c" (place, why: cstring) {
		failure = {}
		copy(failure[:255], string(why))
	})
	failure = {}
	sl_where = "test:1"
}

@(test)
compares :: proc(t: ^testing.T) {
	in_order := []string{"", "\x00", "A", "a", "a string longer than sixteen", "a string longer than sixty", "aa", "ab", "b", "\u00E9", "\U0001F600"}
	for a, i in in_order do for b, j in in_order {
		x, y := made_of(a), made_of(b)
		testing.expect_value(t, sl_string_eq(x, y), i == j)
		order := sl_string_cmp(x, y)
		testing.expectf(t, (order < 0) == (i < j) && (order > 0) == (i > j), "%q and %q: %d", a, b, order)
		release(x)
		release(y)
	}
}

@(test)
changes_case_in_place_if_it_can :: proc(t: ^testing.T) {
	TEXT, LOWER, UPPER :: "@AZ[`az{ \u00C9 and more than 16", "@az[`az{ \u00C9 and more than 16", "@AZ[`AZ{ \u00C9 AND MORE THAN 16"
	mine := made_of(TEXT)
	testing.expect_value(t, sl_string_lower(mine), mine)
	is_new(t, mine, LOWER)

	shared := made_of(TEXT)
	retain(shared)
	is_new(t, sl_string_upper(shared), UPPER)
	is_new(t, shared, TEXT) // it took the count it was given, and no more
}

@(test)
trims_white_space :: proc(t: ^testing.T) {
	s := made_of(" \t\n\v\f\r a b \x1F\u00A0 ")
	defer release(s)
	is_new(t, sl_string_trim(s), "a b \x1F\u00A0")
	is_new(t, sl_string_trim_ends(s, true, false), "a b \x1F\u00A0 ")
	is_new(t, sl_string_trim_ends(s, false, true), " \t\n\v\f\r a b \x1F\u00A0")
	blank := made_of("  \n ")
	defer release(blank)
	is_new(t, sl_string_trim(blank), "")
}

@(test)
finds_parts :: proc(t: ^testing.T) {
	Case :: struct {
		text, part:        string,
		from, first, last: i64,
	}
	for c in ([]Case {
		{"", "", 0, 0, 0}, {"", "a", 0, -1, -1}, {"abc", "", 1, 1, 3}, {"abc", "", 3, 3, 3}, {"abc", "", 4, -1, 3}, {"abc", "abcd", 0, -1, -1}, {"abcabc", "c", 0, 2, 5},
		{"abcabc", "c", 3, 5, 5}, {"abcabc", "bc", -7, 1, 4}, {"abcabc", "bc", 2, 4, 4}, {"aaaa", "aa", 0, 0, 2}, {"aaaa", "aa", 1, 1, 2}, {"aaaa", "aa", 3, -1, 2},
		{"abcabc", "bc", min(i64), 1, 4}, {"abc", "a", 0, 0, 0}, {"abc", "a", 1, -1, 0}, {"abc", "abc", 0, 0, 0}, {"abc", "c", max(i64), -1, 2},
	}) {
		s, part := made_of(c.text), made_of(c.part)
		testing.expectf(t, sl_string_index_of(s, part, c.from) == c.first, "%v: first at %d", c, sl_string_index_of(s, part, c.from))
		testing.expectf(t, sl_string_last_index_of(s, part) == c.last, "%v: last at %d", c, sl_string_last_index_of(s, part))
		testing.expectf(t, sl_string_contains(s, part) == (c.last >= 0), "%v: contains it", c)
		release(s)
		release(part)
	}
	s, start, end, longer := made_of("start and end"), made_of("start"), made_of("end"), made_of("start and end.")
	testing.expect(t, sl_string_starts_with(s, start) && !sl_string_starts_with(s, end) && !sl_string_starts_with(s, longer) && sl_string_starts_with(s, s))
	testing.expect(t, sl_string_ends_with(s, end) && !sl_string_ends_with(s, start) && !sl_string_ends_with(s, longer) && sl_string_ends_with(s, s))
	for o in ([?]^abi.String{s, start, end, longer}) do release(o)
}

@(test)
replaces_every_match :: proc(t: ^testing.T) {
	for c in ([][4]string {
		{"a,b,,c", ",", "; ", "a; b; ; c"}, {"aaaaa", "aa", "b", "bba"}, {"abcabc", "abc", "", ""}, {"xyx", "x", "xx", "xxyxx"}, {"ab", "ab", "ab", "ab"},
	}) {
		is_new(t, sl_string_replace(made_of(c[0]), made_of(c[1]), made_of(c[2])), c[3])
	}
	// It takes all three, and with nothing to replace, `s` comes back as it is.
	s, part, other := made_of("text"), made_of("x!"), made_of("y")
	for o in ([?]^abi.String{s, part, other}) do retain(o)
	testing.expect_value(t, sl_string_replace(s, part, other), s)
	testing.expect_value(t, [3]u32{s.refs, part.refs, other.refs}, [3]u32{2, 1, 1})
	release(part)
	part = made_of("")
	testing.expect_value(t, sl_string_replace(s, part, other), s)
	testing.expect_value(t, s.refs, 2)
	retain(s)
	retain(s)
	retain(s)
	is_new(t, sl_string_replace(s, s, s), "text") // as all three at once
	testing.expect_value(t, s.refs, 2)
	release(s)
	release(s)
}

@(test)
splits :: proc(t: ^testing.T) {
	How :: enum {Lines, Words, On}
	Case :: struct {
		text:      string,
		how:       How,
		separator: string,
		want:      []string,
	}
	for c in ([]Case {
		{"", .On, ",", {""}}, {"a,b,", .On, ",", {"a", "b", ""}}, {",", .On, ",", {"", ""}}, {"a--b-c", .On, "--", {"a", "b-c"}}, {"aaa", .On, "aa", {"", "a"}},
		{"", .On, "", {}}, {"a\u00E9\u20AC\U0001F600", .On, "", {"a", "\u00E9", "\u20AC", "\U0001F600"}},
		{"", .Lines, "", {}}, {"one\ntwo\r\n\nfour", .Lines, "", {"one", "two", "", "four"}}, {"\r\n\r", .Lines, "", {"", "\r"}}, {"a\n", .Lines, "", {"a"}},
		{"", .Words, "", {}}, {" \t", .Words, "", {}}, {"  one two\n three ", .Words, "", {"one", "two", "three"}}, {"1 2 3 4 5 6", .Words, "", {"1", "2", "3", "4", "5", "6"}},
	}) {
		list: struct {
			using list: abi.String_List,
			inside:     [2]abi.Word(^abi.String),
		}
		list.cap, list.items = 2, raw_data(list.inside[:])
		s, separator := made_of(c.text), made_of(c.separator)
		switch c.how {
		case .On: sl_string_split_on(s, separator, &list)
		case .Lines, .Words: sl_string_split(s, c.how == .Lines, &list)
		}
		testing.expectf(t, list.length == i64(len(c.want)), "%v: %d parts", c, list.length)
		for part, i in list.items[:list.length] do is_new(t, part.value, c.want[i])
		if list.items != raw_data(list.inside[:]) do sl_buf_free(list.items)
		testing.expect_value(t, s.refs, 1)
		release(s)
		release(separator)
	}
}

@(test)
slices_at_characters :: proc(t: ^testing.T) {
	catch_failures()
	s := made_of("a\u20ACb")
	defer release(s)
	is_new(t, sl_string_slice(s, 1, 4), "\u20AC")
	is_new(t, sl_string_slice(s, 4, TO_END), "b")
	is_new(t, sl_string_slice(s, 5, 5), "")
	testing.expect_value(t, sl_string_char_at(s, 1), 0x20AC)
	testing.expect_value(t, sl_string_byte_at(s, 1), 0xE2)
	testing.expect_value(t, said_on_failing(t), "")

	is_new(t, sl_string_slice(s, 2, 9), "")
	testing.expect_value(t, said_on_failing(t), "slice(2, 9) is out of range for a string of 5 bytes")
	is_new(t, sl_string_slice(s, 4, 3), "")
	testing.expect_value(t, said_on_failing(t), "slice(4, 3) is out of range for a string of 5 bytes")
	is_new(t, sl_string_slice(s, -1, 4), "")
	testing.expect_value(t, said_on_failing(t), "slice(-1, 4) is out of range for a string of 5 bytes")
	is_new(t, sl_string_slice(s, 9, TO_END), "") // whose end is said as what it stands for
	testing.expect_value(t, said_on_failing(t), "slice(9, 5) is out of range for a string of 5 bytes")
	is_new(t, sl_string_slice(s, 2, 5), "")
	testing.expect_value(t, said_on_failing(t), "byte 2 is in the middle of a character")
	is_new(t, sl_string_slice(s, 1, 3), "")
	testing.expect_value(t, said_on_failing(t), "byte 3 is in the middle of a character")
	testing.expect_value(t, sl_string_char_at(s, 2), 0)
	testing.expect_value(t, said_on_failing(t), "byte 2 is in the middle of a character")
	testing.expect_value(t, sl_string_char_at(s, 5), 0)
	testing.expect_value(t, said_on_failing(t), "byte 5 is out of range for a string of 5 bytes")
	testing.expect_value(t, sl_string_byte_at(s, -1), 0)
	testing.expect_value(t, said_on_failing(t), "byte -1 is out of range for a string of 5 bytes")
	s.bytes[5] = 'x' // the NUL after it, which isn't one of its bytes
	testing.expect_value(t, sl_string_byte_at(s, 5), 0)
	testing.expect_value(t, said_on_failing(t), "byte 5 is out of range for a string of 5 bytes")
	s.bytes[5] = 0
}
