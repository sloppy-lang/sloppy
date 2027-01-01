#+build !wasi
package core

import "core:strings"
import "core:testing"

import "../abi"

@(private = "file")
parsed :: proc(text: string) -> ^abi.String {
	s := abi.String{len = i64(len(text)), bytes = raw_data(text)}
	return sl_uuid_parse(&s)
}

@(test)
a_uuid_is_read_in_either_case_and_nothing_else_is :: proc(t: ^testing.T) {
	good := "C232AB00-9414-11ec-B3C8-9F6bdeCED846"
	got := parsed(good)
	lower := strings.to_lower(good)
	defer delete(lower)
	if testing.expect(t, got != nil) do testing.expect_value(t, text_of(got), lower)
	release(got)
	// With any one byte something else, it's only a UUID if that's another hex digit, or was a hyphen and still is.
	bytes := transmute([]u8)strings.clone(good)
	defer delete(bytes)
	for &byte, at in bytes {
		was := byte
		for other in 0 ..= 255 {
			byte = u8(other)
			digit := strings.index_byte("0123456789abcdefABCDEF", byte) >= 0
			read := parsed(string(bytes))
			testing.expectf(t, (read != nil) == (was == '-' ? byte == '-' : digit), "%q at %d", rune(byte), at)
			release(read)
		}
		byte = was
	}
	for bad in ([]string{"", good[:35], "C232AB00-9414-11ec-B3C8-9F6bdeCED8460", "C232AB00941411ecB3C89F6bdeCED8460000"}) do testing.expect(t, parsed(bad) == nil, bad)
}

@(test)
a_new_uuid_has_its_version_and_the_time :: proc(t: ^testing.T) {
	check :: proc(t: ^testing.T, version: i64, starts: string) {
		last: string
		for _ in 0 ..< 200 {
			uuid := sl_uuid_new(version)
			defer release(uuid)
			text := text_of(uuid)
			read := parsed(text)
			defer release(read)
			testing.expect(t, read != nil && text_of(read) == text, text)
			testing.expect(t, strings.has_prefix(text, starts) && text[14] == u8('0' + version) && strings.index_byte("89ab", text[19]) >= 0, text)
			testing.expect(t, text != last, text)
			delete(last)
			last = strings.clone(text)
		}
		delete(last)
	}
	check(t, 4, "")
	// The example of RFC 9562, and then 0.75 ms later: 3072 of 4096.
	defer sl_clock_release()
	sl_clock_hold(1645557742000 * 1_000_000)
	check(t, 7, "017f22e2-79b0-7000-")
	sl_clock_hold(1645557742000 * 1_000_000 + 750_000)
	check(t, 7, "017f22e2-79b0-7c00-")
	sl_clock_hold(-5) // before 1970 there's no time it can have
	check(t, 7, "00000000-0000-7000-")
	testing.expect_value(t, sl_clock_held(), -5)
	sl_clock_release()
	testing.expect_value(t, sl_clock_held(), NOT_HELD)
}
