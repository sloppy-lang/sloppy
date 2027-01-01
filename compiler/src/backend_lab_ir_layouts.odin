package sloppy

import "core:hash"

// The same concrete slots drive construction, projection, comparison and
// destruction. Publish the pointer before walking a recursive record's fields.
// No recursive edge may require the size of an unfinished inline value.
lab_ir_require :: proc(g: ^Gen, t: ^Type, depth := 0) -> bool {
	if t == nil do return false
	ct := lab_ir_layout(g, t)
	if ready, seen := g.ir_only.ready[ct]; seen {
		if !ready && depth > 0 && g.ir_only.active[ct] {
			// We can enter a recursive layout at Option<Node> just as
			// easily as at Node. A finite type can only get back here
			// through a heap edge, which makes the inline value counted.
			lab_door(.Layout_Memo, ct)
			defer lab_door_close()
			ct.rc = true
			return true
		}
		return ready
	}
	t := ct.type
	if !lab_result_closed(t) || !lab_ir_may_write() do return false
	// What it fills in of `ct` is the layout's, kept for every function.
	lab_door(.Layout_Memo, ct)
	defer lab_door_close()
	g.ir_only.ready[ct] = false
	g.ir_only.active[ct] = true
	defer delete_key(&g.ir_only.active, ct)
	slot :: proc(g: ^Gen, raw: ^Type, depth: int) -> (s: Lab_Mem_Slot, ok: bool) {
		if !lab_ir_require(g, raw, depth+1) do return
		item := lab_ir_layout(g, raw)
		return lab_mem_slot_of(item, item.type, "", ""), true
	}
	switch {
	case is_decimal(t):
		ct.name, ct.rc = "SlDecimal", true
		ct.held, ct.held_drop = ct.lab_id, aprintf("lab_drop_%s", ct.lab_id)
	case t.kind == .Void, t.kind == .Never, t.kind == .Prim:
	case lab_nominal_int(t), lab_float_word(t), lab_f32_type(t):
		if ct.name == "" do return false
	case lab_closure_type(t):
		ct.heap, ct.rc, ct.name = true, true, "SlClosure *"
	case lab_interface(t):
		ct.rc = true
		ct.held, ct.held_drop = ct.lab_id, aprintf("lab_drop_%s", ct.lab_id)
	case lab_raw_pointer(t):
		ct.name = "int64_t" // its bits, which nothing here follows or counts
	case lab_erased(t), lab_pool_held(t), lab_log_held(t):
		// A counted reference to the concrete cell, config or pool state.
		ct.heap, ct.rc, ct.name = true, true, "SlObj *"
	case t.kind == .Named && t.info.is_prelude && t.info.name == "Scope":
		ct.heap, ct.rc = true, true
	case lab_channel(t):
		g.needs_tasks = true
		ct.heap, ct.rc = true, true
		ct.name, ct.drop_fn = aprintf("sl_%s *", ct.lab_id), aprintf("lab_drop_%s", ct.lab_id)
		item, ok := slot(g, t.args[0], depth)
		if !ok do return false
		// The scheduler owns the ring; its drop pops every queued item.
		// Channels don't participate in the runtime's cycle table.
		item.visit = .None
		shape := Lab_Mem_Shape{kind = .Ring, header = 16, slots = make([]Lab_Mem_Slot, 1)}
		shape.slots[0] = item
		g.lab_mem_shapes[aprintf("sl_%s", ct.lab_id)] = shape
	case t.kind == .Named && (t.info == bytes_info || t.info == error_info):
	case lab_mut_bytes(t), lab_weak(t), lab_string_wrapper(t):
		ct.heap, ct.rc = true, true
	case (lab_extern_handle(t) || lab_json_in(t) || lab_json_out(t) || lab_db_handle(t)) && (lab_ir_bundle_signature(g, t.info.drops) || lab_ir_own_import(g, t.info.drops) && lab_ir_import_symbol(g, t.info.drops) != ""):
		ct.heap, ct.rc, ct.name = true, true, "SlHandle *"
		ct.drop_fn = aprintf("lab_drop_%s", ct.lab_id)
	case t.kind == .Set, t.kind == .Named && (t.info == option_info || t.info == result_info):
		parts := t.args
		tag := 1
		if t.kind == .Set {
			parts, tag = lab_result_members(t), 4
			if len(parts) < 2 do return false
		}
		u := Lab_Mem_Union{tag = tag, arms = make([][]Lab_Mem_Slot, max(2, len(parts)))}
		for part, i in parts {
			s, ok := slot(g, part, depth)
			if !ok do return false
			u.arms[i] = make([]Lab_Mem_Slot, 1)
			u.arms[i][0] = s
			ct.rc ||= s.counted
		}
		ct.held, ct.held_drop = ct.lab_id, aprintf("lab_drop_%s", ct.lab_id)
		g.lab_mem_unions[ct] = u
	case t.kind == .Named && is_table(t.info):
		if !lab_table(t) do return false
		ct.heap, ct.rc = true, true
		ct.root = is_cycle_root(t)
		room := twin_is_root(t)
		shape := Lab_Mem_Shape{kind = .Table, root = ct.root, header = room ? 24 : 16, counts = len(t.args) == 1, slots = make([]Lab_Mem_Slot, 2)}
		for &s, i in shape.slots {
			child, ok := slot(g, i < len(t.args) ? t.args[i] : t_void, depth)
			if !ok do return false
			s = child
			s.label = i == 0 ? "[key]" : "[]"
		}
		ct.name, ct.drop_fn = aprintf("sl_%s *", ct.lab_id), aprintf("lab_drop_%s", ct.lab_id)
		g.lab_mem_shapes[aprintf("sl_%s", ct.lab_id)] = shape
		g.lab_table_rooms[ct.lab_id] = room
	case t.kind == .Named && is_list(t.info):
		if len(t.args) != 1 do return false
		item := t.args[0]
		ct.root = is_cycle_root(t)
		ct.heap, ct.rc = true, true
		s, ok := slot(g, item, depth)
		if !ok do return false
		ct.name, ct.drop_fn = aprintf("sl_%s *", ct.lab_id), aprintf("lab_drop_%s", ct.lab_id)
		g.lab_list_layouts[ct.lab_id] = {room = twin_is_root(t), item = s.ct, owner = ct}
	case lab_heap_record(t) || lab_decoding_record(t) || lab_union(t) || lab_enum(t) || lab_atom(t) || lab_counter(t) || lab_task(t) || lab_shared_map(t) ||
	     t.kind == .Named && (t.info == chars_info || t.info == graphemes_info || t.info.is_prelude && t.info.name == "$AtomCell"):
		info := t.info
		// A C struct is a record here. The import's adapter alone knows C's
		// layout, which builds take from the prepared header facts.
		if len(info.params) != len(t.args) do return false
		// With `..`, C's struct is kept whole after the fields, in words, as the prepared header lays it out. See lab_whole_words.
		whole := 0
		if is_c_whole(t) {
			use, known := lab_ir_struct_use(g.ir_only.facts, t)
			if !known || use.facts.align > 16 do return false
			whole = lab_mem_round(max(use.facts.size, 1), 8) / 8
		}
		ct.root = is_cycle_root(t)
		ct.heap, ct.rc = true, true
		ct.name, ct.drop_fn = aprintf("sl_%s *", ct.lab_id), aprintf("lab_drop_%s", ct.lab_id)
		shape := Lab_Mem_Shape{header = ct.root ? 24 : 16, root = ct.root}
		if info.kind == .Record {
			shape.kind = .Fields
			shape.slots = make([]Lab_Mem_Slot, len(info.fields) + whole)
			for field, i in info.fields {
				s, ok := slot(g, subst(field.type, info.params, t.args), depth)
				if !ok do return false
				s.name = lab_member(field.name)
				s.label = aprintf(".%s", field.name)
				shape.slots[i] = s
			}
			word := lab_ir_layout(g, t_int)
			for i in len(info.fields) ..< len(shape.slots) do shape.slots[i] = lab_mem_slot_of(word, t_int, "", "..")
		} else {
			shape.kind = .Union
			shape.arms = make([][]Lab_Mem_Slot, len(info.variants))
			for variant, i in info.variants {
				shape.arms[i] = make([]Lab_Mem_Slot, len(variant.fields)+len(variant.payload))
				for &part, j in shape.arms[i] {
					raw := len(variant.fields) != 0 ? variant.fields[j].type : variant.payload[j]
					s, ok := slot(g, subst(raw, info.params, t.args), depth)
					if !ok do return false
					part = s
					part.label = aprintf(".%s", j < len(variant.fields) ? variant.fields[j].name : variant.name)
				}
			}
		}
		g.lab_mem_shapes[aprintf("sl_%s", ct.lab_id)] = shape
	case: return false
	}
	g.ir_only.ready[ct] = true
	return true
}

// In a build, where a record that keeps C's struct whole with `..` has it in words after its fields: the first of them, and how many.
lab_whole_words :: proc(g: ^Gen, t: ^Type) -> (first, count: int, ok: bool) {
	t := canon(t)
	if !is_c_whole(t) do return
	shape := lab_con_shape_of(g, lab_box_ctype(t)) or_return
	if shape.kind != .Fields || len(shape.slots) <= len(t.info.fields) do return
	return len(t.info.fields), len(shape.slots) - len(t.info.fields), true
}

// Conversions move only the selected payload. A set's tags follow the
// canonical member order, independently of the order in the source.
lab_ir_conversion :: proc(g: ^Gen, from, to: ^Type) -> string {
	// Discovery and publication must agree on the concrete method table.
	// A variant has the methods of its parent; a distinct wrapper does not.
	if !lab_ir_require(g, from) || !lab_ir_require(g, to) do return ""
	src, dst := lab_ir_layout(g, from), lab_ir_layout(g, to)
	if src == dst && !(lab_interface(to) && lab_held_wrapper(from)) do return ""
	concrete := canon(from)
	if concrete.kind == .Variant do concrete = src.type
	id := src.id
	// Method instances can distinguish types sharing a layout, including
	// nested variants and different callback signatures.
	if lab_interface(to) do id = lab_ir_helper_id(concrete, to)
	// A wrapper and its payload can be separate members of one set.
	// Select both the converter and the tag before erasing the wrapper.
	if dst.type.kind == .Set do id = lab_ir_type_id(concrete)
	name := aprintf("conv_%d_%d", id, dst.id)
	if name in g.ir_only.converters do return name
	if !lab_ir_may_write() do return ""
	if lab_interface(to) do return lab_ir_vtable(g, name, concrete, src, dst)
	from, to := src.type, dst.type
	if to.kind == .Set do from = concrete
	// The uninhabited arm of an infallible Result (e.g. a migration's
	// final Ok()) contributes no payload to the widened error type.
	if from.kind == .Never || from.kind == .Void {
		fn := lab_con_empty(g, name, src, dst)
		if fn == nil do return ""
		g.ir_only.converters[name] = fn
		return name
	}
	member := false
	arms := make([dynamic]Lab_Con_Arm, context.temp_allocator)
	if to.kind == .Set {
		member = from.kind != .Set
		items := member ? []^Type{from} : lab_result_members(from)
		for m, i in items {
			at := lab_result_member(to, m)
			if at < 0 do return ""
			append(&arms, Lab_Con_Arm{i, at, ""})
		}
	} else if to.kind == .Named && from.kind == .Named && to.info == from.info &&
	          (to.info == result_info || to.info == option_info) {
		for m, i in from.args {
			inner := lab_ir_conversion(g, m, to.args[i])
			if inner == "" && !lab_con_same_value(lab_ir_layout(g, m), lab_ir_layout(g, to.args[i])) do return ""
			append(&arms, Lab_Con_Arm{i, i, inner})
		}
		if to.info == option_info do append(&arms, Lab_Con_Arm{1, 1, ""})
	} else do return ""
	fn := lab_con_convert(g, name, src, dst, arms[:], member)
	if fn == nil do return ""
	g.ir_only.converters[name] = fn
	return name
}

lab_ir_prepare_result :: proc(g: ^Gen, part: ^Lab_Result) -> bool {
	if !lab_ir_require(g, part.type) do return false
	if part.from == nil do return true
	if !lab_ir_require(g, part.from) do return false
	from, to := part.from, part.type
	if part.op == .Propagate do from, to = from.args[1], to.args[1]
	part.convert = lab_ir_conversion(g, from, to)
	return part.convert != "" || part.op == .Propagate && lab_ir_layout(g, from) == lab_ir_layout(g, to)
}

lab_ir_value_shape :: proc(g: ^Gen, ct: ^C_Type) -> Lab_Mem_Shape {
	shape, _ := lab_con_shape_of(g, ct)
	if list, ok := g.lab_list_layouts[ct.lab_id]; ok {
		shape = {kind = .Items, header = list.room ? 24 : 16, slots = make([]Lab_Mem_Slot, 1)}
		shape.slots[0].ct = list.item
	}
	if u, ok := g.lab_mem_unions[ct]; ok do shape.arms = u.arms
	return shape
}

// Odin seeds each map from the address of its storage, so a map is walked
// in another order in each run. A walk that makes functions, literals or data
// goes in order of the keys instead, so a program builds the same each time:
// what it makes in that order reaches the objects.
Lab_IR_Entry :: struct($K, $V: typeid) {
	key:   K,
	value: V,
}

lab_ir_names :: proc(m: map[string]$V) -> []Lab_IR_Entry(string, V) {
	out := make([]Lab_IR_Entry(string, V), len(m), context.temp_allocator)
	keys := make([]Lab_IR_Key, len(m), context.temp_allocator)
	i := 0
	for k, v in m {
		out[i] = {k, v}
		keys[i] = {hash.fnv64a(transmute([]u8)k), u32(i)}
		i += 1
	}
	out = lab_ir_in_order(out, keys)
	// Two names with the same hash go in the order of the names.
	for j := 1; j < len(out); j += 1 {
		for k := j; k > 0 && keys[k].key == keys[k - 1].key && out[k].key < out[k - 1].key; k -= 1 do out[k], out[k - 1] = out[k - 1], out[k]
	}
	return out
}

lab_ir_numbers :: proc(m: map[int]$V) -> []Lab_IR_Entry(int, V) {
	out := make([]Lab_IR_Entry(int, V), len(m), context.temp_allocator)
	keys := make([]Lab_IR_Key, len(m), context.temp_allocator)
	i := 0
	for k, v in m {
		out[i] = {k, v}
		keys[i] = {u64(k) ~ (1 << 63), u32(i)}
		i += 1
	}
	return lab_ir_in_order(out, keys)
}

// By id, which is a hash of the type's key and never shared.
lab_ir_ctypes :: proc(m: map[^C_Type]$V) -> []Lab_IR_Entry(^C_Type, V) {
	out := make([]Lab_IR_Entry(^C_Type, V), len(m), context.temp_allocator)
	keys := make([]Lab_IR_Key, len(m), context.temp_allocator)
	i := 0
	for k, v in m {
		out[i] = {k, v}
		keys[i] = {u64(k.id) ~ (1 << 63), u32(i)}
		i += 1
	}
	return lab_ir_in_order(out, keys)
}

// `items` put in an order of their names, in place: by a hash of the name, and two with the same hash by the name.
lab_ir_by_name :: proc(items: []$T, name: proc(item: T) -> string) {
	keys := make([]Lab_IR_Key, len(items), context.temp_allocator)
	for item, i in items do keys[i] = {hash.fnv64a(transmute([]u8)name(item)), u32(i)}
	sorted := lab_ir_in_order(items, keys)
	for j := 1; j < len(sorted); j += 1 {
		for k := j; k > 0 && keys[k].key == keys[k - 1].key && name(sorted[k]) < name(sorted[k - 1]); k -= 1 do sorted[k], sorted[k - 1] = sorted[k - 1], sorted[k]
	}
	copy(items, sorted)
}

Lab_IR_Key :: struct {
	key:   u64,
	index: u32,
}

// `items` in the order of their keys, smallest first, and `keys` sorted with them. A radix sort, a byte a pass, which passes over a byte
// every key has the same: core:slice's sort calls back for each comparison, which is slow for many items.
lab_ir_in_order :: proc(items: []$T, keys: []Lab_IR_Key) -> []T {
	if len(keys) <= 16 {
		for j := 1; j < len(keys); j += 1 {
			for k := j; k > 0 && keys[k].key < keys[k - 1].key; k -= 1 do keys[k], keys[k - 1] = keys[k - 1], keys[k]
		}
	} else {
		other := make([]Lab_IR_Key, len(keys), context.temp_allocator)
		from, to := keys, other
		for shift := uint(0); shift < 64; shift += 8 {
			counts: [257]int
			for k in from do counts[(k.key >> shift) & 0xff + 1] += 1
			if counts[(from[0].key >> shift) & 0xff + 1] == len(from) do continue
			for b in 1 ..< len(counts) do counts[b] += counts[b - 1]
			for k in from {
				bucket := (k.key >> shift) & 0xff
				to[counts[bucket]] = k
				counts[bucket] += 1
			}
			from, to = to, from
		}
		if raw_data(from) != raw_data(keys) do copy(keys, from)
	}
	out := make([]T, len(items), context.temp_allocator)
	for k, i in keys do out[i] = items[k.index]
	return out
}

lab_ir_equality :: proc(g: ^Gen, ct: ^C_Type, entries: ^[dynamic]Lab_Function) -> bool {
	if g.ir_only.equalities[ct] do return true
	if !lab_ir_may_write() do return false
	g.ir_only.equalities[ct] = true
	shape := lab_ir_value_shape(g, ct)
	// A TaskLocal is a key. Two keys with the same name can hash alike
	// but must never compare equal. Channels also compare by address.
	t := ct.type
	// And one that keeps C's struct whole, as what it keeps of C's can't be compared from here.
	identity := t.kind == .Fn || lab_interface(t) || lab_erased(t) || lab_weak(t) || lab_channel(t) || is_c_whole(t) ||
	            t.kind == .Named && (t.info.is_mutable || t.info.is_prelude && t.info.name == "TaskLocal")
	fn := lab_con_equality(g, ct, lab_ir_layout(g, t_bool), shape, identity)
	if fn == nil do return false
	append(entries, fn^)
	if identity do return true
	for s in shape.slots do if !lab_ir_equality(g, s.ct, entries) do return false
	for arm in shape.arms do for s in arm do if !lab_ir_equality(g, s.ct, entries) do return false
	return true
}

lab_ir_hash :: proc(g: ^Gen, key: ^C_Type, hashed: ^map[^C_Type]bool, entries: ^[dynamic]Lab_Function) -> bool {
	if hashed^[key] do return true
	hashed^[key] = true
	shape := lab_ir_value_shape(g, key)
	identity := key.type.kind == .Fn || lab_interface(key.type) || lab_erased(key.type) || lab_weak(key.type) || is_c_whole(key.type) || key.type.kind == .Named && key.type.info.is_mutable
	if !identity {
		// A keyed hash may compare a part to itself to detect a NaN.
		for s in shape.slots do if !lab_ir_hash(g, s.ct, hashed, entries) do return false
		for arm in shape.arms do for s in arm do if !lab_ir_hash(g, s.ct, hashed, entries) do return false
		if holds_nan(key.type) && !lab_ir_equality(g, key, entries) do return false
	}
	for keyed in ([2]bool{false, true}) {
		fn := lab_con_hashing(g, key, shape, identity, keyed)
		if fn == nil do return false
		append(entries, fn^)
	}
	return true
}

// The index, copy-on-write update and collision paths all use the same
// layout, including the extra modification counter in sets. The two
// hashes are per key type, shared across maps with different values.
lab_ir_tables :: proc(g: ^Gen, entries: ^[dynamic]Lab_Function) -> bool {
	hashed: map[^C_Type]bool
	for e in lab_ir_names(g.ir_only.builtins) {
		name, inst := e.key, e.value
		if inst.f.owner == nil && inst.f.name == "hashOf" {
			if !lab_ir_hash(g, lab_ir_layout(g, inst.params[0]), &hashed, entries) do return false
		}
	}
	for e in lab_ir_names(g.lab_table_rooms) {
		id := e.key
		ct := g.ir_only.layouts[id]
		shape, ok := lab_con_shape_of(g, ct)
		if !ok || shape.kind != .Table do return false
		key, value := shape.slots[0].ct, shape.slots[1].ct
		if !lab_ir_hash(g, key, &hashed, entries) do return false
		if !lab_ir_equality(g, key, entries) do return false
		for op in Lab_Table_Fn {
			fn := lab_con_table_fn(g, ct, key, value, shape.counts, holds_nan(key.type), op)
			if fn == nil do return false
			append(entries, fn^)
		}
	}
	return true
}

// A one-value type with no `compare` of its own has the order of what it holds, and shares its comparator, including the name.
lab_ir_ordered :: proc(t: ^Type) -> ^Type {
	t := prune(t)
	for t.kind == .Named && t.info.kind == .Distinct && t.info.base != nil && order_method(t) == nil do t = prune(subst(t.info.base, t.info.params, t.args))
	return t
}

lab_ir_order_id :: proc(t: ^Type) -> int {return lab_ir_helper_id(lab_ir_ordered(t))}

// Whether a value of this is one word, which a `compare` of its type's can be given.
lab_ordered_word :: proc(ct: ^C_Type) -> bool {
	_, word := lab_con_mask(ct)
	return word
}

// Discover tuple comparisons recursively. The runtime has direct sorts
// for int, float and string, but a tuple may need their scalar orders too.
lab_ir_order :: proc(g: ^Gen, t: ^Type) -> string {
	if !lab_ir_require(g, t) do return ""
	t := lab_ir_ordered(t)
	ct := lab_ir_layout(g, t)
	id := lab_ir_order_id(t)
	if fn := g.ir_only.orders[id]; fn != nil do return fn.name
	if !lab_ir_may_write() do return ""
	t = lab_canon(t)
	if t.kind == .Variant || lab_decimal_type(t) && order_method(t) == nil do t = ct.type
	fn: ^Lab_Function
	if t.kind == .Prim && t.prim != .Bool {
		fn = lab_con_ordering(g, ct)
	} else if method := order_method(t); method != nil && (lab_ordered_word(ct) || lab_decimal_type(t)) && lab_ordinary_body(method) {
		inst := lab_ir_instance(method, own_params(method), t.args)
		fn = lab_con_order_method(g, aprintf("cmp_v%d", id), ct, aprintf("lab_%s", inst.name), method)
	} else if t.kind == .Named && t.info.is_tuple {
		shape, ok := lab_con_shape_of(g, ct)
		if !ok || shape.kind != .Fields do return ""
		with := make([]string, len(shape.slots), context.temp_allocator)
		if len(shape.slots) != len(t.args) do return ""
		for _, i in shape.slots {
			with[i] = lab_ir_order(g, t.args[i])
			if with[i] == "" do return ""
		}
		fn = lab_con_order_parts(g, aprintf("cmp_v%d", id), ct, shape.slots, with)
	}
	if fn == nil do return ""
	g.ir_only.orders[id] = fn
	return fn.name
}
