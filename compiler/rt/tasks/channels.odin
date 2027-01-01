package tasks

import "base:intrinsics"
import "core:sync"

import "../abi"
import "../core"
import "../libc"

// Channels.

// A channel that's gone to another core can have tasks of any thread on its lists. Each lock covers a set of channels, since what's under it is short and
// nothing holding one takes another. A channel on one thread never takes it.
@(private = "file")
locks: [64]Apart_Lock

@(private)
Side :: enum { Receiving, Sending }

@(private = "file")
lock_take :: #force_inline proc "contextless" (c: ^Channel) -> (shared: bool) {
	shared = .Shared in c.flags
	if shared do sync.lock(lock_of(c, &locks))
	return
}

@(private = "file")
lock_give :: #force_inline proc "contextless" (c: ^Channel, taken: bool) {
	if !taken do return
	sync.unlock(lock_of(c, &locks))
	if to_tell.first != nil do tell()
}

// Other threads' tasks that were taken off a shared channel's lists under its lock, in the order they'd waited. `wait_next` chains them, as nothing else uses
// it until they run again.
@(private = "file", thread_local = "localexec")
to_tell: struct {
	first, last: ^Task,
}

// Tells their threads, once the lock's been let go of. Told under it, a thread that got the CPU of the one holding it spun there for a lock that nobody could
// let go of meanwhile, and a number sent to another core and back took 1.3 times as long. Waiting is safe, as a task that's off the list stays parked until
// it's told, even if it's cancelled before that (see `channel_unpark`), and its thread stays for it, as one of its `shared_waiters`. From here on the channel
// is anyone's, so this doesn't look at it.
@(private = "file")
tell :: #force_no_inline proc "contextless" () {
	next := to_tell.first
	to_tell = {}
	for next != nil {
		t := next
		next = t.wait_next // before it's told, as it can have run and be gone right after
		post(t.home, Wake_Task{t})
	}
}

// Where the list of those waiting on a side starts, and where it ends.
@(private = "file")
waiting :: #force_inline proc "contextless" (c: ^Channel, side: Side) -> (first, last: ^^Task) {
	return side == .Sending ? &c.senders : &c.receivers, side == .Sending ? &c.senders_tail : &c.receivers_tail
}

// True if the task is off whatever it was waiting on, so this can wake it. False if another thread has already taken it off a shared channel, and has sent a
// message saying so or is about to. Then the message wakes it, or the task could be gone by the time the message gets here.
@(private)
channel_unpark :: proc "contextless" (t: ^Task) -> bool {
	c := t.parked_on
	if c == nil do return true
	shared := lock_take(c)
	defer lock_give(c, shared)
	if t.wait_channel == nil do return !shared
	// In constant time, so cancelling many waiting tasks stays linear.
	first, last := waiting(c, t.wait_sending ? .Sending : .Receiving)
	if t.wait_prev != nil do t.wait_prev.wait_next = t.wait_next
	else do first^ = t.wait_next
	if t.wait_next != nil do t.wait_next.wait_prev = t.wait_prev
	else do last^ = t.wait_prev
	t.wait_channel = nil
	return true
}

// Parks this task among those waiting on that side. It's called with the channel's lock held if it's shared. The lock is let go while waiting, and held again
// when this returns. The channel can have gone to another core meanwhile, and from then on it's shared for good, so this says whether it is now and holds the
// lock if so, for the caller to let go of.
@(private)
channel_wait :: proc "contextless" (c: ^Channel, side: Side) -> (shared: bool) {
	t := current_task
	// It's on no list yet: on two, whichever woke it second would be waking it out of something else.
	core.invariant_slow(t.wait_channel == nil && t.parked_on == nil)
	core.invariant(!t.runnable) // as in `sl_sleep_ns`
	t.wait = .Channel
	t.wait_channel, t.parked_on = c, c
	t.home = &scheduler
	t.wait_sending = side == .Sending
	first, last := waiting(c, side)
	t.wait_next, t.wait_prev = nil, last^
	if last^ != nil do last^.wait_next = t
	else do first^ = t
	last^ = t
	if .Shared in c.flags {
		t.wait_counted = true
		scheduler.shared_waiters += 1
		lock_give(c, true)
	} else {
		c.flags += {.Waited_On} // so that if it's shared while this waits, `share` counts this
	}
	schedule()
	core.invariant(t.wait_channel == nil) // whoever woke it took it off the list first, or the list would go on pointing at a task that has moved on
	t.parked_on = nil
	if t.wait_counted {
		t.wait_counted = false
		scheduler.shared_waiters -= 1
	}
	if lock_take(c) do return true
	if c.senders == nil && c.receivers == nil do c.flags -= {.Waited_On}
	return false
}

// Channels that have just been shared, which tasks of this thread were already waiting on. Those are counted from now, as tasks that wait on one from now are,
// since another thread can wake them. Those woken already and not yet run aren't on its lists, and needn't be counted, as they're about to run.
@(private)
count_waiters :: #force_no_inline proc "contextless" (items: []^abi.Object) {
	for item in items {
		if .Waited_On not_in item.flags do continue // which is left, as nothing looks at it once it's shared
		c := (^Channel)(item)
		for list in ([?]^Task{c.receivers, c.senders}) {
			for t := list; t != nil; t = t.wait_next {
				t.wait_counted = true
				scheduler.shared_waiters += 1
			}
		}
	}
}

// Whoever has waited longest on that side, if anyone has.
@(private)
wake_one :: proc "contextless" (c: ^Channel, side: Side) {
	first, last := waiting(c, side)
	t := first^
	if t == nil do return
	core.invariant(t.wait_channel != nil) // whoever's on a list still says it's waiting on a channel, or it left without being taken off
	core.invariant_slow(t.wait_prev == nil)
	first^ = t.wait_next
	if t.wait_next != nil do t.wait_next.wait_prev = nil
	else do last^ = nil
	t.wait_channel = nil
	if t.home == &scheduler {
		make_runnable(t)
		return
	}
	// A thread never touches another's tasks, so it's told, when `lock_give` lets go of the lock that this is under.
	core.invariant(.Shared in c.flags)
	t.wait_next = nil
	if to_tell.first == nil do to_tell.first = t
	else do to_tell.last.wait_next = t
	to_tell.last = t
}

@(export)
sl_chan_new :: proc "c" (capacity, item_size: i64, drop: abi.Drop) -> ^Channel {
	capacity := capacity
	items: rawptr
	bytes, too_many := intrinsics.overflow_mul(capacity, item_size)
	if capacity < 1 {
		sl_panic_soft(core.sl_where, "a channel's capacity has to be at least 1")
	} else {
		if !too_many && bytes <= i64(max(int)) do items = libc.malloc(uint(bytes))
		if items == nil do sl_panic_soft(core.sl_where, "that's too many items for a channel to hold")
	}
	// It's about to be released by whoever's unwinding, but it has to be a real channel until then.
	if items == nil {
		capacity = 1
		items = libc.malloc(uint(item_size))
		if items == nil do libc.abort()
	}
	c := (^Channel)(core.sl_alloc(size_of(Channel), drop))
	c.capacity = capacity
	c.item_size = item_size
	c.items = ([^]u8)(items)
	return c
}

// Where the item that's `after` the oldest is, or goes.
@(private = "file")
item_at :: #force_inline proc "contextless" (c: ^Channel, after: i64) -> [^]u8 {
	at := c.head + after
	if at >= c.capacity do at -= c.capacity
	return c.items[at * c.item_size:]
}

@(private = "file")
drop_oldest :: #force_inline proc "contextless" (c: ^Channel) {
	c.head = c.head + 1 == c.capacity ? 0 : c.head + 1
	c.count -= 1
}

// Gives the receiver that has waited longest an item nobody's been promised, if there's one of each. It's taken off the list now and runs later, and the item
// is its own until then.
@(private = "file")
promise :: proc "contextless" (c: ^Channel) {
	t := c.receivers
	if t == nil || c.count == c.promised do return
	c.promised += 1
	t.promised = true
	wake_one(c, .Receiving)
}

// Whether a receiver has to wait: nothing's there for it, counting out what others were promised.
@(private = "file")
nothing_for :: proc "contextless" (c: ^Channel, t: ^Task) -> bool {
	return !t.promised && c.count == c.promised
}

@(private = "file")
put :: proc "contextless" (c: ^Channel, item: rawptr) {
	core.invariant(u64(c.count) < u64(c.capacity)) // there's room, or this goes over an item nobody has taken yet
	core.invariant_slow(u64(c.head) < u64(c.capacity))
	libc.memcpy(item_at(c, c.count), item, uint(c.item_size))
	c.count += 1
	promise(c)
}

@(private = "file")
take :: proc "contextless" (c: ^Channel, item: rawptr) -> bool {
	t := current_task
	promised := t.promised
	if promised {
		t.promised = false
		c.promised -= 1
		core.invariant(c.promised >= 0 && c.count > c.promised) // what it was promised is still there
	}
	if cancel_due() {
		// It may have been woken for this item, and someone else is still waiting for it.
		promise(c)
		return false
	}
	if c.count == c.promised do return false
	core.invariant(u64(c.head) < u64(c.capacity)) // or what's read as an item is from outside the buffer
	core.invariant_slow(u64(c.count) <= u64(c.capacity)) // what `put` saw going in, coming out
	// The oldest items are the ones promised, to tasks that waited before this one asked. One of those takes the oldest. Anything else takes the first after
	// them, and they move up over where it was. There's rarely more than one of them: a promised task takes its own the next time it runs.
	after := promised ? 0 : c.promised
	libc.memcpy(item, item_at(c, after), uint(c.item_size))
	for at := after; at > 0; at -= 1 do libc.memcpy(item_at(c, at), item_at(c, at - 1), uint(c.item_size))
	drop_oldest(c)
	wake_one(c, .Sending)
	return true
}

// Waits while it's full. Copies the item in, which the channel has from then on. False if it was closed, or this task was stopped, and then the item is still
// the caller's.
@(export)
sl_chan_send :: proc "c" (c: ^Channel, item: rawptr) -> bool {
	shared := lock_take(c)
	defer lock_give(c, shared)
	for c.count == c.capacity && !c.closed && !cancel_due() do shared = channel_wait(c, .Sending)
	if c.closed do return false
	if cancel_due() {
		// It may have been woken for this room, and someone else is still waiting for it.
		if c.count < c.capacity do wake_one(c, .Sending)
		return false
	}
	put(c, item)
	return true
}

// The same without waiting: false if it's full, too.
@(export)
sl_chan_try_send :: proc "c" (c: ^Channel, item: rawptr) -> bool {
	shared := lock_take(c)
	defer lock_give(c, shared)
	if c.closed || c.count == c.capacity do return false
	if current_task.held == 0 && cancel_due() do return false // it doesn't wait, so `sl_hold_still` has nothing against it
	put(c, item)
	return true
}

// Waits for an item, and moves it out to `item`. False if it was closed with nothing left in it, or this task was stopped.
@(export)
sl_chan_recv :: proc "c" (c: ^Channel, item: rawptr) -> bool {
	shared := lock_take(c)
	defer lock_give(c, shared)
	for nothing_for(c, current_task) && !c.closed && !cancel_due() do shared = channel_wait(c, .Receiving)
	return take(c, item)
}

// The same, and false if nothing's come after that long.
@(export)
sl_chan_recv_within :: proc "c" (c: ^Channel, item: rawptr, ns: i64) -> bool {
	t := current_task
	shared := lock_take(c)
	defer lock_give(c, shared)
	if ns > 0 && nothing_for(c, t) && !c.closed && !cancel_due() {
		timer_start(t, ns)
		for nothing_for(c, t) && !c.closed && !cancel_due() && t.alarm != nil do shared = channel_wait(c, .Receiving)
		timer_stop(t)
	}
	return take(c, item)
}

@(export)
sl_chan_is_closed :: proc "c" (c: ^Channel) -> bool {
	shared := lock_take(c)
	defer lock_give(c, shared)
	return c.closed
}

@(export)
sl_chan_close :: proc "c" (c: ^Channel) {
	shared := lock_take(c)
	defer lock_give(c, shared)
	c.closed = true
	for c.receivers != nil do wake_one(c, .Receiving)
	for c.senders != nil do wake_one(c, .Sending)
}

// For a channel's `drop`, which lets go of what's still in it: moves an item out without waiting. False once there's none, when it frees the buffer. Each type
// of channel has a `drop`, and a copy of this in each was 200 bytes.
@(export)
sl_chan_pop :: #force_no_inline proc "c" (c: ^Channel, item: rawptr) -> bool {
	if c.count == 0 {
		core.invariant(c.senders == nil && c.receivers == nil) // it's being freed, and a task waiting on it would be left on the lists of a channel that's gone
		libc.free(c.items)
		c.items = nil
		return false
	}
	libc.memcpy(item, item_at(c, 0), uint(c.item_size))
	drop_oldest(c)
	return true
}
