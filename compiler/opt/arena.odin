package opt

import "base:runtime"
import "core:mem"

// Memory that's given back all at once.
//
// The optimizer has two kinds. An arena that's named, as a Function's, has what stays. `context.allocator` is the other: whatever runs a pass makes it
// an arena of the thread's, which is emptied once the function or the pass is done. So `make` and `append` are for what's looked at and forgotten, and
// what has to be there longer never comes from them.
Arena :: struct {
	chunk:   ^Chunk,
	at, end: uintptr,
	next:    int, // how large the next chunk is, or 0 for the first
}

@(private = "file")
Chunk :: struct {
	before: ^Chunk,
	size:   int,
}

// How large the pieces get that an arena takes from the system, where no single thing needs more. A large program's functions take a few hundred MB, and with pages
// of 4 KB the system is busy giving them out for a sixth of the time. With room for pages of 2 MB it gives those, if it does that and has them.
@(private = "file")
MOST_AT_ONCE :: 8 << 20

// Memory that can have anything in it.
arena_take :: #force_inline proc(a: ^Arena, size, align: int) -> rawptr #no_bounds_check {
	from := runtime.align_forward_uintptr(a.at, uintptr(align))
	if a.at != 0 && from + uintptr(size) <= a.end {
		a.at = from + uintptr(size)
		return rawptr(from)
	}
	return grow_arena(a, size, align)
}

@(private = "file")
grow_arena :: #force_no_inline proc(a: ^Arena, size, align: int) -> rawptr {
	want := max(size_of(Chunk) + size + align, a.next, 4096)
	a.next = min(want * 2, MOST_AT_ONCE)
	bytes, err := mem.alloc_bytes_non_zeroed(want, align_of(Chunk), runtime.heap_allocator())
	if err != nil do panic("out of memory")
	made := (^Chunk)(raw_data(bytes))
	made^ = {a.chunk, want}
	a.chunk = made
	a.at, a.end = uintptr(made) + size_of(Chunk), uintptr(made) + uintptr(want)
	return arena_take(a, size, align)
}

// So many of these, all zero.
arena_make :: proc(a: ^Arena, $T: typeid, #any_int count: int) -> []T {
	if count == 0 do return nil
	made := ([^]T)(arena_take(a, count * size_of(T), align_of(T)))[:count]
	mem.zero_slice(made)
	return made
}

// The same with anything in them, for whoever writes them all at once.
arena_some :: proc(a: ^Arena, $T: typeid, #any_int count: int) -> []T {
	return ([^]T)(arena_take(a, count * size_of(T), align_of(T)))[:count]
}

arena_new :: proc(a: ^Arena, $T: typeid) -> ^T {
	return &arena_make(a, T, 1)[0]
}

// A text of its own, which ends in a 0.
arena_text :: proc(a: ^Arena, text: string) -> cstring {
	to := ([^]u8)(arena_take(a, len(text) + 1, 1))[:len(text) + 1]
	copy(to, text)
	to[len(text)] = 0
	return cstring(raw_data(to))
}

// Gives all of it back.
arena_clear :: proc(a: ^Arena) {
	for chunk := a.chunk; chunk != nil; {
		before := chunk.before
		runtime.mem_free(chunk, runtime.heap_allocator())
		chunk = before
	}
	a^ = {}
}

// What's in it is gone, and the last chunk, which is the largest or nearly that, is for what comes next.
arena_empty :: proc(a: ^Arena) {
	if a.chunk == nil do return
	for chunk := a.chunk.before; chunk != nil; {
		before := chunk.before
		runtime.mem_free(chunk, runtime.heap_allocator())
		chunk = before
	}
	a.chunk.before = nil
	a.at, a.end = uintptr(a.chunk) + size_of(Chunk), uintptr(a.chunk) + uintptr(a.chunk.size)
}

// For `make`, `append`, maps and whatever else takes an allocator.
arena_allocator :: proc(a: ^Arena) -> mem.Allocator {
	return {procedure = arena_proc, data = a}
}

@(private = "file")
arena_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) #no_bounds_check {
	a := (^Arena)(data)
	switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		made := ([^]byte)(arena_take(a, size, max(alignment, 1)))[:size]
		if mode == .Alloc do mem.zero_slice(made)
		return made, nil
	case .Resize, .Resize_Non_Zeroed:
		// The last one made, which can grow where it is.
		if old != nil && uintptr(old) + uintptr(old_size) == a.at && uintptr(old) + uintptr(size) <= a.end {
			a.at = uintptr(old) + uintptr(size)
			made := ([^]byte)(old)[:size]
			if mode == .Resize && size > old_size do mem.zero_slice(made[old_size:])
			return made, nil
		}
		if old != nil && size <= old_size do return ([^]byte)(old)[:size], nil
		made := ([^]byte)(arena_take(a, size, max(alignment, 1)))[:size]
		kept := old == nil ? 0 : old_size
		mem.copy_non_overlapping(raw_data(made), old, kept)
		if mode == .Resize do mem.zero_slice(made[kept:])
		return made, nil
	case .Free:
		return nil, nil
	case .Free_All:
		arena_empty(a)
		return nil, nil
	case .Query_Features:
		set := (^mem.Allocator_Mode_Set)(old)
		if set != nil do set^ = {.Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed, .Free, .Free_All, .Query_Features}
		return nil, nil
	case .Query_Info:
		return nil, .Mode_Not_Implemented
	}
	return nil, .Mode_Not_Implemented
}

// Like `arena_some` for the thread's temporary memory. A pass runs with an arena, so ask it directly: what `make` goes through is many times the work of it.
scratch_some :: #force_inline proc($T: typeid, #any_int count: int) -> []T {
	memory := context.allocator
	return memory.procedure == arena_proc ? arena_some((^Arena)(memory.data), T, count) : make([]T, count)
}

scratch :: proc($T: typeid, #any_int count: int, fill: T) -> []T {
	made := scratch_some(T, count)
	for &item in made do item = fill
	return made
}

// A list in an arena that's named each time it grows, as the thread that works on a function makes it grow in an arena of its own. Copying one copies
// where it is and not what's in it. What it has is `items`, which can be made shorter and never longer.
List :: struct($T: typeid) {
	items: []T,
	room:  u32,
}

// What it takes is put in even if it's in this list itself, which may move.
push :: #force_inline proc(a: ^Arena, list: ^List($T), item: T) -> ^T #no_bounds_check {
	count := len(list.items)
	if count == int(list.room) do grow_list(a, list, count + 1)
	list.items = ([^]T)(raw_data(list.items))[:count + 1]
	list.items[count] = item
	return &list.items[count]
}

// Repeated appends, of one item or a whole block, mustn't copy the list each time.
grow_list :: #force_no_inline proc(a: ^Arena, list: ^List($T), want: int) {
	if want > int(list.room) do reserve_list(a, list, max(want, int(list.room) * 2, 4))
}

// When the whole batch is known, leave just that much room. The old list stays in the arena too.
reserve_list :: proc(a: ^Arena, list: ^List($T), #any_int size: int) {
	if size <= int(list.room) do return
	to := ([^]T)(arena_take(a, size * size_of(T), align_of(T)))
	copy(to[:len(list.items)], list.items)
	list.items, list.room = to[:len(list.items)], u32(size)
}

last :: #force_inline proc(list: List($T)) -> ^T {
	return &list.items[len(list.items) - 1]
}

// Leaves only the first of another kind of list. `resize` can do that too, by a longer way.
shorten :: #force_inline proc(list: ^[dynamic]$T, #any_int count: int) {
	(^runtime.Raw_Dynamic_Array)(list).len = len(list[:count])
}

// The memory of the whole process, for the little that's in no arena.
heap :: proc() -> mem.Allocator {
	return runtime.heap_allocator()
}

clone_text :: proc(text: string, allocator: mem.Allocator) -> string {
	made := make([]u8, len(text), allocator)
	copy(made, text)
	return string(made)
}

// What has to hold where the code says so. It's only asked in a build with -debug, as the tests' are.
holds :: #force_inline proc(condition: bool, what := #caller_expression(condition), loc := #caller_location) {
	when ODIN_DEBUG do assert(condition, what, loc)
}
