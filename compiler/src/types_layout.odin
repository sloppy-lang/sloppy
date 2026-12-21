package sloppy

// How a type is laid out in memory: its `C_Type`, made with its C definition, and the layouts `loops` and a strict build read. Apart from
// codegen.odin so they outlive the C generator.

import "core:fmt"
import "core:os"
import "core:strings"

// Only a real eight-byte-aligned arm puts the payload at +24. A smaller
// sibling fits in the same space but cannot establish that alignment.
@(private = "file")
lab_union_size :: proc(ct: ^C_Type, slots: [][]Slot) {
	if len(slots) != 2 do return
	width := 0
	for s in slots {
		if len(s) == 0 do continue
		if len(s) != 1 || s[0].name != "sl_p0" do return
		f := s[0].ct
		if lab_slot_word(f) {
			width = max(width, 8)
		} else if size := g.lab_inline_sizes[f]; size != 0 {
			width = max(width, size)
		} else if f.name != "bool" && f.name != "SlUnit" && f.name != "int32_t" && f.name != "uint32_t" && f.name != "float" {
			return
		}
	}
	if width != 0 do g.lab_inline_sizes[ct] = 8 + width
}

// A name as C can have it, after `f_`. Each `_` written starts an escape, so no two names are written alike: `$` is `__`, as in the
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

// The C type for a concrete type, defining it on first use.
ctype :: proc(t: ^Type, from: []^Type = nil, to: []^Type = nil) -> ^C_Type {
	if g.ir_only != nil {
		// This is a hard boundary. A placeholder layout would let callers
		// continue into the text generator with incomplete type details.
		fmt.eprintln(backend_problem("IR-only build", tprintf("unsupported: operation requires a C layout for %s", type_name(t))))
		os.exit(1)
	}
	// Calls and bindings usually have an instance's concrete type already.
	// A variant still needs its parent, and prune can flatten a set.
	if t != nil && t.kind != .Variant && t.kind != .Set && is_interned(t) {
		if found := g.ctype_of[t.canon_id - 1]; found != nil do return found
	}
	return ctype_of_shape(t, from, to)
}

@(private = "file")
ctype_of_shape :: proc(t: ^Type, from, to: []^Type) -> ^C_Type {
	t := canon_in(t, from, to)
	if t.kind == .Variant do t = parent_of(t)
	interned := is_interned(t)
	if interned {
		if found := g.ctype_of[t.canon_id - 1]; found != nil do return found
	}
	key := type_key(t)
	if existing, ok := g.ctypes[key]; ok {
		if interned do g.ctype_of[t.canon_id - 1] = existing
		return existing
	}

	// Distinct and opaque types are their base in memory.
	if t.kind == .Named && t.info.kind == .Distinct && t.info.base != nil {
		base := ctype(t.info.base, t.info.params, t.args)
		g.ctypes[key] = base
		if interned do g.ctype_of[t.canon_id - 1] = base
		return base
	}

	ct := new(C_Type)
	ct.key = strings.clone(key)
	ct.type = t
	ct.id = stable_id(tprintf("type %s", key))
	ct.zero = "{0}"
	g.ctypes[ct.key] = ct
	if interned do g.ctype_of[t.canon_id - 1] = ct

	if grows_without_end(t) {
		ct.name = "SlUnit"
		ct.zero = "0"
		return ct
	}

	#partial switch t.kind {
	case .Void, .Never, .Poison, .Var:
		ct.name = "SlUnit"
		ct.zero = "0"
	case .Prim:
		ct.name = PRIM_NAMES[t.prim]
		ct.rc = t.prim == .String
		ct.heap = ct.rc
		ct.zero = ct.rc ? "NULL" : (t.prim == .Bool ? "false" : "0")
		if t.prim == .Decimal {
			// Two words, and counted only in its heap form, which `sl_dec_retain` and the rest look for: see `is_decimal_ct`.
			ct.rc = true
			ct.zero = "{0}"
			g.uses_decimal = true
		}
	case .Fn:
		ct.name = "SlClosure *"
		ct.rc, ct.heap = true, true
		ct.zero = "NULL"
	case .Param:
		// Getting here is a bug, and saying where is more use than a crash.
		gen_error(aprintf("the code generator doesn't know what the generic parameter `%s` is here", t.name))
		ct.name = "SlUnit"
		ct.zero = "0"
	case .Set:
		define_set(ct, t)
	case .Named:
		switch t.info.kind {
		case .Prim:
			ct.name = PRIM_NAMES[t.info.self_type.prim]
		case .Interface:
			define_interface(ct, t)
		case .Distinct:
			ct.name = "SlUnit"
			ct.zero = "0"
		case .Foreign:
			ct.name = "void *"
			ct.zero = "NULL"
			if t.info.drops != nil do define_handle(ct, t)
		case .Record, .Union:
			switch {
			case t.info.is_prelude && t.info.name == "Scope": define_scope(ct)
			case t.info.is_prelude && t.info.name == "Channel": define_channel(ct, t)
			case is_by_value_union(t.info): define_by_value_union(ct, t)
			case is_list(t.info): define_list(ct, t)
			case is_table(t.info): define_table(ct, t)
			case t.info.kind == .Union: define_heap_union(ct, t)
			case: define_record(ct, t)
			}
			note_debug_type(ct, t)
		}
	}
	return ct
}

// What a debugger is told a C type is: its kind, what the source calls it, and a union's variants in the order of their tags.
@(private = "file")
note_debug_type :: proc(ct: ^C_Type, t: ^Type) {
	info := t.info
	if !debug_lines || info.is_prelude && (info.name == "Scope" || info.name == "Channel") do return
	kind := "record"
	switch {
	case is_by_value_union(info): kind = "option"
	case is_list(info): kind = "list"
	case is_table(info): kind = len(t.args) > 1 ? "map" : "set"
	case info.kind == .Union: kind = "union"
	}
	sbprintf(&g.debug_types, "'sl_T%d':('%s','%s'", ct.id, kind, type_name(t))
	if info.kind == .Union && !is_list(info) && !is_table(info) {
		strings.write_string(&g.debug_types, ",[")
		for v in info.variants do sbprintf(&g.debug_types, "'%s',", v.name)
		strings.write_string(&g.debug_types, "]")
	}
	strings.write_string(&g.debug_types, "),\n")
}

// The C type to declare something of this type with. In a build for a debugger, a type of one value (that value in memory) gets a typedef of its
// own, so a debugger can tell a `Duration` from an `int`. The typedefs go before every other type, so they can only name what's declared by then:
// C's own types, and a pointer to a struct.
declared_ctype :: proc(type: ^Type) -> string {
	ct := ctype(type)
	if !debug_lines do return ct.name
	t := canon(type)
	if t.kind != .Named || t.info.kind != .Distinct || t.info.base == nil do return ct.name
	key := type_key(t)
	if name, ok := g.debug_distinct[key]; ok do return name
	name := ct.name
	if strings.has_prefix(ct.name, "sl_T") {
		tag := strings.trim_suffix(ct.name, " *")
		if tag != ct.name && strings.contains(string(g.types.buf[:]), tprintf("struct %s {{", tag)) {
			name = aprintf("sl_D%d", stable_id(tprintf("distinct %s", key)))
			sbprintf(&g.debug_typedefs, "typedef struct %s %s;\n", tag, tag)
		}
	} else if ct.name != "SlUnit" {
		name = aprintf("sl_D%d", stable_id(tprintf("distinct %s", key)))
	}
	if name != ct.name {
		sbprintf(&g.debug_typedefs, "typedef %s %s; /* %s */\n", ct.name, name, key)
		sbprintf(&g.debug_types, "'%s':('distinct','%s'),\n", name, type_name(t))
	}
	g.debug_distinct[strings.clone(key)] = name
	return name
}

// An `extern` type with `drops` is a counted object around C's pointer. Its last release closes it, unless it's closed already.
@(private = "file")
define_handle :: proc(ct: ^C_Type, t: ^Type) {
	ct.name = "SlHandle *"
	ct.rc, ct.heap = true, true
	note_extern(t.info.drops)
	// One that C keeps safe from any thread holds nothing counted, so it's only marked, and needs no entry.
	ct.drop_fn = define_drop({
		own = tprintf("%d", ct.id),
		struct_name = "SlHandle",
		body = tprintf("\n  SlHandle *x = (SlHandle *)o;\n  if (x->handle) %s(x->handle);\n", c_fn_name(t.info.drops)),
		share = {struct_name = "SlHandle", refuse = is_shared_handle(t.info) ? "" : share_refuses(type_name(t))},
		layout = "handle",
		closes = c_fn_name(t.info.drops),
	})
}

is_handle :: proc(t: ^Type) -> bool {
	t := canon(t)
	return t.kind == .Named && t.info.kind == .Foreign && t.info.drops != nil
}

field_ctype :: proc(owner: ^Type, type: ^Type) -> ^C_Type {
	return ctype(type, owner.info.params, owner.args)
}

// A string being built. It's not an object, but an early exit in the middle of an interpolation still has to free it.
builder_ct := C_Type {
	rc = true,
}

// What a place in a struct holds, for `Drop_Def.layout`: any pointer to an object is the same.
layout_place :: proc(ct: ^C_Type) -> string {
	return ct.heap ? "*" : ct.name
}

// Allocates an object of this type, registering it if it's a root.
object_alloc :: proc(ct: ^C_Type, call: string) -> string {
	return ct.root ? tprintf("sl_cycle_root(%s)", call) : call
}

// Where a root keeps its place in the runtime's list of roots, right after the header.
ROOT_AT :: "  size_t sl_root;\n"

@(private = "file")
define_record :: proc(ct: ^C_Type, t: ^Type) {
	ct.name = aprintf("sl_T%d *", ct.id)
	ct.rc, ct.heap = true, true
	ct.zero = "NULL"
	// A field can reach a growing type. Only the layout and the drop, sharing and tracing code are just for C.
	if g.no_text {
		for f in t.info.fields do _ = field_ctype(t, f.type)
		ct.drop_fn = "drop"
		return
	}
	sbprintf(&g.types, "typedef struct sl_T%d sl_T%d; /* %s */\n", ct.id, ct.id, ct.key)
	fields := make([dynamic]^C_Type, context.temp_allocator)
	for f in t.info.fields do append(&fields, field_ctype(t, f.type))
	ct.root = is_cycle_root(t)
	// `struct "wuffs_base__status" { .. }`: C's own struct, whole, after the fields the declaration names. See `struct_into`.
	whole := c_struct_of(t) != nil && c_struct_of(t).rest ? c_struct_of(t).c_name : ""
	if g.lab_split_size > 0 && c_struct_of(t) == nil {
		lab_record_slots(&g, ct, t, fields[:])
	}
	sbprintf(&g.types, "struct sl_T%d {{\n  SlObj h;\n%s", ct.id, ct.root ? ROOT_AT : "")
	for f, i in t.info.fields do sbprintf(&g.types, "  %s %s;\n", debug_lines ? declared_ctype(subst(f.type, t.info.params, t.args)) : fields[i].name, c_field(f.name))
	// Its size is asked for first, inside the struct, so it's in every file the record is in. For a type C only names, that's an error
	// that names the type, with both compilers, which `incomplete_structs` in c_errors.odin goes by. gcc's for the member itself only says
	// "field 'c_whole' has incomplete type", and in a build split into files that can be the first file to fail.
	if whole != "" do sbprintf(&g.types, "  _Static_assert(sizeof(%s) > 0, \"\");\n  %s %s;\n", whole, whole, C_WHOLE)
	sbprintf(&g.types, "}};\n")

	struct_name := tprintf("sl_T%d", ct.id)
	drop := strings.builder_make(context.temp_allocator)
	sbprintf(&drop, "\n%s  sl_T%d *x = (sl_T%d *)o;\n", ct.root ? "  sl_cycle_forget(o);\n" : "", ct.id, ct.id)
	for f, i in t.info.fields {
		if rel := release_of(fields[i], tprintf("x->%s", c_field(f.name))); rel != "" do sbprintf(&drop, "  %s\n", rel)
	}

	// The one mutable thing made to be shared: all it does is replace what it holds, under a lock once shared.
	share := Share_Def{struct_name = struct_name}
	atom_cell := t.info.is_prelude && t.info.name == "$AtomCell"
	if !atom_cell && walk_refuses(t) {
		share.refuse = share_refuses(cycle_name(t))
	} else {
		shared := make([dynamic]Share_Field, context.temp_allocator)
		for f, i in t.info.fields do append(&shared, Share_Field{fields[i], tprintf("x->%s", c_field(f.name)), ""})
		share.fields, share.forget = shared[:], ct.root
		if !ct.root && c_struct_of(t) == nil do share.plain_header = 16 // SlObj
	}

	// An `Atom` only leads to its cell, so a report leaves it out.
	atom := t.info.is_prelude && t.info.name == "Atom"
	trace := strings.builder_make(context.temp_allocator)
	if on_cycle(t) {
		for f, i in t.info.fields {
			label := atom ? "" : strings.concatenate({".", f.name}, context.temp_allocator)
			if v := visit_of(fields[i], subst(f.type, t.info.params, t.args), tprintf("x->%s", c_field(f.name)), c_string(label)); v != "" do sbprintf(&trace, "  %s\n", v)
		}
	}
	names := make([]string, len(t.info.fields), context.temp_allocator)
	layout := strings.builder_make(context.temp_allocator)
	strings.write_string(&layout, ct.root ? "record, root" : "record")
	for f, i in t.info.fields {
		names[i] = c_field(f.name)
		sbprintf(&layout, ", %s", layout_place(fields[i]))
	}
	shape: Lab_Mem_Shape
	if g.lab_split_size > 0 && !is_c_whole(t) {
		shape = {kind = .Fields, header = ct.root ? 24 : 16, root = ct.root, slots = make([]Lab_Mem_Slot, len(fields), context.temp_allocator)}
		for f, i in t.info.fields {
			shape.slots[i] = lab_mem_slot_of(fields[i], subst(f.type, t.info.params, t.args), names[i], atom ? "" : strings.concatenate({".", f.name}, context.temp_allocator))
		}
	}
	if whole != "" do sbprintf(&layout, ", whole %s", whole)
	ct.drop_fn = define_drop({
		plain_header = c_struct_of(t) == nil ? 16 : 0,
		plain_fields = fields[:],
		own = tprintf("%d", ct.id),
		struct_name = struct_name,
		body = strings.to_string(drop),
		share = share,
		shape = shape,
		trace = strings.to_string(trace),
		label = c_string(atom ? "" : cycle_name(t)),
		root = ct.root,
		names = names,
		layout = strings.to_string(layout),
	})
}

// What a report of a cycle calls this type.
cycle_name :: proc(t: ^Type) -> string {
	if t.kind == .Named && t.info.is_prelude && t.info.name == "$AtomCell" do return tprintf("Atom<%s>", type_name(t.args[0]))
	// What a `TaskLocal` holds, which the program wrote as itself.
	if t.kind == .Named && t.info.is_prelude && t.info.name == "$Holding" do return type_name(t.args[0])
	return type_name(t)
}

// Where a record of a struct declared with `..` keeps C's own. A field's name here starts `f_`, so no field is called this.
C_WHOLE :: "c_whole"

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

@(private = "file")
write_union_body :: proc(b: ^strings.Builder, t: ^Type, slots: [][]Slot) {
	any_payload := false
	for s in slots do any_payload = any_payload || len(s) > 0
	if !any_payload do return
	sbprintf(b, "  union {{\n")
	for s, i in slots {
		if len(s) == 0 do continue
		sbprintf(b, "    struct {{\n")
		for slot in s do sbprintf(b, "      %s %s;\n", debug_lines ? declared_ctype(slot.type) : slot.ct.name, slot.name)
		sbprintf(b, "    }} %s;\n", c_variant(t.info.variants[i].name))
	}
	sbprintf(b, "  }} as;\n")
}

@(private = "file")
write_release_switch :: proc(b: ^strings.Builder, t: ^Type, slots: [][]Slot, access: string) {
	sbprintf(b, "  switch (%stag) {{\n", access)
	for s, i in slots {
		wrote := false
		for slot in s {
			rel := release_of(slot.ct, tprintf("%sas.%s.%s", access, c_variant(t.info.variants[i].name), slot.name))
			if rel == "" do continue
			if !wrote do sbprintf(b, "  case %d:\n", i)
			wrote = true
			sbprintf(b, "    %s\n", rel)
		}
		if wrote do sbprintf(b, "    break;\n")
	}
	sbprintf(b, "  default: break;\n  }}\n")
}

// The alignment of the payload union depends on *all* its arms. Keep the
// slots from define_heap_union only if none could require more than 8.
@(private = "file")
lab_variant_layout :: proc(arms: [][]Slot) -> bool {
	for arm in arms {
		for slot in arm {
			f := slot.ct
			if lab_slot_word(f) || g.lab_word_unions[f] do continue
			switch f.name {
			case "bool", "int32_t", "uint32_t", "float":
			case: return false
			}
		}
	}
	return true
}

@(private = "file")
define_heap_union :: proc(ct: ^C_Type, t: ^Type) {
	ct.name = aprintf("sl_T%d *", ct.id)
	ct.rc, ct.heap = !is_enum(t.info), true
	ct.zero = "NULL"
	sbprintf(&g.types, "typedef struct sl_T%d sl_T%d; /* %s */\n", ct.id, ct.id, ct.key)
	slots := make([][]Slot, len(t.info.variants))
	for _, i in t.info.variants do slots[i] = variant_slots(t, i)
	if g.no_text {
		ct.drop_fn = "drop"
		return
	}
	ct.root = is_cycle_root(t)
	sbprintf(&g.types, "struct sl_T%d {{\n  SlObj h;\n%s  int32_t tag;\n", ct.id, ct.root ? ROOT_AT : "")
	write_union_body(&g.types, t, slots)
	sbprintf(&g.types, "}};\n")
	if g.lab_split_size > 0 && lab_variant_layout(slots) do g.lab_variant_slots[ct] = slots

	struct_name := tprintf("sl_T%d", ct.id)
	drop := strings.builder_make(context.temp_allocator)
	sbprintf(&drop, "\n%s  sl_T%d *x = (sl_T%d *)o;\n", ct.root ? "  sl_cycle_forget(o);\n" : "", ct.id, ct.id)
	write_release_switch(&drop, t, slots, "x->")

	share := Share_Def{struct_name = struct_name}
	if walk_refuses(t) {
		share.refuse = share_refuses(cycle_name(t))
	} else {
		shared := make([dynamic]Share_Field, context.temp_allocator)
		for s, i in slots {
			for slot in s do append(&shared, Share_Field{slot.ct, tprintf("x->as.%s.%s", c_variant(t.info.variants[i].name), slot.name), tprintf("x->tag == %d", i)})
		}
		share.fields = shared[:]
	}

	trace := strings.builder_make(context.temp_allocator)
	if on_cycle(t) {
		for s, i in slots {
			variant := t.info.variants[i]
			for slot, j in s {
				label := j < len(variant.fields) ? tprintf(".%s", variant.fields[j].name) : tprintf(".%s", variant.name)
				if v := visit_of(slot.ct, slot.type, tprintf("x->as.%s.%s", c_variant(variant.name), slot.name), c_string(label)); v != "" do sbprintf(&trace, "  if (x->tag == %d) %s\n", i, v)
			}
		}
	}
	names := make([dynamic]string, context.temp_allocator)
	layout := strings.builder_make(context.temp_allocator)
	strings.write_string(&layout, ct.root ? "union, root" : "union")
	for s, i in slots {
		append(&names, c_variant(t.info.variants[i].name))
		strings.write_string(&layout, " |")
		for slot in s {
			append(&names, slot.name)
			sbprintf(&layout, " %s", layout_place(slot.ct))
		}
	}
	ct.drop_fn = define_drop({
		own = tprintf("%d", ct.id),
		struct_name = struct_name,
		body = strings.to_string(drop),
		share = share,
		shape = g.lab_split_size > 0 ? {kind = .Union, header = ct.root ? 24 : 16, root = ct.root, arms = lab_mem_variants(t, slots, true)} : {},
		trace = strings.to_string(trace),
		label = c_string(cycle_name(t)),
		root = ct.root,
		names = names[:],
		layout = strings.to_string(layout),
	})
}

// Whether a value of this type holds a counted reference, from the type alone, as `ctype` sets `rc`. An `Option`, a `Result` or a union of types needs it
// before what it holds is defined: `Node?` reached before the `Node` that holds one defines `Node` in the middle of defining `Node?`, and `Node`'s drop
// has to release that field.
counts :: proc(t: ^Type) -> bool {
	t := canon(t)
	if t.kind == .Variant do t = parent_of(t)
	#partial switch t.kind {
	case .Prim: return t.prim == .String || t.prim == .Decimal
	case .Fn: return true
	case .Set:
		for m in type_members(t) do if counts(m) do return true
	case .Named:
		info := t.info
		switch info.kind {
		case .Prim: return false
		case .Interface: return true
		case .Distinct: return info.base != nil && counts(subst(info.base, info.params, t.args))
		case .Foreign: return info.drops != nil
		case .Record, .Union:
			if !is_by_value_union(info) do return !is_enum(info)
			for v in info.variants {
				for f in v.fields do if counts(subst(f.type, info.params, t.args)) do return true
				for p in v.payload do if counts(subst(p, info.params, t.args)) do return true
			}
		}
	}
	return false
}

// A type can be discovered by a body later replaced by IR. Give the splitter
// each standalone helper to follow from surviving C. Never split an existing
// work item or a provisional bridge (which may still be rolled back). These
// helpers name all their types directly, unlike the enclosing work item.
@(private = "file")
lab_helper_cut :: proc(start: int, prefix: string, id: int, required := false) {
	if g.lab_split_size == 0 || g.lab_in_bridges do return
	if start != 0 && (len(g.cuts) == 0 || g.cuts[len(g.cuts)-1].end != start) do return
	if start == strings.builder_len(g.funcs) do return
	// Give helpers for one concrete type the same placement key. Their
	// individual liveness still depends on their own function name.
	name := required ? "" : aprintf("%s_%d", prefix, id)
	append(&g.cuts, Cut{end = strings.builder_len(g.funcs), name = aprintf("sl_T%d", id), only_function = name})
}

// Gives what was just written to g.funcs, from `start`, a cut of its own with the same as IR, if there is any.
lab_con_cut :: proc(start: int, name: string, memory: ^Lab_Function) {
	if g.lab_split_size == 0 || g.lab_in_bridges || strings.builder_len(g.funcs) == start do return
	end := strings.builder_len(g.funcs)
	if n := len(g.cuts); n > 0 && g.cuts[n-1].end == end && g.cuts[n-1].only_function == name {
		g.cuts[n-1].memory = memory
		return
	}
	if start > 0 && (len(g.cuts) == 0 || g.cuts[len(g.cuts)-1].end < start) {
		append(&g.cuts, Cut{reached = {g.reached_from, len(g.reached)}, end = start, name = tprintf("before_%s", name)})
	}
	append(&g.cuts, Cut{reached = {g.reached_from, len(g.reached)}, end = end, name = name, only_function = name, memory = memory})
}

// The same for one that can be asked for before what it needs to know the layout of is written, which is made at the end then.
lab_con_cut_again :: proc(start: int, again: Lab_Con_Again) {
	end := strings.builder_len(g.funcs)
	if g.lab_split_size == 0 || g.lab_in_bridges || end == start do return
	if !lab_con_wanted(&g) do return
	// Reserve the cut before making the IR, which can write more helpers.
	// lab_helper_cut may already own this list helper. A second cut at the
	// same end would attach the IR to an empty span and leave the C live.
	if again.what != .List || len(g.cuts) == 0 || g.cuts[len(g.cuts)-1].end != end {
		lab_con_cut(start, "later", nil)
		g.cuts[len(g.cuts)-1].only_function = "" // unless it can be made
	}
	again := again
	again.cut = len(g.cuts)-1
	if lab_con_made_again(&g, again) do return
	again.name, again.prim = strings.clone(again.name), strings.clone(again.prim)
	append(&g.lab_con_later, again)
}

// `Option` and `Result` live on the stack: they're everywhere, and they can't be recursive on their own.
@(private = "file")
define_by_value_union :: proc(ct: ^C_Type, t: ^Type) {
	ct.name = aprintf("sl_T%d", ct.id)
	ct.rc = counts(t)
	slots := make([][]Slot, len(t.info.variants))
	for _, i in t.info.variants do slots[i] = variant_slots(t, i)
	slots_count := false
	for s in slots {
		for slot in s do slots_count = slots_count || slot.ct.rc
	}
	if slots_count != ct.rc do gen_error(aprintf("the code generator worked out wrongly whether `%s` holds anything counted", type_name(t)))
	if g.no_text do return
	ct.zero = "{0}"
	b := strings.builder_make(context.temp_allocator)
	sbprintf(&b, "typedef struct {{ /* %s */\n  uint8_t tag;\n", ct.key)
	write_union_body(&b, t, slots)
	if g.lab_split_size > 0 do g.lab_mem_unions[ct] = {1, lab_mem_variants(t, slots, false)}
	if g.lab_split_size > 0 do lab_union_size(ct, slots)
	if g.lab_split_size > 0 {
		if lab_word_union(slots) do g.lab_word_unions[ct] = true
		if g.lab_word_unions[ct] || g.lab_inline_sizes[ct] == 16 {
			if tags := lab_share_tags(slots); tags != 0 do g.lab_share_tags[ct] = tags
		} else if ct.rc && g.lab_inline_sizes[ct] == 24 {
			fields: [2]^C_Type
			for arm, i in slots do if len(arm) != 0 do fields[i] = arm[0].ct
			lab_share_layout(&g, ct, fields)
		}
	}
	sbprintf(&b, "}} sl_T%d;\n", ct.id)
	strings.write_string(&g.types, strings.to_string(b))
	if !ct.rc do return
	sbprintf(&g.protos, "static void ret_%d(sl_T%d x);\nstatic void rel_%d(sl_T%d x);\n", ct.id, ct.id, ct.id, ct.id)
	start := strings.builder_len(g.funcs)
	first := start
	sbprintf(&g.funcs, "static void rel_%d(sl_T%d x) {{\n", ct.id, ct.id)
	write_release_switch(&g.funcs, t, slots, "x.")
	sbprintf(&g.funcs, "}}\n\n")
	lab_helper_cut(start, "rel", ct.id)
	lab_con_cut(start, aprintf("rel_%d", ct.id), lab_con_counting(&g, aprintf("rel_%d", ct.id), ct, false))
	start = strings.builder_len(g.funcs)
	sbprintf(&g.funcs, "static void ret_%d(sl_T%d x) {{\n  switch (x.tag) {{\n", ct.id, ct.id)
	for s, i in slots {
		for slot in s {
			if r := retain_of(slot.ct, tprintf("x.as.%s.%s", c_variant(t.info.variants[i].name), slot.name)); r != "" {
				sbprintf(&g.funcs, "  case %d: %s break;\n", i, r)
			}
		}
	}
	sbprintf(&g.funcs, "  default: break;\n  }}\n}}\n\n")
	lab_helper_cut(start, "ret", ct.id)
	lab_con_cut(start, aprintf("ret_%d", ct.id), lab_con_counting(&g, aprintf("ret_%d", ct.id), ct, true))
	if !g.lab_in_bridges && g.lab_split_size > 0 && lab_forward_native_supported() {
		tags := g.lab_share_tags[ct]
		for arm in slots do if len(arm) != 0 && arm[0].ct.drop != "" do tags = 0
		if tags != 0 && g.lab_inline_sizes[ct] == 16 {
			append(&g.lab_lifetimes, Lab_Lifetime{ct.id, tags, first, start, strings.builder_len(g.funcs)})
		}
	}
}

@(private = "file")
define_set :: proc(ct: ^C_Type, t: ^Type) {
	ct.name = aprintf("sl_T%d", ct.id)
	ct.rc = counts(t) // before its members are defined, as for an `Option`
	members := make([]^C_Type, len(type_members(t)))
	members_count := false
	for m, i in type_members(t) {
		members[i] = ctype(m)
		members_count = members_count || members[i].rc
	}
	if members_count != ct.rc do gen_error(aprintf("the code generator worked out wrongly whether `%s` holds anything counted", type_name(t)))
	if g.no_text do return
	b := strings.builder_make(context.temp_allocator)
	sbprintf(&b, "typedef struct {{ /* %s */\n  int32_t tag;\n  union {{\n", ct.key)
	for m, i in members do sbprintf(&b, "    %s sl_m%d;\n", m.name, i)
	if g.lab_split_size > 0 {
		arms := make([][]Lab_Mem_Slot, len(members))
		for m, i in type_members(t) {
			arms[i] = make([]Lab_Mem_Slot, 1)
			arms[i][0] = {members[i], m, aprintf("as.sl_m%d", i), "", counts(m), .None}
		}
		g.lab_mem_unions[ct] = {4, arms}
	}
	if g.lab_split_size > 0 && len(members) > 0 {
		words, pointers := true, true
		for m in members {
			words = words && lab_slot_word(m)
			pointers = pointers && m.heap && m.rc
		}
		if words do g.lab_inline_sizes[ct] = 16
		if pointers do g.lab_pointer_sets[ct] = true
	}
	sbprintf(&b, "  }} as;\n}} sl_T%d;\n", ct.id)
	strings.write_string(&g.types, strings.to_string(b))
	if !ct.rc do return
	sbprintf(&g.protos, "static void ret_%d(sl_T%d x);\nstatic void rel_%d(sl_T%d x);\n", ct.id, ct.id, ct.id, ct.id)
	start := strings.builder_len(g.funcs)
	sbprintf(&g.funcs, "static void rel_%d(sl_T%d x) {{\n  switch (x.tag) {{\n", ct.id, ct.id)
	for m, i in members {
		if rel := release_of(m, tprintf("x.as.sl_m%d", i)); rel != "" do sbprintf(&g.funcs, "  case %d: %s break;\n", i, rel)
	}
	sbprintf(&g.funcs, "  default: break;\n  }}\n}}\n\n")
	lab_helper_cut(start, "rel", ct.id)
	lab_con_cut(start, aprintf("rel_%d", ct.id), lab_con_counting(&g, aprintf("rel_%d", ct.id), ct, false))
	start = strings.builder_len(g.funcs)
	sbprintf(&g.funcs, "static void ret_%d(sl_T%d x) {{\n  switch (x.tag) {{\n", ct.id, ct.id)
	for m, i in members {
		if r := retain_of(m, tprintf("x.as.sl_m%d", i)); r != "" do sbprintf(&g.funcs, "  case %d: %s break;\n", i, r)
	}
	sbprintf(&g.funcs, "  default: break;\n  }}\n}}\n\n")
	lab_helper_cut(start, "ret", ct.id)
	lab_con_cut(start, aprintf("ret_%d", ct.id), lab_con_counting(&g, aprintf("ret_%d", ct.id), ct, true))
}

@(private = "file")
define_interface :: proc(ct: ^C_Type, t: ^Type) {
	ct.name = aprintf("sl_T%d", ct.id)
	ct.rc = true
	sbprintf(&g.types, "typedef struct {{ /* %s */\n  SlObj *self;\n  void *const *vt;\n}} sl_T%d;\n", ct.key, ct.id)
	sbprintf(&g.protos, "static void ret_%d(sl_T%d x) {{ sl_retain(x.self); }}\nstatic void rel_%d(sl_T%d x) {{ sl_release(x.self); }}\n", ct.id, ct.id, ct.id, ct.id)
}

@(private = "file")
define_list :: proc(ct: ^C_Type, t: ^Type) {
	ct.name = aprintf("sl_T%d *", ct.id)
	ct.rc, ct.heap = true, true
	ct.zero = "NULL"
	id := ct.id
	item := ctype(t.args[0])
	if g.no_text {
		ct.drop_fn = "drop"
		return
	}
	ct.root = is_cycle_root(t)
	room := twin_is_root(t)
	sbprintf(&g.types, "typedef struct sl_T%d {{ /* %s */\n  SlObj h;\n%s  int64_t f_length;\n  int64_t cap;\n  %s *items;\n}} sl_T%d;\n", id, ct.key, room ? ROOT_AT : "", debug_lines ? declared_ctype(t.args[0]) : item.name, id)
	if g.lab_split_size > 0 {
		g.lab_list_layouts[lab_layout_id(id)] = {room, item, ct}
	}
	rel := release_of(item, "l->items[i]")
	ret := retain_of(item, "out->items[i]")
	trace := ""
	if v := visit_of(item, t.args[0], "x->items[i]", `"[]"`); v != "" do trace = tprintf("  for (int64_t i = 0; i < x->f_length; i++) {{ %s }}\n", v)
	drop_start := strings.builder_len(g.funcs)
	ct.drop_fn = define_drop({
		own = tprintf("%d", id),
		struct_name = tprintf("sl_T%d", id),
		body = tprintf("%s\n  sl_T%d *l = (sl_T%d *)o;\n  for (int64_t i = 0; i < l->f_length; i++) {{ %s }}\n  if ((void *)l->items != (void *)(l + 1)) sl_buf_free(l->items);\n", ct.root ? "\n  sl_cycle_forget(o);" : "", id, id, rel),
		// Never refused, even for a `MutList`: `freeze` keeps the object it was given, so a list that's now immutable can have this drop. What holds a `MutList` is refused instead.
		share = {struct_name = tprintf("sl_T%d", id), fields = []Share_Field{{item, "x->items[i]", ""}}, each = true, forget = ct.root},
		trace = trace,
		shape = {kind = .Items, header = room ? 24 : 16, root = ct.root, slots = []Lab_Mem_Slot{lab_mem_slot_of(item, t.args[0], "", "[]")}},
		label = c_string(cycle_name(t)),
		root = ct.root,
		layout = tprintf("list%s, %s", room ? ", root" : "", layout_place(item)),
	})
	// define_drop can reuse an existing identity. Only record a new
	// definition, never a provisional bridge or a root-aware layout.
	drop_end := strings.builder_len(g.funcs)
	if g.lab_split_size > 0 && !g.lab_in_bridges && !room && !ct.root && drop_end > drop_start {
		helper := ""
		if !item.rc do helper = "fn_0_list_plain_drop"
		else if item.heap && item.drop == "" do helper = "fn_0_list_refs_drop"
		else if lab_ref_option_slot(&g, t.args[0], item) do helper = "fn_0_list_opts_drop"
		if helper != "" do append(&g.lab_drops, Lab_Pending_Drop{{name = ct.drop_fn}, helper, {drop_start, drop_end}})
	}
	// A type first reached by a bridge can't switch runtimes after the
	// inline definitions have been written into the application.
	if g.lab_split_size > 0 && g.lab_ref_runtime != .Inline && !room && !ct.root && item.heap && item.rc && item.drop == "" &&
	   (strings.builder_len(g.protos) + strings.builder_len(g.funcs)) / g.lab_split_size >= 2 {
		lab_ref_list_helpers(&g, ct)
		return
	}
	sbprintf(&g.protos, "static sl_T%d *list_new_%d(int64_t cap);\nstatic void list_push_%d(sl_T%d *l, %s item);\nstatic sl_T%d *list_copy_%d(sl_T%d *from);\n", id, id, id, id, item.name, id, id, id)
	// Keep a newly emitted list drop as a root, separate from its constructor.
	lab_helper_cut(drop_start, "list_drop", id, required = true)
	item_info: Lab_Item_Info
	sized := false
	if g.lab_split_size > 0 && !g.lab_in_bridges && !ct.root && !room && item.drop == "" {
		item_info, sized = lab_list_item_info(&g, item)
	}
	start := strings.builder_len(g.funcs)
	sbprintf(&g.funcs, `static sl_T%d *list_new_%d(int64_t cap) {{
  if (cap <= 0) cap = 4;
  size_t bytes = sizeof(%s) * (size_t)cap;
  bool inside = bytes <= SL_LIST_INSIDE;
  sl_T%d *l = %s;
  l->cap = cap;
  l->items = inside ? (void *)(l + 1) : sl_buf_alloc(bytes);
  if (!l->items) abort();
  return l;
}}

`, id, id, item.name, id, object_alloc(ct, tprintf("sl_alloc_more(sizeof(sl_T%d), inside ? bytes : 0, %s)", id, ct.drop_fn)))
	lab_helper_cut(start, "list_new", id)
	if sized do lab_note_list_helper(&g, .ListNew, aprintf("list_new_%d", id), ct.drop_fn, item_info, false, start)
	else do lab_con_list_cut(ct, item, .ListNew, start)
	start = strings.builder_len(g.funcs)
	sbprintf(&g.funcs, `static void list_push_%d(sl_T%d *l, %s item) {{
  if (l->f_length == l->cap) l->items = sl_list_grow(l->items, &l->cap, l + 1, sizeof(%s));
  l->items[l->f_length++] = item;
}}

`, id, id, item.name, item.name)
	lab_helper_cut(start, "list_push", id)
	if sized && item_info.abi <= 2 do lab_note_list_helper(&g, .ListPush, aprintf("list_push_%d", id), "", item_info, false, start)
	else do lab_con_list_cut(ct, item, .ListPush, start)
	start = strings.builder_len(g.funcs)
	sbprintf(&g.funcs, `static sl_T%d *list_copy_%d(sl_T%d *from) {{
  sl_T%d *out = list_new_%d(from->f_length + 1);
  out->f_length = from->f_length;
  memcpy(out->items, from->items, sizeof(%s) * (size_t)from->f_length);
  for (int64_t i = 0; i < out->f_length; i++) {{ %s }}
  return out;
}}

`, id, id, id, id, id, item.name, ret)
	lab_helper_cut(start, "list_copy", id)
	if sized && (!item.rc || item.heap && item_info.size == 8 && !is_decimal_ct(item)) {
		lab_note_list_helper(&g, .ListCopy, aprintf("list_copy_%d", id), ct.drop_fn, item_info, item.rc, start)
	} else do lab_con_list_cut(ct, item, .ListCopy, start)
}

// The same, of any other list, with what else is made from the pieces builtins use.
@(private = "file")
lab_con_list_cut :: proc(ct, item: ^C_Type, kind: Lab_Helper_Kind, start: int) {
	lab_con_cut_again(start, {what = .List, ct = ct, key = item, helper = kind})
}

@(private = "file")
define_scope :: proc(ct: ^C_Type) {
	g.needs_tasks = true
	ct.name = "SlScope *"
	ct.rc, ct.heap = true, true
	ct.zero = "NULL"
}

// The queue itself is in the runtime, by item size. Only releasing what's left in it depends on the type.
@(private = "file")
define_channel :: proc(ct: ^C_Type, t: ^Type) {
	g.needs_tasks = true
	ct.name = "SlChan *"
	ct.rc, ct.heap = true, true
	ct.zero = "NULL"
	item := ctype(t.args[0])
	ct.drop_fn = define_drop({
		own = tprintf("%d", ct.id),
		struct_name = "SlChan",
		body = tprintf("\n  %s x;\n  while (sl_chan_pop((SlChan *)o, &x)) {{ %s }}\n", item.name, release_of(item, "x")),
		share = {struct_name = "SlChan", fields = []Share_Field{{item, tprintf("((%s *)x->items)[(x->head + i) %% x->capacity]", item.name), ""}}, ring = true},
		shape = {kind = .Ring, header = 16, slots = []Lab_Mem_Slot{lab_mem_slot_of(item, t.args[0], "items", "")}},
		layout = tprintf("channel, %s", item.name),
	})
}

lab_table_part :: proc(id: int, op: Lab_Table_Op, start: int) {
	if g.lab_split_size > 0 && !g.lab_in_bridges {
		append(&g.lab_table_parts, Lab_Table_Part{id, op, {start, strings.builder_len(g.funcs)}})
	}
}

is_string_ct :: proc(ct: ^C_Type) -> bool {return ct.type.kind == .Prim && ct.type.prim == .String}

// A value of an interface's type is an object and a table of methods. So a value that isn't an object, such as an `int` or a type of one value around one, goes in
// a small box of its own when it becomes one: the value plus the header every object has, and nothing else. There's one per C type, as `Quantity` and `int` are the
// same in memory, and the table says which it is. It never changes, so it holds only what was made before it, which keeps it off any cycle not through what it holds.
held_box :: proc(ct: ^C_Type) -> string {
	lab_keep_box(g.lab_keeping, ct)
	was := lab_ask_begin(&g)
	defer if lab_ask_end(&g, was) do lab_ask_box(&g, ct)
	if ct.held != "" do return ct.held
	if g.lab_keeping != nil do g.lab_keeping.making += 1
	defer if g.lab_keeping != nil do g.lab_keeping.making -= 1
	name := aprintf("sl_Held%d", ct.id)
	ct.held = name
	sbprintf(&g.types, "typedef struct {{ SlObj h; %s v; }} %s;\n", ct.name, name)
	if debug_lines do sbprintf(&g.debug_types, "'%s':('box',''),\n", name)
	// One that holds nothing counted has no `drop`, so it's freed at once and there's nothing in it to mark as shared or to trace.
	if !ct.rc do return name
	trace := ""
	if v := visit_of(ct, ct.type, "x->v", `""`); v != "" do trace = tprintf("  %s\n", v)
	ct.held_drop = define_drop({
		plain_header = 16,
		plain_fields = []^C_Type{ct},
		own = name,
		struct_name = name,
		body = tprintf(" %s *x = (%s *)o; %s ", name, name, release_of(ct, "x->v")),
		share = {struct_name = name, fields = []Share_Field{{ct, "x->v", ""}}},
		trace = trace,
		shape = {kind = .Fields, header = 16, slots = []Lab_Mem_Slot{lab_mem_slot_of(ct, ct.type, "v", "")}},
		label = c_string(cycle_name(ct.type)),
		layout = tprintf("held, %s", layout_place(ct)),
	})
	return name
}

// A `var` a closure captures lives in a small object both can reach.
box_type :: proc(ct: ^C_Type) -> string {
	if name, ok := g.boxes[ct.key]; ok do return name
	name := aprintf("sl_Box%d", ct.id)
	g.boxes[ct.key] = name
	// What it holds could lead to a closure, which could hold this box. A report gets which `var` it is from the closure.
	root := reaches_anything(ct.type)
	g.box_roots[name] = root
	g.has_roots = g.has_roots || root
	sbprintf(&g.types, "typedef struct {{ SlObj h; %s%s v; }} %s;\n", root ? "size_t sl_root; " : "", ct.name, name)
	if debug_lines do sbprintf(&g.debug_types, "'%s':('box',''),\n", name)
	g.box_drops[name] = define_drop({
		plain_header = 16,
		plain_fields = []^C_Type{ct},
		own = name,
		struct_name = name,
		body = tprintf(" %s%s *x = (%s *)o; %s ", root ? "sl_cycle_forget(o); " : "", name, name, release_of(ct, "x->v")),
		share = {struct_name = name, refuse = share_refuses("var")},
		trace = root ? tprintf("  %s\n", visit_of(ct, ct.type, "x->v", `""`)) : "",
		shape = {kind = .Fields, header = root ? 24 : 16, root = root, slots = []Lab_Mem_Slot{lab_mem_slot_of(ct, ct.type, "v", "")}},
		label = `""`,
		root = root,
		layout = tprintf("box%s, %s", root ? ", root" : "", layout_place(ct)),
	})
	return name
}

// Where a value is in memory, as the C compiler lays out what was generated for it, for `sloppy loops`: see loops.odin. It's worked out from the
// choices `ctype` makes, after generating, and tests/loops checks it against the C compiler's own `sizeof` and `offsetof`.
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

// The fields of one variant, as `write_union_body` makes its struct, placed from `at`, which is where the union of all of them starts.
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

// How big the union of a type's variants is, as `write_union_body` makes it.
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
