package core

import "base:intrinsics"
import "core:math/bits"
import "core:sync"

import "../abi"
import "../libc"

// The index of a map or a set: open addressing, where each place has the number of an entry, or something below 0 if it's empty. See TABLE_BLOCK in rt/abi.

// Whether too many places in a row are taken around one.
@(export)
sl_table_long :: proc "c" (index: [^]i32, cap: i64, at: u64) -> bool {
	last, run := u64(cap) - 1, 1
	for before := (at - 1) & last; index[before] >= 0 && run <= abi.TABLE_RUN; before = (before - 1) & last do run += 1
	for after := (at + 1) & last; index[after] >= 0 && run <= abi.TABLE_RUN; after = (after + 1) & last do run += 1
	return run > abi.TABLE_RUN
}

// Fills an index from the entries, reading only their hashes, which are `offset` bytes into each. Gives whether too many in a row are taken.
@(export)
sl_table_index :: proc "c" (index: [^]i32, cap: i64, fill: [^]u8, keyed: bool, entries: [^]u8, used: i64, stride, offset: uint) -> bool {
	libc.memset(index, keyed ? 0xfe : 0xff, size_of(i32) * uint(cap))
	counts := cap > abi.TABLE_SMALL ? fill[:cap / abi.TABLE_BLOCK] : nil
	libc.memset(raw_data(counts), 0, len(counts))
	last := u64(cap) - 1
	for i in 0 ..< used {
		hash := intrinsics.unaligned_load((^u64)(entries[uint(i) * stride + offset:]))
		if hash & abi.ENTRY_DEAD != 0 do continue
		at := hash & last
		for index[at] >= 0 do at = (at + 1) & last
		index[at] = i32(i)
		if counts != nil do counts[at / abi.TABLE_BLOCK] += 1
	}
	if keyed do return false
	for count, block in counts {
		if count == abi.TABLE_BLOCK && sl_table_long(index, cap, u64(block) * abi.TABLE_BLOCK) do return true
	}
	return false
}

// The hashes every run shares.

// A release always takes what's this small into the program itself. With its loop unrolled this would be larger and no quicker, as each byte waits for the one
// before it.
@(export, optimization_mode = "favor_size")
sl_string_hash :: proc "c" (s: ^abi.String) -> u64 {
	hash := u64(1469598103934665603)
	for byte in bytes_of(s) do hash = (hash ~ u64(byte)) * 1099511628211
	return hash
}

// Both rounds of MurmurHash3's finish. With only the first, numbers a stride apart, as even ones or multiples of 65,536 are, get homes nearly a stride apart
// too, and fill a map's index in runs long enough to turn it to its keyed hash.
@(export)
sl_hash_int :: proc "c" (value: u64) -> u64 {
	x := value
	x ~= x >> 33
	x *= 0xff51afd7ed558ccd
	x ~= x >> 33
	x *= 0xc4ceb9fe1a85ec53
	x ~= x >> 33
	return x
}

@(export)
sl_hash_combine :: proc "c" (a, b: u64) -> u64 {
	return (a ~ b) * 1099511628211 + 0x9e3779b97f4a7c15
}

// The hash a map turns to once a run in its index is too long. With a hash anyone can work out, keys that all land in one place are found offline, and each
// insert walks all of them before it: 100,000 in a 2 MB JSON object cost seconds of a core. A random start for FNV-1a isn't enough, as a table takes a key's
// place from the low bits, and those depend only on the low bits of the start: 17 bits of key for a table of 100,000, few enough to find by timing. SipHash is
// a function of the whole key, made for this: without the key, which keys collide is as hard to say as guessing it. Its 1-3 form, one round a word and three at
// the end, is enough here. Integers have it too: anything quicker that's linear in the key, as the usual multiply-and-shift is, gives away the next collision
// with the first, and a record of two of them would collide wherever their fields do.
@(private = "file")
Sip :: [4]u64

// With the key in it: what every hash starts from. It's made the first time a map turns to this hash, so a program whose maps never do never asks the system.
@(private = "file")
sip_start: Sip
@(private = "file")
sip_keyed: sync.Once

@(private = "file")
start_sip :: #force_inline proc "contextless" () -> Sip {
	sync.once_do(&sip_keyed, proc "contextless" () {
		key := [2]u64{1, 2} // in a simulated test, so that a seed replays exactly. A map's order is the order things went in, whichever hash it has
		// Only a system with no random source at all fails to give one. What's left to go on then is the time and where things are, which is better than nothing.
		when !SIM do if libc.getentropy(&key, size_of(key)) != .OK {
			key = {u64(unix_ns()), u64(uintptr(&key)) ~ u64(libc.getpid()) << 32 ~ u64(uintptr(&sip_start))}
		}
		sip_start = {key[0] ~ 0x736f6d6570736575, key[1] ~ 0x646f72616e646f6d, key[0] ~ 0x6c7967656e657261, key[1] ~ 0x7465646279746573}
	})
	return sip_start
}

@(private = "file")
sip_round :: #force_inline proc "contextless" (v: ^Sip) {
	v[0] += v[1]
	v[1] = bits.rotate_left64(v[1], 13) ~ v[0]
	v[0] = bits.rotate_left64(v[0], 32)
	v[2] += v[3]
	v[3] = bits.rotate_left64(v[3], 16) ~ v[2]
	v[0] += v[3]
	v[3] = bits.rotate_left64(v[3], 21) ~ v[0]
	v[2] += v[1]
	v[1] = bits.rotate_left64(v[1], 17) ~ v[2]
	v[2] = bits.rotate_left64(v[2], 32)
}

@(private = "file")
add_word :: #force_inline proc "contextless" (v: ^Sip, word: u64) {
	v[3] ~= word
	sip_round(v)
	v[0] ~= word
}

@(private = "file")
finish_sip :: #force_inline proc "contextless" (v: ^Sip) -> u64 {
	v[2] ~= 0xff
	for _ in 0 ..< 3 do sip_round(v)
	return v[0] ~ v[1] ~ v[2] ~ v[3]
}

@(export)
sl_map_hash_bytes :: proc "c" (bytes: [^]u8, len: uint) -> u64 {
	v := start_sip()
	whole := len &~ 7
	for at := uint(0); at < whole; at += 8 do add_word(&v, u64(intrinsics.unaligned_load((^u64le)(bytes[at:]))))
	last := u64(len) << 56
	for byte, i in bytes[whole:len] do last |= u64(byte) << uint(8 * i)
	add_word(&v, last)
	return finish_sip(&v)
}

// The same as `sl_map_hash_bytes` of its 8 bytes, little-end first.
@(export)
sl_map_hash_int :: proc "c" (value: u64) -> u64 {
	v := start_sip()
	add_word(&v, value)
	add_word(&v, 8 << 56)
	return finish_sip(&v)
}

// What a keyed map places a key equal to nothing by, as NaN is: a different number each time, so such keys spread over its index instead of making one run that
// grows with each. Any place is right for a key no lookup can find.
@(export)
sl_map_hash_unequal :: proc "c" () -> u64 {
	@(static) count: u64
	return sl_map_hash_int(intrinsics.atomic_add_explicit(&count, 1, .Relaxed))
}
