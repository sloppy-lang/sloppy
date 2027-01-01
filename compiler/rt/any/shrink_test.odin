#+build linux, darwin
package rt_any

import "core:testing"

import "../tasks"

@(test)
a_failure_is_known_by_its_place :: proc(t: ^testing.T) {
	Case :: struct {
		line, place: string,
	}
	cases := []Case {
		{"orders.slop:12: assertion failed: xs.length < 4", "orders.slop:12: assertion failed"}, // and not by what the check was given
		{"<prelude>:40: panic: index 3 is past the end", "<prelude>:40: panic"},
		{"orders.slop:9: test failed with an error: no room: 4", "orders.slop:9: test failed with an error"},
		{"orders.slop:9: panic", "orders.slop:9: panic"},
		{"orders.slop:9: \x00", "orders.slop:9: \x00"},
		{"", ""},
		{"  left:  3", ""},
		{"  orders.slop:12: assertion failed", ""},
		{"my orders.slop:12: panic: no", ""}, // a place has no space in it
		{"12: panic: no", ""},
		{"orders.slop:: panic: no", ""},
		{"orders.slop:12:panic", ""},
		{"orders.slop:12: ", ""},
		{"orders.slop:12:  indented", ""},
		{"a simulated test failed with seed 3: `sloppy test --seed 3` runs only that one", ""},
	}
	for c in cases {
		place, ok := place_of(c.line)
		testing.expect_value(t, place, c.place)
		testing.expect_value(t, ok, c.place != "")
	}
}

@(test)
fewer_choices_are_simpler_and_then_smaller_ones :: proc(t: ^testing.T) {
	in_order := [][]u64{{}, {0}, {5}, {max(u64)}, {0, 0}, {0, 9}, {1, 0}, {0, 0, 0}}
	for a, i in in_order do for b, j in in_order {
		testing.expectf(t, simpler(a, b) == (i < j), "%v and %v", a, b)
	}
}

// A seed has to make the same values from one version to the next, as people keep the seed of a failure.
@(test)
a_seed_draws_the_same_numbers_everywhere :: proc(t: ^testing.T) {
	state: u64
	for want in ([]u64{0xe220a8397b1dcdaf, 0x6e789e6aa1b965f4, 0x06c45d188009454f, 0xf88bb8a8724c81ec, 0x1b39896a51a8749b}) {
		testing.expect_value(t, tasks.random_after(&state), want)
	}
}
