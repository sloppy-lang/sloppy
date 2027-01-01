package core

import "../abi"
import "../libc"

// What a program does with a `string`. Places in one are byte offsets, as its `length` is.

// A new string of `length` bytes, which are the caller's to write. They're right after the object, with a NUL after them, so a string is one allocation, and freeing
// it needs no `drop`.
new_string :: #force_inline proc "contextless" (length: int) -> (s: ^abi.String, bytes: []u8) {
	s = (^abi.String)(new_block(size_of(abi.String) + uint(length) + 1))
	start_object(s, nil)
	s.bytes, s.len = ([^]u8)(s)[size_of(abi.String):], i64(length)
	s.bytes[length] = 0
	return s, s.bytes[:length]
}

// A size that was worked out in 64 bits, as what it's asked for in. As WebAssembly that has 32, which what's longer than what's there already can go past, and
// there's no memory for that much.
fit :: #force_inline proc "contextless" ($T: typeid, size: i64) -> T {
	when size_of(T) < size_of(i64) do if size > i64(max(T)) do libc.abort()
	return T(size)
}

@(private)
new_string_of :: #force_inline proc "contextless" (from: []u8) -> ^abi.String {
	s, to := new_string(len(from))
	if len(from) > 0 do copy_bytes(raw_data(to), from)
	return s
}

// What's given after something failed. A program with tasks goes on with it for a moment, before it unwinds.
@(private, cold)
empty_string :: proc "contextless" () -> ^abi.String {
	return new_string_of({})
}

@(export)
sl_string_copy :: proc "c" (bytes: [^]u8, len: i64) -> ^abi.String {
	invariant(len >= 0) // a length that C worked out from two places the wrong way around: the NUL would go in the string's own fields
	return new_string_of(bytes[:len])
}

@(export)
sl_string_eq :: proc "c" (a, b: ^abi.String) -> bool {
	return a == b || equal(bytes_of(a), bytes_of(b))
}

// By their bytes, which is the order of their characters too.
@(export)
sl_string_cmp :: proc "c" (a, b: ^abi.String) -> i32 {
	shared := min(a.len, b.len)
	order := shared > 0 ? libc.memcmp(a.bytes, b.bytes, uint(shared)) : 0
	if order != 0 do return order
	return i32(a.len > b.len) - i32(a.len < b.len)
}

// Only whether the first is less, which is all that a sort asks, and takes less to work out.
@(private)
string_less :: #force_inline proc "contextless" (a, b: ^abi.String) -> bool {
	shared := min(a.len, b.len)
	order := shared > 0 ? libc.memcmp(a.bytes, b.bytes, uint(shared)) : 0
	return a.len < b.len if order == 0 else order < 0
}

@(private)
equal :: #force_inline proc "contextless" (a, b: []u8) -> bool {
	return len(a) == len(b) && (len(a) == 0 || libc.memcmp(raw_data(a), raw_data(b), len(a)) == 0)
}

@(export)
sl_string_lower :: proc "c" (s: ^abi.String) -> ^abi.String {
	made, _ := change_ascii_case(s, 'A')
	return made
}

@(export)
sl_string_upper :: proc "c" (s: ^abi.String) -> ^abi.String {
	made, _ := change_ascii_case(s, 'a')
	return made
}

// `from` is the first letter of the case that changes. The text is reused if nothing else holds it, which a move of its last use makes possible. It also says whether
// there was nothing but ASCII in it.
change_ascii_case :: #force_inline proc "contextless" (s: ^abi.String, from: u8) -> (made: ^abi.String, all_ascii: bool) {
	// A letter's case is one bit. There's no branch here, so LLVM makes it 16 bytes at a time.
	changed :: #force_inline proc "contextless" (b, from: u8) -> u8 {return b ~ u8(b - from < 26) << 5}
	seen: u8
	if unique(s) {
		for &b in bytes_of(s) {
			seen |= b
			b = changed(b, from)
		}
		return s, seen < 0x80
	}
	to: []u8
	made, to = new_string(int(s.len))
	for b, i in bytes_of(s) {
		seen |= b
		to[i] = changed(b, from)
	}
	release(s)
	return made, seen < 0x80
}

// What ASCII has of white space: the space, and tab to carriage return.
is_space :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == ' ' || b - '\t' < 5
}

@(export)
sl_string_trim :: proc "c" (s: ^abi.String) -> ^abi.String {
	return sl_string_trim_ends(s, true, true)
}

@(export)
sl_string_trim_ends :: proc "c" (s: ^abi.String, start, end: bool) -> ^abi.String {
	text := bytes_of(s)
	if start do for len(text) > 0 && is_space(text[0]) do text = text[1:]
	if end do for len(text) > 0 && is_space(text[len(text) - 1]) do text = text[:len(text) - 1]
	return new_string_of(text)
}

// Where `part` first is. An empty one is at the front of anything.
@(private)
find :: proc "contextless" (text, part: []u8) -> (at: int, found: bool) {
	if len(part) == 0 do return 0, true
	if len(text) < len(part) do return 0, false
	here: rawptr
	if len(part) == 1 do here = libc.memchr(raw_data(text), i32(part[0]), len(text)) // usually a separator, and memmem takes longer to get going
	else do here = libc.memmem(raw_data(text), len(text), raw_data(part), len(part))
	if here == nil do return 0, false
	return int(uintptr(here) - uintptr(raw_data(text))), true
}

@(export)
sl_string_contains :: proc "c" (s, part: ^abi.String) -> bool {
	_, found := find(bytes_of(s), bytes_of(part))
	return found
}

@(export)
sl_string_starts_with :: proc "c" (s, part: ^abi.String) -> bool {
	return s.len >= part.len && equal(s.bytes[:part.len], bytes_of(part))
}

@(export)
sl_string_ends_with :: proc "c" (s, part: ^abi.String) -> bool {
	return s.len >= part.len && equal(s.bytes[s.len - part.len:s.len], bytes_of(part))
}

// Searching from a byte on. Past the end there's nothing to find, not even an empty string.
@(export)
sl_string_index_of :: proc "c" (s, part: ^abi.String, from: i64) -> i64 {
	start := max(from, 0)
	if start > s.len do return -1
	at, found := find(s.bytes[start:s.len], bytes_of(part))
	return found ? start + i64(at) : -1
}

@(export)
sl_string_last_index_of :: proc "c" (s, part: ^abi.String) -> i64 {
	text, wanted := bytes_of(s), bytes_of(part)
	if len(wanted) == 0 do return s.len
	for at := len(text) - len(wanted); at >= 0; at -= 1 {
		if text[at] == wanted[0] && equal(text[at:][:len(wanted)], wanted) do return i64(at)
	}
	return -1
}

// Every match, from left to right, none of them overlapping. An empty `from` matches nothing. It takes all three, and gives back `s` itself if nothing changes.
@(export)
sl_string_replace :: proc "c" (s, from, to: ^abi.String) -> ^abi.String {
	defer {
		release(from)
		release(to)
	}
	text, part := bytes_of(s), bytes_of(from)
	at, found := find(text, part)
	if !found || len(part) == 0 do return s
	made: abi.Builder = ---
	sl_b_init(&made)
	for found {
		sl_b_bytes(&made, raw_data(text), i64(at))
		sl_b_string(&made, to)
		text = text[at + len(part):]
		at, found = find(text, part)
	}
	sl_b_bytes(&made, raw_data(text), i64(len(text)))
	replaced := sl_b_finish(&made)
	release(s)
	return replaced
}

// Puts a string in a list, which then owns it. What's after the list is the room that a list literal has for its first items.
push_string :: #force_inline proc "contextless" (list: ^abi.String_List, s: ^abi.String) {
	Item :: abi.Word(^abi.String)
	if list.length == list.cap do list.items = ([^]Item)(sl_list_grow(list.items, &list.cap, ([^]abi.String_List)(list)[1:], size_of(Item)))
	list.items[list.length] = {value = s}
	list.length += 1
}

// Like JavaScript's: a separator at the end leaves an empty string after it, no text at all is one empty string, and an empty separator gives the characters.
@(export)
sl_string_split_on :: proc "c" (s, separator: ^abi.String, out: ^abi.String_List) {
	if separator.len == 0 {
		for at: i64 = 0; at < s.len; {
			_, next := char_at(s, at)
			push_string(out, new_string_of(s.bytes[at:next]))
			at = next
		}
		return
	}
	text := bytes_of(s)
	for {
		at := find(text, bytes_of(separator)) or_break
		push_string(out, new_string_of(text[:at]))
		text = text[at + int(separator.len):]
	}
	push_string(out, new_string_of(text))
}

// Into lines, without the `\n` or `\r\n` that ends each, or into what's between white space.
@(export)
sl_string_split :: proc "c" (s: ^abi.String, lines: bool, out: ^abi.String_List) {
	text := bytes_of(s)
	if lines {
		for len(text) > 0 {
			end, more := find(text, {'\n'})
			if !more do end = len(text)
			line := text[:end]
			if more && end > 0 && line[end - 1] == '\r' do line = line[:end - 1]
			push_string(out, new_string_of(line))
			text = text[min(end + 1, len(text)):]
		}
		return
	}
	for at := 0; at < len(text); {
		from := at
		for at < len(text) && !is_space(text[at]) do at += 1
		if at > from do push_string(out, new_string_of(text[from:at]))
		at += 1
	}
}

@(export)
sl_string_byte_at :: proc "c" (s: ^abi.String, at: i64) -> i64 {
	if u64(at) < u64(s.len) do return i64(s.bytes[at])
	out_of_range(s, at)
	return 0
}

@(export)
sl_string_char_at :: proc "c" (s: ^abi.String, at: i64) -> u32 {
	if u64(at) >= u64(s.len) {
		out_of_range(s, at)
		return 0
	}
	if s.bytes[at] & 0xC0 == 0x80 {
		inside_character(at)
		return 0
	}
	c, _ := char_at(s, at)
	return c
}

@(private = "file", cold)
out_of_range :: proc "contextless" (s: ^abi.String, at: i64) {
	why: [128]u8
	libc.snprintf(raw_data(why[:]), len(why), "byte %lld is out of range for a string of %lld bytes", at, s.len)
	fail(sl_where, cstring(raw_data(why[:])))
}

// Whether this is in the middle of a character.
@(private = "file")
in_character :: proc "contextless" (s: ^abi.String, at: i64) -> bool {
	return at < s.len && s.bytes[at] & 0xC0 == 0x80
}

@(private = "file", cold)
inside_character :: proc "contextless" (at: i64) {
	why: [128]u8
	libc.snprintf(raw_data(why[:]), len(why), "byte %lld is in the middle of a character", at)
	fail(sl_where, cstring(raw_data(why[:])))
}

@(private)
TO_END :: max(i64) // what a slice whose end was left out has for it

@(export)
sl_string_slice :: proc "c" (s: ^abi.String, from, to: i64) -> ^abi.String {
	end := to == TO_END ? s.len : to
	switch {
	case from < 0 || end > s.len || from > end: slice_out_of_range(s, from, end)
	case in_character(s, from): inside_character(from)
	case in_character(s, end): inside_character(end)
	case: return new_string_of(s.bytes[from:end])
	}
	return empty_string()
}

@(private = "file", cold)
slice_out_of_range :: proc "contextless" (s: ^abi.String, from, end: i64) {
	why: [128]u8
	libc.snprintf(raw_data(why[:]), len(why), "slice(%lld, %lld) is out of range for a string of %lld bytes", from, end, s.len)
	fail(sl_where, cstring(raw_data(why[:])))
}
