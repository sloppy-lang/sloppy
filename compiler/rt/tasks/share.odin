package tasks

import "base:intrinsics"

import "../abi"
import "../core"
import "../libc"

// What may go to another core.
//
// It's marked as shared first, with everything it reaches, so from then on its counts are atomic and a channel among it takes its lock. core does the marking,
// for a top-level `let` too, and this looks at each thing on the way for what's only safe on the thread that made it. The compiler reports that where it can
// see it. Inside a closure that's given as a value, only this walk can.

// A `Running` holds nothing. This is how it's known for what it is.
@(private)
running_drop :: proc "c" (_: ^abi.Object) {}

// What something is that can't leave its thread, or nil if it can as far as this knows.
@(private = "file")
stays :: proc "contextless" (o: ^abi.Object) -> cstring {
	switch o.drop {
	case scope_drop: return "`Scope`"
	case running_drop: return "`Task`"
	case core.sl_weak_slot_drop: return "`Weak`"
	}
	return nil
}

// Marks `root` and all it reaches. False if something among it can't go, having started a panic unless `quiet`.
//
// A later walk stops at what's marked, so being marked has to mean that all of it was looked at. If it's refused, what this marked is unmarked, which nobody
// else can have seen yet.
@(private)
share :: proc "contextless" (root: ^abi.Object, quiet: bool) -> bool {
	work := &core.sl_share_work
	core.sl_share_add(root)
	refused: cstring
	waited_on := false
	for at: uint = 0; at < work.len && refused == nil; at += 1 { // `trace` adds to it
		o := work.items[at]
		waited_on ||= .Waited_On in o.flags
		if o.drop == nil do continue
		refused = stays(o)
		if refused != nil do break
		type := core.sl_share_type(o)
		if type == nil do continue
		if type.refuse != nil do refused = type.refuse
		else do type.trace(o)
	}
	marked := work.items[:work.len]
	if refused != nil {
		for o in marked do o.flags -= {.Shared}
	} else if waited_on {
		count_waiters(marked)
	}
	core.sl_share_walked()
	if refused == nil do return true
	if quiet do return false
	why: [200]u8 = ---
	libc.snprintf(raw_data(why[:]), len(why), "%s is only safe on the thread that made it, so it can't go to another core", refused)
	sl_panic_soft(core.sl_where, cstring(raw_data(why[:])))
	return false
}

@(private)
share_quietly :: proc "c" (root: ^abi.Object) -> bool {
	return share(root, true)
}

@(private = "file")
share_loudly :: proc "c" (root: ^abi.Object) {
	share(root, false)
}

// `share`, through the pointers that the first crossing sets. Until then no other core is running, so a program that only ever asks to send something where a
// core is running already doesn't link the walk. A walk that's refused unmarks `root` too.
@(private)
share_if_crossed :: proc "contextless" (root: ^abi.Object, quiet: bool) -> bool {
	if quiet do return intrinsics.atomic_load_explicit(&core.sl_share_quietly, .Relaxed)(root)
	intrinsics.atomic_load_explicit(&core.sl_share_loudly, .Relaxed)(root)
	return root.flags & {.Shared, .Immortal} != {}
}

// Something's about to go to another core.
@(private)
crossing_began :: proc "contextless" () {
	first_core_begins()
	core.sl_threads_began()
	intrinsics.atomic_store_explicit(&core.sl_share_quietly, share_quietly, .Relaxed)
	intrinsics.atomic_store_explicit(&core.sl_share_loudly, share_loudly, .Relaxed)
	before_crossing()
}

// A library can hold what a task on another core could ask for, and has its say first.
@(private)
before_crossing :: proc "contextless" () {
	if before := intrinsics.atomic_load_explicit(&core.sl_before_crossing, .Relaxed); before != nil do before()
}

// Gives a task's `TaskLocal` frames without those whose value `crosses` says can't go, held for the caller.
Frames_For_Core :: #type proc "c" (frames: ^abi.Object, crosses: proc "c" (^abi.Object) -> bool) -> ^abi.Object

// Only a program that holds a `TaskLocal` has one.
@(export)
sl_frames_for_core: Frames_For_Core

// It's offered as a `TaskLocal` is set, by whichever thread sets one, so it's written and read atomically, as the same pointer each time.
@(export)
sl_offer_frames_for_core :: proc "c" (frames_for_core: Frames_For_Core) {
	intrinsics.atomic_store_explicit(&sl_frames_for_core, frames_for_core, .Relaxed)
}

// What work going to another core inherits, held for it: this task's `TaskLocal` frames, marked as they cross. Where one holds what can't go, such as a `Weak`,
// it's the same without that one. False after starting a panic. `marked` is one of the two above, and `quietly` the same as what `sl_frames_for_core` asks,
// which the first crossing hasn't set yet.
@(private)
locals_for_core :: proc "contextless" (
	$marked: proc "contextless" (^abi.Object, bool) -> bool, quietly: proc "c" (^abi.Object) -> bool,
) -> (locals: ^abi.Object, crossed: bool) {
	locals = current_task.locals
	if locals == nil do return nil, true
	frames_for_core := intrinsics.atomic_load_explicit(&sl_frames_for_core, .Relaxed)
	if marked(locals, frames_for_core != nil) {
		core.retain(locals)
		return locals, true
	}
	if frames_for_core == nil do return nil, false
	locals = frames_for_core(locals, quietly)
	if locals == nil || marked(locals, false) do return locals, true
	core.release(locals)
	return nil, false
}
