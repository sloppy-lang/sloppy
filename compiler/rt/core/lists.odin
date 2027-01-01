package core

import "base:intrinsics"

import "../abi"
import "../libc"

// Doubles the room for a list's items, and moves them out of the list if that's where they are.
@(export)
sl_list_grow :: #force_no_inline proc "c" (items: rawptr, cap: ^i64, inside: rawptr, item_size: uint) -> (grown: rawptr) {
	invariant(cap^ > 0) // twice nothing is no room, and the item that's waiting would be written past it. An empty literal has this, but is never the only holder
	bytes := i64(item_size) * cap^
	twice := fit(uint, bytes * 2)
	if items == inside {
		grown = sl_buf_alloc(twice)
		if grown != nil do intrinsics.mem_copy_non_overlapping(grown, inside, int(bytes))
	} else {
		grown = sl_buf_grow(items, twice)
	}
	if grown == nil do libc.abort()
	cap^ *= 2
	return
}

// Numbers of values, in the order of the values' keys. There are `n` + 1 keys of 8 bytes, then room for two lists of as many numbers, and what's given back is
// one of those lists. Two with the same key stay as they were, and NaN goes after every other number. What asked for it still needs the keys that are strings,
// to let go of them, and no others.
@(export)
sl_sort_order :: proc "c" (keys: rawptr, n: i64, by: abi.Sort_Key) -> [^]i64 {
	order := ([^]i64)(keys)[n + 1:]
	scratch := order[n + 1:]
	if by == .String {
		less :: proc "contextless" (a, b: abi.Word(^abi.String)) -> bool {return string_less(a.value, b.value)}
		return merge_sort(([^]abi.Word(^abi.String))(keys), order, scratch, n, less)
	}
	if by == .Float do for &key in ([^]i64)(keys)[:n] do key = float_in_order(transmute(f64)key)
	return merge_sort(([^]i64)(keys), order, scratch, n, proc "contextless" (a, b: i64) -> bool {return a < b})
}

// An integer for a float, where the integers are in the order of the floats. Comparing floats takes two tests, as NaN isn't less or more than anything, and a
// sort spends three times as long on those as on one.
@(private = "file")
float_in_order :: #force_inline proc "contextless" (x: f64) -> i64 {
	if x != x do return max(i64)
	bits := transmute(i64)x
	size := bits & max(i64) // a larger one has larger bits but for the sign, so this is the order of the sizes, and -0 is 0
	return bits < 0 ? -size : size
}

// Merges runs of 2, then of 4, 8 and so on, from `order` to `scratch` and back.
@(private = "file")
merge_sort :: proc "contextless" (keys: [^]$Key, order, scratch: [^]i64, n: i64, $before: proc "contextless" (a, b: Key) -> bool) -> [^]i64 {
	// The runs of 2 are made here, as they'd be half of all the merges, and there's nothing to merge in one.
	for i := i64(1); i < n; i += 2 {
		second := i64(before(keys[i], keys[i - 1]))
		order[i - 1], order[i] = i - 1 + second, i - second
	}
	if n & 1 == 1 do order[n - 1] = n - 1
	from, to := order, scratch
	for width := i64(2); width < n; width *= 2 {
		for start := i64(0); start < n; start += 2 * width {
			middle, end := min(start + width, n), min(start + 2 * width, n)
			// Two that are in order already are one as they stand, which makes a list that's sorted, or nearly, quick to sort. For two of 2 that's too dear to ask.
			if width >= 4 && middle < end && !before(keys[from[middle]], keys[from[middle - 1]]) {
				intrinsics.mem_copy_non_overlapping(to[start:], from[start:], int(end - start) * size_of(i64))
				continue
			}
			a, b, into := from[start:], from[middle:], to[start:]
			a_last, b_last, into_last := from[middle - 1:], from[end - 1:], to[end - 1:]
			// Numbers are merged from both ends at once. In as many steps as the shorter run is long neither can run out, so all there is to ask is which key is less,
			// and no branch depends on the keys. That takes half the time. It compares a few more, though, and for strings those take up what it saves.
			when intrinsics.type_is_integer(Key) do for _ in 0 ..< min(width, end - middle) {
				x, y := a[0], b[0]
				second := i64(before(keys[y], keys[x]))
				into[0] = y if second == 1 else x
				a, b, into = a[1 - second:], b[second:], into[1:]
				x, y = a_last[0], b_last[0]
				second = i64(before(keys[y], keys[x]))
				into_last[0] = x if second == 1 else y
				a_last, b_last, into_last = a_last[-second:], b_last[second - 1:], into_last[-1:]
			}
			if a <= a_last && b <= b_last {
				x, y := keys[a[0]], keys[b[0]]
				for {
					if before(y, x) {
						into[0], into, b = b[0], into[1:], b[1:]
						if b > b_last do break
						y = keys[b[0]]
					} else {
						into[0], into, a = a[0], into[1:], a[1:]
						if a > a_last do break
						x = keys[a[0]]
					}
				}
			}
			rest := a if a <= a_last else b
			for ; into <= into_last; rest, into = rest[1:], into[1:] do into[0] = rest[0]
		}
		from, to = to, from
	}
	return from
}
