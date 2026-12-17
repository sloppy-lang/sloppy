package sloppy

import "core:strings"

Lab_Share_Row :: struct {
	drop, trace, refuse: string,
}

Lab_Walk :: struct {
	name: string,
	mask: u64,
	release: bool,
	tagged: []Lab_Tagged_Drop,
}

// A plain record or closure shares direct references in field order. A
// scalar only moves the offset; an inline option/result/set with proved
// arm actions calls fn_0_share_tagged with its entry plan. Refuse unknown
// layouts, conditional fields and anything needing its own walker.
// A bit denotes an absolute word offset including the object header.
lab_pointer_share :: proc(g: ^Gen, def: Share_Def, bodies: ^strings.Builder) -> string {
	at := def.plain_header
	if at == 0 || def.each || def.ring || def.table || def.forget do return ""
	mask: u64
	tagged: [dynamic]Lab_Tagged_Drop
	for f in def.fields {
		if f.when_ != "" || f.ct.drop != "" do return ""
		size, align := 8, 8
		interface: bool
		switch {
		case lab_slot_word(f.ct):
		case f.ct.name == "bool" || f.ct.name == "uint8_t" || f.ct.name == "int8_t" || f.ct.name == "SlUnit":
			size, align = 1, 1
		case f.ct.name == "int16_t" || f.ct.name == "uint16_t":
			size, align = 2, 2
		case f.ct.name == "int32_t" || f.ct.name == "uint32_t" || f.ct.name == "float":
			size, align = 4, 4
		case f.ct.type != nil && f.ct.type.kind == .Named && f.ct.type.info.kind == .Interface:
			size, align, interface = 16, 8, true
		case g.lab_inline_sizes[f.ct] != 0:
			size = g.lab_inline_sizes[f.ct]
			align = min(size, 8)
		case: return ""
		}
		at = (at + align-1) &~ (align-1)
		if at >= 512 do return ""
		word := at / 8
		if interface || f.ct.rc && f.ct.heap {
			mask |= 1 << uint(word)
		} else if f.ct.rc {
			if size > 32 do return ""
			plan := lab_tagged_drop(g, f.ct)
			if plan == 0 do return ""
			append(&tagged, Lab_Tagged_Drop{word, plan})
			mask |= 1 << uint(word)
		}
		at += size
	}
	if mask == 0 do return ""
	name: string
	if len(tagged) == 0 {
		name = tprintf("share_%d_refs", mask)
	} else {
		builder := strings.builder_make(context.temp_allocator)
		sbprintf(&builder, "share_%d_refs", mask)
		for t in tagged do sbprintf(&builder, "_%d_%x", t.word, t.plan)
		name = strings.to_string(builder)
	}
	if name not_in g.drops_made {
		name = strings.clone(name)
		g.drops_made[name] = true
		if len(g.lab_walks) == 0 {
			strings.write_string(bodies, LAB_FIELD_ABI)
			strings.write_string(bodies, LAB_CALLBACK_ABI)
		}
		if !lab_forward_native_supported() do sbprintf(bodies, "extern void %s(SlObj *);\n", name)
		append(&g.lab_walks, Lab_Walk{name = name, mask = mask, tagged = tagged[:]})
	}
	return name
}

// lab_union_size proves a byte tag, eight-byte aligned payload, and at
// most one value per arm. Keep the actual action separate from that proof:
// 0 skips, 1 adds a pointer, 2..4 test a nested byte tag (mask + 1),
// and 5 upward test a signed set tag (member count + 4).
lab_share_layout :: proc(g: ^Gen, ct: ^C_Type, fields: [2]^C_Type) {
	arms: [2]int
	for f, i in fields {
		if f == nil || !f.rc do continue
		if f.heap {
			arms[i] = 1
		} else if tags := g.lab_share_tags[f]; tags != 0 {
			arms[i] = 1 + tags
		} else if g.lab_pointer_sets[f] {
			arms[i] = 4 + len(type_members(f.type))
		} else {
			return
		}
	}
	g.lab_share_arms[ct] = arms
}

// Held boxes have a single inline union after the two-word SlObj.
// Use the same checked arm encoding and walk as for a record field.
lab_held_walk :: proc(g: ^Gen, ct: ^C_Type, name: string, bodies: ^strings.Builder) -> bool {
	if g.lab_ref_runtime != .Shared || !lab_forward_native_supported() do return false
	plan := lab_tagged_drop(g, ct)
	if plan == 0 do return false
	if len(g.lab_walks) == 0 do strings.write_string(bodies, LAB_FIELD_ABI + LAB_CALLBACK_ABI)
	tagged := make([]Lab_Tagged_Drop, 1)
	tagged[0] = {2, plan}
	append(&g.lab_walks, Lab_Walk{name = strings.clone(name), mask = 1 << 2, tagged = tagged})
	return true
}

// Only the table's callback is shared. The drop, refusal, root and trace
// entries still distinguish types. As in lab_held_share, never copy a
// pointer out of an inactive arm, even if all valid arms hold pointers.
lab_nested_share :: proc(g: ^Gen, ct: ^C_Type, bodies: ^strings.Builder) -> string {
	arms, ok := g.lab_share_arms[ct]
	set := g.lab_pointer_sets[ct]
	if set {
		arms[0] = 4 + len(type_members(ct.type))
	} else if !ok {
		return ""
	}
	name := tprintf("share_%d_%d_%s", arms[0], arms[1], set ? "set" : "nested")
	if name in g.drops_made do return name
	g.drops_made[strings.clone(name)] = true
	if lab_held_walk(g, ct, name, bodies) do return name
	if "share_0_layout" not_in g.drops_made {
		g.drops_made["share_0_layout"] = true
		strings.write_string(bodies, LAB_FIELD_ABI)
	}
	sbprintf(bodies, `static void %s(SlObj *o) {{
  const unsigned char *p = (const unsigned char *)o + offsetof(%s, v);
  SlObj *child;
`, name, ct.held)
	if !set do strings.write_string(bodies, "  switch (*p) {\n")
	for arm, i in arms {
		if arm == 0 do continue
		if !set do sbprintf(bodies, "  case %d: {{\n    p += 8;\n", i)
		if arm >= 5 {
			sbprintf(bodies, "    int32_t tag;\n    memcpy(&tag, p, 4);\n    if ((uint32_t)tag >= %d) return;\n", arm - 4)
		} else if arm > 1 {
			sbprintf(bodies, "    if (*p %s) return;\n", arm == 2 ? "!= 0" : arm == 3 ? "!= 1" : "> 1")
		}
		if arm != 1 do strings.write_string(bodies, "    p += 8;\n")
		strings.write_string(bodies, "    memcpy(&child, p, sizeof child);\n    sl_share_add(child);\n")
		if !set do strings.write_string(bodies, "    return;\n  }\n")
	}
	if !set do strings.write_string(bodies, "  }\n")
	strings.write_string(bodies, "}\n\n")
	return name
}
