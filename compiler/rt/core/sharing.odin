package core

import "../abi"
import "../libc"

// What's reached from a value is marked, with everything it reaches: as shared, for what goes to another core, which the tasks' code walks, or as immortal, for
// a top-level `let`. Only a program that has one of those has a table of what holds what.

// What a type's row says, found from an object by its `drop`, as each type and each closure has its own. It's open addressing, at most half full, filled as the
// program starts and only read after that.
@(private)
index_by_drop :: proc "contextless" (types: []$Type) -> []^Type {
	size := 16
	for size < len(types) * 2 do size *= 2
	index := cleared(^Type, size)
	for &type in types {
		at := home(rawptr(type.drop), size)
		for index[at] != nil do at = (at + 1) & (size - 1)
		index[at] = &type
	}
	return index
}

// Nil if it has no row.
@(private)
type_by_drop :: #force_inline proc "contextless" (index: []^$Type, drop: abi.Drop) -> ^Type {
	for at := home(rawptr(drop), len(index));; at = (at + 1) & (len(index) - 1) {
		type := index[at]
		if type == nil || type.drop == drop do return type
	}
}

// Where an address is looked for first in a table of this size, which is a power of 2.
@(private)
home :: #force_inline proc "contextless" (address: rawptr, size: int) -> int {
	return int(sl_hash_int(u64(uintptr(address)))) & (size - 1)
}

// Working space from malloc that's all zero.
@(private)
cleared :: proc "contextless" ($T: typeid, count: int) -> []T {
	at := ([^]T)(libc.calloc(uint(count), size_of(T)))
	if at == nil do libc.abort()
	return at[:count]
}

@(private = "file")
share_types: []^abi.Share_Type
@(require, thread_local = "localexec", link_name = "sl_share_work")
sl_share_work: abi.Share_Work
@(private = "file", thread_local = "localexec")
marks_immortal: bool // and not shared

@(export)
sl_shares_use :: #force_no_inline proc "c" (types: [^]abi.Share_Type, count: i32) {
	share_types = index_by_drop(types[:count])
}

// What says what this holds, or nil if it holds nothing counted: a type with no `drop` doesn't, or one that's not in the table.
@(export)
sl_share_type :: proc "c" (o: ^abi.Object) -> ^abi.Share_Type {
	return share_types != nil ? type_by_drop(share_types, o.drop) : nil
}

// Only this thread can see it until it's marked, so an ordinary write will do. What's marked or immortal has been seen to already, or needn't be, though
// something shared can still be made immortal.
@(export)
sl_share_add :: #force_no_inline proc "c" (o: ^abi.Object) {
	if o == nil || .Immortal in o.flags || (.Shared in o.flags && !marks_immortal) do return
	o.flags += {.Immortal if marks_immortal else .Shared}
	work := &sl_share_work
	if work.len == work.cap {
		work.cap = max(work.cap * 2, 256)
		work.items = ([^]^abi.Object)(libc.realloc(work.items, work.cap * size_of(^abi.Object)))
		if work.items == nil do libc.abort()
	}
	work.items[work.len] = o
	work.len += 1
}

// Empties the list of what the walk has marked. A very long one isn't kept.
@(export)
sl_share_walked :: proc "c" () {
	sl_share_work.len = 0
	if sl_share_work.cap <= 1 << 16 do return
	libc.free(sl_share_work.items)
	sl_share_work = {}
}

// Which top-level `let` is being worked out, for a panic meanwhile to name, or nil.
@(export)
sl_starting: cstring

// What `sl_share_add` is given between these two becomes immortal, with everything that holds.
@(export)
sl_immortal_begin :: proc "c" () {
	marks_immortal = true
}

@(export)
sl_immortal_end :: proc "c" () {
	refused: cstring
	// More can come at the end of the list as what's on it is gone through.
	for at := uint(0); at < sl_share_work.len; at += 1 {
		o := sl_share_work.items[at]
		count_one(&objects_freed) // it never will be, so it isn't counted as alive at the end either
		type := o.drop != nil ? sl_share_type(o) : nil
		if type == nil do continue
		if type.refuse != nil do refused = type.refuse
		else do type.trace(o)
	}
	marks_immortal = false
	sl_share_walked()
	if refused == nil do return
	// The compiler only lets a top-level `let` hold what every thread can, so nothing should be refused. If something is, it's said.
	why: [200]u8
	libc.snprintf(raw_data(why[:]), len(why), "%s is only safe on the thread that made it, so a top-level `let` can't hold it", refused)
	sl_panic(sl_where, cstring(raw_data(why[:])))
}

// This thread is one of those that work sent to another core runs on.
@(require, thread_local = "localexec", link_name = "sl_worker_thread")
sl_worker_thread: bool
// It has something in stdout's buffer to write out once it's idle.
@(require, thread_local = "localexec", link_name = "sl_worker_printed")
sl_worker_printed: bool

// For a library that holds objects a task on another core could ask for. They're variables, so a program that sends nothing anywhere doesn't link what they
// call.
@(export)
sl_before_crossing: proc "c" () // called each time anything's about to go to another core
@(export)
sl_share_quietly: proc "c" (root: ^abi.Object) -> bool // whether this can go too, and marks it if so
@(export)
sl_share_loudly: proc "c" (root: ^abi.Object) // the same, and it's a panic if it can't
