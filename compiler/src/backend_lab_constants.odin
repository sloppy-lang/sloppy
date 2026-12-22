package sloppy

import "core:mem"
import "core:strings"

// The program's constants as bytes and the addresses in them, which is all an object file needs: lists, records, units, tables of methods,
// function values and top-level lets. Each is noted where its C is written, and laid out once every type's fields are known. What isn't
// understood here stays in C.

Lab_Const :: struct {
	kind:  enum u8 {Unknown, Word, Float, Name, Union, Decimal},
	word:  i64,
	high:  i64,
	float: f64,
	name:  string, // what it's the address of
	index: int, // a union's variant
	parts: []Lab_Const_Part,
	add:   int, // an offset from the named symbol, for a string literal's object
}
Lab_Const_Part :: struct {
	index: int, // which of the fields
	value: Lab_Const,
}

Lab_Const_Def :: struct {
	name: string,
	kind: enum u8 {Record, Variant, List, Items, Table, Function, Value, Let, No_Items},
	ct: ^C_Type, // the object's, or an item's
	value: Lab_Const, // a record's is its fields
	items: []Lab_Const,
	count: int, // of a list, whose items are `value`
}

Lab_Datum :: struct {
	name:   string,
	bytes:  []u8,
	refs:   [dynamic]Lab_Datum_Ref,
	fixed:  bool, // nothing writes it
}
Lab_Datum_Ref :: struct {
	at:   int,
	name: string, // "" for no text
	add:  int,
}

@(private = "file")
put :: proc(to: []u8, at, size: int, word: i64) {
	word := word
	copy(to[at:at+size], mem.ptr_to_bytes(&word))
}

@(private = "file")
fill :: proc(g: ^Gen, d: ^Lab_Datum, at: int, ct: ^C_Type, v: Lab_Const) -> bool {
	layout := lab_mem_layout(g, ct) or_return
	if at + layout.size > len(d.bytes) do return false
	single, double := ct.name == "float", ct.name == "double"
	switch v.kind {
	case .Unknown: return false
	case .Decimal:
		if ct.name != "SlDecimal" do return false
		put(d.bytes, at, 8, v.word)
		put(d.bytes, at + 8, 8, v.high)
	case .Name:
		if !ct.heap && !strings.has_suffix(ct.name, "*") do return false
		append(&d.refs, Lab_Datum_Ref{at, v.name, v.add})
	case .Word:
		if single || double do return fill(g, d, at, ct, {kind = .Float, float = f64(v.word)})
		if layout.size > 8 || ct in g.lab_mem_unions || (ct.heap || strings.has_suffix(ct.name, "*")) && v.word != 0 do return false
		put(d.bytes, at, layout.size, v.word)
	case .Float:
		switch {
		case double: put(d.bytes, at, 8, transmute(i64)v.float)
		case single: put(d.bytes, at, 4, i64(transmute(u32)f32(v.float)))
		case: return false
		}
	case .Union:
		u := g.lab_mem_unions[ct] or_return
		if v.index >= len(u.arms) do return false
		put(d.bytes, at, u.tag, i64(v.index))
		return fill_parts(g, d, at + layout.payload, u.arms[v.index], 0, v.parts)
	}
	return true
}

@(private = "file")
fill_parts :: proc(g: ^Gen, d: ^Lab_Datum, at: int, slots: []Lab_Mem_Slot, start: int, parts: []Lab_Const_Part) -> bool {
	offsets := make([]int, len(slots), context.temp_allocator)
	_, _ = lab_mem_fields(g, slots, start, offsets) or_return
	for p in parts {
		if p.index < 0 || p.index >= len(slots) do return false
		fill(g, d, at + offsets[p.index], slots[p.index].ct, p.value) or_return
	}
	return true
}

lab_const_layout :: proc(g: ^Gen, it: Lab_Const_Def) -> (d: Lab_Datum, ok: bool) {
	d.name = it.name
	IMMORTAL :: 1 | 2 << 32 // how many, and SL_IMMORTAL
	object :: proc(d: ^Lab_Datum, size: int) {
		d.bytes = make([]u8, lab_mem_round(size, 8))
		put(d.bytes, 0, 8, IMMORTAL)
	}
	switch it.kind {
	case .Record, .Variant:
		shape := lab_con_shape_of(g, it.ct) or_return
		if it.kind == .Record {
			if shape.kind != .Fields || shape.counts do return
			size, align := lab_mem_fields(g, shape.slots, shape.header, nil) or_return
			if align > 8 do return
			object(&d, size)
			fill_parts(g, &d, 0, shape.slots, shape.header, it.value.parts) or_return
			return d, true
		}
		if shape.kind != .Union || it.value.index >= len(shape.arms) do return
		at := lab_con_arms_at(g, shape) or_return
		size := shape.header + 4
		for arm in shape.arms {
			arm_size, arm_align := lab_mem_fields(g, arm, 0, nil) or_return
			if arm_align > 8 do return
			if arm_size > 0 do size = max(size, at + arm_size)
		}
		object(&d, size)
		put(d.bytes, shape.header, 4, i64(it.value.index))
		fill_parts(g, &d, at, shape.arms[it.value.index], 0, it.value.parts) or_return
	case .List, .No_Items:
		list := g.lab_list_layouts[lab_layout_id(it.ct.id)] or_return
		at := list.room ? 24 : 16
		object(&d, at + 24)
		put(d.bytes, at, 8, i64(it.count))
		put(d.bytes, at+8, 8, i64(it.count))
		append(&d.refs, Lab_Datum_Ref{at+16, it.kind == .No_Items ? it.name : it.value.name, 0})
		d.fixed = it.kind == .No_Items
	case .Items:
		layout := lab_mem_layout(g, it.ct) or_return
		each := lab_mem_round(layout.size, layout.align)
		if each == 0 do return
		d.bytes = make([]u8, each * max(len(it.items), 1))
		for v, i in it.items do fill(g, &d, i*each, it.ct, v) or_return
	case .Table:
		d.bytes = make([]u8, 8 * max(len(it.items), 1))
		for v, i in it.items do if v.kind == .Name do append(&d.refs, Lab_Datum_Ref{8*i, v.name, 0})
		d.fixed = true
	case .Function:
		object(&d, 24)
		append(&d.refs, Lab_Datum_Ref{16, it.value.name, 0})
	case .Value:
		layout := lab_mem_layout(g, it.ct) or_return
		d.bytes = make([]u8, max(layout.size, 1))
		d.fixed = true
		fill(g, &d, 0, it.ct, it.value) or_return
	case .Let:
		layout := lab_mem_layout(g, it.ct) or_return
		d.bytes = make([]u8, max(layout.size, 1))
	}
	return d, true
}

// An object with the program's constants, and the words its lets start in. A constant's own addresses are relocations, so it's read-only once
// they're in.
lab_data_object :: proc(data: []Lab_Datum) -> []u8 {
	when LAB_HOST {
		RODATA :: 1
		DATA :: 2
		RELRO :: 3
		SYMTAB :: 4
		STRTAB :: 5
		THREAD :: 8
		if len(data) == 0 do return nil
		names := make([dynamic]u8, 1)
		symbols := make([dynamic]Lab_ELF_Symbol, 1)
		for section in ([4]u16le{RODATA, DATA, RELRO, THREAD}) do append(&symbols, Lab_ELF_Symbol{info = 3, section = section})
		externals: map[string]u32le
		bytes: [2][dynamic]u8 // what changes, and what doesn't
		starts := make([]int, len(data), context.temp_allocator)
		for d, i in data {
			to := &bytes[d.fixed ? 1 : 0]
			for len(to) % 16 != 0 do append(to, 0)
			starts[i] = len(to)
			append(to, ..d.bytes)
			if d.name in externals do continue
			externals[d.name] = u32le(len(symbols))
			append(&symbols, Lab_ELF_Symbol{name = lab_elf_string(&names, d.name), info = 0x11, other = 2, section = d.fixed ? RELRO : DATA, value = u64le(starts[i]), size = u64le(len(d.bytes))})
		}
		// A word's address: R_X86_64_64, or R_AARCH64_ABS64 for an AArch64 target.
		ABS64 := u32le(lab_arm() ? 257 : 1)
		relocs: [2][dynamic]Lab_ELF_Rela
		for fixed in 0 ..< 2 do for d, i in data do if int(d.fixed) == fixed do for r in d.refs {
			to := r.name == "" ? RODATA : lab_elf_external(&symbols, &names, &externals, r.name)
			append(&relocs[fixed], Lab_ELF_Rela{u64le(starts[i] + r.at), ABS64, to, i64le(r.add)})
		}
		empty := []u8{0} // the text of an empty string
		sections := [?]Lab_ELF_Section{
			{},
			{name = lab_elf_string(&names, ".rodata"), kind = 1, flags = 2, alignment = 8},
			{name = lab_elf_string(&names, ".data"), kind = 1, flags = 3, alignment = 16},
			{name = lab_elf_string(&names, ".data.rel.ro"), kind = 1, flags = 3, alignment = 16},
			{name = lab_elf_string(&names, ".symtab"), kind = 2, link = STRTAB, info = 5, alignment = 8, entsize = 24},
			{name = lab_elf_string(&names, ".strtab"), kind = 3, alignment = 1},
			{name = lab_elf_string(&names, ".rela.data"), kind = 4, flags = 64, link = SYMTAB, info = DATA, alignment = 8, entsize = 24},
			{name = lab_elf_string(&names, ".rela.data.rel.ro"), kind = 4, flags = 64, link = SYMTAB, info = RELRO, alignment = 8, entsize = 24},
			// Empty, for its alignment, which the program's thread-local data then has.
			{name = lab_elf_string(&names, ".tdata"), kind = 1, flags = 0x403, alignment = 16},
			{name = lab_elf_string(&names, ".note.GNU-stack"), kind = 1, alignment = 1},
		}
		contents := [len(sections)][]u8{nil, empty, bytes[0][:], bytes[1][:], mem.slice_to_bytes(symbols[:]), names[:], mem.slice_to_bytes(relocs[0][:]), mem.slice_to_bytes(relocs[1][:]), nil, nil}
		return lab_elf_object(sections[:], contents[:], STRTAB)
	} else do return nil
}
