package core

import "base:intrinsics"
import "core:sync"

import "../abi"
import "../libc"

// Where objects and buffers come from and go back to, and what a count does that isn't a plain one.
//
// Small objects come and go by the hundred per request, so they don't go through malloc: a free list per size, each a push and a pop, filled from 64 KiB
// chunks. A freed block stays on its list for the next object of that size, so memory doesn't go back to malloc, and peak use is what's kept. Like the rest of
// the state here, the lists are per thread, so an object goes back on the list of whichever thread let go of it last.
//
// Under AddressSanitizer everything goes to malloc, so that it can still see a use after free.
@(private = "file")
Free_Block :: struct {
	next: ^Free_Block,
}

@(private = "file")
SIZE_STEP :: uint(abi.SIZE_STEP)
@(private = "file")
SIZE_CLASSES :: uint(0 when ADDRESS_SANITIZER else abi.SIZE_CLASSES)
@(private = "file")
CHUNK :: uint(65536)

// The optimizer's quick ways of making an object (opt/quick.odin) go through the lists, their counts and the number of objects made, and what compares those
// with this file (opt/lab/quick_run) looks at the chunk too. They know all five by these names, and how each is laid out.
@(private, require, thread_local = "localexec", link_name = "sl_free_lists.sloppy")
free_lists: [abi.SIZE_CLASSES]^Free_Block
@(private, require, thread_local = "localexec", link_name = "sl_free_counts.sloppy")
free_counts: [abi.SIZE_CLASSES]u32
@(private = "file", require, thread_local = "localexec", link_name = "sl_chunk_at.sloppy")
chunk_at: uintptr
@(private = "file", require, thread_local = "localexec", link_name = "sl_chunk_end.sloppy")
chunk_end: uintptr
@(private, require, thread_local = "localexec", link_name = "sl_alloc_count.sloppy")
objects_made: u64
@(private, thread_local = "localexec")
objects_freed: u64

// A plain increment that another thread can read: the total is only looked at when the program ends.
@(private)
count_one :: #force_inline proc "contextless" (count: ^u64) {
	intrinsics.atomic_store_explicit(count, intrinsics.atomic_load_explicit(count, .Relaxed) + 1, .Relaxed)
}

// With more than one thread, one can make what another frees. Left alone, the first would go on carving chunks while the second's lists grew for ever. So a
// list that gets long gives half of itself to a common stack of batches, where a thread with an empty list looks before carving.
@(private = "file")
Batch :: struct {
	blocks: ^Free_Block,
	below:  ^Batch,
}

@(private = "file")
LONG_LIST :: 16384
// For each size class. They change under the lock, and are read without it too, so an empty list doesn't take it when there's nothing there.
@(private = "file")
batches: [abi.SIZE_CLASSES]^Batch
@(private = "file")
batches_lock: sync.Atomic_Mutex

// What's done with a list that's long, and with one that's empty, from when there's a second thread. They're variables, so a program with one thread links
// neither.
@(private = "file")
when_long: proc "contextless" (size_class: uint)
@(private = "file")
when_empty: proc "contextless" (size_class: uint) -> ^Free_Block

// The first time a second thread is going to hold objects, so freed blocks start going where other threads can have them.
@(export)
sl_threads_began :: proc "c" () {
	intrinsics.atomic_store_explicit(&when_long, give_batch, .Relaxed)
	intrinsics.atomic_store_explicit(&when_empty, take_batch, .Relaxed)
}

// Whether that's happened, for what can do without a lock until it has.
@(export)
sl_threads_many :: proc "c" () -> bool {
	return intrinsics.atomic_load_explicit(&when_long, .Relaxed) != nil
}

@(private = "file")
give_batch :: proc "contextless" (size_class: uint) {
	first := free_lists[size_class]
	last := first
	for _ in 1 ..< LONG_LIST / 2 do last = last.next
	free_lists[size_class] = last.next
	free_counts[size_class] -= LONG_LIST / 2
	last.next = nil
	// The batch's own record goes in its first block, which is at least 16 bytes. So that one isn't among its blocks.
	batch, blocks := (^Batch)(first), first.next
	sync.atomic_mutex_guard(&batches_lock)
	batch^ = {blocks, intrinsics.atomic_load_explicit(&batches[size_class], .Relaxed)}
	intrinsics.atomic_store_explicit(&batches[size_class], batch, .Relaxed)
}

// A block of a batch from another thread, whose others go on this thread's list, which is empty. Or nil, if there are none.
@(private = "file")
take_batch :: proc "contextless" (size_class: uint) -> ^Free_Block {
	if intrinsics.atomic_load_explicit(&batches[size_class], .Relaxed) == nil do return nil
	batch: ^Batch
	{
		sync.atomic_mutex_guard(&batches_lock)
		batch = intrinsics.atomic_load_explicit(&batches[size_class], .Relaxed)
		if batch == nil do return nil
		intrinsics.atomic_store_explicit(&batches[size_class], batch.below, .Relaxed)
	}
	free_lists[size_class] = batch.blocks
	free_counts[size_class] = LONG_LIST / 2 - 1
	return (^Free_Block)(batch)
}

// Room for an object, not cleared. Only `size_class` is set in its header.
@(private)
new_block :: proc "contextless" (size: uint) -> ^abi.Object {
	size_class := class_of(size)
	if size_class >= SIZE_CLASSES {
		o := (^abi.Object)(sl_buf_alloc(size))
		if o == nil do libc.abort()
		o.size_class = 0
		return o
	}
	block := free_lists[size_class]
	if intrinsics.expect(block != nil, true) do return off_list(block, size_class)
	if take := intrinsics.atomic_load_explicit(&when_empty, .Relaxed); take != nil do block = take(size_class)
	if block == nil do block = carve(size_class * SIZE_STEP)
	o := (^abi.Object)(block)
	o.size_class = u16(size_class)
	return o
}

// Which list an object of this size comes from, if there's one for it: see SIZE_CLASSES.
@(private = "file")
class_of :: #force_inline proc "contextless" (size: uint) -> uint {
	return (size + SIZE_STEP - 1) / SIZE_STEP
}

// The block at the front of a list, as a new object.
@(private = "file")
off_list :: #force_inline proc "contextless" (block: ^Free_Block, size_class: uint) -> ^abi.Object {
	// What `free_block` checks as a block goes on, as it comes off. Not in a release: two instructions here are enough for what calls this in a loop not to have
	// it inlined.
	invariant_slow(uintptr(block.next) & 15 == 0 && free_counts[size_class] > 0)
	free_lists[size_class] = block.next
	free_counts[size_class] -= 1
	o := (^abi.Object)(block)
	o.size_class = u16(size_class)
	return o
}

@(private = "file")
carve :: proc "contextless" (bytes: uint) -> ^Free_Block {
	if uint(chunk_end - chunk_at) < bytes {
		chunk_at = uintptr(libc.malloc(CHUNK))
		if chunk_at == 0 do libc.abort()
		chunk_end = chunk_at + uintptr(CHUNK)
	}
	defer chunk_at += uintptr(bytes)
	return (^Free_Block)(chunk_at)
}

// A block is an object from here on, held once.
@(private)
start_object :: #force_inline proc "contextless" (o: ^abi.Object, drop: abi.Drop) {
	o.refs, o.flags, o.drop = 1, {}, drop
	count_one(&objects_made)
}

// An object of `size` bytes, all zero but for its header, with room for `more` after it that isn't cleared.
@(export, link_name = "sl_alloc_more_plain" when RELEASE else "sl_alloc_more")
sl_alloc_more :: proc "c" (size, more: uint, drop: abi.Drop) -> rawptr {
	o := new_block(size + more)
	clear_after_header(o, size)
	start_object(o, drop)
	return o
}

@(export, link_name = "sl_alloc_plain" when RELEASE else "sl_alloc")
sl_alloc :: proc "c" (size: uint, drop: abi.Drop) -> rawptr {
	return sl_alloc_more(size, 0, drop)
}

// A multi-pointer, and not a sum of a `uintptr`, as LLVM loses what that points into. It would then read a new list's length back where a program adds to it.
@(private = "file")
clear_after_header :: #force_inline proc "contextless" (o: ^abi.Object, size: uint) {
	intrinsics.mem_zero(([^]u8)(o)[size_of(abi.Object):], int(size - size_of(abi.Object)))
}

// The release's writer takes some of these into a program, in place of a call: those of about 30 instructions, and whatever is `#force_inline`. What makes an
// object is more than twice that. So these two are only the usual path, a block off its size's list, which with a size that's known clears with a few stores.
// The runtime itself calls the ones above, whose names have `_plain` then: a `link_name` that asks for RELEASE gives a procedure another name there.
//
// They count the object before they write to it. In the program, anything might be reading that count, so a store to it among the object's or after them would
// keep LLVM from merging those, and make it read the object's fields again.
when RELEASE {
	// Another block, from a batch or the chunk, is a call that gives the block, so that LLVM sees what's written here, a list's length say, on either path.
	@(export, link_name = "sl_alloc_more")
	alloc_more_in_place :: #force_inline proc "c" (size, more: uint, drop: abi.Drop) -> rawptr {
		count_one(&objects_made)
		size_class := class_of(size + more)
		block := front(size_class)
		return start_counted(intrinsics.expect(block != nil, true) ? off_list(block, size_class) : sl_new_block_called(size + more), size, drop)
	}

	// Without room for more, a call that gives the block makes a program 2% slower than one that does it all.
	@(export, link_name = "sl_alloc")
	alloc_in_place :: #force_inline proc "c" (size: uint, drop: abi.Drop) -> rawptr {
		size_class := class_of(size)
		block := front(size_class)
		if intrinsics.expect(block == nil, false) do return sl_alloc(size, drop)
		count_one(&objects_made)
		return start_counted(off_list(block, size_class), size, drop)
	}

	@(export)
	sl_new_block_called :: #force_no_inline proc "c" (size: uint) -> ^abi.Object {
		return new_block(size)
	}

	// What's first on a size's list, or nil if that has nothing, or there's no list for it.
	@(private = "file")
	front :: #force_inline proc "contextless" (size_class: uint) -> ^Free_Block {
		return size_class < SIZE_CLASSES ? free_lists[size_class] : nil
	}

	@(private = "file")
	start_counted :: #force_inline proc "contextless" (o: ^abi.Object, size: uint, drop: abi.Drop) -> rawptr {
		clear_after_header(o, size)
		o.refs, o.flags, o.drop = 1, {}, drop
		return o
	}
}

@(private)
free_block :: #force_inline proc "contextless" (o: ^abi.Object, size_class: uint) {
	if size_class != 0 {
		block := (^Free_Block)(o)
		block.next = free_lists[size_class]
		// A freed block's first word is its link, where its count was. So a release or a retain of something already freed moves the link by one, and no block is at
		// an address like that. It's found here, when the next of its size is freed: in the block at the front, or as the front itself if that block has been handed
		// out since.
		invariant(block.next == nil || (uintptr(block.next) | uintptr(block.next.next)) & 15 == 0)
		free_lists[size_class] = block
		free_counts[size_class] += 1
		if intrinsics.expect(free_counts[size_class] > LONG_LIST, false) {
			if give := intrinsics.atomic_load_explicit(&when_long, .Relaxed); give != nil do give(size_class)
		}
	} else {
		sl_buf_free(o)
	}
	count_one(&objects_freed)
}

// Freeing is iterative: releasing the head of a long chain would otherwise recurse once per object, and tasks have small stacks. What's waiting for it is a
// list that's linked through the dead objects' headers, so it needs no memory of its own. The link has to replace the size class, which goes in its low bits,
// as a block is at a multiple of 16.
@(private = "file", thread_local = "localexec")
dead: uintptr
// In some object's `drop`, which can't start unwinding, and which puts this aside while it waits: the scheduler does that.
@(require, thread_local = "localexec", link_name = "sl_draining")
sl_draining: bool

@(export)
sl_free :: proc "c" (o: ^abi.Object) {
	// A size class past the lists is a header that something wrote over, most likely the object before it running off its end. The count and the flag are the
	// other side of the release that sent it here. Every object that dies comes through here, and one compare is 0.6% of what the word count takes, so it's not in
	// a release.
	invariant_slow(o.size_class < 16 && o.refs == 0 && .Immortal not_in o.flags)
	if o.drop == nil { // holds nothing, so nothing nests
		free_block(o, uint(o.size_class))
		return
	}
	link := uintptr(o) | uintptr(o.size_class)
	o.next_dead = dead
	dead = link
	if sl_draining do return
	sl_draining = true
	for dead != 0 {
		current, size_class := (^abi.Object)(dead &~ 15), uint(dead & 15)
		dead = current.next_dead
		current.drop(current)
		free_block(current, size_class)
	}
	sl_draining = false
}

// Set by the first `Weak`. It's exported, or LLVM would see the one thing that's ever put in it, call that directly, and link it into every program.
@(export)
sl_weak_freed: proc "c" (o: ^abi.Object)

// An object is about to be freed, so a `Weak` to it has nothing to give from here on.
@(private)
empty_weaks :: #force_inline proc "contextless" (o: ^abi.Object) {
	// Atomic, as another thread can be making a `Weak` to something else, and sets it again.
	if .Weak in o.flags do intrinsics.atomic_load_explicit(&sl_weak_freed, .Relaxed)(o)
}

// Any flag at all sends an object here, but only one that other threads hold needs its count changed atomically.
@(export, link_name = "sl_retain_plain_slow" when RELEASE else "sl_retain_slow")
sl_retain_slow :: proc "c" (o: ^abi.Object) {
	if .Immortal not_in o.flags do retain_counted(o)
}

@(private = "file")
retain_counted :: #force_inline proc "contextless" (o: ^abi.Object) {
	if .Shared in o.flags do intrinsics.atomic_add_explicit(&o.refs, 1, .Relaxed)
	else do o.refs += 1
}

// What the release's writer takes into a program: the test for a literal or a singleton, which leaves what another core has to a call.
when RELEASE {
	@(export, link_name = "sl_retain_slow")
	retain_slow_in_place :: #force_inline proc "c" (o: ^abi.Object) {
		// Read again, and not taken from what `retain` has tested, which would cost the usual path a load and a test of their own.
		if .Immortal not_in intrinsics.atomic_load_explicit(&o.flags, .Relaxed) do sl_retain_counted_slow(o)
	}

	@(export)
	sl_retain_counted_slow :: #force_no_inline proc "c" (o: ^abi.Object) {
		retain_counted(o)
	}
}

@(export)
sl_release_slow :: proc "c" (o: ^abi.Object) {
	if .Immortal in o.flags do return
	if .Shared in o.flags {
		if intrinsics.atomic_sub_explicit(&o.refs, 1, .Acq_Rel) != 1 do return
	} else {
		o.refs -= 1
		if o.refs != 0 do return
	}
	empty_weaks(o)
	sl_free(o)
}

// The buffers behind strings, lists and maps, which a request also goes through by the dozen. With musl they're kept for next time rather than handed back: its
// malloc gives memory back to the system when the last block in a group goes, so a program with little in use pays an mmap and a munmap for most of these. That
// makes `work` in benchmarks/http/micro 3 times slower than with glibc; this, with `copy_bytes`, brings it to 1.14 times. glibc needs none of it, and is 5%
// slower with it. They're still ordinary malloc blocks, so freeing one with `free` is right. A list holds so many of each size, and a larger block always goes
// to malloc, so this can only keep about 1 MiB. It's per thread, as above.
@(private = "file")
KEEPS_BUFFERS :: MUSL && !ADDRESS_SANITIZER
@(private = "file")
KEPT_SIZES, SMALLEST_KEPT, KEPT_EACH :: 8, uint(64), 64 // how many sizes, each twice the one before

when KEEPS_BUFFERS {
	@(private = "file", thread_local = "localexec")
	kept_buffers: [KEPT_SIZES]^Free_Block
	@(private = "file", thread_local = "localexec")
	kept_counts: [KEPT_SIZES]u8
}

// A malloc block that's cheaper to get, or nil if there's no memory.
@(export)
sl_buf_alloc :: proc "c" (bytes: uint) -> rawptr {
	when KEEPS_BUFFERS do for &kept, i in kept_buffers {
		size := SMALLEST_KEPT << uint(i)
		if bytes > size do continue
		if kept == nil do return libc.malloc(size)
		block := kept
		kept = block.next
		kept_counts[i] -= 1
		return block
	}
	return libc.malloc(bytes)
}

// Only for growing. A large block is `realloc`'s, which might manage it without copying.
@(export)
sl_buf_grow :: proc "c" (block: rawptr, bytes: uint) -> rawptr {
	when KEEPS_BUFFERS do if bytes <= SMALLEST_KEPT << (KEPT_SIZES - 1) {
		grown := sl_buf_alloc(bytes)
		if grown == nil do return nil
		if block != nil do intrinsics.mem_copy_non_overlapping(grown, block, int(min(libc.malloc_usable_size(block), bytes)))
		sl_buf_free(block)
		return grown
	}
	return libc.realloc(block, bytes)
}

@(export)
sl_buf_free :: proc "c" (block: rawptr) {
	if block == nil do return
	when KEEPS_BUFFERS {
		usable := libc.malloc_usable_size(block)
		#reverse for &kept, i in kept_buffers {
			size := SMALLEST_KEPT << uint(i)
			if usable < size || usable >= 2 * size do continue
			if kept_counts[i] == KEPT_EACH do break
			(^Free_Block)(block).next = kept
			kept = (^Free_Block)(block)
			kept_counts[i] += 1
			return
		}
	} else when TRIMS {
		bytes_freed += libc.malloc_usable_size(block)
	}
	libc.free(block)
}

// glibc only gives memory back from the top of its heap as things are freed, and each time it frees an mmapped block it raises its mmap threshold, so later
// large blocks stay on the heap too. A desktop program's million rows, as a thousand batches of about 35 KB with what made them in between, left 18 MB of 78
// behind that way after they'd gone. So what's freed here is counted, and once it reaches 4 MiB, `malloc_trim` gives back every free page the next time there's
// nothing to do. That took 1.2 ms after those rows: its cost is what there is to give back, and freeing that much cost more. Fixing the mmap threshold instead
// makes a loop that allocates a lot 10% slower, as each large block then costs an mmap and its page faults. musl gives memory back as it goes.
//
// A trim comes at most once in TRIM_GAP. A client waiting for its next large body has nothing to do, so trimming each time would give back each body's pages
// for the next to fault in again: an 8 MiB `get` goes at 3003 MiB/s that way, and at 8485 with no trim. The first trim after a quiet spell still comes at once,
// and one that has to wait for the gap asks the scheduler to be back for it, so a program that goes idle gives its memory back within the gap however busy it
// was.
@(private = "file")
TRIMS :: ODIN_OS == .Linux && !MUSL && !ADDRESS_SANITIZER

when TRIMS {
	@(private = "file")
	TRIM_AFTER :: 4 << 20
	@(private = "file")
	TRIM_GAP :: 250_000_000 // ns
	@(private = "file", thread_local = "localexec")
	bytes_freed: uint
	@(private = "file", thread_local = "localexec")
	trimmed: i64 // when the last one began, by `now_ns`, where 0 is longer ago than the gap by the time anything runs

	@(private = "file")
	foreign _ {
		malloc_trim :: proc "c" (keep: uint) -> i32 ---
	}
}

// What the cycle collector does then, which only a program that has one links. Exported for the same reason as `sl_weak_freed`.
@(export)
sl_idle_hook: proc "c" (elsewhere: abi.Run_Elsewhere) -> i64

// There's nothing to run, and the scheduler or a frame loop is about to wait. Gives for how many ms at most, or -1 for no limit. It can free things whose
// cleanup waits, so a caller that can't wait itself says where to do that.
@(export)
sl_idle :: proc "c" (elsewhere: abi.Run_Elsewhere) -> (again: i64) {
	again = sl_idle_hook != nil ? sl_idle_hook(elsewhere) : -1
	when TRIMS do if bytes_freed >= TRIM_AFTER {
		now := now_ns()
		since := now - trimmed
		if since >= TRIM_GAP {
			malloc_trim(0)
			bytes_freed, trimmed = 0, now
		} else {
			due := (TRIM_GAP - since) / 1_000_000 + 1
			if again < 0 || due < again do again = due
		}
	}
	return
}

// What the other threads that hold objects have counted. Those threads stay until the program ends, so this only grows.
@(private = "file")
Counted :: struct {
	made, freed: ^u64,
}
@(private = "file")
counted: [512]Counted
@(private = "file")
counted_threads: int

// A thread that's going to hold objects says so, so its counts are among those of `sl_live_objects`.
@(export)
sl_counts_share :: proc "c" () {
	at := intrinsics.atomic_add(&counted_threads, 1)
	if at >= len(counted) do libc.abort()
	counted[at] = {&objects_made, &objects_freed}
}

@(export)
sl_live_objects :: proc "c" () -> i64 {
	live := objects_made - objects_freed
	for other in counted[:intrinsics.atomic_load(&counted_threads)] {
		if other.made == nil || other.made == &objects_made do continue
		live += intrinsics.atomic_load_explicit(other.made, .Relaxed) - intrinsics.atomic_load_explicit(other.freed, .Relaxed)
	}
	return i64(live)
}

// Says which cycles are among what's left, which only a program that can have one links. Exported for the same reason as `sl_weak_freed`.
@(export)
sl_audit_hook: proc "c" ()

@(export)
sl_report_leaks :: proc "c" () {
	if sl_audit_hook != nil do sl_audit_hook()
	libc.fprintf(libc.stderr, "leaked %lld objects\n", sl_live_objects())
}
