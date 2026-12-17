package sloppy

import "core:slice"
import "core:strings"

// A common generated C helper whose body can be replaced by a native ELF
// stub that tail-jumps to the cached shared runtime with its type's
// immediates. The caller keeps the same symbol, ABI and owned behavior.
Lab_Helper_Kind :: enum {
	ListNew,
	ListPush,
	ListCopy,
}

Lab_Pending_Helper :: struct {
	name:      string,
	drop:      string,
	item_size: int,
	abi:       u8, // ListPush: 0 integer/pointer, 1 float, 2 double
	retains:   bool, // ListCopy: retain each 8-byte heap item
	kind:      Lab_Helper_Kind,
	span:      [2]int,
}

Lab_Item_Info :: struct {
	size: int,
	abi:  u8, // 0 integer/pointer, 1 float, 2 double, 3 aggregate
}

// C type sizes for the layouts here are fixed by the SysV AMD64 ABI and
// the generator's exact C type spelling. By-value unions whose layout was
// already proved by lab_union_size can also be copied as bytes.
lab_list_item_info :: proc(g: ^Gen, ct: ^C_Type) -> (info: Lab_Item_Info, ok: bool) {
	if ct == nil do return
	switch ct.name {
	case "bool", "uint8_t", "int8_t", "SlUnit":
		return {1, 0}, true
	case "int16_t", "uint16_t":
		return {2, 0}, true
	case "int32_t", "uint32_t":
		return {4, 0}, true
	case "float":
		return {4, 1}, true
	case "int64_t", "uint64_t":
		return {8, 0}, true
	case "double":
		return {8, 2}, true
	}
	if strings.has_suffix(ct.name, "*") do return {8, 0}, true
	if size := g.lab_inline_sizes[ct]; size > 0 do return {size, 3}, true
	return {}, false
}

// Record a concrete helper's exact definition span while it is generated.
// The caller keeps its prototype and calls, and commit_helpers omits the
// definition only if the remaining C still splits.
lab_note_list_helper :: proc(g: ^Gen, kind: Lab_Helper_Kind, name, drop: string, info: Lab_Item_Info, retains: bool, start: int) {
	if g.lab_split_size == 0 || g.lab_in_bridges do return
	append(&g.lab_helpers, Lab_Pending_Helper{name = strings.clone(name), drop = drop, item_size = info.size,
	                                         abi = info.abi, retains = retains, kind = kind,
	                                         span = {start, strings.builder_len(g.funcs)}})
}

// Every omitted helper is defined in makers.o with the original hidden C
// symbol. Only commit when the remaining C still splits; otherwise the
// original concrete definitions stay in place.
lab_commit_helpers :: proc(g: ^Gen) {
	if len(g.lab_helpers) == 0 || g.lab_ref_runtime == .Inline || !lab_forward_native_supported() do return
	left := strings.builder_len(g.funcs)
	for span in g.lab_forwards.omit do left -= span[1] - span[0]
	for h in g.lab_helpers do left -= h.span[1] - h.span[0]
	if left / g.lab_split_size < 2 do return
	for h in g.lab_helpers {
		append(&g.lab_forwards.omit, h.span)
		m := Lab_Maker{symbol = h.name, drop = h.drop}
		switch h.kind {
		case .ListNew: m.kind, m.entry = .ListNew, "fn_0_list_new_typed"
		case .ListCopy: m.kind, m.entry = .ListCopy, "fn_0_list_copy_typed"
		case .ListPush:
			m.kind = .ListPush
			switch h.abi {
			case 0: m.entry = aprintf("fn_0_list_push_%d", h.item_size)
			case 1: m.entry = "fn_0_list_push_f32"
			case 2: m.entry = "fn_0_list_push_f64"
			case: unreachable()
			}
		}
		m.layout.item_size = h.item_size
		m.layout.retains = h.retains
		append(&g.lab_makers, m)
	}
	if len(g.lab_forwards.omit) == 0 do return
	g.lab_ref_runtime = .Shared
	slice.sort_by(g.lab_forwards.omit[:], proc(a, b: [2]int) -> bool {return a[0] < b[0]})
}
