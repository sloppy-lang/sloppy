package sloppy

import "base:runtime"
import "core:mem"
import "core:mem/virtual"
import "core:sync"

// What a compiler run allocates lives about as long as the run, so it's handed out in order from large blocks and never reused. The
// last allocation can grow in place, which covers most of what a growing array or string does. A block is fresh from the system, so
// it's zero until something is written there.
Bump :: struct {
	block:   []u8,
	ready:   int, // what ends past here needs a new block, or its helper told, before it's handed out
	used:    int,
	touched: int, // nothing past here has been written, so it's still zero
	last:    int, // where the last allocation starts
	ahead:   bool, // a helper asks for its pages before they're written, where there can be one: see `ask_ahead`
	helper:  ^Page_Helper,
}

// What an arena tells the thread that asks for its pages.
Page_Helper :: struct {
	wanted: uintptr, // the address it should have asked up to
	wake:   sync.Sema,
}

@(private = "file")
BLOCK :: 64 * mem.Megabyte

bump_allocator :: proc(b: ^Bump) -> mem.Allocator {
	return {procedure = bump_proc, data = b}
}

@(private = "file")
bump_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) #no_bounds_check {
	b := (^Bump)(data)
	switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		return bump_alloc(b, size, alignment, mode == .Alloc)
	case .Resize, .Resize_Non_Zeroed:
		if old_memory == nil do return bump_alloc(b, size, alignment, mode == .Resize)
		base := uintptr(raw_data(b.block))
		in_block := uintptr(old_memory) >= base && uintptr(old_memory) < base + uintptr(len(b.block))
		at := in_block ? int(uintptr(old_memory) - base) : -1
		// The last allocation, which can grow or shrink in place.
		if in_block && at == b.last && at + size <= len(b.block) {
			b.used = at + size
			if mode == .Resize && size > old_size do zero(b, at + old_size, at + size)
			b.touched = max(b.touched, b.used)
			return b.block[at:at + size], nil
		}
		if size <= old_size do return ([^]byte)(old_memory)[:size], nil
		out, err := bump_alloc(b, size, alignment, mode == .Resize)
		if err != nil do return nil, err
		copy(out, ([^]byte)(old_memory)[:old_size])
		when ODIN_OS == .Linux do discard_pages(old_memory, old_size)
		return out, nil
	case .Free:
		when ODIN_OS == .Linux do discard_pages(old_memory, old_size)
		return nil, nil
	case .Free_All, .Query_Info:
		return nil, .Mode_Not_Implemented
	case .Query_Features:
		set := (^mem.Allocator_Mode_Set)(old_memory)
		if set != nil do set^ = {.Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed, .Free, .Query_Features}
		return nil, nil
	}
	return nil, .Mode_Not_Implemented
}

// Everything a run allocates comes through here, and each slice it hands out is in its block by the test before it, so it isn't checked
// again.
bump_alloc :: proc(b: ^Bump, size, alignment: int, zeroed: bool) -> ([]byte, mem.Allocator_Error) #no_bounds_check {
	align := max(alignment, 1)
	at := runtime.align_forward_int(int(uintptr(raw_data(b.block))) + b.used, align) - int(uintptr(raw_data(b.block)))
	if b.block == nil || at + size > b.ready {
		if b.block == nil || at + size > len(b.block) {
			// WASI has no virtual memory to reserve, and memory only grows, so there a block comes from the heap, and is smaller.
			when ODIN_OS == .WASI {
				block, err := mem.alloc_bytes(max(BLOCK / 8, size + align), 16, runtime.default_wasm_allocator()) // zeroed, as it may reuse memory freed before
			} else {
				block, err := virtual.reserve_and_commit(uint(max(BLOCK, size + align)))
			}
			if err != nil do return nil, err
			b.block, b.used, b.touched = block, 0, 0
			at = runtime.align_forward_int(int(uintptr(raw_data(b.block))), align) - int(uintptr(raw_data(b.block)))
		}
		b.ready = len(b.block)
		when ODIN_OS == .Linux do if b.ahead do ask_ahead(b, at + size)
	}
	b.last, b.used = at, at + size
	if zeroed do zero(b, at, at + size)
	b.touched = max(b.touched, b.used)
	return b.block[at:at + size], nil
}

// The formatter reserves an upper bound for a string, and the result is usually shorter. Give back the unused tail while this is still
// the last allocation, so the next allocation can use those bytes.
bump_trim_last :: proc(b: ^Bump, ptr: rawptr, size: int) {
	if b.block == nil || size < 0 do return
	base := uintptr(raw_data(b.block))
	if uintptr(ptr) != base + uintptr(b.last) do return
	end := b.last + size
	if end >= b.last && end <= b.used do b.used = end
}

// Zeroes only what's been written before, since the rest of a block is still as the system gave it.
@(private = "file")
zero :: proc(b: ^Bump, from, to: int) {
	if from < b.touched do mem.zero_slice(b.block[from:min(to, b.touched)])
}
