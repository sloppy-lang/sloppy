#+build !wasi
package sloppy

import "core:mem"
import "core:mem/virtual"
import "core:slice"
import "core:testing"

// A shrink leaves dirty bytes for a later grow, and moving a large
// allocation can return pages that border two still-live allocations.
@(test)
bump_preserves_neighbours_and_zeroes_regrowth :: proc(t: ^testing.T) {
	b: Bump
	a := bump_allocator(&b)
	n := 32 * mem.PAGE_SIZE + 17
	left, err := mem.alloc_bytes(31, 1, a)
	testing.expect(t, err == nil)
	defer virtual.release(raw_data(b.block), uint(len(b.block)))
	slice.fill(left, 1)
	middle, _ := mem.alloc_bytes(n, 1, a)
	slice.fill(middle, 2)
	right, _ := mem.alloc_bytes(47, 1, a)
	slice.fill(right, 3)
	moved, _ := mem.resize_bytes(middle, 2*n, 1, a)
	check :: proc(t: ^testing.T, data: []byte, want: byte) {
		for x, i in data {
			if x == want do continue
			testing.expectf(t, false, "byte %d: got %d, expected %d", i, x, want)
			break
		}
	}
	check(t, moved[:n], 2)
	check(t, moved[n:], 0)
	slice.fill(moved, 4)
	short, _ := mem.resize_bytes(moved, n, 1, a)
	long, _ := mem.resize_bytes(short, 3*n, 1, a)
	check(t, long[:n], 4)
	check(t, long[n:], 0)
	_ = mem.free_bytes(long, a)
	check(t, left, 1)
	check(t, right, 3)
}

@(test)
bump_trim_last_reuses_only_the_last_reservation :: proc(t: ^testing.T) {
	b: Bump
	a := bump_allocator(&b)
	first, first_err := mem.alloc_bytes(32, 1, a)
	testing.expect(t, first_err == nil)
	second, second_err := mem.alloc_bytes(64, 1, a)
	testing.expect(t, second_err == nil)
	defer virtual.release(raw_data(b.block), uint(len(b.block)))
	testing.expect(t, len(first) == 32 && len(second) == 64)
	bump_trim_last(&b, raw_data(first), 8)
	third, third_err := mem.alloc_bytes(16, 1, a)
	testing.expect(t, third_err == nil)
	testing.expect(t, uintptr(raw_data(third)) == uintptr(raw_data(second)) + 64)
	for &v in third do v = 9
	bump_trim_last(&b, raw_data(third), 4)
	reused, _ := mem.alloc_bytes(12, 1, a)
	testing.expect(t, uintptr(raw_data(reused)) == uintptr(raw_data(third)) + 4)
	for v in reused do testing.expect(t, v == 0)
	for v in third[:4] do testing.expect(t, v == 9)
}
