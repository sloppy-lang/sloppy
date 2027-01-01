#+build !wasi
package core

import "base:intrinsics"
import "core:testing"
import "core:thread"

import "../abi"

@(private = "file")
Cell :: struct {
	using object: abi.Object,
	value:        [2]i64, // the same number twice
}

@(private = "file")
get :: proc(cell: ^Cell) -> [2]i64 {
	sl_atom_value_lock(cell)
	defer sl_atom_value_unlock(cell)
	return cell.value
}

// So that another thread comes in between what's done before and after, if it can.
@(private = "file")
wait_a_bit :: proc() {
	for _ in 0 ..< 50 do intrinsics.cpu_relax()
}

@(private = "file")
add_one :: proc(cell: ^Cell) {
	value := get(cell) + 1
	wait_a_bit()
	sl_atom_value_lock(cell)
	cell.value[0] = value[0]
	wait_a_bit()
	cell.value[1] = value[1]
	sl_atom_value_unlock(cell)
}

// Threads that update the same cells, with a leaf's update inside, and read one that another is updating. Without the locks, some of what they add would be
// lost, or a value read half old and half new.
@(test)
an_update_of_what_is_shared_is_alone :: proc(t: ^testing.T) {
	ROUNDS :: 5_000
	Cells :: struct {
		t:     ^testing.T,
		atoms: [3]^Cell,
		leaf:  ^Cell,
	}
	cells := Cells {
		t    = t,
		leaf = (^Cell)(sl_alloc(size_of(Cell), nil)),
	}
	for &cell in cells.atoms do cell = (^Cell)(sl_alloc(size_of(Cell), nil))
	sl_atom_make_leaf(cells.leaf)
	threads: [4]^thread.Thread
	for &some in threads do some = thread.create_and_start_with_poly_data(&cells, proc(cells: ^Cells) {
		halves := 0
		for i in 0 ..< ROUNDS {
			cell, other := cells.atoms[i % 3], cells.atoms[(i + 1) % 3]
			sl_atom_write_begin(cell)
			add_one(cell)
			sl_atom_write_begin(cells.leaf)
			add_one(cells.leaf)
			sl_atom_write_end(cells.leaf)
			sl_atom_write_end(cell)
			for _ in 0 ..< 4 {
				value := get(other)
				halves += int(value[0] != value[1])
			}
		}
		testing.expect_value(cells.t, halves, 0)
	}, context) // the test's, as its logger is what a failure is counted by
	thread.join_multiple(..threads[:])
	for some in threads do thread.destroy(some)
	sum: [2]i64
	for cell in cells.atoms {
		sum += cell.value
		release(cell)
	}
	testing.expect_value(t, sum, len(threads) * ROUNDS)
	testing.expect_value(t, cells.leaf.value, len(threads) * ROUNDS)
	release(cells.leaf)
}

// Changing something else from inside an update is refused, which `writing` says. It does so in a leaf's too, and once that's over, whatever it said before.
@(test)
a_leaf_puts_back_what_it_was_inside_of :: proc(t: ^testing.T) {
	leaf, outside := (^abi.Object)(sl_alloc(size_of(Cell), nil)), (^abi.Object)(sl_alloc(size_of(Cell), nil))
	defer release(leaf)
	defer release(outside)
	sl_atom_make_leaf(leaf)
	sl_atom_write_begin(leaf)
	testing.expect(t, writing)
	sl_atom_write_end(leaf)
	testing.expect(t, !writing)
	sl_atom_write_begin(outside)
	sl_atom_write_begin(leaf)
	sl_atom_write_end(leaf)
	testing.expect(t, writing)
	sl_atom_write_end(outside)
	testing.expect(t, !writing)
}
