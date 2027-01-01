package core

import "base:intrinsics"
import "core:sync"

import "../abi"

// An `Atom` that's gone to another core. One lock holds a value still just long enough to read and retain it, or replace it. The other makes an `update` the
// only one for as long as what it was given runs, so it's held across code that isn't the runtime's. Nothing waits while holding either: what's given to
// `update` can't give way, and changing another `Atom` from inside is refused, which is the only way two of these could be taken in opposite orders. Reading
// one from inside is fine, as that's only the first lock. Each lock is one of a set, as most `Atom`s aren't shared and there can be a great many of them.
@(private = "file")
value_locks: [256]Atom_Lock
@(private = "file")
writer_locks: [256]Atom_Lock
@(private, thread_local = "localexec")
writing: bool // this thread holds one of `writer_locks`, or a leaf's

// In a cache line of its own, as the locks of unrelated `Atom`s are taken on different cores all the time.
@(private = "file")
Atom_Lock :: struct #align (64) {
	using mutex: sync.Atomic_Mutex,
}

@(private = "file")
lock_of :: #force_inline proc "contextless" (locks: ^[$N]Atom_Lock, cell: rawptr) -> ^sync.Atomic_Mutex {
	return &locks[home(cell, N)]
}

@(export)
sl_atom_value_lock :: proc "c" (cell: rawptr) {
	sync.atomic_mutex_lock(lock_of(&value_locks, cell))
}

@(export)
sl_atom_value_unlock :: proc "c" (cell: rawptr) {
	sync.atomic_mutex_unlock(lock_of(&value_locks, cell))
}

@(export)
sl_atom_write_begin :: proc "c" (cell: ^abi.Object) {
	if intrinsics.expect(.Leaf in cell.flags, false) {
		intrinsics.atomic_load_explicit(&leaf_begin, .Relaxed)(cell)
		return
	}
	if writing {
		fail(
			sl_where,
			"this changes an `Atom` or a `SharedMap` that's shared with another core from inside an `update`, and if two cores did that the other way round they would wait for each other for good: work out the new value first, or keep what has to change together in one `Atom`",
		)
		return
	}
	sync.atomic_mutex_lock(lock_of(&writer_locks, cell))
	writing = true
}

@(export)
sl_atom_write_end :: proc "c" (cell: ^abi.Object) {
	if intrinsics.expect(.Leaf in cell.flags, false) {
		intrinsics.atomic_load_explicit(&leaf_end, .Relaxed)(cell)
		return
	}
	writing = false
	sync.atomic_mutex_unlock(lock_of(&writer_locks, cell))
}

// A third set, for an `Atom.leaf`: taken from inside the `update` of anything, and held by nothing that takes another, so two of these can't wait for each
// other. While one is held, `writing` says so too, so that changing any other `Atom` or `SharedMap` that's shared is refused as it is inside an `update`, and
// `writing_leaf` refuses another leaf. Only the first set, a value's, can be taken inside it.
@(private = "file")
leaf_locks: [64]Atom_Lock
@(private = "file", thread_local = "localexec")
writing_leaf, writing_outside: bool // and what `writing` was before it

// What a leaf is changed under. `sl_atom_make_leaf` sets them, so that a program that never makes one links none of it.
@(private = "file")
leaf_begin, leaf_end: proc "c" (cell: rawptr)

@(export)
sl_atom_make_leaf :: proc "c" (cell: ^abi.Object) {
	cell.flags += {.Leaf}
	intrinsics.atomic_store_explicit(&leaf_begin, leaf_write_begin, .Relaxed)
	intrinsics.atomic_store_explicit(&leaf_end, leaf_write_end, .Relaxed)
}

@(private = "file")
leaf_write_begin :: proc "c" (cell: rawptr) {
	if writing_leaf {
		fail(
			sl_where,
			"this changes an `Atom.leaf` that's shared with another core from inside the `update` of one that is too, and a leaf's lock is taken last so that it can never wait for another: change it after, or count with a `Counter`, which any `update` can",
		)
		return
	}
	sync.atomic_mutex_lock(lock_of(&leaf_locks, cell))
	writing_leaf, writing_outside, writing = true, writing, true
}

@(private = "file")
leaf_write_end :: proc "c" (cell: rawptr) {
	writing, writing_leaf = writing_outside, false
	sync.atomic_mutex_unlock(lock_of(&leaf_locks, cell))
}
