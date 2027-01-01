package core

import "base:intrinsics"
import "core:sync"

import "../abi"
import "../libc"

// Weak references. An object that has any is marked as `.Weak`. That sends its retains and releases the slow way and makes it never unique, so it's never
// changed in place. A table finds its slot, which every `Weak` to it shares and counts. Freeing the object empties the slot, and when the last `Weak` goes, so
// does the mark. An object nobody holds weakly pays nothing, and neither does a program with no `Weak`, which links none of this.
@(private = "file")
Slot :: struct {
	using object: abi.Object,
	target:       ^abi.Object, // nil once it's been freed
}

// Slots by what they refer to: open addressing, at most half full. An object with a `Weak` can still go to another core, so its last release can be on any
// thread.
@(private = "file")
slots: []^Slot
@(private = "file")
slots_used: int
@(private = "file")
slots_lock: sync.Atomic_Mutex
@(private = "file")
FEWEST_SLOTS :: 64

@(export)
sl_weak_new :: proc "c" (o: ^abi.Object) -> rawptr {
	sync.atomic_mutex_guard(&slots_lock)
	if at, found := find_slot(o); found {
		retain(slots[at])
		return slots[at]
	}
	slot := (^Slot)(sl_alloc(size_of(Slot), sl_weak_slot_drop))
	slot.target = o
	if (slots_used + 1) * 2 > len(slots) do resize_slots(max(len(slots) * 2, FEWEST_SLOTS))
	place_slot(slot)
	slots_used += 1
	intrinsics.atomic_store_explicit(&sl_weak_freed, forget, .Relaxed)
	// An immortal one is never freed, and may be read-only. One that's shared is being read by other threads, whoever holds it having it held while this goes on.
	if .Immortal not_in o.flags do intrinsics.atomic_or_explicit((^u16)(&o.flags), transmute(u16)abi.Flags{.Weak}, .Relaxed)
	return slot
}

// What it refers to may be on its way out on another thread, having reached zero and not yet got here to say so. That's nothing to get back.
@(export)
sl_weak_get :: proc "c" (slot: rawptr) -> rawptr {
	sync.atomic_mutex_guard(&slots_lock)
	o := (^Slot)(slot).target
	if o == nil || .Shared not_in o.flags {
		retain(o)
		return o
	}
	count := intrinsics.atomic_load_explicit(&o.refs, .Relaxed)
	for count != 0 {
		was, swapped := intrinsics.atomic_compare_exchange_weak_explicit(&o.refs, count, count + 1, .Acquire, .Relaxed)
		if swapped do return o
		count = was
	}
	return nil
}

// The last `Weak` to something has gone.
@(export)
sl_weak_slot_drop :: proc "c" (o: ^abi.Object) {
	sync.atomic_mutex_guard(&slots_lock)
	target := (^Slot)(o).target
	if target == nil do return
	at, found := find_slot(target)
	invariant(found)
	remove_slot(at)
	if .Immortal not_in target.flags do intrinsics.atomic_and_explicit((^u16)(&target.flags), ~transmute(u16)abi.Flags{.Weak}, .Relaxed)
}

// The object is about to be freed.
@(private = "file")
forget :: proc "c" (o: ^abi.Object) {
	{
		sync.atomic_mutex_guard(&slots_lock)
		at, found := find_slot(o)
		invariant(found) // it was marked as having a `Weak`, so it has a slot
		slots[at].target = nil
		remove_slot(at)
	}
	o.flags -= {.Weak}
}

@(private = "file")
find_slot :: proc "contextless" (target: ^abi.Object) -> (at: int, found: bool) {
	if slots_used == 0 do return
	for at = home(target, len(slots)); slots[at] != nil; at = (at + 1) & (len(slots) - 1) {
		if slots[at].target == target do return at, true
	}
	return
}

@(private = "file")
place_slot :: proc "contextless" (slot: ^Slot) {
	at := home(slot.target, len(slots))
	for slots[at] != nil do at = (at + 1) & (len(slots) - 1)
	slots[at] = slot
}

@(private = "file")
remove_slot :: proc "contextless" (at: int) {
	// What comes after it moves back into the gap, unless that would put it before where it's looked for first.
	gap, last := at, len(slots) - 1
	for next := (gap + 1) & last; slots[next] != nil; next = (next + 1) & last {
		first := home(slots[next].target, len(slots))
		if (next - first) & last < (next - gap) & last do continue
		slots[gap] = slots[next]
		gap = next
	}
	slots[gap] = nil
	slots_used -= 1
	if len(slots) > FEWEST_SLOTS && slots_used * 8 < len(slots) do resize_slots(len(slots) / 2)
}

@(private = "file")
resize_slots :: proc "contextless" (size: int) {
	old := slots
	slots = cleared(^Slot, size)
	for slot in old do if slot != nil do place_slot(slot)
	libc.free(raw_data(old))
}
