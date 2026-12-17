package sloppy

import "core:slice"
import "core:strings"

Lab_Pending_Drop :: struct {
	walk: Lab_Walk,
	list_helper: string,
	span: [2]int,
}

// Keep each drop's address distinct for the collector. All omissions must
// fit the split budget together, including early callback wrappers.
lab_commit_drops :: proc(g: ^Gen) {
	if len(g.lab_drops) == 0 || g.lab_ref_runtime == .Inline || !lab_forward_native_supported() do return
	left := strings.builder_len(g.funcs)
	for span in g.lab_forwards.omit do left -= span[1] - span[0]
	for d in g.lab_drops do left -= d.span[1] - d.span[0]
	if left / g.lab_split_size < 2 do return
	g.lab_ref_runtime = .Shared
	interleaved := len(g.lab_forwards.omit) > 0
	for d in g.lab_drops {
		append(&g.lab_forwards.omit, d.span)
		if d.list_helper != "" {
			append(&g.lab_makers, Lab_Maker{d.walk.name, d.list_helper, "", 0, .ListDrop, {}})
		} else {
			append(&g.lab_walks, d.walk)
		}
	}
	if interleaved do slice.sort_by(g.lab_forwards.omit[:], proc(a, b: [2]int) -> bool {return a[0] < b[0]})
}

Lab_Tagged_Drop :: struct {
	word: int,
	plan: u32,
}

// Only the actual substituted storage types supplied to release_of. A
// stack closure's custom drop is never an ordinary pointer release. The
// union facts are from variant_slots and define_set (stored types, never
// stack temporaries). For an interface rel_N releases just its first word.
lab_drop_walk :: proc(g: ^Gen, name: string, header: int, fields: []^C_Type) -> (Lab_Walk, bool) {
	walk := Lab_Walk{name = name, release = true}
	at := header
	tagged: [dynamic]Lab_Tagged_Drop
	for f in fields {
		if f.drop != "" do return {}, false
		size := 8
		switch {
		case lab_slot_word(f):
		case !f.rc && (f.name == "bool" || f.name == "SlUnit" || f.name == "uint8_t"): size = 1
		case !f.rc && (f.name == "uint32_t" || f.name == "int32_t" || f.name == "float"): size = 4
		case !f.rc && f.name == "void *":
		case f.rc && f.type != nil && f.type.kind == .Named && f.type.info.kind == .Interface: size = 16
		case g.lab_inline_sizes[f] != 0: size = g.lab_inline_sizes[f]
		case: return {}, false
		}
		align := min(size, 8)
		at = (at + align-1) &~ (align-1)
		if f.rc {
			if at >= 512 do return {}, false
			walk.mask |= 1 << uint(at/8)
			if g.lab_inline_sizes[f] != 0 {
				plan := lab_tagged_drop(g, f)
				if plan == 0 do return {}, false
				append(&tagged, Lab_Tagged_Drop{at/8, plan})
			}
		}
		at += size
	}
	walk.tagged = tagged[:]
	return walk, true
}

// Two 16-bit actions, one per byte tag, as in lab_share_layout. Reserve
// 65535 in the first arm for a top-level int32 set tag and member count.
lab_tagged_drop :: proc(g: ^Gen, f: ^C_Type) -> u32 {
	if tags := g.lab_share_tags[f]; tags != 0 do return u32(tags & 1 | (tags >> 1) << 16)
	if g.lab_pointer_sets[f] {
		n := len(type_members(f.type))
		if n > 65535 do return 0
		return u32(65535 | n << 16)
	}
	arms := g.lab_share_arms[f]
	if arms[0] >= 65535 || arms[1] >= 65535 do return 0
	return u32(arms[0] | arms[1] << 16)
}

LAB_TAGGED_DROP :: `
static inline SlObj *fn_0_tagged_child(const unsigned char *p, uint32_t plan) {
    uint32_t action;
    if ((uint16_t)plan == 65535) {
        action = 4 + (plan >> 16);
    } else {
        if (*p > 1) return NULL;
        action = *p ? plan >> 16 : (uint16_t)plan;
        if (!action) return NULL;
        p += 8;
    }
    if (action >= 5) {
        uint32_t tag;
        memcpy(&tag, p, 4);
        if (tag >= action - 4) return NULL;
    } else if (action > 1) {
        if (*p > 1 || !((action - 1) & (1u << *p))) return NULL;
    }
    SlObj *child;
    memcpy(&child, action == 1 ? p : p + 8, sizeof child);
    return child;
}

void fn_0_drop_tagged(const unsigned char *p, uint32_t plan) {
    SlObj *child = fn_0_tagged_child(p, plan);
    if (child) sl_release(child);
}

void fn_0_share_tagged(const unsigned char *p, uint32_t plan) {
    SlObj *child = fn_0_tagged_child(p, plan);
    if (child) sl_share_add(child);
}
`
