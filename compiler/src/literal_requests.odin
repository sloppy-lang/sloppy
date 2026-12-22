package sloppy

import "core:fmt"
import "core:strings"

// A changed span (an escape or SQL's `$1`) stands for its whole spelling.
// Bytes between changes are copied verbatim. For a half-open range, map
// its last byte separately so removed indentation on the next line isn't
// included, and an escape at the end is underlined in full.
literal_source_byte :: proc(base: int, edits: []$Edit, piece, offset: int, past := false) -> int {
	source := base + offset
	for edit in edits {
		at: int
		when Edit == Literal_Edit {
			if edit.piece < piece do continue
			if edit.piece > piece do break
			at = edit.offset
		} else {
			at = edit.sql_offset
		}
		if at > offset do break
		if offset - at < edit.length do return past ? edit.source_end : edit.source
		source = edit.source_end + (offset - at - edit.length)
	}
	return past ? source + 1 : source
}

// Only `wire` crosses the boundary. Sites and declarations stay here, so an
// answer for the same request can be applied after whitespace has moved it.
Literal_Batch :: struct {
	wire: struct {
		definitions: [dynamic]Literal_Definition,
		requests:    [dynamic]Literal_Request,
		schema:      int,
	},
	types: [dynamic]struct {t: ^Type, slot: u64},
	slots: map[u64]int,
	sites: [dynamic]struct {file: ^Source_File, expr: ^Expr},
}

Literal_Request :: struct {
	pieces: []string,
	holes: []int, // position is the hole number, value is a definition ID
	requested: int, // -1 for a fragment with no result type to check
}

Literal_Definition :: struct {
	kind, owner, name: string,
	arguments, variants: []int,
	fields: []struct {name, key: string, ref: int},
	custom, opaque: bool,
}

@(private = "file")
literal_fields :: proc(t: ^Type) -> []Field_Decl {
	if t.info == nil || t.info.type_decl == nil do return nil
	d := t.info.type_decl
	if t.kind != .Variant do return d.fields
	if t.variant >= len(d.variants) do return nil
	return d.variants[t.variant].fields
}

// Only an index into this batch. Include arguments so that thousands of
// `ItemN?` fields don't all compete for one slot. Union order doesn't count.
@(private = "file")
literal_slot :: proc(given: ^Type) -> u64 {
	t := prune(given)
	if t == nil do return 0
	if t.kind == .Prim do return u64(t.prim)
	h := u64(uintptr(t.info))
	if t.kind == .Variant do h = (h ~ u64(t.variant)) * 0x100000001b3
	for a in t.args do h = (h ~ literal_slot(a)) * 0x100000001b3
	for m in type_members(t) do h += literal_slot(m)
	return h
}

// Number a type before visiting its fields: `Tree.children: List<Tree>` is
// a back reference. A growing instantiation hits the same bound as lowering.
literal_type :: proc(b: ^Literal_Batch, given: ^Type) -> (id: int, ok: bool) {
	t := prune(given)
	if t == nil || too_big(t) do return -1, false
	if t.kind == .Var && t.literal == .Int do t = t_int
	if t.kind == .Var && t.literal == .Float do t = t_float
	if t.kind != .Prim && t.kind != .Named && t.kind != .Variant && t.kind != .Set do return -1, false
	slot := literal_slot(t)
	for {
		known, taken := b.slots[slot]
		if !taken do break
		if types_equal(b.types[known].t, t) do return known, true
		slot += 1
	}
	id = len(b.types)
	b.slots[slot] = id
	append(&b.types, {t, slot})
	append(&b.wire.definitions, Literal_Definition{})
	d := Literal_Definition{}
	d.arguments = make([]int, len(t.args))
	for a, i in t.args do d.arguments[i] = literal_type(b, a) or_return
	if t.kind == .Set {
		d.kind = "Union"
		d.variants = make([]int, len(type_members(t)))
		for m, i in type_members(t) do d.variants[i] = literal_type(b, m) or_return
	} else {
		info := t.info
		d.name = info.name
		if info.is_prelude || t.kind == .Prim {
			d.owner = "prelude"
			if lib := prelude_library(info.name); lib != "" do d.owner = fmt.aprintf("std/%s", lib)
		} else if info.pkg != nil {
			d.owner = strings.clone(package_key(info.pkg))
		}
		d.custom = marshal_wire_type(info) != nil
		d.opaque = info.is_opaque
		switch {
		case t.kind == .Prim: d.kind = "Scalar"
		case info == list_info: d.kind = "List"
		case info == option_info: d.kind = "Optional"
		case t.kind == .Named && info.kind == .Union:
			d.kind = "Union"
			d.variants = make([]int, len(info.variants))
			for _, i in info.variants do d.variants[i] = literal_type(b, variant_type(info, t.args, i)) or_return
		case:
			d.kind = fmt.aprintf("%v", info.kind)
			if t.kind == .Variant {
				d.kind = "Variant"
				d.name = fmt.aprintf("%s.%s", info.name, info.variants[t.variant].name)
			}
			fields := fields_of(t)
			decls := literal_fields(t)
			d.fields = make(type_of(d.fields), len(fields))
			for f, i in fields {
				field := &d.fields[i]
				field.name, field.key = f.name, f.name
				if i < len(decls) && decls[i].name == f.name do field.key = key_of(decls[i])
				field.ref = literal_type(b, f.type) or_return
			}
		}
	}
	b.wire.definitions[id] = d
	return id, true
}

// Called with already checked holes. No application expression is evaluated
// here. A string computed by the program contributes no syntax at all.
add_literal :: proc(b: ^Literal_Batch, file: ^Source_File, expr: ^Expr, requested: ^Type = nil) -> bool {
	count := len(b.types)
	ok := false
	defer if !ok {
		for len(b.types) > count {
			entry := pop(&b.types)
			delete_key(&b.slots, entry.slot)
		}
		resize(&b.wire.definitions, count)
	}
	r := Literal_Request{requested = -1}
	if len(b.wire.requests) == 0 do b.wire.schema = -1
	lit, written := expr.v.(String_Lit)
	parts := lit.parts
	if written && lit.name == nil && !expr.made {
		r.pieces = lit.segments
	} else {
		r.pieces = make([]string, 2)
		parts = {expr}
	}
	r.holes = make([]int, len(parts))
	for part, i in parts {
		if part.type != nil do settle_literals(part.type)
		id, known := literal_type(b, part.type)
		if !known {
			report(file, part.pos, part.end, "this hole needs a concrete type before the literal can be checked", "Give the value a type in a `let` before this call.")
			return false
		}
		r.holes[i] = id
	}
	if requested != nil {
		id, known := literal_type(b, requested)
		if !known {
			report(file, expr.pos, expr.end, "the result type isn't concrete enough to check this literal")
			return false
		}
		r.requested = id
	}
	append(&b.wire.requests, r)
	append(&b.sites, {file, expr})
	ok = true
	return true
}

// Zero-based indices and half-open decoded UTF-8 byte ranges. Bad answers
// must be rejected, never clamped onto some other part of the program.
Literal_Problem :: struct {
	request: int,
	kind: string, // piece, hole or field
	index: int, // piece, hole or type ID
	start, end: int,
	field, message: string,
}

// Diagnostics and editor tokens refer to decoded bytes, including when a
// cached answer is applied to a different spelling of the same literal.
literal_range :: proc(e: ^Expr, piece, first, past: int) -> (start, end: int, ok: bool) {
	lit, written := e.v.(String_Lit)
	if !written || e.made || lit.name != nil || piece < 0 || piece >= len(lit.segments) do return
	text := lit.segments[piece]
	if first < 0 || past <= first || past > len(text) do return
	if text[first] & 0xc0 == 0x80 || past < len(text) && text[past] & 0xc0 == 0x80 do return
	start = literal_source_byte(e.pos.offset + 1, lit.edits, piece, first)
	end = literal_source_byte(e.pos.offset + 1, lit.edits, piece, past - 1, true)
	return start, end, start > e.pos.offset && end > start && end <= e.end
}

literal_problem :: proc(b: ^Literal_Batch, p: Literal_Problem) -> bool {
	if p.request < 0 || p.request >= len(b.sites) || p.index < 0 || strings.trim_space(p.message) == "" do return false
	site := b.sites[p.request]
	r := b.wire.requests[p.request]
	e := site.expr
	lit, written := e.v.(String_Lit)
	switch p.kind {
	case "hole":
		if p.index >= len(r.holes) do return false
		if written && !e.made && lit.name == nil do e = lit.parts[p.index]
		report(site.file, e.pos, e.end, p.message)
	case "piece":
		if !written || e.made || lit.name != nil || p.index >= len(r.pieces) do return false
		text := r.pieces[p.index]
		// There is no token to underline in an empty literal.
		if len(r.pieces) == 1 && text == "" && p.start == 0 && p.end == 0 {
			report(site.file, e.pos, e.end, p.message)
			return true
		}
		start, end, ok := literal_range(e, p.index, p.start, p.end)
		if !ok || end > len(site.file.text) do return false
		report(site.file, pos_at(site.file, start), end, p.message)
	case "field":
		if p.index >= len(b.types) do return false
		t := b.types[p.index].t
		info := t.info
		if info == nil || info.type_decl == nil || info.pkg == nil do return false
		for f in literal_fields(t) do if f.name == p.field {
			file := merged_sources[info.type_decl] or_else info.pkg.file
			report(file, f.pos, f.pos.offset + len(f.name), p.message)
			return true
		}
		return false
	case: return false
	}
	return true
}
