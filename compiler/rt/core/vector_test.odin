#+build !wasi
package core

import "core:simd"
import "core:testing"

@(test)
finds_the_first_lane_that_matched :: proc(t: ^testing.T) {
	when VECTORS {
		bytes: [48]u8
		for at in 0 ..< 32 {
			_, found := first(simd.lanes_eq(block_at(bytes[:], at), Block('x')))
			testing.expect(t, !found)
			for lane in 0 ..< 16 {
				bytes[at + lane] = 'x'
				if lane + 1 < 16 do bytes[at + 15] = 'x' // a later one doesn't matter
				got, any := first(simd.lanes_eq(block_at(bytes[:], at), Block('x')))
				testing.expectf(t, any && got == lane, "from %d, lane %d: %v, %d", at, lane, any, got)
				bytes = {}
			}
		}
	}
}

// One byte that JSON has to escape, at each place in text of each length, and one past the end, which isn't looked at.
@(test)
finds_what_json_escapes_at_every_place :: proc(t: ^testing.T) {
	text: [81]u8
	for length in 0 ..< len(text) do for ordinary in ([?]u8{' ', '!', '#', '[', ']', 0x7F, 0x80, 0xFF}) {
		text = ordinary
		text[length] = '"'
		testing.expectf(t, json_plain(text[:length]) == length, "%d of %2x: %d are plain", length, ordinary, json_plain(text[:length]))
		for at in 0 ..< length do for special in ([?]u8{0, 0x1F, '"', '\\'}) {
			text[at] = special
			testing.expectf(t, json_plain(text[:length]) == at, "%d of %2x, with %2x at %d: %d are plain", length, ordinary, special, at, json_plain(text[:length]))
			text[at] = ordinary
		}
	}
}
