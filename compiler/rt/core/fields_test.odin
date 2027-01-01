#+build !wasi
package core

import "core:testing"

@(private = "file")
unsafe_from :: proc(text: []u8) -> int {
	return int(uintptr(sl_field_unsafe_at(raw_data(text), raw_data(text)[len(text):])) - uintptr(raw_data(text)))
}

@(test)
finds_what_a_field_cannot_hold :: proc(t: ^testing.T) {
	// Each length has an allocation of its own size, so the sanitizer sees a read past its end.
	for length in 0 ..= 70 {
		text := make([]u8, length + 1)
		defer delete(text)
		value := text[:length]
		for &b, i in value do b = i % 9 == 4 ? '\t' : i % 7 == 3 ? 0xC3 : 'a' + u8(i % 26) // a tab can be in one, and so can what isn't ASCII
		text[length] = '\n' // right after the end, where it doesn't count
		testing.expectf(t, unsafe_from(value) == length, "%d bytes: %d", length, unsafe_from(value))
		for &b, at in value {
			was := b
			for bad in ([]u8{0, 1, '\b', '\n', '\r', 0x1F, 0x7F}) {
				b = bad
				testing.expectf(t, unsafe_from(value) == at, "%d bytes with %d at %d: %d", length, bad, at, unsafe_from(value))
			}
			value[length - 1] = '\r' // a later one doesn't matter
			testing.expectf(t, unsafe_from(value) == at, "%d bytes with two from %d: %d", length, at, unsafe_from(value))
			value[length - 1] = 'z'
			b = at == length - 1 ? 'z' : was
		}
	}
}

@(test)
knows_every_byte_that_a_field_cannot_hold :: proc(t: ^testing.T) {
	for value in 0 ..< 256 {
		unsafe := value < 0x20 && value != '\t' || value == 0x7F
		for length in ([]int{1, 5, 9, 16, 33}) {
			text: [33]u8 = 'x'
			for at in 0 ..< length {
				text[at] = u8(value)
				testing.expectf(t, unsafe_from(text[:length]) == (unsafe ? at : length), "0x%2x at %d of %d: %d", value, at, length, unsafe_from(text[:length]))
				text[at] = 'x'
			}
		}
	}
}
