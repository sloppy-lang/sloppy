package sloppy

import "core:fmt"
import "core:mem"
import "core:strconv"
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
	kind: enum u8 {Record, Variant, List, Items, Table, Function, Value, Let, No_Items, No_Text},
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

lab_const_note :: proc(g: ^Gen, d: Lab_Const_Def) {
	if lab_con_wanted(g) do append(&g.lab_constants, d)
}

lab_const_name :: proc(name: string) -> Lab_Const {return {kind = .Name, name = strings.clone(name)}}

// A value that's written the same in C as anywhere: a number, a bool, or the address of something with a name.
lab_const_leaf :: proc(text: string) -> (v: Lab_Const) {
	text := text
	for strings.has_prefix(text, "(") && strings.has_suffix(text, ")") {
		// Only a pair around all of it.
		depth := 0
		for ch, i in text {
			if ch == '(' do depth += 1
			if ch == ')' do depth -= 1
			if depth == 0 && i < len(text)-1 {
				depth = -1
				break
			}
		}
		if depth != 0 do break
		text = text[1:len(text)-1]
	}
	for cast_of in ([?]string{"(int64_t)", "(uint64_t)", "(uint32_t)", "(uint16_t)", "(uint8_t)", "(int32_t)", "(int16_t)", "(int8_t)", "(double)", "(float)"}) {
		if !strings.has_prefix(text, cast_of) do continue
		v = lab_const_leaf(text[len(cast_of):])
		if v.kind == .Word && (cast_of == "(double)" || cast_of == "(float)") do return {kind = .Float, float = f64(v.word)}
		if v.kind == .Word || v.kind == .Float && (cast_of == "(double)" || cast_of == "(float)") do return v
		return {}
	}
	switch text {
	case "true": return {kind = .Word, word = 1}
	case "false", "NULL", "0": return {kind = .Word}
	}
	if strings.has_prefix(text, "&") {
		for ch in text[1:] do if !(ch == '_' || ch >= '0' && ch <= '9' || ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z') do return {}
		return lab_const_name(text[1:])
	}
	if strings.has_prefix(text, "-(") {
		v = lab_const_leaf(text[1:])
		if v.kind != .Word && v.kind != .Float do return {}
		v.word, v.float = -v.word, -v.float
		return v
	}
	digits := strings.trim_right(text, "UL")
	if strings.has_prefix(digits, "0x") {
		n, ok := strconv.parse_u64(digits[2:], 16)
		return ok ? {kind = .Word, word = transmute(i64)n} : {}
	}
	if n, ok := strconv.parse_i64(digits, 10); ok do return {kind = .Word, word = n}
	if n, ok := strconv.parse_u64(digits, 10); ok do return {kind = .Word, word = transmute(i64)n}
	for ch in text do if !(ch >= '0' && ch <= '9' || ch == '.' || ch == '-' || ch == '+' || ch == 'e' || ch == 'E') do return {}
	if f, ok := strconv.parse_f64(text); ok do return {kind = .Float, float = f}
	return {}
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
	case .No_Text:
		object(&d, 32)
		append(&d.refs, Lab_Datum_Ref{24, "", 0})
		d.fixed = true
	}
	return d, true
}

// All that's understood, by name, for split_c to leave out of the C.
lab_const_settle :: proc(g: ^Gen) -> map[string]Lab_Datum {
	made := make(map[string]Lab_Datum, len(g.lab_constants))
	if g.lab_ref_runtime != .Shared do return made
	for it in g.lab_constants do if d, ok := lab_const_layout(g, it); ok do made[d.name] = d
	else do when #config(LAB_SAY_DATA, false) do fmt.eprintfln("DATA %v", it)
	return made
}

lab_data_object :: proc(data: []Lab_Datum) -> []u8 {
	when ODIN_OS == .Linux && ODIN_ARCH == .amd64 {
		o := CC_Object{tag = "constants"}
		append(&o.ro, 0)
		for d in data {
			to := &o.data[d.fixed ? 1 : 0]
			for len(to.bytes) % 16 != 0 do append(&to.bytes, 0)
			start := len(to.bytes)
			append(&to.bytes, ..d.bytes)
			append(&o.symbols, CC_Symbol{d.name, start, len(d.bytes), d.fixed ? 2 : 1})
			for r in d.refs do append(&to.relocs, CC_Reloc{at = start + r.at, kind = r.name == "" ? .Text : .Name, name = r.name, add = r.add})
		}
		return cc_object(&o)
	} else do return nil
}
