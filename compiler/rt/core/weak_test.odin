#+build !wasi
package core

import "core:math/rand"
import "core:testing"

import "../abi"

// Enough at a time for the table to grow and get smaller again, with both ways a slot goes: what it refers to is freed, or the last `Weak` to it is.
@(test)
a_weak_gives_back_what_is_still_there :: proc(t: ^testing.T) {
	Target :: struct {
		object: ^abi.Object,
		weak:   [3]rawptr,
	}
	targets: [3000]Target
	before := objects_made - objects_freed
	for most in ([]int{3000, 3000, 20, 3000, 0}) {
		for _ in 0 ..< 20_000 {
			target := &targets[rand.int_max(len(targets))]
			weak := &target.weak[rand.int_max(3)]
			switch {
			case target.object == nil && weak^ != nil || rand.int_max(4) == 0 && weak^ != nil:
				release((^abi.Object)(weak^))
				weak^ = nil
			case target.object == nil:
				if target.weak == {} && rand.int_max(3000) < most do target.object = (^abi.Object)(sl_alloc(32, nil))
			case weak^ == nil && rand.int_max(3000) < most:
				weak^ = sl_weak_new(target.object)
			case rand.int_max(3000) >= most || rand.int_max(6) == 0:
				release(target.object)
				target.object = nil
			}
			for some in target.weak do if some != nil {
				got := sl_weak_get(some)
				if got != target.object do testing.fail_now(t, "a `Weak` gave something else")
				release((^abi.Object)(got))
			}
		}
		for target in targets do if target.object != nil && .Weak in target.object.flags != (target.weak != {}) do testing.fail_now(t, "an object has the wrong mark")
	}
	for target in targets {
		if target.object != nil do release(target.object)
		for some in target.weak do if some != nil do release((^abi.Object)(some))
	}
	testing.expect_value(t, objects_made - objects_freed, before)
}
