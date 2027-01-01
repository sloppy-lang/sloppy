package core

import "../abi"

// Bytes as text, as RFC 4648 has it: hex, base32 and base64 in both its alphabets, for `Bytes.toHex` and the rest, and for `Bytes` in JSON.

// A `kind` in the prelude is one of these.
@(private = "file")
Encoding :: enum i64 {Hex = 4, Base32, Base64, Base64_Url}

// What's wrong with text that isn't the encoding, by its number in the prelude's `$unbased`.
@(private = "file")
Fault :: enum i64 {None, Not_In_Alphabet, Cut_Short, Bad_Padding, Stray_Bits}

@(private = "file")
LETTERS :: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
@(private = "file")
BASE64, BASE64_URL :: LETTERS + "0123456789+/", LETTERS + "0123456789-_"

// What to take from a character to get what it's worth, as a byte, which wraps. That leaves 0x80 or more for one that isn't in the alphabet: NOT sees to that for
// ASCII, and what's past ASCII is so already. Hex and base32 take either case.
@(private = "file")
NOT :: 0x80
@(private = "file", rodata)
HEX_LESS := [256]u8 {
	0 ..< '0' = NOT, '0' ..= '9' = '0', ':' ..= '@' = NOT, 'A' ..= 'F' = 'A' - 10, 'G' ..= '`' = NOT, 'a' ..= 'f' = 'a' - 10, 'g' ..= 0x7F = NOT,
}
@(private = "file", rodata)
BASE32_LESS := [256]u8 {
	0 ..< '2' = NOT, '2' ..= '7' = '2' - 26, '8' ..= '@' = NOT, 'A' ..= 'Z' = 'A', '[' ..= '`' = NOT, 'a' ..= 'z' = 'a', '{' ..= 0x7F = NOT,
}
@(private = "file", rodata)
BASE64_LESS := [256]u8 {
	0 ..< '+' = NOT, '+' = 256 + '+' - 62, ',' ..= '.' = NOT, '/' = 256 + '/' - 63, '0' ..= '9' = 256 + '0' - 52, ':' ..= '@' = NOT,
	'A' ..= 'Z' = 'A', '[' ..= '`' = NOT, 'a' ..= 'z' = 'a' - 26, '{' ..= 0x7F = NOT,
}
@(private = "file", rodata)
BASE64_URL_LESS := [256]u8 {
	0 ..< '-' = NOT, '-' = 256 + '-' - 62, '.' ..= '/' = NOT, '0' ..= '9' = 256 + '0' - 52, ':' ..= '@' = NOT,
	'A' ..= 'Z' = 'A', '[' ..= '^' = NOT, '_' = '_' - 63, '`' = NOT, 'a' ..= 'z' = 'a' - 26, '{' ..= 0x7F = NOT,
}

// How long `length` bytes are as base64, with `=` up to a whole group of 4 if it's padded.
@(private)
base64_size :: proc "contextless" (length: int, padding: bool) -> int {
	length := i64(length)
	return fit(int, padding ? (length + 2) / 3 * 4 : (length * 4 + 2) / 3)
}

// `to` is `base64_size` long.
@(private)
base64_into :: proc "contextless" (to, from: []u8, url, padding: bool) {
	alphabet := url ? BASE64_URL : BASE64
	groups := len(from) / 3
	for g in 0 ..< groups {
		bytes, text := from[g * 3:][:3], to[g * 4:][:4]
		group := u32(bytes[0]) << 16 | u32(bytes[1]) << 8 | u32(bytes[2])
		text[0], text[1], text[2], text[3] = alphabet[group >> 18], alphabet[group >> 12 & 63], alphabet[group >> 6 & 63], alphabet[group & 63]
	}
	bytes, text := from[groups * 3:], to[groups * 4:]
	if len(bytes) == 0 do return
	group := u32(bytes[0]) << 16 | (len(bytes) == 2 ? u32(bytes[1]) << 8 : 0)
	text[0], text[1] = alphabet[group >> 18], alphabet[group >> 12 & 63]
	if len(bytes) == 2 do text[2] = alphabet[group >> 6 & 63]
	else if padding do text[2] = '='
	if padding do text[3] = '='
}

@(export)
sl_out_base64 :: proc "c" (data: ^abi.String, url, padding: bool) -> ^abi.String {
	from := bytes_of(data)
	s, text := new_string(base64_size(len(from), padding))
	base64_into(text, from, url, padding)
	return s
}

// In capitals. Five whole bytes are eight letters, and what's left over goes a bit at a time.
@(export)
sl_out_base32 :: proc "c" (data: ^abi.String, padding: bool) -> ^abi.String {
	letters := "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
	from := bytes_of(data)
	s, text := new_string(fit(int, padding ? (data.len + 4) / 5 * 8 : (data.len * 8 + 4) / 5))
	groups := len(from) / 5
	for g in 0 ..< groups {
		group: u64
		for b in from[g * 5:][:5] do group = group << 8 | u64(b)
		for &c, i in text[g * 8:][:8] do c = letters[group >> uint(35 - 5 * i) & 31]
	}
	at := groups * 8
	held, bits: uint
	for b in from[groups * 5:] {
		held = held << 8 | uint(b)
		for bits += 8; bits >= 5; at += 1 {
			bits -= 5
			text[at] = letters[held >> bits & 31]
		}
	}
	if bits > 0 {
		text[at] = letters[held << (5 - bits) & 31]
		at += 1
	}
	for &c in text[at:] do c = '='
	return s
}

// A digit is worked out rather than looked up, so LLVM makes this 16 or more bytes at a time.
@(export)
sl_out_hex :: proc "c" (data: ^abi.String) -> ^abi.String {
	digit :: #force_inline proc "contextless" (n: u8) -> u8 {return n + (n < 10 ? '0' : 'a' - 10)}
	from := bytes_of(data)
	s, text := new_string(fit(int, data.len * 2))
	for b, i in from do text[i * 2], text[i * 2 + 1] = digit(b >> 4), digit(b & 15)
	return s
}

// The bytes that text is the encoding of, or nil if it isn't.
@(export)
sl_out_unbase :: proc "c" (text: ^abi.String, kind: i64) -> ^abi.String {
	from, encoding := bytes_of(text), Encoding(kind)
	s, bytes := new_string(most_bytes(len(from), encoding))
	count, fault, _ := decode(bytes, from, encoding)
	if fault != .None {
		release(s)
		return nil
	}
	s.len = i64(count)
	s.bytes[count] = 0
	return s
}

// For text that `sl_out_unbase` gave nil for: the byte where it went wrong times 8, plus what was wrong.
@(export)
sl_out_unbase_fault :: proc "c" (text: ^abi.String, kind: i64) -> i64 {
	from, encoding := bytes_of(text), Encoding(kind)
	bytes := space(u8, most_bytes(len(from), encoding))
	defer give_back(bytes)
	_, fault, at := decode(bytes, from, encoding)
	return i64(at) * 8 + i64(fault)
}

@(private = "file")
bits_each :: proc "contextless" (encoding: Encoding) -> int {return encoding == .Base64_Url ? 6 : int(encoding)}

@(private = "file")
most_bytes :: proc "contextless" (length: int, encoding: Encoding) -> int {return int(i64(length) * i64(bits_each(encoding)) / 8)}

// Writes what `text` is the encoding of, and says how many bytes that is, or else what's wrong and at which byte. All but hex can be padded with `=` to a whole
// group, or not at all. There's one way to write each value apart from its padding and, for hex and base32, its case: nothing from outside the alphabet, a length
// that some number of bytes could have, padding that's all there or not there, and none of the bits left over at the end set.
@(private = "file")
decode :: proc "contextless" (to, text: []u8, encoding: Encoding) -> (count: int, fault: Fault, at: int) {
	less: ^[256]u8
	group: int // how many characters are a whole number of bytes
	switch encoding {
	case .Hex: less, group = &HEX_LESS, 2
	case .Base32: less, group = &BASE32_LESS, 8
	case .Base64: less, group = &BASE64_LESS, 4
	case .Base64_Url: less, group = &BASE64_URL_LESS, 4
	}
	// What's left after the whole groups goes a character at a time, and so does a group with anything else in it, to say what that is.
	n: int
	n, count = decode_groups(to, text, less, group)
	width := uint(bits_each(encoding))
	held, bits: uint
	for ; n < len(text) && !(text[n] == '=' && encoding != .Hex); n += 1 {
		worth := text[n] - less[text[n]]
		if worth >= NOT do return 0, .Not_In_Alphabet, n
		held = (held & 0xFF) << width | uint(worth)
		bits += width
		if bits >= 8 {
			bits -= 8
			to[count] = u8(held >> bits)
			count += 1
		}
	}
	if bits >= width do return 0, .Cut_Short, n
	for c, i in text[n:] do if c != '=' do return 0, .Bad_Padding, n + i
	if n < len(text) && (n % group == 0 || len(text) - n != group - n % group) do return 0, .Bad_Padding, n
	if held & (1 << bits - 1) != 0 do return 0, .Stray_Bits, n - 1
	return count, .None, 0
}

// Whole groups at once, up to the first that has anything else in it, `=` included: how many characters that was, and how many bytes it made.
@(private = "file")
decode_groups :: proc "contextless" (to, text: []u8, less: ^[256]u8, group: int) -> (n, count: int) {
	switch group {
	case 2:
		for ; len(text) - n >= 2; n += 2 {
			a, b := text[n] - less[text[n]], text[n + 1] - less[text[n + 1]]
			if a | b >= NOT do break
			to[count] = a << 4 | b
			count += 1
		}
	case 4:
		for ; len(text) - n >= 4; n += 4 {
			chars, bytes := text[n:][:4], to[count:][:3]
			a, b, c, d := chars[0] - less[chars[0]], chars[1] - less[chars[1]], chars[2] - less[chars[2]], chars[3] - less[chars[3]]
			if a | b | c | d >= NOT do break
			bytes[0], bytes[1], bytes[2] = a << 2 | b >> 4, b << 4 | c >> 2, c << 6 | d
			count += 3
		}
	case 8:
		for ; len(text) - n >= 8; n += 8 {
			value: u64
			seen: u8
			for c in text[n:][:8] {
				worth := c - less[c]
				seen |= worth
				value = value << 5 | u64(worth & 31)
			}
			if seen >= NOT do break
			for &b, i in to[count:][:5] do b = u8(value >> uint(32 - 8 * i))
			count += 5
		}
	}
	return
}
