package sloppy

// How a type is laid out in memory: its `C_Type`, and the layouts `loops` and a build read.

import "core:strings"

// A name as a symbol can have it, after `f_`. Each `_` written starts an escape, so no two names are written alike: `$` is `__`, as in the
// compiler's `$marshal`, a `_` of the name's own is `_u`, and a byte past ASCII is `_` and two hex digits, as `é` is `_c3_a9`. So a
// program's `$x` is `f__u_ux`, never the compiler's `$x`, and its `_c3_a9` is never `é`. `u` isn't a hex digit.
c_field :: proc(name: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "f_")
	for i in 0 ..< len(name) {
		ch := name[i]
		if ch == '$' {
			strings.write_string(&b, "__")
		} else if ch == '_' {
			strings.write_string(&b, "_u")
		} else if ch < 0x80 {
			strings.write_byte(&b, ch)
		} else {
			sbprintf(&b, "_%02x", ch)
		}
	}
	return strings.clone(strings.to_string(b))
}

PRIM_NAMES := [Prim]string {
	.Int    = "int64_t",
	.I8     = "int8_t",
	.I16    = "int16_t",
	.I32    = "int32_t",
	.I64    = "int64_t",
	.U8     = "uint8_t",
	.U16    = "uint16_t",
	.U32    = "uint32_t",
	.U64    = "uint64_t",
	.Float  = "double",
	.F32    = "float",
	.Bool   = "bool",
	.String = "SlString *",
	.Char   = "uint32_t",
	.Decimal = "SlDecimal",
}

// A concrete type as `sloppy loops` says how it's laid out: its name in C, and whether its objects are roots of the cycle collector. What a
// build lays out is `lab_ir_layout`'s, the same in memory.
ctype :: proc(t: ^Type, from: []^Type = nil, to: []^Type = nil) -> ^C_Type {
	t := canon_in(t, from, to)
	if t.kind == .Variant do t = parent_of(t)
	key := type_key(t)
	if existing, ok := g.ctypes[key]; ok do return existing

	// Distinct and opaque types are their base in memory.
	if t.kind == .Named && t.info.kind == .Distinct && t.info.base != nil {
		base := ctype(t.info.base, t.info.params, t.args)
		g.ctypes[strings.clone(key)] = base
		return base
	}

	ct := new(C_Type)
	ct.key, ct.type, ct.name = strings.clone(key), t, "SlUnit"
	ct.id = stable_id(tprintf("type %s", key))
	g.ctypes[ct.key] = ct
	if grows_without_end(t) do return ct

	#partial switch t.kind {
	case .Prim: ct.name = PRIM_NAMES[t.prim]
	case .Fn:   ct.name = "SlClosure *"
	case .Set:  ct.name = aprintf("sl_T%d", ct.id)
	case .Named:
		switch t.info.kind {
		case .Prim:      ct.name = PRIM_NAMES[t.info.self_type.prim]
		case .Interface: ct.name = aprintf("sl_T%d", ct.id)
		case .Distinct:
		case .Foreign:   ct.name = t.info.drops != nil ? "SlHandle *" : "void *"
		case .Record, .Union:
			switch {
			case t.info.is_prelude && t.info.name == "Scope":   ct.name = "SlScope *"
			case t.info.is_prelude && t.info.name == "Channel": ct.name = "SlChan *"
			case is_by_value_union(t.info):                     ct.name = aprintf("sl_T%d", ct.id)
			case:
				ct.name = aprintf("sl_T%d *", ct.id)
				ct.root = !is_list(t.info) && !is_table(t.info) && is_cycle_root(t)
			}
		}
	}
	return ct
}

is_handle :: proc(t: ^Type) -> bool {
	t := canon(t)
	return t.kind == .Named && t.info.kind == .Foreign && t.info.drops != nil
}

field_ctype :: proc(owner: ^Type, type: ^Type) -> ^C_Type {
	return ctype(type, owner.info.params, owner.args)
}

// What a report of a cycle calls this type.
cycle_name :: proc(t: ^Type) -> string {
	if t.kind == .Named && t.info.is_prelude && t.info.name == "$AtomCell" do return tprintf("Atom<%s>", type_name(t.args[0]))
	// What a `TaskLocal` holds, which the program wrote as itself.
	if t.kind == .Named && t.info.is_prelude && t.info.name == "$Holding" do return type_name(t.args[0])
	return type_name(t)
}

// Whether a type is such a struct, which is the same as another only when it's that one: see `keeps_c_whole` in check.odin.
is_c_whole :: proc(t: ^Type) -> bool {
	in_c := c_struct_of(t)
	return in_c != nil && in_c.rest
}

variant_slots :: proc(t: ^Type, index: int) -> []Slot {
	variant := t.info.variants[index]
	slots := make([dynamic]Slot)
	for f in variant.fields do append(&slots, Slot{c_field(f.name), field_ctype(t, f.type), subst(f.type, t.info.params, t.args)})
	for p, i in variant.payload do append(&slots, Slot{aprintf("sl_p%d", i), field_ctype(t, p), subst(p, t.info.params, t.args)})
	return slots[:]
}

c_variant :: proc(name: string) -> string {
	return strings.concatenate({"v_", c_field(name)})
}

is_string_ct :: proc(ct: ^C_Type) -> bool {return ct.type.kind == .Prim && ct.type.prim == .String}

// Where a value is in memory, for `sloppy loops`: see loops.odin. It's worked out from the
// choices lowering makes.
Layout_Field :: struct {
	name:    string, // as the program calls it, or what the runtime keeps there, as `header`
	c_name:  string, // what `offsetof` takes, as `f_price` or `as.v_f_Some.p0`
	type:    string, // the program's name for its type, or what it is
	offset, size: int,
	pointer: bool, // it holds the address of something kept elsewhere
	variant: string, // for a union: whose field it is, as fields of different variants overlap
	holds:   bool, // it's a value held in place, such as a `Node?`, that can have an address in it
}

Type_Layout :: struct {
	name:     string, // the program's name for it
	c_name:   string, // the struct's name in C, as `T123`; empty for what isn't one, such as an `int` or a `string`
	object:   bool, // made on its own and reached through a pointer, as a record, a union and a list are, rather than held in place, as an `int?` is
	size, align: int, // `sizeof` and `_Alignof` of the struct: for an object, the object itself
	fields:   []Layout_Field,
	pointers: int, // how many of its fields hold an address, leaving out the header and a list's or map's own storage
	padding:  int, // bytes that hold nothing, between fields and at the end, with its largest variant
}

// How big a value of this C type is where it's held, and what it's aligned to.
@(private = "file")
value_size :: proc(ct: ^C_Type) -> (size, align: int) {
	if strings.has_suffix(ct.name, "*") do return 8, 8
	switch ct.name {
	case "int64_t", "uint64_t", "double": return 8, 8
	case "int32_t", "uint32_t", "float": return 4, 4
	case "int16_t", "uint16_t": return 2, 2
	case "int8_t", "uint8_t", "bool", "SlUnit": return 1, 1
	}
	t := ct.type
	if t == nil do return 8, 8
	if t.kind == .Set {
		body, body_align := 0, 1
		for m in type_members(t) {
			s, a := value_size(ctype(m))
			body, body_align = max(body, s), max(body_align, a)
		}
		return struct_size({{4, 4}, {align_up(body, body_align), body_align}})
	}
	if t.kind == .Named && t.info.kind == .Interface do return 16, 8
	if t.kind == .Named && is_by_value_union(t.info) {
		size, align, _ := by_value_layout(t)
		return size, align
	}
	return 8, 8
}

@(private = "file")
holds_address :: proc(ct: ^C_Type) -> bool {
	return strings.has_suffix(ct.name, "*") || ct.type != nil && ct.type.kind == .Named && ct.type.info.kind == .Interface
}

// Whether a value held in place, as an `Option` or a union of types is, can have an address in it.
@(private = "file")
address_inside :: proc(ct: ^C_Type) -> bool {
	t := ct.type
	if t == nil || holds_address(ct) do return false
	if t.kind == .Set {
		for m in type_members(t) {
			inner := ctype(m)
			if holds_address(inner) || address_inside(inner) do return true
		}
	}
	if t.kind == .Named && is_by_value_union(t.info) {
		for _, i in t.info.variants {
			for slot in variant_slots(t, i) do if holds_address(slot.ct) || address_inside(slot.ct) do return true
		}
	}
	return false
}

@(private = "file")
align_up :: proc(n, to: int) -> int {return (n + to - 1) / to * to}

// A struct of these sizes and alignments, in order, as C lays one out.
@(private = "file")
struct_size :: proc(parts: [][2]int) -> (size, align: int) {
	align = 1
	for p in parts {
		size = align_up(size, p[1]) + p[0]
		align = max(align, p[1])
	}
	return align_up(size, align), align
}

// The fields of one variant, placed from `at`, which is where the union of all of them starts.
@(private = "file")
place_slots :: proc(fields: ^[dynamic]Layout_Field, t: ^Type, index: int, at: int) -> (size, align: int) {
	variant := t.info.variants[index]
	offset := 0
	align = 1
	for slot, j in variant_slots(t, index) {
		s, a := value_size(slot.ct)
		offset = align_up(offset, a)
		name := j < len(variant.fields) ? variant.fields[j].name : (len(variant.payload) == 1 ? "value" : tprintf("value %d", j - len(variant.fields)))
		append(fields, Layout_Field{name, tprintf("as.%s.%s", c_variant(variant.name), slot.name), type_name(slot.type), at + offset, s, holds_address(slot.ct), variant.name, address_inside(slot.ct)})
		offset += s
		align = max(align, a)
	}
	return align_up(offset, align), align
}

// How big the union of a type's variants is.
@(private = "file")
variants_size :: proc(t: ^Type) -> (size, align: int) {
	align = 1
	for _, i in t.info.variants {
		scratch := make([dynamic]Layout_Field, context.temp_allocator)
		s, a := place_slots(&scratch, t, i, 0)
		size, align = max(size, s), max(align, a)
	}
	return align_up(size, align), align
}

// An `Option` or a `Result`: a tag of one byte, then the union of what its variants hold.
@(private = "file")
by_value_layout :: proc(t: ^Type) -> (size, align: int, fields: []Layout_Field) {
	out := make([dynamic]Layout_Field)
	append(&out, Layout_Field{"tag", "tag", "which variant it is", 0, 1, false, "", false})
	body, body_align := variants_size(t)
	if body == 0 do return 1, 1, out[:]
	for _, i in t.info.variants do place_slots(&out, t, i, align_up(1, body_align))
	size, align = struct_size({{1, 1}, {body, body_align}})
	return size, align, out[:]
}

// What a value of this type is in memory: an object's own layout, header and all, or what's held in place. It's only for a type the program's C has.
type_layout :: proc(type: ^Type) -> Type_Layout {
	ct := ctype(type)
	t := ct.type
	out := Type_Layout{name = type_name(type)}
	fields := make([dynamic]Layout_Field)
	header :: proc(fields: ^[dynamic]Layout_Field, root: bool) -> int {
		append(fields, Layout_Field{"header", "h", "its count, flags and how to free it", 0, 16, false, "", false})
		if !root do return 16
		append(fields, Layout_Field{"cycle root", "sl_root", "where it is on the cycle collector's list", 16, 8, false, "", false})
		return 24
	}
	place :: proc(fields: ^[dynamic]Layout_Field, at: ^int, name, c_name, type: string, ct: ^C_Type) {
		s, a := value_size(ct)
		at^ = align_up(at^, a)
		append(fields, Layout_Field{name, c_name, type, at^, s, holds_address(ct), "", address_inside(ct)})
		at^ += s
	}
	int_ct := ctype(t_int)
	switch {
	case t != nil && t.kind == .Set:
		// `int | string`: which one it is, then the union of them.
		out.c_name = ct.name
		append(&fields, Layout_Field{"tag", "tag", "which type it is", 0, 4, false, "", false})
		body, body_align := 0, 1
		for m in type_members(t) {
			s, a := value_size(ctype(m))
			body, body_align = max(body, s), max(body_align, a)
		}
		for m, i in type_members(t) {
			inner := ctype(m)
			s, _ := value_size(inner)
			append(&fields, Layout_Field{"value", tprintf("as.sl_m%d", i), type_name(m), align_up(4, body_align), s, holds_address(inner), type_name(m), address_inside(inner)})
		}
		out.size, out.align = struct_size({{4, 4}, {align_up(body, body_align), body_align}})
	case t == nil || t.kind != .Named || t.info.kind != .Record && t.info.kind != .Union || strings.has_prefix(ct.name, "Sl"):
		out.size, out.align = value_size(ct)
		out.object = strings.has_suffix(ct.name, "*")
		if t != nil && t.kind == .Named && t.info.kind == .Interface {
			out.c_name = ct.name
			append(&fields, Layout_Field{"object", "self", "the value", 0, 8, true, "", false}, Layout_Field{"methods", "vt", "its table of methods", 8, 8, true, "", false})
		}
	case is_by_value_union(t.info):
		out.c_name = ct.name
		size, align, placed := by_value_layout(t)
		out.size, out.align = size, align
		append(&fields, ..placed)
	case is_list(t.info):
		out.c_name, out.object = strings.trim_suffix(ct.name, " *"), true
		at := header(&fields, twin_is_root(t))
		place(&fields, &at, "length", "f_length", "int", int_ct)
		place(&fields, &at, "room", "cap", "int", int_ct)
		place(&fields, &at, "items", "items", tprintf("where its items are, each `%s`", type_name(t.args[0])), ctype_named("void *"))
		out.size, out.align = align_up(at, 8), 8
	case is_table(t.info):
		out.c_name, out.object = strings.trim_suffix(ct.name, " *"), true
		at := header(&fields, twin_is_root(t))
		place(&fields, &at, "length", "f_length", "int", int_ct)
		place(&fields, &at, "used", "used", "int", int_ct)
		place(&fields, &at, "room", "cap", "int", int_ct)
		place(&fields, &at, "entries", "entries", "where its entries are, each a key, a value and a hash", ctype_named("void *"))
		place(&fields, &at, "index room", "index_cap", "int", int_ct)
		place(&fields, &at, "index", "index", "where its hash index is", ctype_named("void *"))
		place(&fields, &at, "fill", "fill", "how full each part of its index is", ctype_named("void *"))
		if t.info.name == "Set" || t.info.name == "MutSet" do place(&fields, &at, "changes", "changes", "int", int_ct)
		place(&fields, &at, "keyed", "keyed", "whether it places keys by its hash keyed for the run", ctype_named("uint8_t"))
		out.size, out.align = align_up(at, 8), 8
	case t.info.kind == .Union:
		out.c_name, out.object = strings.trim_suffix(ct.name, " *"), true
		at := header(&fields, ct.root)
		place(&fields, &at, "tag", "tag", "which variant it is", ctype_named("int32_t"))
		body, body_align := variants_size(t)
		if body > 0 {
			for _, i in t.info.variants do place_slots(&fields, t, i, align_up(at, body_align))
			at = align_up(at, body_align) + body
		}
		out.size, out.align = align_up(at, 8), 8
	case:
		out.c_name, out.object = strings.trim_suffix(ct.name, " *"), true
		at := header(&fields, ct.root)
		for f in t.info.fields do place(&fields, &at, f.name, c_field(f.name), type_name(subst(f.type, t.info.params, t.args)), field_ctype(t, f.type))
		out.size, out.align = align_up(at, 8), 8
	}
	out.fields = fields[:]
	used := len(out.fields) == 0 ? out.size : 0
	if len(out.fields) > 0 {
		// Fields of different variants overlap, so what's used is what's always there and the largest variant's.
		by_variant := make(map[string]int, context.temp_allocator)
		for f in out.fields {
			by_variant[f.variant] += f.size
			if (f.pointer || f.holds) && f.c_name != "items" && f.c_name != "entries" && f.c_name != "index" && f.c_name != "fill" && f.c_name != "vt" do out.pointers += 1
		}
		most := 0
		for k, n in by_variant do if k != "" do most = max(most, n)
		used = by_variant[""] + most
	}
	out.padding = max(out.size - used, 0)
	return out
}

// A C type made only to be measured, as a struct's tag or a list's pointer to its items.
@(private = "file")
ctype_named :: proc(name: string) -> ^C_Type {
	ct := new(C_Type)
	ct.name = name
	return ct
}
