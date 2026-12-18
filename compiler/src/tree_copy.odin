package sloppy

import "base:runtime"
import "core:mem"
import "core:slice"

// A template's instance has a tree of its own, which checking writes to, and each was parsed again from the template's text: a thousand or
// more parses of the same few dozen functions in a program that uses JSON. Instead, the tree from the first of those parses is kept as
// bytes, with where each of its pointers goes, and each later instance is a copy of those bytes, with the pointers moved. A copy is what
// parsing again gives: what parsing made is copied, pointers that two places share still are, and what's outside it, such as the file it's
// in, is pointed to as parsing points to it. What can't be copied so is parsed again each time: see `tree_keep`.

// One template's tree, kept by `tree_keep`.
Tree_Kept :: struct {
	ok:    bool, // it can be copied; otherwise each instance parses again
	made:  bool, // `parsing_made` while it was parsed, which a parse again would take too
	bytes: []u8,
	root:  int, // where what was parsed starts in `bytes`
	moves: []Tree_Move,
	lists: []Tree_List,
}

// A pointer at `at` in the bytes, to `to` in the bytes.
Tree_Move :: struct {
	at, to: int,
}

// A dynamic array, whose header is at `at` and whose `bytes` of elements are at `data`: a copy's are its own, so growing it frees nothing
// in the middle of the copy, as an allocator other than this run's own can't.
Tree_List :: struct {
	at, data, bytes: int,
}

// A function's tree for an instance of its template: a copy of the first parse's, or a parse again.
tree_for_instance :: proc(source: ^Source_File, d: ^Fn_Decl) -> ^Fn_Decl {
	kept := c.comptime.trees[d]
	if kept == nil {
		out := tree_keep(source, proc(source: ^Source_File, d: rawptr) -> rawptr {return reparse_fn(source, (^Fn_Decl)(d))}, d, type_info_of(Fn_Decl), &kept)
		c.comptime.trees[d] = kept
		return (^Fn_Decl)(out)
	}
	if !kept.ok || kept.made != parsing_made_now() do return reparse_fn(source, d)
	return (^Fn_Decl)(tree_copy(kept))
}

// And an `inline for`'s body for one of its passes, which the same text in each instance of its function gives.
tree_for_pass :: proc(source: ^Source_File, b: ^Block) -> ^Block {
	span := Template_Span{source, b.pos.offset, b.end}
	kept := c.comptime.passes[span]
	if kept == nil {
		out := tree_keep(source, proc(source: ^Source_File, b: rawptr) -> rawptr {return reparse_block(source, (^Block)(b))}, b, type_info_of(Block), &kept)
		c.comptime.passes[span] = kept
		return (^Block)(out)
	}
	if !kept.ok || kept.made != parsing_made_now() do return reparse_block(source, b)
	return (^Block)(tree_copy(kept))
}

@(private = "file")
tree_copy :: proc(kept: ^Tree_Kept) -> rawptr {
	bytes, _ := mem.alloc_bytes_non_zeroed(len(kept.bytes), 16)
	copy(bytes, kept.bytes)
	base := uintptr(raw_data(bytes))
	for m in kept.moves do (^uintptr)(base + uintptr(m.at))^ = base + uintptr(m.to)
	for l in kept.lists {
		header := (^runtime.Raw_Dynamic_Array)(base + uintptr(l.at))
		data, _ := mem.alloc_bytes_non_zeroed(l.bytes, 16)
		copy(data, bytes[l.data:][:l.bytes])
		header.data, header.allocator = raw_data(data), context.allocator
	}
	return rawptr(base + uintptr(kept.root))
}

// What was allocated while a template was parsed, so its tree can be told from what's outside it.
@(private = "file")
Tree_Watch :: struct {
	inner: [2]mem.Allocator,
	live:  map[uintptr]int, // where each allocation starts, and its size
	done:  bool, // the parse is over: a dynamic array of the tree still has this as its allocator, and grows through it
}

@(private = "file")
tree_watch_proc :: proc(which: int) -> mem.Allocator_Proc {
	return which == 0 ? tree_watch_main : tree_watch_temp
}

@(private = "file")
tree_watch_main :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	return tree_watched(0, data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
tree_watch_temp :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	return tree_watched(1, data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
tree_watched :: proc(which: int, data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc: runtime.Source_Code_Location) -> ([]byte, mem.Allocator_Error) {
	w := (^Tree_Watch)(data)
	inner := w.inner[which]
	out, err := inner.procedure(inner.data, mode, size, alignment, old_memory, old_size, loc)
	if w.done do return out, err
	switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if err == nil && out != nil do w.live[uintptr(raw_data(out))] = len(out)
	case .Resize, .Resize_Non_Zeroed:
		if err == nil {
			if old_memory != nil do delete_key(&w.live, uintptr(old_memory))
			if out != nil do w.live[uintptr(raw_data(out))] = len(out)
		}
	case .Free:
		if old_memory != nil do delete_key(&w.live, uintptr(old_memory))
	case .Free_All:
		clear(&w.live)
	case .Query_Features, .Query_Info:
	}
	return out, err
}

// Parses the template again, as for any instance, keeping its tree in `kept` to copy for the next ones. `root` is what `parse` makes.
@(private = "file")
tree_keep :: proc(source: ^Source_File, parse: proc(_: ^Source_File, _: rawptr) -> rawptr, what: rawptr, root: ^runtime.Type_Info, kept: ^^Tree_Kept) -> rawptr {
	k := new(Tree_Kept)
	kept^ = k
	k.made = parsing_made_now()
	watch := new_clone(Tree_Watch{inner = {context.allocator, context.temp_allocator}})
	watch.live = make(map[uintptr]int, 256, runtime.default_allocator())
	defer {
		delete(watch.live)
		watch.done = true
	}
	// Parsed apart from what the file has said, so that anything it says shows, even what was said already, as each instance's
	// check says it afresh.
	said, gave_up := source.diagnostics, source.gave_up
	source.diagnostics, source.gave_up = make([dynamic]Diagnostic, runtime.default_allocator()), false
	out: rawptr
	{
		context.allocator = {tree_watch_proc(0), watch}
		context.temp_allocator = {tree_watch_proc(1), watch}
		out = parse(source, what)
	}
	quiet := len(source.diagnostics) == 0 && !source.gave_up
	delete(source.diagnostics)
	source.diagnostics, source.gave_up = said, gave_up
	// One that says something, or gives up, does so each time, and the tree it makes can depend on what was said before, so it's
	// parsed again each time, starting now, where it is.
	if !quiet do return parse(source, what)
	pack := Tree_Pack{}
	pack.ranges = make([]Tree_Range, len(watch.live), runtime.default_allocator())
	defer delete(pack.ranges, runtime.default_allocator())
	i := 0
	for from, size in watch.live {
		pack.ranges[i] = {from = from, to = from + uintptr(size), at = -1}
		i += 1
	}
	slice.sort_by(pack.ranges, proc(a, b: Tree_Range) -> bool {return a.from < b.from})
	pack.seen = make(map[Tree_Seen]bool, 256, runtime.default_allocator())
	defer delete(pack.seen)
	pack.moves = make([dynamic]Tree_Move, runtime.default_allocator())
	defer delete(pack.moves)
	pack.lists = make([dynamic]Tree_List, runtime.default_allocator())
	defer delete(pack.lists)
	if tree_range(&pack, uintptr(out), root.size) < 0 do return out
	tree_walk(&pack, uintptr(out), root)
	if pack.failed do return out
	// The ranges the tree is in, one after another in the bytes.
	total := 0
	for &r in pack.ranges {
		if !r.used do continue
		r.at = total
		total += mem.align_forward_int(int(r.to - r.from), 16)
	}
	at :: proc(pack: ^Tree_Pack, address: uintptr) -> int {
		r := &pack.ranges[tree_find(pack, address)]
		return r.at + int(address - r.from)
	}
	k.bytes = make([]u8, total)
	for r in pack.ranges do if r.used do copy(k.bytes[r.at:], ([^]u8)(rawptr(r.from))[:r.to - r.from])
	k.root = at(&pack, uintptr(out))
	moves := make([]Tree_Move, len(pack.moves))
	for m, i in pack.moves do moves[i] = {at(&pack, uintptr(m.at)), at(&pack, uintptr(m.to))}
	lists := make([]Tree_List, len(pack.lists))
	for l, i in pack.lists do lists[i] = {at(&pack, uintptr(l.at)), at(&pack, uintptr(l.data)), l.bytes}
	// A list's elements are copied to memory of their own after the pointers are moved, so nothing else can point into them.
	for l in lists {
		for m in moves do if m.to >= l.data && m.to < l.data + max(l.bytes, 1) do return out
		for other in lists do if l.at >= other.data && l.at < other.data + other.bytes do return out
	}
	k.moves, k.lists, k.ok = moves, lists, true
	return out
}

@(private = "file")
Tree_Range :: struct {
	from, to: uintptr,
	at:       int, // where it is in the kept bytes
	used:     bool,
}

@(private = "file")
Tree_Seen :: struct {
	at: uintptr,
	id: typeid,
}

// While a tree is kept: what it's in, and its pointers, at their addresses until they're put in order. `failed` if it can't be copied.
@(private = "file")
Tree_Pack :: struct {
	ranges: []Tree_Range,
	seen:   map[Tree_Seen]bool,
	moves:  [dynamic]Tree_Move,
	lists:  [dynamic]Tree_List,
	failed: bool,
}

@(private = "file")
tree_find :: proc(pack: ^Tree_Pack, address: uintptr) -> int {
	lo, hi := 0, len(pack.ranges)
	for lo < hi {
		mid := (lo + hi) / 2
		if pack.ranges[mid].from <= address do lo = mid + 1
		else do hi = mid
	}
	if lo == 0 || address >= pack.ranges[lo - 1].to do return -1
	return lo - 1
}

// The allocation that `size` bytes at `address` are in, marked as part of the tree, or -1 if they're outside what parsing made.
@(private = "file")
tree_range :: proc(pack: ^Tree_Pack, address: uintptr, size: int) -> int {
	i := tree_find(pack, address)
	if i < 0 do return -1
	if address + uintptr(size) > pack.ranges[i].to {
		pack.failed = true
		return -1
	}
	pack.ranges[i].used = true
	return i
}

// Follows what the tree holds at `address`, as a `ti`.
@(private = "file")
tree_walk :: proc(pack: ^Tree_Pack, address: uintptr, ti: ^runtime.Type_Info) {
	if pack.failed do return
	ti := runtime.type_info_base(ti)
	#partial switch v in ti.variant {
	case runtime.Type_Info_Integer, runtime.Type_Info_Rune, runtime.Type_Info_Float, runtime.Type_Info_Complex, runtime.Type_Info_Quaternion,
	     runtime.Type_Info_Boolean, runtime.Type_Info_Enum, runtime.Type_Info_Bit_Set, runtime.Type_Info_Bit_Field, runtime.Type_Info_String,
	     runtime.Type_Info_Type_Id, runtime.Type_Info_Procedure, runtime.Type_Info_Simd_Vector, runtime.Type_Info_Matrix:
	// Text is never written to, so a copy shares it, and a procedure is the same procedure.
	case runtime.Type_Info_Pointer:
		to := (^uintptr)(address)^
		if to == 0 do return
		if v.elem == nil {
			pack.failed = true
			return
		}
		tree_target(pack, address, to, v.elem, 1)
	case runtime.Type_Info_Slice:
		raw := (^runtime.Raw_Slice)(address)^
		if raw.data == nil do return
		tree_target(pack, address, uintptr(raw.data), v.elem, raw.len)
	case runtime.Type_Info_Dynamic_Array:
		raw := (^runtime.Raw_Dynamic_Array)(address)^
		if raw.data == nil do return
		i := tree_find(pack, uintptr(raw.data))
		if i < 0 || pack.ranges[i].from != uintptr(raw.data) || int(pack.ranges[i].to - pack.ranges[i].from) < raw.cap * v.elem_size {
			pack.failed = true
			return
		}
		pack.ranges[i].used = true
		append(&pack.lists, Tree_List{int(address), int(uintptr(raw.data)), raw.cap * v.elem_size})
		for e in 0 ..< raw.len do tree_walk(pack, uintptr(raw.data) + uintptr(e * v.elem_size), v.elem)
	case runtime.Type_Info_Array:
		for e in 0 ..< v.count do tree_walk(pack, address + uintptr(e * v.elem_size), v.elem)
	case runtime.Type_Info_Enumerated_Array:
		for e in 0 ..< v.count do tree_walk(pack, address + uintptr(e * v.elem_size), v.elem)
	case runtime.Type_Info_Struct:
		if v.soa_kind != .None {
			pack.failed = true
			return
		}
		for f in 0 ..< int(v.field_count) do tree_walk(pack, address + v.offsets[f], v.types[f])
	case runtime.Type_Info_Union:
		if len(v.variants) == 1 && v.tag_type == nil {
			tree_walk(pack, address, v.variants[0])
			return
		}
		tag: i64
		switch v.tag_type.size {
		case 1: tag = i64((^u8)(address + v.tag_offset)^)
		case 2: tag = i64((^u16)(address + v.tag_offset)^)
		case 4: tag = i64((^u32)(address + v.tag_offset)^)
		case: tag = i64((^u64)(address + v.tag_offset)^)
		}
		which := v.no_nil ? tag : tag - 1
		if which >= 0 && int(which) < len(v.variants) do tree_walk(pack, address, v.variants[which])
	case:
		// A map, an `any`, a raw pointer: nothing parsing makes, unless it's empty.
		for b in ([^]u8)(rawptr(address))[:ti.size] {
			if b != 0 {
				pack.failed = true
				return
			}
		}
	}
}

// A pointer at `from` to `count` of `elem` at `to`: in the tree, and followed, or outside it and left as it is.
@(private = "file")
tree_target :: proc(pack: ^Tree_Pack, from, to: uintptr, elem: ^runtime.Type_Info, count: int) {
	if tree_range(pack, to, count * elem.size) < 0 do return
	append(&pack.moves, Tree_Move{int(from), int(to)})
	for e in 0 ..< count {
		at := to + uintptr(e * elem.size)
		key := Tree_Seen{at, elem.id}
		if key in pack.seen do continue
		pack.seen[key] = true
		tree_walk(pack, at, elem)
	}
}
