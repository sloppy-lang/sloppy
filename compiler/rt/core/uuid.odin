package core

import "../abi"
import "../libc"

// RFC 9562's version 4, or 7: the milliseconds since 1970, then where in that millisecond, in 4096ths, as PostgreSQL 18 does, so ones made in order sort in order to
// about a quarter of a microsecond. A test that holds the clock with `time.TestClock` holds this one too. Nil if the system gives no random bytes.
@(export)
sl_uuid_new :: proc "c" (version: i64) -> ^abi.String {
	bytes: [16]u8
	if libc.getentropy(&bytes, size_of(bytes)) != .OK do return nil
	if version == 7 {
		held := sl_clock_held()
		nanos := u64(max(held == NOT_HELD ? unix_ns() : held, 0))
		millis, fraction := nanos / 1_000_000, nanos % 1_000_000 * 4096 / 1_000_000
		for &byte, i in bytes[:6] do byte = u8(millis >> uint(40 - 8 * i))
		bytes[6], bytes[7] = u8(fraction >> 8), u8(fraction)
	}
	bytes[6] = bytes[6] & 0x0f | (version == 7 ? 0x70 : 0x40)
	bytes[8] = bytes[8] & 0x3f | 0x80
	return uuid_text(bytes)
}

// Hex digits of either case, with the hyphens where they go, and nothing else. Gives it in lower case, or nil if it isn't one.
@(export)
sl_uuid_parse :: proc "c" (text: ^abi.String) -> ^abi.String {
	if text.len != 36 do return nil
	bytes: [16]u8
	at := 0
	for &byte, i in bytes {
		if hyphen_before(i) {
			if text.bytes[at] != '-' do return nil
			at += 1
		}
		for digit in text.bytes[at:at + 2] {
			value: u8
			switch digit {
			case '0' ..= '9':
				value = digit - '0'
			case 'a' ..= 'f':
				value = digit - 'a' + 10
			case 'A' ..= 'F':
				value = digit - 'A' + 10
			case:
				return nil
			}
			byte = byte << 4 | value
		}
		at += 2
	}
	return uuid_text(bytes)
}

@(private = "file")
uuid_text :: proc "contextless" (bytes: [16]u8) -> ^abi.String {
	digits := "0123456789abcdef"
	text: [36]u8
	at := 0
	for byte, i in bytes {
		if hyphen_before(i) {
			text[at] = '-'
			at += 1
		}
		text[at], text[at + 1] = digits[byte >> 4], digits[byte & 15]
		at += 2
	}
	return sl_string_copy(raw_data(text[:]), len(text))
}

@(private = "file")
hyphen_before :: proc "contextless" (byte: int) -> bool {
	return byte == 4 || byte == 6 || byte == 8 || byte == 10
}
