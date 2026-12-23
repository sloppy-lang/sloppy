#+build linux
package sloppy

// The thread that asks for an arena's pages before they're written: see `ask_ahead`.

import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:sys/posix"
import "core:testing"
import "core:time"

// An arena that has taken 3 MB and written none of it, so what's in memory of its block is what its helper asked for.
@(private = "file")
helped_arena :: proc(t: ^testing.T, b: ^Bump) -> bool {
	b.ahead = true
	for _ in 0 ..< 48 do _, _ = bump_alloc(b, 64 * mem.Kilobyte, 1, false)
	if os.get_processor_core_count() < 2 do return false
	testing.expect(t, b.helper != nil)
	page := raw_data(b.block)[:mem.PAGE_SIZE]
	return linux.madvise(raw_data(page), len(page), .POPULATE_WRITE) == nil // Linux before 5.14 can't be asked
}

// A block's memory, and not its addresses, as its helper can still be asking for pages there, and mustn't in what comes after it.
@(private = "file")
give_back :: proc(block: []u8) {
	_ = linux.madvise(raw_data(block), uint(len(block)), .DONTNEED)
}

// How many of these pages are in memory.
@(private = "file")
pages_there :: proc(bytes: []u8) -> (n: int) {
	there := make([]b8, len(bytes) / mem.PAGE_SIZE, context.temp_allocator)
	_ = linux.mincore(raw_data(bytes), uint(len(bytes)), there)
	for page in there do if page do n += 1
	return
}

@(test)
pages_are_there_before_theyre_written :: proc(t: ^testing.T) {
	// 4 KB pages only, as with larger ones the system gives more than it's asked for.
	PR_SET_THP_DISABLE :: 41
	prctl(PR_SET_THP_DISABLE, 1, 0, 0, 0)
	defer prctl(PR_SET_THP_DISABLE, 0, 0, 0, 0)
	b: Bump
	for _ in 0 ..< 3 {
		if !helped_arena(t, &b) do return
		// It's told every quarter of the distance, so this much is asked for wherever the last time was.
		sure := b.block[b.used:b.used + PAGES_AHEAD * 3 / 4]
		from := time.tick_now()
		for pages_there(sure) < len(sure) / mem.PAGE_SIZE && time.tick_since(from) < 20 * time.Second do time.sleep(time.Millisecond)
		testing.expect_value(t, pages_there(sure), len(sure) / mem.PAGE_SIZE)
		testing.expect_value(t, pages_there(b.block[b.used + PAGES_AHEAD:]), 0)
		// The next one is in another block.
		give_back(b.block)
		b.used = len(b.block)
	}
}

// It never touches what's been handed out, in a block or the ones after it, one of them made for something larger than a block.
@(test)
what_a_helped_arena_hands_out_is_zero_and_stays_as_written :: proc(t: ^testing.T) {
	b := Bump{ahead = true}
	a := bump_allocator(&b)
	sizes := []int{40, 3 * mem.Megabyte, 5000, 70_001, 9 * mem.Megabyte, 1, 300_000}
	pieces: [dynamic][]u8
	defer delete(pieces)
	blocks: [dynamic][]u8
	defer delete(blocks)
	for i in 0 ..< 50 {
		size := i == 20 ? 70 * mem.Megabyte : sizes[i % len(sizes)]
		piece, err := mem.alloc_bytes(size, 1, a)
		testing.expect(t, err == nil)
		if len(blocks) == 0 || raw_data(blocks[len(blocks) - 1]) != raw_data(b.block) do append(&blocks, b.block)
		// The ends and every page between, as each byte of all of it takes a debug build a while.
		for at := 0; at < size; at += 1024 {
			if piece[at] != 0 do testing.expectf(t, false, "piece %d isn't zero at %d", i, at)
			piece[at] = u8(i + 1)
		}
		piece[size - 1] = u8(i + 1)
		append(&pieces, piece)
	}
	testing.expect_value(t, len(blocks), 3)
	for piece, i in pieces {
		wrong := piece[len(piece) - 1] != u8(i + 1)
		for at := 0; at < len(piece); at += 1024 do wrong ||= piece[at] != u8(i + 1)
		testing.expectf(t, !wrong, "piece %d isn't as it was written", i)
	}
	for block in blocks do give_back(block)
}

// A build forks to make sure of where it started, while its helper is at work. The copy has none, and nothing there waits for one.
@(test)
a_copy_goes_on_without_a_helper :: proc(t: ^testing.T) {
	b: Bump
	_ = helped_arena(t, &b)
	defer give_back(b.block)
	for i in 0 ..< 20 {
		piece, _ := bump_alloc(&b, mem.Megabyte, 1, false)
		pid := posix.fork()
		if pid == 0 {
			posix.alarm(20)
			for _ in 0 ..< 8 {
				more, err := bump_alloc(&b, mem.Megabyte, 1, true)
				if err != nil do posix._exit(1)
				for at := 0; at < len(more); at += 4096 do more[at] += 1
			}
			posix._exit(0)
		}
		slice.fill(piece[:4096], u8(i))
		status: i32
		if !testing.expect(t, pid > 0 && posix.waitpid(pid, &status, {}) == pid && posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0) do break
	}
}

// Ctrl-C and the rest are for the thread that waits for them, which a helper that got one would keep from it.
@(test)
a_helper_gets_no_signals :: proc(t: ^testing.T) {
	threads :: proc() -> (ids: [dynamic]string) {
		ids = make([dynamic]string, context.temp_allocator)
		listed, _ := os.read_all_directory_by_path("/proc/self/task", context.temp_allocator)
		for each in listed do append(&ids, each.name)
		return
	}
	none, before, after: posix.sigset_t
	posix.sigemptyset(&none)
	posix.sigprocmask(.SETMASK, &none, &before)
	defer posix.sigprocmask(.SETMASK, &before, nil)
	others := threads()
	b: Bump
	if !helped_arena(t, &b) do return
	defer give_back(b.block)
	posix.sigprocmask(.SETMASK, nil, &after)
	testing.expect(t, after == none)
	found := false
	for id in threads() {
		if slice.contains(others[:], id) do continue
		found = true
		status, _ := os.read_entire_file(strings.concatenate({"/proc/self/task/", id, "/status"}, context.temp_allocator), context.temp_allocator)
		at := strings.index(string(status), "SigBlk:\t")
		blocked, _ := strconv.parse_u64_of_base(string(status)[at + len("SigBlk:\t"):][:16], 16)
		for signal in ([]posix.Signal{.SIGINT, .SIGTERM, .SIGHUP, .SIGCHLD, .SIGALRM, .SIGPIPE, .SIGTSTP}) {
			testing.expectf(t, blocked & (1 << u64(i32(signal) - 1)) != 0, "%v isn't blocked in %x", signal, blocked)
		}
	}
	testing.expect(t, found)
}

@(test)
an_arena_goes_on_where_there_can_be_no_helper :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 20 * time.Second)
	// One processor to run on, whatever the machine has.
	all, one: [128]u64
	size, _ := linux.sched_getaffinity(0, size_of(all), &all)
	for set, i in all do if set != 0 {
		one[i] = set & -set
		break
	}
	_, _ = linux.sched_setaffinity(0, size_of(one), &one)
	defer linux.sched_setaffinity(0, uint(size), &all)
	b := Bump{ahead = true}
	a := bump_allocator(&b)
	piece, err := mem.alloc_bytes(5 * mem.Megabyte, 1, a)
	defer give_back(b.block)
	testing.expect(t, err == nil && len(piece) == 5 * mem.Megabyte)
	testing.expect(t, b.helper == nil && !b.ahead && b.ready == len(b.block))

	// The system refuses, as it does for what isn't there at all, so the helper is done.
	gone, _ := virtual.reserve_and_commit(2 * uint(PAGES_AHEAD))
	virtual.release(raw_data(gone), uint(len(gone)))
	h: Page_Helper
	h.wanted = uintptr(raw_data(gone)) + 2 * PAGES_AHEAD
	sync.sema_post(&h.wake)
	ask_for_pages(&h)
}
