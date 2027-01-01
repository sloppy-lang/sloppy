package core

import "../libc"

// What grows as it's pushed to, and has its room from malloc. Nothing here has a context, which is where a `[dynamic]` would look for its allocator.
Pile :: struct($T: typeid) {
	items: [^]T,
	count: int,
	room:  int,
}

push :: #force_inline proc "contextless" (pile: ^Pile($T), item: T) {
	if pile.count == pile.room do resize(pile, max(pile.room * 2, 256))
	pile.items[pile.count] = item
	pile.count += 1
}

pop :: #force_inline proc "contextless" (pile: ^Pile($T)) -> T {
	pile.count -= 1
	return pile.items[pile.count]
}

all :: #force_inline proc "contextless" (pile: Pile($T)) -> []T {
	return pile.items[:pile.count]
}

// A call, as what pushes is small and runs for each reference that's gone through: with this inside, it would save three registers each time, and not one.
resize :: #force_no_inline proc "contextless" (pile: ^Pile($T), room: int) {
	pile.items = ([^]T)(libc.realloc(pile.items, fit(uint, i64(room) * size_of(T))))
	if pile.items == nil do libc.abort()
	pile.room = room
}
