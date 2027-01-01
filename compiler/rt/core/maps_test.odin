#+build !wasi
package core

import "core:math/rand"
import "core:testing"

import "../abi"

// An index has each entry that's there, where a walk from its home finds it before an empty place, and says when more than TABLE_RUN in a row are taken around
// a full block.
@(test)
an_index_finds_every_entry :: proc(t: ^testing.T) {
	Entry :: struct {
		key:  i64,
		hash: u64,
	}
	crowded_ones := 0
	for round in 0 ..< 300 {
		// Some have all their homes next to each other, and about as many as a run can have, with one in five gone.
		near := rand.int_max(2) == 0
		cap := near ? 512 : 8 << uint(rand.int_max(9))
		used := near ? abi.TABLE_RUN * 5 / 4 - 40 + rand.int_max(80) : rand.int_max(cap / 2 + 1)
		entries, index := make([]Entry, used, context.temp_allocator), make([]i32, cap, context.temp_allocator)
		fill := make([]u8, cap / abi.TABLE_BLOCK + 1, context.temp_allocator)
		first_home := rand.uint64()
		for &e in entries {
			e.hash = (near ? first_home + u64(rand.int_max(8)) : rand.uint64()) &~ abi.ENTRY_DEAD
			if rand.int_max(5) == 0 do e.hash = abi.ENTRY_DEAD
		}
		keyed := rand.int_max(4) == 0
		hash_at := uint(offset_of(Entry, hash))
		crowded := sl_table_index(raw_data(index), i64(cap), raw_data(fill), keyed, ([^]u8)(raw_data(entries)), i64(used), size_of(Entry), hash_at)

		taken := 0
		for number in index {
			taken += int(number >= 0)
			if number < 0 && (number == abi.TABLE_KEYED) != keyed do testing.fail_now(t, "an empty place says the wrong hash")
		}
		for e, i in entries do if e.hash != abi.ENTRY_DEAD {
			taken -= 1
			at := int(e.hash) & (cap - 1)
			for index[at] != i32(i) {
				if index[at] < 0 do testing.fail_now(t, "an entry isn't in the index")
				at = (at + 1) & (cap - 1)
			}
		}
		testing.expect_value(t, taken, 0)

		// By walking all the way round from an empty place, for a run that has a whole block in it.
		should := false
		empty := 0
		for index[empty] >= 0 do empty += 1
		for at := empty + 1; at < empty + cap; {
			start := at
			for index[at & (cap - 1)] >= 0 do at += 1
			first_block := (start + abi.TABLE_BLOCK - 1) &~ (abi.TABLE_BLOCK - 1)
			if at - start > abi.TABLE_RUN && first_block + abi.TABLE_BLOCK <= at do should = true
			at += 1
		}
		testing.expectf(t, crowded == (should && !keyed && cap > abi.TABLE_SMALL), "round %d: %d in %d, keyed %v: crowded %v", round, used, cap, keyed, crowded)
		crowded_ones += int(crowded)
		free_all(context.temp_allocator)
	}
	testing.expectf(t, crowded_ones > 10 && crowded_ones < 140, "%d of 300 were crowded, which is no test", crowded_ones)
}

@(test)
hashes_are_the_ones_others_work_out :: proc(t: ^testing.T) {
	// The compiler writes out an integer's in a program, and a generated file can have a string's.
	testing.expect_value(t, sl_hash_int(0), 0)
	testing.expect_value(t, sl_hash_int(1), 0xb456bcfc34c2cb2c)
	testing.expect_value(t, sl_hash_int(0xdeadbeef), 0xd24bd59f862a1dac)
	text := "a string"
	s := abi.String{len = i64(len(text)), bytes = raw_data(text)}
	testing.expect_value(t, sl_string_hash(&s), 0x94708f1772597c2b)
	testing.expect_value(t, sl_hash_combine(1, 2), 3 * 1099511628211 + 0x9e3779b97f4a7c15)

	// A map's second hash has a key that's made once, and an integer's is that of its bytes.
	for _ in 0 ..< 100 {
		x := rand.uint64()
		bytes := transmute([8]u8)u64le(x)
		testing.expect_value(t, sl_map_hash_int(x), sl_map_hash_bytes(raw_data(bytes[:]), 8))
	}
	// Every byte counts, and so does how many there are. What equals nothing has a new one each time.
	seen: map[u64]bool
	defer delete(seen)
	bytes: [24]u8
	should := 0
	for n in 0 ..= uint(len(bytes)) {
		seen[sl_map_hash_bytes(raw_data(bytes[:]), n)] = true
		for &byte in bytes[:n] {
			byte = 1
			seen[sl_map_hash_bytes(raw_data(bytes[:]), n)] = true
			byte = 0
		}
		should += 1 + int(n)
	}
	testing.expect_value(t, len(seen), should)
	clear(&seen)
	for _ in 0 ..< 100 do seen[sl_map_hash_unequal()] = true
	testing.expect_value(t, len(seen), 100)
}
