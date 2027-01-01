package sloppy

import "core:fmt"
import "core:slice"
import "core:strings"
import "../opt"

// What a `-g` build tells a debugger its values are (lab ABI 10): a table of types, as C would declare them, made from lowering's own
// layouts, named as the source names them, and what the gdb script it carries needs to know of each. The member names (`f_sku`, `tag`,
// `as`, `v_f_Draft`, `items`, `entries`) are what the script (runtime/sloppy_gdb.py) goes by. The table is
// made once, on the main thread, after lowering and before packing: each named local's type, and what that reaches.
Lab_Debug_Kind :: opt.Lab_Type_Kind

Lab_Debug_Type :: struct {
	name:    string,
	kind:    Lab_Debug_Kind,
	shown:   Lab_Shown, // a Base's
	size:    int,
	of:      int, // a Pointer's or Typedef's, 1 + its index, or 0 for void
	members: [dynamic]Lab_Debug_Member,
}

Lab_Debug_Member :: struct {
	name:         string,
	type, offset: int,
}

Lab_Debug_Types :: struct {
	g:      ^Gen,
	types:  [dynamic]Lab_Debug_Type,
	known:  map[string]int, // by what it is, 1 + its index
	named:  map[string]int, // the names given, and how many times, so that no two types have one
	script: strings.Builder, // the entries of `sloppy_load`'s first dict
	words:  map[^Type]int, // what a word of each type is, so a type's asked once
}

// A name's type, recorded with the name when it's lowered with `-g`: see `lab_record_names`.
@(private = "file")
add :: proc(d: ^Lab_Debug_Types, key: string, it: Lab_Debug_Type) -> int {
	if at, ok := d.known[key]; ok do return at
	append(&d.types, it)
	d.known[key] = len(d.types)
	return len(d.types)
}

@(private = "file")
base :: proc(d: ^Lab_Debug_Types, name: string, size: int, shown: Lab_Shown) -> int {
	return add(d, fmt.tprintf("base %s %d %d", name, size, shown), {name = name, kind = .Base, size = size, shown = shown})
}

@(private = "file")
pointer :: proc(d: ^Lab_Debug_Types, to: int) -> int {
	return add(d, fmt.tprintf("pointer %d", to), {kind = .Pointer, size = 8, of = to})
}

// A name no other type has: the source's, and after the first a number.
@(private = "file")
unique :: proc(d: ^Lab_Debug_Types, name: string) -> string {
	n := d.named[name]
	d.named[name] = n + 1
	return n == 0 ? name : fmt.aprintf("%s#%d", name, n + 1)
}

// A struct to be filled in: it's in the table before its members are, so a type that reaches itself refers to it.
@(private = "file")
open :: proc(d: ^Lab_Debug_Types, key, name: string, size: int) -> (at: int, fresh: bool) {
	if known, ok := d.known[key]; ok do return known, false
	return add(d, key, {name = unique(d, name), kind = .Struct, size = size}), true
}

@(private = "file")
say :: proc(d: ^Lab_Debug_Types, at: int, kind, source: string, variants: []string = nil) {
	quoted :: proc(b: ^strings.Builder, text: string) {
		strings.write_byte(b, '\'')
		for ch in text {
			if ch == '\'' || ch == '\\' do strings.write_byte(b, '\\')
			strings.write_rune(b, ch)
		}
		strings.write_byte(b, '\'')
	}
	b := &d.script
	quoted(b, d.types[at - 1].name)
	strings.write_string(b, ":(")
	quoted(b, kind)
	strings.write_byte(b, ',')
	quoted(b, source)
	if variants != nil {
		strings.write_string(b, ",[")
		for v in variants {
			quoted(b, v)
			strings.write_byte(b, ',')
		}
		strings.write_byte(b, ']')
	}
	strings.write_string(b, "),\n")
}

@(private = "file")
member :: proc(d: ^Lab_Debug_Types, at: int, name: string, type, offset: int) {
	append(&d.types[at - 1].members, Lab_Debug_Member{name, type, offset})
}

// The runtime's header, and a string, as sloppy.h declares them.
@(private = "file")
header :: proc(d: ^Lab_Debug_Types) -> int {
	at, fresh := open(d, "SlObj", "SlObj", 16)
	if fresh {
		member(d, at, "rc", base(d, "uint32_t", 4, .Unsigned), 0)
		member(d, at, "flags", base(d, "uint16_t", 2, .Unsigned), 4)
		member(d, at, "size_class", base(d, "uint16_t", 2, .Unsigned), 6)
		member(d, at, "drop", pointer(d, 0), 8)
	}
	return at
}

@(private = "file")
string_type :: proc(d: ^Lab_Debug_Types) -> int {
	at, fresh := open(d, "SlString", "SlString", 32)
	if fresh {
		member(d, at, "h", header(d), 0)
		member(d, at, "len", base(d, "int64_t", 8, .Int), 16)
		member(d, at, "bytes", pointer(d, base(d, "char", 1, .Int)), 24)
	}
	return pointer(d, at)
}

@(private = "file")
closure_type :: proc(d: ^Lab_Debug_Types) -> int {
	at, fresh := open(d, "SlClosure", "SlClosure", 24)
	if fresh {
		member(d, at, "h", header(d), 0)
		member(d, at, "fn", pointer(d, 0), 16)
	}
	return pointer(d, at)
}

// What's there in place of what the table can't say yet: a word with the address of an object.
@(private = "file")
object :: proc(d: ^Lab_Debug_Types) -> int {
	at, fresh := open(d, "object", "object", 16)
	if fresh do member(d, at, "h", header(d), 0)
	return pointer(d, at)
}

// The type a debugger is given for a word that holds a value of `t`, as a named local or parameter does, or 0 if there's none to give.
lab_debug_word :: proc(d: ^Lab_Debug_Types, raw: ^Type) -> int {
	t := lab_canon(raw)
	if t == nil do return 0
	if known, ok := d.words[t]; ok do return known
	at := lab_debug_value(d, t, true)
	d.words[t] = at
	return at
}

// The type of `t` where it's held: in a word (`word`), as a local holds it, or as a struct's member or a list's item holds it.
@(private = "file")
lab_debug_value :: proc(d: ^Lab_Debug_Types, raw: ^Type, word: bool) -> int {
	g := d.g
	t := lab_canon(raw)
	if t == nil do return 0
	if t.kind == .Variant do t = parent_of(t)
	name := type_name(t)
	if t.kind == .Prim {
		switch t.prim {
		case .Int, .I64: return base(d, "int", 8, .Int)
		case .I32: return base(d, "i32", 4, .Int)
		case .I16: return base(d, "i16", 2, .Int)
		case .I8: return base(d, "i8", 1, .Int)
		case .U64: return base(d, "u64", 8, .Unsigned)
		case .U32: return base(d, "u32", 4, .Unsigned)
		case .U16: return base(d, "u16", 2, .Unsigned)
		case .U8: return base(d, "u8", 1, .Unsigned)
		case .Char: return base(d, "Char", 4, .Unsigned)
		case .Float: return base(d, "float", 8, .Float)
		case .F32: return base(d, "f32", 4, .Float32)
		case .Bool: return base(d, "bool", 1, .Bool)
		case .String: return string_type(d)
		case .Decimal:
			if word do return 0
			at, fresh := open(d, "SlDecimal", "Decimal", 16)
			if fresh {
				u := base(d, "uint64_t", 8, .Unsigned)
				member(d, at, "lo", u, 0)
				member(d, at, "hi", u, 8)
			}
			return at
		}
	}
	if t.kind == .Var {
		if t.literal == .Int do return base(d, "int", 8, .Int)
		if t.literal == .Float do return base(d, "float", 8, .Float)
		return 0
	}
	if t.kind == .Void || t.kind == .Never do return base(d, "void", 1, .Unsigned)
	if t.kind == .Fn do return closure_type(d)
	// A type of one value is that value, under a name of its own.
	if t.kind == .Named && (t.info == error_info || t.info == bytes_info) || lab_string_wrapper(t) do return one_value(d, t, string_type(d))
	if lab_duration(t) do return one_value(d, t, base(d, "int", 8, .Int))
	if lab_nominal_int(t) {
		if b := lab_nominal_int_base(t); b != nil do return one_value(d, t, lab_debug_value(d, b, word))
	}
	if lab_float_word(t) do return one_value(d, t, base(d, "float", 8, .Float))
	if lab_ir_alias(t) {
		if b := lab_wrapper_base(t); b != nil && lab_ir_layout(g, b) == lab_ir_layout(g, t) do return one_value(d, t, lab_debug_value(d, b, word))
	}
	// What C has there is C's, so a debugger shows where it is.
	if lab_raw_pointer(t) do return one_value(d, t, pointer(d, 0))
	ct := lab_ir_layout(g, t)
	if ct == nil do return 0
	// An option of an object is its address, or null for None.
	if word && lab_ref_option(t) {
		inner := lab_debug_value(d, t.args[0], true)
		if inner == 0 do return 0
		key := fmt.tprintf("nullable %s", ct.lab_id)
		if known, ok := d.known[key]; ok do return known
		at := add(d, key, {name = unique(d, name), kind = .Typedef, size = 8, of = inner})
		say(d, at, "nullable", name)
		return at
	}
	if u, ok := g.lab_mem_unions[ct]; ok {
		held := union_value(d, t, ct, u)
		if held == 0 || !word do return held
		// A local holds it in a box of its own, and its word is the box's address.
		key := fmt.tprintf("held %s", ct.lab_id)
		if known, found := d.known[key]; found do return known
		size := d.types[held - 1].size
		box, _ := open(d, key, fmt.tprintf("%s box", name), 16 + size)
		member(d, box, "h", header(d), 0)
		member(d, box, "v", held, 16)
		say(d, box, "box", "")
		return pointer(d, box)
	}
	if list, ok := g.lab_list_layouts[ct.lab_id]; ok {
		at, fresh := open(d, ct.lab_id, name, list.room ? 48 : 40)
		if fresh {
			from := list.room ? 24 : 16
			member(d, at, "h", header(d), 0)
			if list.room do member(d, at, "sl_root", base(d, "size_t", 8, .Unsigned), 16)
			member(d, at, "f_length", base(d, "int64_t", 8, .Int), from)
			member(d, at, "cap", base(d, "int64_t", 8, .Int), from + 8)
			item := list.item != nil ? lab_debug_value(d, list.item.type, false) : 0
			member(d, at, "items", pointer(d, item), from + 16)
			say(d, at, "list", name)
		}
		return pointer(d, at)
	}
	if _, ok := g.lab_table_rooms[ct.lab_id]; ok && t.kind == .Named {
		key_ct := lab_ir_layout(g, t.args[0])
		value_ct := lab_ir_layout(g, len(t.args) > 1 ? t.args[1] : t_void)
		layout, known := lab_con_table_of(g, ct, key_ct, value_ct)
		if !known do return object(d)
		shape, _ := lab_con_shape_of(g, ct)
		from := int(layout.at)
		size := from + 64 + (shape.counts ? 8 : 0)
		at, fresh := open(d, ct.lab_id, name, size)
		if fresh {
			entry, _ := open(d, fmt.tprintf("entry %s", ct.lab_id), fmt.tprintf("%s entry", name), layout.size)
			member(d, entry, "k", lab_debug_value(d, t.args[0], false), 0)
			if len(t.args) > 1 do member(d, entry, "v", lab_debug_value(d, t.args[1], false), layout.value_at)
			member(d, entry, "hash", base(d, "uint64_t", 8, .Unsigned), layout.hash_at)
			i64_t := base(d, "int64_t", 8, .Int)
			member(d, at, "h", header(d), 0)
			if from > 16 do member(d, at, "sl_root", base(d, "size_t", 8, .Unsigned), 16)
			member(d, at, "f_length", i64_t, from)
			member(d, at, "used", i64_t, from + 8)
			member(d, at, "cap", i64_t, from + 16)
			member(d, at, "entries", pointer(d, entry), from + 24)
			member(d, at, "index_cap", i64_t, from + 32)
			member(d, at, "index", pointer(d, base(d, "int32_t", 4, .Int)), from + 40)
			member(d, at, "fill", pointer(d, base(d, "uint8_t", 1, .Unsigned)), from + 48)
			if shape.counts do member(d, at, "changes", i64_t, from + 56)
			member(d, at, "keyed", base(d, "uint8_t", 1, .Unsigned), from + 56 + (shape.counts ? 8 : 0))
			say(d, at, len(t.args) > 1 ? "map" : "set", name)
		}
		return pointer(d, at)
	}
	if shape, ok := lab_con_shape_of(g, ct); ok && t.kind == .Named && (shape.kind == .Fields || shape.kind == .Union) {
		at, fresh := open(d, ct.lab_id, name, shape.header)
		if !fresh do return pointer(d, at)
		member(d, at, "h", header(d), 0)
		if shape.root do member(d, at, "sl_root", base(d, "size_t", 8, .Unsigned), 16)
		if shape.kind == .Fields {
			offsets := make([]int, len(shape.slots), context.temp_allocator)
			size, _, laid := lab_mem_fields(g, shape.slots, shape.header, offsets)
			if !laid do return object(d)
			d.types[at - 1].size = lab_mem_round(size, 8) // the header aligns the object, even with only narrow fields
			for s, i in shape.slots do member(d, at, s.name, lab_debug_value(d, s.type, false), offsets[i])
			say(d, at, "record", name)
		} else {
			arms_at, laid := lab_con_arms_at(g, shape)
			if !laid do return object(d)
			member(d, at, "tag", base(d, "int32_t", 4, .Int), shape.header)
			body, size := arms(d, t, shape.arms, fmt.tprintf("%s %s", name, ct.lab_id))
			if body != 0 do member(d, at, "as", body, arms_at)
			d.types[at - 1].size = lab_mem_round(arms_at + size, 8)
			variants := make([]string, len(t.info.variants), context.temp_allocator)
			for v, i in t.info.variants do variants[i] = v.name
			say(d, at, "union", name, variants)
		}
		return pointer(d, at)
	}
	return ct.heap || strings.has_suffix(ct.name, "*") ? object(d) : 0
}

// A one-value type: a typedef of what it holds, which the script shows inside the type's name.
@(private = "file")
one_value :: proc(d: ^Lab_Debug_Types, t: ^Type, of: int) -> int {
	if of == 0 do return 0
	name := type_name(t)
	key := fmt.tprintf("distinct %s %d", type_key(t), of)
	if known, ok := d.known[key]; ok do return known
	at := add(d, key, {name = unique(d, name), kind = .Typedef, size = d.types[of - 1].size, of = of})
	say(d, at, "distinct", name)
	return at
}

// The union of a type's variants that hold something, each a struct of what it holds: a field by its name (`f_id`), and a variant's
// payload by place (`sl_p0`). Its size, or 0 if none holds anything.
@(private = "file")
arms :: proc(d: ^Lab_Debug_Types, t: ^Type, arms: [][]Lab_Mem_Slot, key: string) -> (at, size: int) {
	g := d.g
	align := 1
	for arm, i in arms {
		if len(arm) == 0 do continue
		offsets := make([]int, len(arm), context.temp_allocator)
		arm_size, arm_align, laid := lab_mem_fields(g, arm, 0, offsets)
		if !laid do return 0, 0
		size, align = max(size, arm_size), max(align, arm_align)
		if at == 0 do at = add(d, fmt.tprintf("arms %s", key), {kind = .Union})
		variant := i < len(t.info.variants) ? t.info.variants[i] : Variant{}
		vname := variant.name
		if vname == "" do vname = i == 0 ? (t.info == result_info ? "Ok" : "Some") : (t.info == result_info ? "Err" : "None")
		held := add(d, fmt.tprintf("arm %s %d", key, i), {kind = .Struct, size = arm_size})
		for slot, j in arm {
			field := j < len(variant.fields) ? lab_member(variant.fields[j].name) : fmt.tprintf("sl_p%d", j)
			member(d, held, field, lab_debug_value(d, slot.type, false), offsets[j])
		}
		member(d, at, strings.concatenate({"v_", lab_member(vname)}), held, 0)
	}
	if at != 0 do d.types[at - 1].size = size
	return at, size
}

// An Option, a Result or a union of types, as a struct where it's held by value: a tag, a byte or for a union of types an int32_t, then
// what its variant holds (`lab_mem_layout`).
@(private = "file")
union_value :: proc(d: ^Lab_Debug_Types, t: ^Type, ct: ^C_Type, u: Lab_Mem_Union) -> int {
	g := d.g
	layout, laid := lab_mem_layout(g, ct)
	if !laid do return 0
	name := type_name(t)
	at, fresh := open(d, fmt.tprintf("union %s", ct.lab_id), name, layout.size)
	if !fresh do return at
	member(d, at, "tag", u.tag == 1 ? base(d, "uint8_t", 1, .Unsigned) : base(d, "int32_t", 4, .Int), 0)
	variants: []string
	if t.kind == .Set {
		members := lab_result_members(t)
		variants = make([]string, len(members))
		for m, i in members do variants[i] = type_name(m)
		// What each holds, by its place, under the member type's name.
		body := add(d, fmt.tprintf("arms %s", ct.lab_id), {kind = .Union})
		size := 0
		for arm, i in u.arms {
			if len(arm) == 0 do continue
			held := add(d, fmt.tprintf("arm %s %d", ct.lab_id, i), {kind = .Struct, size = 8})
			member(d, held, "sl_p0", lab_debug_value(d, arm[0].type, false), 0)
			l, _ := lab_mem_layout(g, arm[0].ct)
			d.types[held - 1].size = l.size
			size = max(size, l.size)
			member(d, body, strings.concatenate({"v_", lab_member(variants[i])}), held, 0)
		}
		d.types[body - 1].size = size
		member(d, at, "as", body, layout.payload)
	} else {
		variants = t.info == result_info ? []string{"Ok", "Err"} : []string{"Some", "None"}
		body, _ := arms(d, t, u.arms, fmt.tprintf("%s %s", name, ct.lab_id))
		if body != 0 do member(d, at, "as", body, layout.payload)
	}
	say(d, at, "option", name, variants)
	return at
}

// An option of a word, as lowering holds it in two: whether it's there, 1 for Some, and what it holds. As a struct of those two words, with
// the variants the other way round from a tag in memory.
lab_debug_pair :: proc(d: ^Lab_Debug_Types, raw: ^Type) -> int {
	t := lab_canon(raw)
	key := fmt.tprintf("pair %s", type_key(t))
	if known, ok := d.known[key]; ok do return known
	held := lab_debug_value(d, t.args[0], true)
	if held == 0 do return 0
	name := type_name(t)
	at, _ := open(d, key, name, 16)
	member(d, at, "tag", base(d, "uint8_t", 1, .Unsigned), 0)
	some := add(d, fmt.tprintf("pair some %s", type_key(t)), {kind = .Struct, size = 8})
	member(d, some, "sl_p0", held, 0)
	body := add(d, fmt.tprintf("pair arms %s", type_key(t)), {kind = .Union, size = 8})
	member(d, body, "v_f_Some", some, 0)
	member(d, at, "as", body, 8)
	say(d, at, "option", name, []string{"None", "Some"})
	return at
}

// A closure's environment, as the words its captures are in, each `sl_c` and its number, and with their names for the
// script. A `var` it shares is the address of its box, whose value is `v`.
lab_debug_env :: proc(d: ^Lab_Debug_Types, parts: []Lab_Env_Part) -> int {
	g := d.g
	key := strings.builder_make(context.temp_allocator)
	strings.write_string(&key, "env")
	types := make([]int, len(parts), context.temp_allocator)
	for p, i in parts {
		if p.type == nil do return 0
		switch p.how {
		case .Word: types[i] = lab_debug_word(d, p.type)
		case .Pair: types[i] = lab_debug_pair(d, p.type)
		case .Box: types[i] = lab_debug_var(d, p.type)
		}
		if types[i] == 0 do return 0
		fmt.sbprintf(&key, " %s %d", p.name, types[i])
	}
	if known, ok := d.known[strings.to_string(key)]; ok do return known
	at, _ := open(d, strings.clone(strings.to_string(key)), "Env", 0)
	offset := 0
	names := make([]string, len(parts), context.temp_allocator)
	for p, i in parts {
		member(d, at, fmt.tprintf("sl_c%d", i), types[i], offset)
		offset += p.how == .Pair ? 16 : 8
		names[i] = p.name
	}
	d.types[at - 1].size = offset
	say(d, at, "env", "", names)
	return at
}

// A `var` a closure shares, in its box: the box's address, and its value is `v`.
lab_debug_var :: proc(d: ^Lab_Debug_Types, t: ^Type) -> int {
	g := d.g
	inner := lab_debug_value(d, t, true)
	ct := lab_ir_layout(g, t)
	box, known := g.lab_boxes[ct.lab_id]
	if inner == 0 || !known || box.rep == .Option || box.rep == .Held do return 0
	at, fresh := open(d, fmt.tprintf("var %s", ct.lab_id), fmt.tprintf("%s var", type_name(t)), 0)
	if fresh {
		from := box.root ? 24 : 16
		member(d, at, "h", header(d), 0)
		if box.root do member(d, at, "sl_root", base(d, "size_t", 8, .Unsigned), 16)
		member(d, at, "v", inner, from)
		d.types[at - 1].size = from + max(8, d.types[inner - 1].size)
		say(d, at, "box", "")
	}
	return pointer(d, at)
}

// The table of each `-g` function's names, and their types in it, for `lab_pack`. Nothing for a build without names.
lab_debug_types :: proc(g: ^Gen, functions: []Lab_Function) -> ^Lab_Debug_Types {
	d := new(Lab_Debug_Types)
	d.g = g
	d.script = strings.builder_make()
	// By the functions' names, not the order lowering's threads finished them in, so that the table, and so the names `unique` gives and the
	// parts' keys, are the same each time.
	Named :: struct {name: string, at: int}
	order := make([]Named, len(functions), context.temp_allocator)
	for &o, at in order do o = {functions[at].name, at}
	slice.sort_by(order, proc(a, b: Named) -> bool {return a.name < b.name})
	for o in order {
		f := &functions[o.at]
		for &n in f.names {
			if n.type == nil do continue
			switch {
			case n.boxed: n.debug = lab_debug_var(d, n.type)
			case len(n.more) == 1 && lab_option_type(n.type): n.debug = lab_debug_pair(d, n.type)
			case: n.debug = lab_debug_word(d, n.type)
			}
		}
		for &n in f.names do if len(n.env) > 0 {
			n.debug = lab_debug_env(d, n.env)
		}
	}
	return d
}
