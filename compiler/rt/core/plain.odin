package core

import "core:c"

import "../abi"
import "../libc"

// Text in memory from malloc, for what the blocking pool's threads work on. A program's own strings are counted, and a count isn't atomic, so those threads get
// none. It ends with a NUL, as the system wants it, which isn't in its count. Nothing here returns without the memory: it ends the program.
@(private)
Plain_Text :: Pile(u8)

@(private)
plain_add :: proc "contextless" (to: ^Plain_Text, parts: ..string) {
	need := to.count + 1
	for part in parts do need += len(part)
	if need > to.room do resize(to, max(need, to.room * 2))
	for part in parts do to.count += copy(to.items[to.count:][:len(part)], part)
	to.items[to.count] = 0
}

@(private)
plain_add_number :: proc "contextless" (to: ^Plain_Text, number: u64) {
	digits: [20]u8 = ---
	first, left := len(digits), number
	for {
		first -= 1
		digits[first] = '0' + u8(left % 10)
		left /= 10
		if left == 0 do break
	}
	plain_add(to, string(digits[first:]))
}

// Keeps its first `length` bytes.
@(private)
plain_cut :: proc "contextless" (text: ^Plain_Text, length: int) {
	text.count = length
	text.items[length] = 0
}

@(private)
plain_set :: proc "contextless" (text: ^Plain_Text, parts: ..string) {
	text.count = 0
	plain_add(text, ..parts)
}

// For the system, until the text changes.
@(private)
plain_c :: #force_inline proc "contextless" (text: Plain_Text) -> cstring {
	return cstring(text.items)
}

@(private)
plain_string :: #force_inline proc "contextless" (text: Plain_Text) -> string {
	return string(all(text))
}

@(private)
plain_copy :: proc "contextless" (text: cstring) -> cstring {
	copied := libc.strdup(text)
	if copied == nil do libc.abort()
	return copied
}

@(private)
plain_free :: proc "contextless" (text: cstring) {
	libc.free(rawptr(text))
}

@(private)
sort :: proc "contextless" (pile: Pile($T), compare: proc "c" (a, b: rawptr) -> c.int) {
	if pile.count > 1 do libc.qsort(pile.items, uint(pile.count), size_of(T), compare)
}

// What a C string has before its NUL, and nothing if it's nil. `string(text)` has that too, and looks for the NUL a byte at a time, which shows in a timing.
@(private)
text_in :: #force_inline proc "contextless" (text: cstring) -> string {
	return string(([^]u8)(text)[:libc.strlen(text)]) if text != nil else ""
}

// A counted string of what the system gave, for the thread whose program it is.
@(private)
string_of :: proc "contextless" (text: cstring) -> ^abi.String {
	return sl_string_copy_valid(([^]u8)(text), i64(libc.strlen(text)))
}

// The system would stop at a NUL, so `/etc/passwd\0.png` would pass a check for `.png` and read /etc/passwd. A request's decoded `%00` is exactly that.
@(private)
has_nul :: proc "contextless" (s: ^abi.String) -> bool {
	return libc.memchr(s.bytes, 0, uint(s.len)) != nil
}

// Puts these after one another, and a NUL after them. What doesn't fit is left out, and then it isn't `whole`.
@(private)
fit_into :: proc "contextless" (into: []u8, parts: ..string) -> (text: string, whole: bool) {
	length := 0
	whole = true
	for part in parts {
		copied := copy(into[length:len(into) - 1], part)
		length += copied
		if copied < len(part) do whole = false
	}
	into[length] = 0
	return string(into[:length]), whole
}

// Where `part` first is in a text, or -1.
@(private)
index_in :: proc "contextless" (text, part: string) -> int {
	at, found := find(transmute([]u8)text, transmute([]u8)part)
	return at if found else -1
}

// Where the last of a byte is, or -1.
@(private)
last_of :: proc "contextless" (text: string, byte: u8) -> int {
	for at := len(text) - 1; at >= 0; at -= 1 do if text[at] == byte do return at
	return -1
}

@(private)
starts_with :: proc "contextless" (text, start: string) -> bool {
	return len(text) >= len(start) && text[:len(start)] == start
}

// The text without `end`, if that's what it ends with.
@(private)
without_end :: proc "contextless" (text, end: string) -> string {
	return text[:len(text) - len(end)] if len(text) >= len(end) && text[len(text) - len(end):] == end else text
}
