package sloppy

import "core:strings"

// x86-64: the low bytes of a word carry narrow scalars. sl_alloc clears
// the tag and padding. Propagation and extraction borrow their input.
LAB_HELD_MAKERS :: `
typedef void (*LabHeldDrop)(SlObj *);
void *fn_0_variant_word(uint64_t x, LabHeldDrop drop, unsigned size, int32_t tag) {
    unsigned char *p = sl_alloc(size, drop);
    memcpy(p + 16, &tag, sizeof tag);
    memcpy(p + 24, &x, sizeof x);
    return p;
}
void *fn_0_held_ok(uint64_t x, LabHeldDrop drop, unsigned size) {
    unsigned char *p = sl_alloc(size, drop);
    memcpy(p + 24, &x, 8);
    return p;
}
void *fn_0_held_err(uint64_t x, LabHeldDrop drop, unsigned size) {
    unsigned char *p = fn_0_held_ok(x, drop, size);
    p[16] = 1;
    return p;
}
void *fn_0_held_member(uint64_t x, LabHeldDrop drop, int32_t member) {
    unsigned char *p = sl_alloc(40, drop);
    p[16] = 1;
    memcpy(p + 24, &member, 4);
    memcpy(p + 32, &x, 8);
    return p;
}
void *fn_0_held_copy_err(void *x, LabHeldDrop drop, unsigned size) {
    sl_retain(x);
    return fn_0_held_err((uintptr_t)x, drop, size);
}
void *fn_0_held_copy_member(void *x, LabHeldDrop drop, int32_t member) {
    sl_retain(x);
    return fn_0_held_member((uintptr_t)x, drop, member);
}
void *fn_0_held_copy_set(const unsigned char *src, LabHeldDrop drop, unsigned size) {
    void *x;
    memcpy(&x, src + 32, 8);
    sl_retain(x);
    unsigned char *p = sl_alloc(size, drop);
    if (size == 40) p[16] = 1;
    memcpy(p + size - 16, src + 24, 16);
    return p;
}
/* The caller still owes a release of the source. Transfer the payload
   intact and return a second owner of the storage with its new drop.
   Compaction leaves the allocator's original size class in the header. */
void *fn_0_held_reuse_set(unsigned char *src, LabHeldDrop drop, unsigned size) {
    if (!sl_is_unique(src)) return fn_0_held_copy_set(src, drop, size);
    if (size == 32) memmove(src + 16, src + 24, 16);
    ((SlObj *)src)->drop = drop;
    sl_retain(src);
    return src;
}
void *fn_0_held_reuse_err(unsigned char *src, LabHeldDrop drop, unsigned size) {
    if (!sl_is_unique(src)) {
        void *x;
        memcpy(&x, src + 24, 8);
        return fn_0_held_copy_err(x, drop, size);
    }
    ((SlObj *)src)->drop = drop;
    sl_retain(src);
    return src;
}
`

Lab_Maker_Kind :: enum {Closure, Record, Ok, Err, Held, Empty, List, ListDrop, Variant, ListBuiltin, StaticAddress, ListNew, ListPush, ListCopy, WireForward, StaticBool}

// In split builds, the actual drop and any closure entry are link-visible.
// Keep those identities for tracing and sharing. The stub supplies either
// a closure entry or a tag before the argument words; records have neither.
Lab_Maker :: struct {
	symbol, entry, drop: string,
	count: int, // arity, or the helper's size/member immediate for Held and Empty
	kind: Lab_Maker_Kind,
	using layout: Lab_Maker_Layout,
}

Lab_Maker_Layout :: struct {
	offsets: [LAB_MAX_ENTRY]i16, // negative for byte stores
	options: u16, // one nullable word expands to tag and payload
	size: int, // full allocation, including inactive arms
	tag: int,
	alias: string, // same address as a builtin previously exported with fn_0_lab_alias
	item_size: int, // list helper element width in bytes
	retains: bool, // list copy retains each 8-byte heap item
}

// The largest arm determines the allocation, even for a smaller active
// payload. Require a word-aligned union before using the +24 payload base.
lab_variant_maker :: proc(g: ^Gen, call: ^Lab_Call) -> bool {
	part, ok := g.lab_unions[call.instance]
	n := len(call.params)
	if !ok || part.held != 0 || n == 0 || n > 8 || len(call.args) != n || !lab_union(part.type) ||
	   !lab_forward_type(part.type, .Obj, call.records[0]) ||
	   call.instance != tprintf("fn_variant_%s_%d", call.records[0], part.index) {
		return false
	}
	ct := lab_box_ctype(part.type)
	arms := g.lab_variant_slots[ct]
	if ct.root || ct.drop_fn == "" || part.index < 0 || part.index >= len(arms) || len(arms[part.index]) != n {
		return false
	}
	m := Lab_Maker{call.symbol, "", ct.drop_fn, n, .Variant, {tag = part.index}}
	aligned := false
	for arm, index in arms {
		at := 24
		for field, i in arm {
			f := field.ct
			size := 8
			switch {
			case lab_slot_word(f): aligned = true
			case g.lab_word_unions[f]: aligned, size = true, 16
			case f.name == "bool": size = 1
			case f.name == "int32_t" || f.name == "uint32_t" || f.name == "float": size = 4
			case: return false
			}
			align := min(size, 8)
			at = (at + align-1) &~ (align-1)
			if index == part.index {
				kind, key := call.params[i], call.records[i+1]
				if f != lab_box_ctype(field.type) || f.drop != "" || call.takes[i] != lab_reference(kind) do return false
				if size == 16 {
					if kind != .Obj || key != lab_layout_id(f.id) || !lab_ref_option_slot(g, field.type, f) do return false
					m.options |= 1 << uint(i)
				} else if f.name == "double" {
					if kind != .I64 || key != "" || !lab_float_type(field.type) do return false
				} else if size == 4 || !lab_forward_type(field.type, kind, key) do return false
				m.offsets[i] = i16(size == 1 ? -at : at)
			}
			at += size
		}
		m.size = max(m.size, (at+7) &~ 7)
	}
	if !aligned || m.size > 248 do return false
	if n == 1 && m.options == 0 && m.offsets[0] == 24 && g.lab_ref_runtime == .Shared {
		m.entry = "fn_0_variant_word"
	}
	append(&g.lab_makers, m)
	return true
}

// When every set member is a counted pointer, the tag chooses its type
// but cannot change the retain. Preserve the canonical tag and copy the
// active pointer, either into its own box or into another Err.
lab_copy_set_maker :: proc(g: ^Gen, call: ^Lab_Call, part: Lab_Result) -> bool {
	if g.lab_ref_runtime != .Shared || len(call.params) != 1 || call.params[0] != .Obj || len(call.args) != 1 ||
	   len(call.takes) != 1 || call.takes[0] {
		return false
	}
	src, dst, size := part.type, part.type, 32
	if part.op == .Propagate {
		src, size = part.from, 40
		if part.convert != "" || dst.info != result_info || src.info != result_info ||
		   lab_box_ctype(src.args[1]) != lab_box_ctype(dst.args[1]) || g.lab_inline_sizes[lab_box_ctype(dst)] != 24 {
			return false
		}
	} else {
		if part.op != .Error || part.member != -1 || src.info != result_info do return false
		dst = prune(src.args[1])
	}
	if lab_record_key(src) != call.records[1] || lab_record_key(dst) != call.records[0] ||
	   g.lab_inline_sizes[lab_box_ctype(src)] != 24 || !g.lab_pointer_sets[lab_box_ctype(src.args[1])] {
		return false
	}
	ct := lab_box_ctype(dst)
	if ct.held_drop == "" do return false
	entry := part.reuse ? "fn_0_held_reuse_set" : "fn_0_held_copy_set"
	append(&g.lab_makers, Lab_Maker{call.symbol, entry, ct.held_drop, size, .Held, {}})
	return true
}

// Match the typed bridge's bit copies, not numeric conversions of a
// distinct value that happens to have floating-point storage.
lab_held_word :: proc(item: ^Type, kind: Lab_Kind, key: string) -> bool {
	if kind == .Obj do return lab_result_word(item, kind, key)
	if key != "" do return false
	f := lab_box_ctype(item)
	switch kind {
	case .Str: return lab_result_word(item, kind, key)
	case .Bool: return f.name == "bool"
	case .I64:
		if f.name == "double" do return lab_float_type(item)
		if f.name == "float" do return lab_f32_type(item)
		return f.name == "int64_t" || f.name == "uint64_t" || f.name == "uint32_t" || f.name == "int32_t"
	case .Void, .Obj, .Slot, .Str_Slot, .Obj_Slot, .Optional, .F64, .Stack, .Pair_F64, .Sret, .F64_I64, .F64_F64:
	}
	return false
}

// The shared helper receives the original word, the actual held drop and
// either the allocation size or the index of a direct error-set member.
lab_held_maker :: proc(g: ^Gen, call: ^Lab_Call, part: Lab_Result, ct: ^C_Type) -> bool {
	size := 16 + g.lab_inline_sizes[ct]
	if g.lab_ref_runtime != .Shared || size != 32 && size != 40 do return false
	m := Lab_Maker{call.symbol, "fn_0_held_ok", ct.held_drop, size, .Held, {}}
	#partial switch part.op {
	case .None:
		if part.type.info != option_info || len(call.params) != 0 do return false
		m.kind, m.entry = .Empty, "fn_0_held_err"
	case .Ok, .Err, .Some_Word:
		if (part.op == .Some_Word ? option_info : result_info) != part.type.info do return false
		if part.member >= 0 {
			if part.op != .Err || size != 40 || prune(part.type.args[1]).kind != .Set ||
			   g.lab_inline_sizes[lab_box_ctype(part.type.args[1])] != 16 || part.member >= len(lab_result_members(part.type.args[1])) {
				return false
			}
			m.entry, m.count = "fn_0_held_member", part.member
		} else if part.op == .Err do m.entry = "fn_0_held_err"
		item := lab_result_item(part.type, part.op, part.member)
		if len(call.params) == 0 {
			if part.op != .Ok || !lab_unit_param(item) do return false
			m.kind = .Empty
		} else {
			if len(call.params) != 1 || call.takes[0] != lab_reference(call.params[0]) do return false
			if !lab_held_word(item, call.params[0], call.records[1]) do return false
		}
	case: return false
	}
	append(&g.lab_makers, m)
	return true
}

lab_native_maker :: proc(g: ^Gen, call: ^Lab_Call) -> bool {
	n := len(call.params)
	if call.deferred || call.no_release || call.result != .Obj || n > LAB_MAX_ENTRY || len(call.records) != n+1 || len(call.takes) != n do return false
	if strings.has_prefix(call.instance, "fn_variant_T") do return lab_variant_maker(g, call)
	if strings.has_prefix(call.instance, "fn_make_") {
		if !strings.has_prefix(call.instance, "fn_make_T") do return lab_closure_maker(g, call)
		shape, known := g.lab_shapes[call.instance]
		if !known || shape.op != .Record || n == 0 || n != len(shape.type.info.fields) || len(call.args) != n do return false
		ct := lab_box_ctype(shape.type)
		owner := call.records[0]
		if ct.root || ct.drop_fn == "" || owner != lab_layout_id(ct.id) || call.instance != tprintf("fn_make_%s", owner) do return false
		// Slots come from define_record, so exclude hidden roots above and
		// match every substituted field against the typed store. Only plain
		// doubles use memcpy; a distinct double may need numeric conversion.
		m := Lab_Maker{call.symbol, "", ct.drop_fn, n, .Record, {}}
		limit := 16
		for field, i in shape.type.info.fields {
			slot, ok := g.lab_slots[{owner, lab_member(field.name)}]
			kind, key := call.params[i], call.records[i+1]
			if !ok || slot.offset < 16 || slot.offset > limit || call.takes[i] != lab_reference(kind) do return false
			limit += 8
			ft := subst(field.type, shape.type.info.params, shape.type.args)
			if slot.result == "word_union" {
				// Eight arguments bound both the allocation immediate and
				// the existing single-byte unwind advance, even for all None.
				f := lab_box_ctype(ft)
				if n > 8 || kind != .Obj || key != lab_layout_id(f.id) || !lab_ref_option_slot(g, ft, f) do return false
				m.options |= 1 << uint(i)
				limit += 8
			} else if slot.result == "double" {
				if kind != .I64 || key != "" || !lab_float_type(ft) do return false
			} else if slot.result == "unit" {
				if kind != .I64 || key != "" || !lab_unit_param(ft) do return false
			} else if slot.result != lab_kind_names[kind] {
				return false
			} else if kind == .Obj && lab_enum(ft) {
				// Immortal enum pointers have no reference count.
				if key != lab_record_key(ft) do return false
			} else if !lab_forward_type(ft, kind, key) {
				return false
			}
			m.offsets[i] = i16(kind == .Bool || slot.result == "unit" ? -slot.offset : slot.offset)
			m.size = (slot.offset &~ 7) + (slot.result == "word_union" ? 16 : 8)
		}
		append(&g.lab_makers, m)
		return true
	}
	if !strings.has_prefix(call.instance, "fn_result_") || len(call.args) != n do return false
	part, known := g.lab_results[call.instance]
	if !known do return false
	if part.op == .Error || part.op == .Propagate do return lab_copy_set_maker(g, call, part)
	if part.op != .Ok && part.op != .Err && part.op != .None && part.op != .Some_Word do return false
	ct := lab_box_ctype(part.type)
	if ct.held == "" || ct.rc && ct.held_drop == "" || call.records[0] != lab_layout_id(ct.id) do return false
	if !g.lab_word_unions[ct] || n != 1 || part.member != -1 || part.type.info != result_info {
		return lab_held_maker(g, call, part, ct)
	}
	// Only a constructor for a direct payload can reuse the same physical
	// layout as its reader. In particular, don't store a lent box pointer
	// in place of the aggregate it contains.
	if call.takes[0] != lab_reference(call.params[0]) ||
	   !lab_result_word(lab_result_item(part.type, part.op, -1), call.params[0], call.records[1]) {
		return lab_held_maker(g, call, part, ct)
	}
	append(&g.lab_makers, Lab_Maker{call.symbol, "", ct.held_drop, n, part.op == .Ok ? .Ok : .Err, {}})
	return true
}
