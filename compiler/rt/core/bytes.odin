package core

import "base:intrinsics"
import "core:sync"

import "../abi"
import "../libc"

// `Bytes`, which are a string's object holding bytes that needn't be text, and `MutBytes`, which change in place.

// `Bytes.new`, from a list's numbers.
@(export)
sl_bytes_of :: proc "c" (values: [^]i64, count: i64) -> ^abi.String {
	s, bytes := new_string(int(count))
	for value, i in values[:count] {
		if value < 0 || value > 255 {
			sl_byte_unfit(sl_where, value)
			s.len = i64(i)
			s.bytes[i] = 0
			break
		}
		bytes[i] = u8(value)
	}
	return s
}

@(export)
sl_bytes_slice :: proc "c" (s: ^abi.String, from, to: i64) -> ^abi.String {
	end := to == TO_END ? s.len : to
	if from < 0 || end > s.len || from > end {
		why: [128]u8
		libc.snprintf(raw_data(why[:]), len(why), "slice(%lld, %lld) is out of range for %lld byte%s", from, end, s.len, plural(s.len))
		fail(sl_where, cstring(raw_data(why[:])))
		return empty_string()
	}
	return new_string_of(s.bytes[from:end])
}

@(private = "file")
plural :: proc "contextless" (count: i64) -> cstring {
	return count == 1 ? "" : "s"
}

@(export, cold)
sl_byte_unfit :: proc "c" (place: cstring, value: i64) {
	why: [64]u8
	libc.snprintf(raw_data(why[:]), len(why), "%lld doesn't fit in a byte", value)
	fail(place, cstring(raw_data(why[:])))
}

@(export, cold)
sl_bytes_index_unfit :: proc "c" (place: cstring, at, len_: i64) {
	why: [128]u8
	libc.snprintf(raw_data(why[:]), len(why), "byte %lld is out of range for %lld byte%s", at, len_, plural(len_))
	fail(place, cstring(raw_data(why[:])))
}

// A number that C is handed, which the type of its parameter can't hold.
@(export, cold)
sl_c_unfit :: proc "c" (place: cstring, value: i64, what: cstring) {
	why: [256]u8
	libc.snprintf(raw_data(why[:]), len(why), "%lld doesn't fit %s", value, what)
	fail(place, cstring(raw_data(why[:])))
}

// And one that C gives back, which an `int` can't.
@(export, cold)
sl_c_unfit_back :: proc "c" (place: cstring, value: u64, what: cstring) {
	why: [256]u8
	libc.snprintf(raw_data(why[:]), len(why), "%llu doesn't fit an `int`, and %s", value, what)
	fail(place, cstring(raw_data(why[:])))
}

// Room that a program's own C fills and returns as `Bytes`. It's a string's object with the room right after it, as `new_string` lays one out, so what comes back
// becomes a `Bytes` without a copy. It's malloc's and not the free lists', as it can be made on the blocking pool, and it's only counted once it's returned.
//
// What's out with C is in a set by address, so what C returns or hands back is known to be room before anything at it is read: a pointer that isn't room can be the
// first byte of a mapping, and room that's been freed or moved by `sl_bytes_grow` can be anything by then. Any thread can make room, so the set has a lock.
@(private = "file")
Rooms :: struct {
	lock:  sync.Atomic_Mutex,
	slots: []uintptr, // each address inverted, or LeakSanitizer would take it for a reference to room that C has lost. 0 is an empty slot
	count: int,
}
@(private = "file")
rooms: Rooms

@(export)
sl_bytes_alloc :: proc "c" (len: i64) -> [^]u8 {
	size, fits := room_size(len)
	if !fits do return nil
	s := (^abi.String)(libc.malloc(size))
	if s == nil do return nil
	s.object = {}
	room := start_room(s, len)
	sync.atomic_mutex_lock(&rooms.lock)
	add_room(room)
	sync.atomic_mutex_unlock(&rooms.lock)
	return room
}

// The lock is held across the `realloc`, so the address that it frees can't be made into room again by another thread while the set still has it.
@(export)
sl_bytes_grow :: proc "c" (room: [^]u8, len: i64) -> [^]u8 {
	if room == nil do return sl_bytes_alloc(len)
	size, fits := room_size(len)
	if !fits do return nil
	sync.atomic_mutex_lock(&rooms.lock)
	defer sync.atomic_mutex_unlock(&rooms.lock)
	if !take_room(room) {
		sl_invariant_failed("sl_bytes_grow was given what sl_bytes_alloc didn't make, or what was already returned, freed or grown")
	}
	s := (^abi.String)(libc.realloc(string_before(room), size))
	if s == nil {
		add_room(room) // still where it was, and still C's
		return nil
	}
	grown := start_room(s, len)
	add_room(grown)
	return grown
}

@(export)
sl_bytes_free :: proc "c" (room: [^]u8) {
	if room == nil do return
	if !return_room(room) {
		sl_invariant_failed("sl_bytes_free was given what sl_bytes_alloc didn't make, or what was already returned, freed or grown")
	}
	libc.free(string_before(room))
}

// What a C function returned as `Bytes`, which is room with at least that many bytes in it, or else the function's mistake.
@(export)
sl_bytes_adopt :: proc "c" (made: abi.Bytes, place, function: cstring) -> ^abi.String {
	why: [200]u8
	// A panic in a program with tasks unwinds from after this returns, so it returns something harmless.
	if !return_room(made.data) {
		FORMAT :: "`%s` returned bytes that `sl_bytes_alloc` didn't make, or that were already returned, freed or grown"
		libc.snprintf(raw_data(why[:]), len(why), FORMAT, function)
		fail(place, cstring(raw_data(why[:])))
		return new_string_of({})
	}
	s := string_before(made.data)
	if made.len < 0 || made.len > s.len {
		libc.snprintf(raw_data(why[:]), len(why), "`%s` returned %lld bytes from room for %lld", function, made.len, s.len)
		libc.free(s)
		fail(place, cstring(raw_data(why[:])))
		return new_string_of({})
	}
	// Most of the room left unused is given back, as a guess at the size can be far over.
	if s.len - made.len > 4096 && made.len < s.len / 2 {
		size, _ := room_size(made.len)
		if smaller := (^abi.String)(libc.realloc(s, size)); smaller != nil do s = smaller
	}
	room := start_room(s, made.len)
	room[made.len] = 0
	start_object(s, nil)
	return s
}

// How much to allocate for room of this many bytes, if there can be that much.
@(private = "file")
room_size :: proc "contextless" (len: i64) -> (size: uint, fits: bool) {
	if len < 0 || len > i64(max(int)) - size_of(abi.String) - 1 do return 0, false
	return size_of(abi.String) + uint(len) + 1, true
}

@(private = "file")
start_room :: proc "contextless" (s: ^abi.String, len: i64) -> [^]u8 {
	s.len, s.bytes = len, ([^]u8)(s)[size_of(abi.String):]
	return s.bytes
}

@(private = "file")
string_before :: proc "contextless" (room: [^]u8) -> ^abi.String {
	return (^abi.String)(intrinsics.ptr_offset(room, -size_of(abi.String)))
}

// Whether it was out with C. It isn't any more.
@(private = "file")
return_room :: proc "contextless" (room: [^]u8) -> bool {
	sync.atomic_mutex_guard(&rooms.lock)
	return take_room(room)
}

// These three are with the lock held. The set is a table with a place for each address to start looking at, and the next empty slot from there is where it goes.

// Where an address is, or the empty slot where it'd go.
@(private = "file")
slot_of :: proc "contextless" (inverted: uintptr) -> int {
	at := home_of(inverted)
	for rooms.slots[at] != 0 && rooms.slots[at] != inverted do at = (at + 1) & (len(rooms.slots) - 1)
	return at
}

@(private = "file")
home_of :: proc "contextless" (inverted: uintptr) -> int {
	return int(sl_hash_int(u64(inverted)) & u64(len(rooms.slots) - 1))
}

@(private = "file")
add_room :: proc "contextless" (room: [^]u8) {
	if (rooms.count + 1) * 4 > len(rooms.slots) * 3 {
		old := rooms.slots
		size := max(len(old) * 2, 16)
		slots := ([^]uintptr)(libc.calloc(uint(size), size_of(uintptr)))
		if slots == nil do libc.abort() // the few words that each room takes here are all it ever takes
		rooms.slots = slots[:size]
		for inverted in old do if inverted != 0 do rooms.slots[slot_of(inverted)] = inverted
		give_back(old)
	}
	rooms.slots[slot_of(~uintptr(room))] = ~uintptr(room)
	rooms.count += 1
}

// Whether the set had it. It doesn't any more, and what was put past it moves up, so that no search stops short at the slot this leaves empty.
@(private = "file")
take_room :: proc "contextless" (room: [^]u8) -> bool {
	if rooms.count == 0 do return false
	hole := slot_of(~uintptr(room))
	if rooms.slots[hole] == 0 do return false
	rooms.count -= 1
	last := len(rooms.slots) - 1
	for at := (hole + 1) & last; rooms.slots[at] != 0; at = (at + 1) & last {
		// Only if the hole isn't before where its search starts.
		if (at - home_of(rooms.slots[at])) & last < (at - hole) & last do continue
		rooms.slots[hole] = rooms.slots[at]
		hole = at
	}
	rooms.slots[hole] = 0
	return true
}

// `MutBytes`: a string's object that changes in place. Its bytes are a buffer of their own, so they can grow, and there's one more than `room`, for the NUL that
// `freeze` puts after them. Then it's a string like any with a buffer. A program's code goes to `room` by its place here.
@(private = "file")
Mut_Bytes :: struct {
	using string: abi.String,
	room:         i64,
}
@(private = "file")
SMALLEST_ROOM :: 24
@(private = "file")
MOST_ROOM :: i64(max(int)) - 1

// An empty one. If there's no memory for that much room it fails, and has the least there is: a panic in a program with tasks unwinds from after this returns.
@(private = "file")
new_mut_bytes :: proc "contextless" (room: i64, zeroed := false) -> (b: ^Mut_Bytes, enough: bool) {
	b = (^Mut_Bytes)(sl_alloc(size_of(Mut_Bytes), string_drop))
	b.room = max(room, SMALLEST_ROOM)
	// A large block that comes zeroed isn't touched until something is written there, and by the thread that writes it. So a buffer that's lent to a `blocking` C
	// function costs the task that made it nothing to clear.
	b.bytes = ([^]u8)(zeroed ? libc.calloc(1, uint(b.room) + 1) : sl_buf_alloc(uint(b.room) + 1))
	if b.bytes != nil do return b, true
	no_memory()
	b.room = SMALLEST_ROOM
	b.bytes = ([^]u8)(sl_buf_alloc(SMALLEST_ROOM + 1))
	if b.bytes == nil do libc.abort()
	return b, false
}

@(private = "file")
no_memory :: proc "contextless" () {
	fail(sl_where, "there's no memory for that many bytes")
}

@(export)
sl_mutbytes_of :: proc "c" (bytes: [^]u8, len: i64) -> ^abi.String {
	b, enough := #force_inline new_mut_bytes(len) // otherwise what it gives goes through memory, and every `MutBytes.empty()` waits for it
	if enough && len > 0 {
		intrinsics.mem_copy_non_overlapping(b.bytes, bytes, int(len))
		b.len = len
	}
	return b
}

@(export)
sl_mutbytes_capacity :: proc "c" (room: i64) -> ^abi.String {
	if !can_have(room) do return sl_mutbytes_of(nil, 0)
	b, _ := new_mut_bytes(room)
	return b
}

@(export)
sl_mutbytes_zeroed :: proc "c" (len: i64) -> ^abi.String {
	if !can_have(len) do return sl_mutbytes_of(nil, 0)
	b, enough := new_mut_bytes(len, zeroed = true)
	if enough do b.len = len
	return b
}

@(private = "file")
can_have :: proc "contextless" (count: i64) -> bool {
	if count >= 0 && count <= MOST_ROOM do return true
	why: [96]u8
	libc.snprintf(raw_data(why[:]), len(why), "a `MutBytes` can't have %lld bytes", count)
	fail(sl_where, cstring(raw_data(why[:])))
	return false
}

// Keeps the first `len`.
@(export)
sl_mutbytes_truncate :: proc "c" (b: ^abi.String, len_: i64) {
	if len_ >= 0 && len_ <= b.len {
		b.len = len_
		return
	}
	why: [128]u8
	libc.snprintf(raw_data(why[:]), len(why), "can't keep the first %lld of %lld byte%s", len_, b.len, plural(b.len))
	fail(sl_where, cstring(raw_data(why[:])))
}

// Room for `more` past what it holds.
@(export)
sl_mutbytes_reserve :: proc "c" (b: ^abi.String, more: i64) -> bool {
	b := (^Mut_Bytes)(b)
	need, over := intrinsics.overflow_add(b.len, more)
	if over || need > MOST_ROOM {
		fail(sl_where, "there's no room for that many bytes")
		return false
	}
	if need <= b.room do return true
	room := b.room
	for room < need do room = room > i64(max(int)) / 2 ? need : room * 2
	grown := sl_buf_grow(b.bytes, uint(room) + 1)
	if grown == nil && room > need {
		room = need // which may fit where twice what it had doesn't
		grown = sl_buf_grow(b.bytes, uint(room) + 1)
	}
	if grown == nil {
		no_memory()
		return false
	}
	b.bytes, b.room = ([^]u8)(grown), room
	return true
}

// `Bytes` of it, which are the same object if nothing else holds it.
@(export)
sl_mutbytes_freeze :: proc "c" (b: ^abi.String) -> ^abi.String {
	if unique(b) {
		b.bytes[b.len] = 0
		return b
	}
	made := #force_no_inline sl_string_copy(b.bytes, b.len) // this is rare, and inlined it would have every other freeze save more registers
	release(b)
	return made
}
