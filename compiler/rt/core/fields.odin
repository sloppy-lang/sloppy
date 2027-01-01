package core

import "core:simd"

// The first byte that can't be in the value of an HTTP field, or `end` if they all can: none is a control character other than a tab, or DEL.
@(export)
sl_field_unsafe_at :: proc "c" (from, end: [^]u8) -> [^]u8 {
	value := from[:uintptr(end) - uintptr(from)]
	when VECTORS {
		if len(value) < size_of(Block) {
			lane, _ := first(unsafe(transmute(Block)in_words(value))) // the zeros after it can't be in a value either, so the first of those is its end
			return from[lane:]
		}
		for at := 0; at < len(value); at += size_of(Block) {
			start := min(at, len(value) - size_of(Block)) // the last overlaps the one before
			if lane, found := first(unsafe(block_at(value, start))); found do return from[start + lane:]
		}
	} else {
		for b, at in value do if b < ' ' && b != '\t' || b == 0x7F do return from[at:]
	}
	return end
}

@(private = "file")
unsafe :: #force_inline proc "contextless" (block: Block) -> Block {
	control := simd.bit_and_not(simd.lanes_lt(block, Block(' ')), simd.lanes_eq(block, Block('\t')))
	return simd.bit_or(control, simd.lanes_eq(block, Block(0x7F)))
}
