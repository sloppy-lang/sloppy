#+build !wasi
package core

import "core:math"
import "core:math/rand"
import "core:testing"

import "../abi"

@(private = "file")
Sorted :: struct($Key: typeid) #raw_union {
	keys: [203 + 2 * 203]Key,
	room: [203 + 2 * 203]i64,
}

// The order has each number once, no key is before a smaller one, and equal ones are as they were. Keys that are strings stay where they are, as they're let go
// of from there. And what's in order already stays as it is.
@(private = "file")
check_order :: proc(t: ^testing.T, keys: []$Key, by: abi.Sort_Key, compare: proc(a, b: Key) -> int) {
	room: Sorted(Key)
	copy(room.keys[:], keys)
	order := sl_sort_order(&room, i64(len(keys)), by)[:len(keys)]
	seen: [203]bool
	for at, i in order {
		testing.expectf(t, !seen[at], "%d is in the order twice", at)
		seen[at] = true
		if i == 0 do continue
		c := compare(keys[order[i - 1]], keys[at])
		if !testing.expectf(t, c < 0 || c == 0 && order[i - 1] < at, "%v is before %v", keys[order[i - 1]], keys[at]) do return
	}
	if by == .String do for key, i in keys do testing.expectf(t, compare(room.keys[i], key) == 0, "key %d was %v, and is %v", i, key, room.keys[i])

	sorted: Sorted(Key)
	for at, i in order do sorted.keys[i] = keys[at]
	for at, i in sl_sort_order(&sorted, i64(len(keys)), by)[:len(keys)] do if !testing.expect_value(t, at, i64(i)) do return
}

@(test)
sorting_keeps_equal_ones_in_order :: proc(t: ^testing.T) {
	texts := [?]string{"", "a", "aa", "ab", "b", "\xff", "a\x00"}
	strings: [len(texts)]abi.String
	for &s, i in strings do s = {len = i64(len(texts[i])), bytes = raw_data(texts[i])}
	other_nans := [2]f64{transmute(f64)u64(0xfff8000000000000), transmute(f64)u64(0x7ff8000000000001)} // the first is what x86-64 makes of 0 / 0
	floats := [?]f64{0, math.copy_sign(f64(0), -1), 1, -1, math.inf_f64(1), math.inf_f64(-1), math.nan_f64(), other_nans[0], other_nans[1], 1e-300}
	for n in 0 ..= 200 {
		ints, reals, words := make([]i64, n), make([]f64, n), make([]^abi.String, n)
		defer {
			delete(ints)
			delete(reals)
			delete(words)
		}
		for i in 0 ..< n {
			ints[i] = i64(rand.int_max(20)) - 10 if rand.int_max(4) > 0 else i64(rand.uint64())
			reals[i] = rand.choice(floats[:])
			words[i] = &strings[rand.int_max(len(strings))]
		}
		check_order(t, ints, .Int, proc(a, b: i64) -> int {return int(a > b) - int(a < b)})
		check_order(t, reals, .Float, proc(a, b: f64) -> int {
			if a != a || b != b do return int(a != a) - int(b != b)
			return int(a > b) - int(a < b)
		})
		check_order(t, words, .String, proc(a, b: ^abi.String) -> int {return int(text_of(a) > text_of(b)) - int(text_of(a) < text_of(b))})
	}
}

@(test)
a_list_moves_out_as_it_grows :: proc(t: ^testing.T) {
	inside := [3]i32{1, 2, 3}
	cap := i64(3)
	items := ([^]i32)(sl_list_grow(&inside, &cap, &inside, size_of(i32)))
	testing.expect_value(t, cap, 6)
	testing.expect(t, items != raw_data(inside[:]) && items[0] == 1 && items[1] == 2 && items[2] == 3)
	for i in 3 ..< 6 do items[i] = i32(i + 1)
	items = ([^]i32)(sl_list_grow(items, &cap, &inside, size_of(i32)))
	testing.expect_value(t, cap, 12)
	for i in 0 ..< 6 do testing.expect_value(t, items[i], i32(i + 1))
	sl_buf_free(items)
}
