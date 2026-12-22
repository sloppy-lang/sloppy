#+build !wasi
package sloppy

import "core:testing"

// goes with the C path: how many files the C is cut into.
@(test)
debug_c_files_grow_after_there_is_enough_parallel_work :: proc(t: ^testing.T) {
	for cores in ([]int{1, 4, 64}) {
		for example in ([][2]int{
			{319_999, 1}, {320_000, 2}, {1_790_000, 11},
			{2_719_999, 16}, {2_720_000, 17}, {8_639_999, 17}, {8_640_000, 18},
			{17_320_000, 36}, {20_780_000, 43},
		}) {
			got := c_files_for_length(example[0], false, 0, cores)
			testing.expectf(t, got == example[1], "%d bytes on %d cores: got %d files, wanted %d", example[0], cores, got, example[1])
		}
		testing.expect_value(t, c_files_for_length(17_320_000, true, 0, cores), 108)
		testing.expect_value(t, c_files_for_length(17_320_000, false, 160_000, cores), 108)
		testing.expect_value(t, c_files_for_length(1_790_000, false, 640_000, cores), 2)
	}
	for release in ([]bool{false, true}) {
		testing.expect_value(t, c_files_for_length(50_000, release, 100, 4), 8)
		testing.expect_value(t, c_files_for_length(17_320_000, release, 100, 4), 108)
	}
}
