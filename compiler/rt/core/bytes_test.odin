#+build !wasi
package core

import "core:testing"

import "../abi"

@(test)
makes_and_slices_bytes :: proc(t: ^testing.T) {
	catch_failures()
	values := []i64{0, 255, 128, 65}
	b := sl_bytes_of(raw_data(values), 4)
	is_new(t, sl_bytes_slice(b, 1, TO_END), "\xFF\x80A")
	is_new(t, sl_bytes_slice(b, 4, 4), "")
	testing.expect_value(t, said_on_failing(t), "")
	is_new(t, sl_bytes_slice(b, -1, 2), "")
	testing.expect_value(t, said_on_failing(t), "slice(-1, 2) is out of range for 4 bytes")
	is_new(t, sl_bytes_slice(b, 3, 2), "")
	testing.expect_value(t, said_on_failing(t), "slice(3, 2) is out of range for 4 bytes")
	is_new(t, sl_bytes_slice(b, 1, 5), "")
	testing.expect_value(t, said_on_failing(t), "slice(1, 5) is out of range for 4 bytes")
	is_new(t, b, "\x00\xFF\x80A")
	values[2] = 256
	is_new(t, sl_bytes_of(raw_data(values), 4), "\x00\xFF")
	testing.expect_value(t, said_on_failing(t), "256 doesn't fit in a byte")
}

// What C does with room: makes it, grows it, and returns some of it, or frees it.
@(test)
takes_back_room_that_c_filled :: proc(t: ^testing.T) {
	catch_failures()
	another := sl_bytes_alloc(1) // so that the set is never empty
	defer sl_bytes_free(another)
	room := sl_bytes_alloc(3)
	copy(room[:3], "abc")
	room = sl_bytes_grow(room, 5000)
	copy(room[3:][:3], "def")
	is_new(t, sl_bytes_adopt({room, 5}, "", ""), "abcde")
	testing.expect_value(t, said_on_failing(t), "")

	is_new(t, sl_bytes_adopt({sl_bytes_grow(nil, 2), 3}, "", "f"), "")
	testing.expect_value(t, said_on_failing(t), "`f` returned 3 bytes from room for 2")
	is_new(t, sl_bytes_adopt({sl_bytes_alloc(2), -1}, "", "f"), "")
	testing.expect_value(t, said_on_failing(t), "`f` returned -1 bytes from room for 2")
	OTHER :: "`f` returned bytes that `sl_bytes_alloc` didn't make, or that were already returned, freed or grown"
	freed := sl_bytes_alloc(1)
	sl_bytes_free(freed)
	text := "not room"
	for what in ([?][^]u8{nil, freed, raw_data(text), ([^]u8)(~uintptr(0))}) {
		catch_failures()
		is_new(t, sl_bytes_adopt({what, 0}, "", "f"), "")
		testing.expect_value(t, said_on_failing(t), OTHER)
	}
	for size in ([?]i64{-1, min(i64), max(i64), max(i64) - size_of(abi.String)}) do testing.expect(t, sl_bytes_alloc(size) == nil)
}

// More at once than the set starts with room for, going in every order.
@(test)
keeps_every_room_apart :: proc(t: ^testing.T) {
	rooms: [300][^]u8
	for &room, i in rooms {
		room = sl_bytes_alloc(8)
		(^int)(room)^ = i
	}
	for step in ([?]int{3, 2, 1}) {
		for i := 0; i < len(rooms); i += step {
			if rooms[i] == nil do continue
			s := sl_bytes_adopt({rooms[i], 8}, "", "")
			testing.expect_value(t, s.len, 8)
			testing.expect_value(t, (^int)(s.bytes)^, i)
			release(s)
			rooms[i] = nil
		}
	}
}

@(test)
changes_bytes_in_place :: proc(t: ^testing.T) {
	catch_failures()
	b := sl_mutbytes_of(raw_data(string("abc")), 3)
	testing.expect(t, sl_mutbytes_reserve(b, 21))
	testing.expect(t, sl_mutbytes_reserve(b, 1000)) // past the 24 that there's always room for
	copy(b.bytes[3:][:1000], "de")
	b.len = 5
	sl_mutbytes_truncate(b, 4)
	retain(b)
	is_new(t, sl_mutbytes_freeze(b), "abcd") // a copy, as something else holds it
	testing.expect_value(t, b.refs, 1)
	testing.expect_value(t, sl_mutbytes_freeze(b), b)
	is_new(t, b, "abcd")

	zeros := sl_mutbytes_zeroed(30)
	for byte in bytes_of(zeros) do testing.expect_value(t, byte, 0)
	sl_mutbytes_truncate(zeros, 31)
	testing.expect_value(t, said_on_failing(t), "can't keep the first 31 of 30 bytes")
	sl_mutbytes_truncate(zeros, -1)
	testing.expect_value(t, said_on_failing(t), "can't keep the first -1 of 30 bytes")
	testing.expect(t, !sl_mutbytes_reserve(zeros, max(i64)))
	testing.expect_value(t, said_on_failing(t), "there's no room for that many bytes")
	testing.expect_value(t, zeros.len, 30)
	release(zeros)
	is_new(t, sl_mutbytes_freeze(sl_mutbytes_zeroed(-1)), "")
	testing.expect_value(t, said_on_failing(t), "a `MutBytes` can't have -1 bytes")
	is_new(t, sl_mutbytes_freeze(sl_mutbytes_capacity(min(i64))), "")
	testing.expect_value(t, said_on_failing(t), "a `MutBytes` can't have -9223372036854775808 bytes")
}
