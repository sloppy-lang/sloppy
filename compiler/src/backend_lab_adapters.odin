package sloppy

import "base:intrinsics"
import "core:strings"

// What a lowered body calls to make, read and change things in memory, as IR. Each does what the C that's written for it does. What has a
// representation that isn't known here gives nothing, and stays in C.

// How a lowered body has a value that's kept in memory: in one word, as null or a reference, as a pair, or in a counted box.
lab_con_kept_rep :: proc(g: ^Gen, t: ^Type, boxed := false) -> (rep: Lab_Con_Rep, ct: ^C_Type) {
	t := prune(t)
	if t == nil do return .Unknown, nil
	if lab_interface_option(t) || lab_wrapped_interface(t) {
		opt := lab_interface_option(t) ? t : lab_wrapped_option(t)
		ct = lab_box_ctype(opt)
		u := g.lab_mem_unions[ct] or_else {}
		if !boxed || u.tag != 1 || len(u.arms) != 2 || len(u.arms[0]) != 1 || u.arms[0][0].ct.held == "" do return .Unknown, nil
		return .Boxed, ct
	}
	ct = lab_box_ctype(t)
	w := lab_wrapped_option(t)
	if w != nil do ct = lab_box_ctype(w)
	if lab_ref_option(t) || w != nil || lab_option_type(t) {
		u := g.lab_mem_unions[ct] or_else {}
		if u.tag != 1 || len(u.arms) != 2 || len(u.arms[0]) != 1 || len(u.arms[1]) != 0 do return .Unknown, nil
		return lab_option_type(t) ? .Pair : .Nullable, ct
	}
	if ct.heap do return .Word, ct
	switch ct.name {
	case "bool", "uint8_t", "SlUnit", "uint16_t", "uint32_t", "int64_t", "uint64_t", "double", "float", "int8_t", "int16_t", "int32_t": return .Word, ct
	}
	if strings.has_suffix(ct.name, "*") do return .Unknown, nil
	if ct.held == "" || ct.rc && ct.held_drop == "" do return .Unknown, nil
	return .Held, ct
}

// Starts one that's entered as the body calls it. Its parameters are the first values.
lab_con_adapter :: proc(c: ^Lab_Con, g: ^Gen, call: ^Lab_Call) -> bool {
	if !lab_con_wanted(g) || g.lab_ref_runtime != .Shared || call.deferred || len(call.params) > LAB_MAX_PARAMS do return false
	c.g, c.ok, c.into = g, true, -1
	c.fn.name = call.symbol
	#partial switch call.result {
	case .Optional: c.fn.result = .Optional
	case .Obj, .Str, .Bool, .I64: c.fn.result = .I64
	case: return false
	}
	for p, i in call.params {
		kind: Lab_Kind
		#partial switch p {
		case .Obj, .Str: kind = .Obj
		case .Bool, .I64: kind = .I64
		case: return false
		}
		append(&c.fn.params, kind)
		lab_mem_op(&c.b, .Arg, kind, i)
	}
	return true
}

lab_con_null :: proc(c: ^Lab_Con, object: int) -> int {
	if c.fn.code[object].kind != .Obj {
		c.ok = false
		return lab_con_is(c, object, 0)
	}
	return lab_mem_op(&c.b, .Eq, .Bool, object, lab_mem_op(&c.b, .Const, .Obj))
}

// Keeps an argument where there are only zeros. A pair has whether it's there apart. What's in a box is copied, and gets an owner of its own.
lab_con_put :: proc(c: ^Lab_Con, base, at: int, t: ^Type, value: int, there := -1) {
	rep, ct := lab_con_kept_rep(c.g, t, true)
	if rep == .Unknown || value >= len(c.fn.params) || there >= len(c.fn.params) {
		c.ok = false
		return
	}
	layout, ok := lab_mem_layout(c.g, ct)
	reference := c.fn.params[value] == .Obj
	if !ok || reference != (rep == .Nullable || rep == .Held || rep == .Boxed || ct.heap) || (there >= 0) != (rep == .Pair) {
		c.ok = false
		return
	}
	switch rep {
	case .Unknown:
	case .Word: lab_mem_op(&c.b, .Write, .Void, base, value, i64(at), layout.size)
	case .Nullable:
		lab_mem_op(&c.b, .Write, .Void, base, lab_con_null(c, value), i64(at), 1)
		lab_mem_op(&c.b, .Write, .Void, base, value, i64(at + layout.payload), 8)
	case .Pair:
		payload, known := lab_mem_layout(c.g, c.g.lab_mem_unions[ct].arms[0][0].ct)
		if !known || payload.size == 0 {
			c.ok = false
			return
		}
		lab_mem_op(&c.b, .Write, .Void, base, lab_con_is(c, lab_mem_op(&c.b, .And, .I64, there, lab_mem_const(&c.b, 0xff)), 0), i64(at), 1)
		lab_mem_op(&c.b, .Write, .Void, base, value, i64(at + layout.payload), payload.size)
	case .Held:
		v := lab_con_load(c, value, 16, ct)
		if !c.ok do return
		lab_con_store(c, base, at, v)
		lab_con_count(c, v, true)
	case .Boxed:
		// This takes the box, as it does a reference.
		inner := c.g.lab_mem_unions[ct].arms[0][0].ct
		lab_mem_op(&c.b, .Write, .Void, base, lab_con_null(c, value), i64(at), 1)
		none := lab_mem_op(&c.b, .When, .Void, lab_con_null(c, value))
		v := lab_con_load(c, value, 16, inner)
		if !c.ok do return
		lab_con_store(c, base, at + layout.payload, v)
		lab_con_count(c, v, true)
		lab_con_words(c, "lab_release", {value})
		lab_mem_land(&c.b, none)
	}
}

// Keeps what an option that's lent in a box holds, which the body has tested that it does.
@(private = "file")
lab_con_decoded :: proc(c: ^Lab_Con, base, at: int, t: ^Type, held: ^C_Type, arg: int) {
	option := lab_box_ctype(option_of(t))
	layout, fits := lab_mem_layout(c.g, option)
	if !fits || option.heap || arg >= len(c.fn.params) || c.fn.params[arg] != .Obj {
		c.ok = false
		return
	}
	v := lab_con_load(c, arg, 16 + layout.payload, held)
	if !c.ok do return
	lab_con_store(c, base, at, v)
	lab_con_count(c, v, true)
}

// Returns what's kept in memory, with an owner of its own unless it's already moved out.
lab_con_take :: proc(c: ^Lab_Con, base, at: int, t: ^Type, kind: Lab_Kind, moves := false) {
	rep, ct := lab_con_kept_rep(c.g, t, true)
	if rep == .Unknown || (kind == .Optional) != (rep == .Pair) || (kind == .Obj || kind == .Str) != (rep == .Nullable || rep == .Held || rep == .Boxed || ct != nil && ct.heap) {
		c.ok = false
		return
	}
	if rep == .Boxed {
		layout, _ := lab_mem_layout(c.g, ct)
		some := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, lab_mem_op(&c.b, .Read, .I64, base, value = i64(at), width = 1), 0))
		lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
		lab_mem_land(&c.b, some)
		v := lab_con_load(c, base, at + layout.payload, c.g.lab_mem_unions[ct].arms[0][0].ct)
		if !c.ok do return
		if !moves do lab_con_count(c, v, true)
		lab_con_give_ir(c, v, .Held)
		return
	}
	v := lab_con_load(c, base, at, ct)
	if !c.ok do return
	if !moves do lab_con_count(c, v, true)
	lab_con_give_ir(c, v, rep)
}

// Only the mixed path supplies a quoted literal. Strict IR keeps the
// file and line as raw text, including quotes or backslashes in a path.
lab_con_location :: proc(c: ^Lab_Con, literal: string) -> int {
	if c.place > 0 do return c.place - 1
	raw, ok := literal, true
	if c.g.ir_only == nil do raw, ok = lab_plain_location(literal)
	c.ok &&= ok
	append(&c.texts, strings.clone(raw))
	return lab_mem_op(&c.b, .Text, .I64, len(c.texts) - 1)
}

// One whose number in the table of them is an argument.
lab_con_place :: proc(c: ^Lab_Con, number: int) -> int {
	append(&c.texts, "fn_0_lab_places")
	table := lab_mem_op(&c.b, .Symbol, .Obj, len(c.texts) - 1)
	return lab_mem_op(&c.b, .Read, .I64, lab_mem_op(&c.b, .Offset, .Obj, table, number, 8), width = 8)
}

// Calls the runtime's own with the same words. `gives` is how many of the result's bits it fills in.
lab_con_runtime :: proc(g: ^Gen, call: ^Lab_Call, symbol: string, at := "", gives := 64) -> ^Lab_Function {
	c: Lab_Con
	if !lab_con_adapter(&c, g, call) do return nil
	if at != "" do lab_con_set_where(&c, at)
	args := make([]int, len(c.fn.params), context.temp_allocator)
	for &a, i in args do a = i
	r := lab_con_words(&c, symbol, args, .I64)
	if gives < 64 do r = lab_mem_op(&c.b, .Extend, .I64, r, value = 0, width = gives / 8)
	lab_mem_op(&c.b, .Return, a = r)
	return lab_con_end(&c)
}

lab_con_set_where :: proc(c: ^Lab_Con, literal: string) -> int {
	at := lab_con_location(c, literal)
	append(&c.texts, "sl_where")
	lab_mem_op(&c.b, .Write, .Void, lab_mem_op(&c.b, .Symbol, .Obj, len(c.texts) - 1, value = 2), at, width = 8)
	return at
}

lab_con_zero :: proc(c: ^Lab_Con) {
	zero := lab_mem_const(&c.b, 0)
	if c.fn.result == .Optional do lab_mem_op(&c.b, .Pair, .Void, lab_mem_const(&c.b, 1), zero)
	else do lab_mem_op(&c.b, .Return, a = zero)
}

lab_con_yes :: proc(c: ^Lab_Con, truth: int) {
	lab_mem_op(&c.b, .Return, a = lab_con_pick(c, truth, lab_mem_const(&c.b, 1), lab_mem_const(&c.b, 0)))
}

// Where a body is in its file, for a call it makes.
lab_con_site :: proc(fn: Lab_Function, site: int) -> string {
	for op in fn.code do if op.op == .Call && op.a == site do return lab_location(fn.file, op.line)
	return ""
}

// What a name from a body's own program or the prelude calls, once it says where it's called from.
lab_con_checked :: proc(g: ^Gen, call: ^Lab_Call, key, at: string) -> ^Lab_Function {
	name := strings.trim_suffix(key, "_lent")
	inst := g.lab_written[name] or_else nil
	if target, ok := g.lab_forwards.targets[name]; ok do inst = target.inst
	if inst == nil || key != (inst.lent_name != "" ? inst.lent_name : inst.name) do return nil
	return lab_con_callee(g, call, inst, at)
}

// A panic of one of `any`'s helpers, said where the call of `any` that asked is: see sl_test_any_place in runtime/sl_tests.c.
lab_con_panic_any :: proc(g: ^Gen, call: ^Lab_Call) -> ^Lab_Function {
	c: Lab_Con
	if len(call.params) != 1 || !lab_con_adapter(&c, g, call) do return nil
	place := lab_con_words(&c, "sl_test_any_place", {}, .I64)
	lab_con_words(&c, g.tasks ? "sl_panic_string_soft" : "sl_panic_string", {place, 0})
	lab_con_zero(&c)
	return lab_con_end(&c)
}

lab_con_panic_string :: proc(g: ^Gen, call: ^Lab_Call, at: string) -> ^Lab_Function {
	c: Lab_Con
	if len(call.params) != 1 && len(call.params) != 2 || !lab_con_adapter(&c, g, call) do return nil
	place := lab_con_set_where(&c, at)
	if len(call.params) == 2 {
		// The caller's place is let go of first, so what's said is a copy.
		if c.fn.params[1] != .Obj do return nil
		copy := lab_mem_op(&c.b, .Room, .Obj, value = 1024)
		slot := lab_mem_op(&c.b, .Slot, .Slot, place)
		none := lab_mem_op(&c.b, .When, .Void, lab_con_null(&c, 1))
		length := lab_mem_op(&c.b, .Read, .I64, 1, value = 16, width = 8)
		most := lab_mem_const(&c.b, 1023)
		n := lab_con_pick(&c, lab_mem_op(&c.b, .Lt, .Bool, length, most), length, most)
		lab_con_words(&c, "memcpy", {copy, lab_mem_op(&c.b, .Read, .I64, 1, value = 24, width = 8), n}, .I64)
		lab_mem_op(&c.b, .Write, .Void, lab_mem_op(&c.b, .Offset, .Obj, copy, n, 1), lab_mem_const(&c.b, 0), 0, 1)
		lab_con_words(&c, "lab_release", {1})
		kept := lab_mem_op(&c.b, .Room, .Obj, value = 8)
		lab_mem_op(&c.b, .Write, .Void, kept, copy, 0, 8)
		lab_mem_op(&c.b, .Store, .Void, slot, lab_mem_op(&c.b, .Read, .I64, kept, width = 8))
		lab_mem_land(&c.b, none)
		place = lab_mem_op(&c.b, .Load, .I64, slot)
	}
	lab_con_words(&c, g.tasks ? "sl_panic_string_soft" : "sl_panic_string", {place, 0})
	lab_con_zero(&c)
	return lab_con_end(&c)
}

// The address of something that's made once.
lab_con_static :: proc(g: ^Gen, call: ^Lab_Call, value: string) -> ^Lab_Function {
	if !strings.has_prefix(value, "(&") || !strings.has_suffix(value, ")") do return nil
	name := value[2:len(value)-1]
	if !strings.has_prefix(name, "const_") && !strings.has_prefix(name, "lit_") && !strings.has_prefix(name, "unit_") && !strings.has_prefix(name, "closure_obj_") || lab_verify_name(name, "") == false do return nil
	c: Lab_Con
	if !lab_con_adapter(&c, g, call) do return nil
	lab_mem_op(&c.b, .Return, a = lab_entry_symbol(&c.b, name))
	return lab_con_end(&c)
}

// What a record or a union that's an object is like in memory.
lab_con_shape_of :: proc(g: ^Gen, ct: ^C_Type) -> (shape: Lab_Mem_Shape, ok: bool) {
	return g.lab_mem_shapes[strings.trim_suffix(ct.name, " *")]
}

// Where a record's field is, or one of an active variant's parts.
lab_con_part :: proc(g: ^Gen, t: ^Type, index: int) -> (at: int, ct: ^C_Type, ok: bool) {
	t := canon(t)
	// One that keeps C's struct whole has it after its fields, in a strict build. See lab_whole_words.
	if is_c_whole(t) && g.ir_only == nil do return
	shape := lab_con_shape_of(g, lab_box_ctype(t)) or_return
	slots := shape.slots
	start := shape.header
	#partial switch shape.kind {
	case .Fields:
	case .Union:
		if t.kind != .Variant || t.variant >= len(shape.arms) do return
		slots, start = shape.arms[t.variant], lab_con_arms_at(g, shape) or_return
	case: return
	}
	if index < 0 || index >= len(slots) do return
	offsets := make([]int, len(slots), context.temp_allocator)
	// The arms are in a union of their own, after the tag.
	inside := shape.kind == .Union
	_, _ = lab_mem_fields(g, slots, inside ? 0 : start, offsets) or_return
	return offsets[index] + (inside ? start : 0), slots[index].ct, true
}

lab_con_arms_at :: proc(g: ^Gen, shape: Lab_Mem_Shape) -> (at: int, ok: bool) {
	align := 1
	for arm in shape.arms {
		_, arm_align := lab_mem_fields(g, arm, 0, nil) or_return
		align = max(align, arm_align)
	}
	return lab_mem_round(shape.header + 4, align), true
}

// A new object, all zeros after its header.
lab_con_object :: proc(c: ^Lab_Con, ct: ^C_Type, shape: Lab_Mem_Shape) -> int {
	size, align := 0, 8
	ok: bool
	if shape.kind == .Union {
		at: int
		at, ok = lab_con_arms_at(c.g, shape)
		size = shape.header + 4
		for arm in shape.arms {
			arm_size, arm_align, known := lab_mem_fields(c.g, arm, 0, nil)
			ok &&= known
			if arm_size > 0 do size = max(size, lab_mem_round(at, arm_align) + arm_size)
		}
	} else do size, align, ok = lab_mem_fields(c.g, shape.slots, shape.header, nil)
	if !ok || ct.drop_fn == "" || align > 8 {
		c.ok = false
		return 0
	}
	made := lab_con_words(c, "sl_alloc", {lab_mem_const(&c.b, lab_mem_round(size, 8)), lab_entry_symbol(&c.b, ct.drop_fn)}, .Obj)
	if ct.root do lab_con_words(c, "sl_cycle_root", {made}, .Obj)
	return made
}

// The same as lab_union_body.
lab_con_union :: proc(g: ^Gen, call: ^Lab_Call, part: Lab_Union) -> ^Lab_Function {
	ct := lab_box_ctype(part.type)
	shape, ok := lab_con_shape_of(g, ct)
	if !ok || shape.kind != .Union || part.index >= len(shape.arms) do return nil
	c: Lab_Con
	if !lab_con_adapter(&c, g, call) do return nil
	made := lab_con_object(&c, ct, shape)
	if !c.ok do return nil
	lab_mem_op(&c.b, .Write, .Void, made, lab_mem_const(&c.b, part.index), i64(shape.header), 4)
	variant := part.type.info.variants[part.index]
	slots := shape.arms[part.index]
	offsets := make([]int, len(slots), context.temp_allocator)
	start, known := lab_con_arms_at(g, shape)
	_, _, fits := lab_mem_fields(g, slots, 0, offsets)
	if !known || !fits || len(slots) != len(variant.fields) + len(variant.payload) do return nil
	arg := 0
	for slot, i in slots {
		raw := len(variant.fields) > 0 ? variant.fields[i].type : variant.payload[i]
		item := subst(raw, part.type.info.params, part.type.args)
		if part.held & (1 << uint(i)) != 0 {
			lab_con_decoded(&c, made, start + offsets[i], item, slot.ct, arg)
		} else if rep, as := lab_con_kept_rep(g, item); as != slot.ct do return nil
		else if rep == .Pair {
			lab_con_put(&c, made, start + offsets[i], item, arg+1, arg)
			arg += 1
		} else do lab_con_put(&c, made, start + offsets[i], item, arg)
		if !c.ok do return nil
		arg += 1
	}
	if arg != len(call.params) do return nil
	lab_mem_op(&c.b, .Return, a = made)
	return lab_con_end(&c)
}

// The same as lab_shape_body.
lab_con_shape :: proc(g: ^Gen, call: ^Lab_Call, shape: Lab_Shape, at: string) -> ^Lab_Function {
	ct := lab_box_ctype(shape.type)
	c: Lab_Con
	#partial switch shape.op {
	case .Record, .Batch, .ReadRecord, .With, .Defaults:
		return lab_con_record(g, call, shape)
	case .TaskResult: return lab_con_task_result(g, call, shape.type)
	case .RangeLength: return lab_con_range_length(g, call, shape.type, at)
	case .UnionField: return lab_con_union_field(g, call, shape.type, shape.field, shape.other)
	case .Unit: return lab_con_static(g, call, unit_object(ct, shape.index))
	case .Channel:
		layout, ok := lab_mem_layout(g, lab_box_ctype(shape.type.args[0]))
		if !ok || ct.drop_fn == "" || !lab_con_adapter(&c, g, call) do return nil
		lab_con_set_where(&c, at)
		lab_mem_op(&c.b, .Return, a = lab_con_words(&c, "sl_chan_new", {0, lab_mem_const(&c.b, layout.size), lab_entry_symbol(&c.b, ct.drop_fn)}, .Obj))
	case .Equal:
		truth := lab_box_ctype(t_bool)
		of := shape.type
		nullable := lab_ref_option(of)
		if nullable do of = prune(shape.type.args[0])
		ct = lab_box_ctype(of)
		if !nullable && !ct.heap && (ct.held == "" || !lab_result_abi(of) && !lab_interface(of)) || !lab_con_adapter(&c, g, call) do return nil
		if len(c.fn.params) != 2 || c.fn.params[0] != .Obj || c.fn.params[1] != .Obj do return nil
		if nullable {
			for side in 0 ..< 2 {
				there := lab_mem_op(&c.b, .Unless, .Void, lab_con_null(&c, side))
				lab_con_yes(&c, lab_con_null(&c, 1 - side))
				lab_mem_land(&c.b, there)
			}
		}
		x := ct.heap ? Lab_Con_Value{ct = ct, count = 1, room = -1, words = {0, 0}} : lab_con_load(&c, 0, 16, ct)
		y := ct.heap ? Lab_Con_Value{ct = ct, count = 1, room = -1, words = {1, 0}} : lab_con_load(&c, 1, 16, ct)
		if !c.ok do return nil
		r, ok := lab_con_call(&c, aprintf("eq_%d", ct.id), {x, y}, truth)
		if !ok do return nil
		lab_mem_op(&c.b, .Return, a = lab_con_narrow(&c, truth, r.words[0]))
	case .OptionField, .WrappedOptionField, .VariantField, .FloatField, .LiftField:
		base := canon(shape.op == .LiftField ? prune(shape.type.args[0]) : shape.type)
		if base.kind != .Named && base.kind != .Variant || !lab_box_ctype(base).heap do return nil
		key := lab_layout_id(lab_box_ctype(base).id)
		layout, list := g.lab_list_layouts[key]
		room, table := g.lab_table_rooms[key]
		if shape.op == .LiftField && (list || table) {
			if shape.index >= len(base.info.fields) || base.info.fields[shape.index].name != "length" || call.result != .Optional || !lab_con_adapter(&c, g, call) do return nil
			there := lab_mem_op(&c.b, .Unless, .Void, lab_con_null(&c, 0))
			lab_con_zero(&c)
			lab_mem_land(&c.b, there)
			lab_mem_op(&c.b, .Pair, .Void, lab_mem_const(&c.b, 0), lab_mem_op(&c.b, .Read, .I64, 0, value = layout.room || room ? 24 : 16, width = 8))
			return lab_con_end(&c)
		}
		variant := shape.op == .VariantField || base.kind == .Variant
		if variant && base.kind != .Variant || !variant && (base.info.kind != .Record || shape.index >= len(base.info.fields)) do return nil
		f := variant ? lab_variant_part(base, shape.index) : base.info.fields[shape.index]
		t := subst(f.type, base.info.params, base.args)
		at, held, ok := lab_con_part(g, base, shape.index)
		if !ok || !lab_con_adapter(&c, g, call) || len(c.fn.params) == 0 || c.fn.params[0] != .Obj do return nil
		if shape.op != .LiftField {
			if _, as := lab_con_kept_rep(g, t, true); as != held do return nil
			lab_con_take(&c, 0, at, t, call.result)
			break
		}
		if lab_numeric_option(t) || lab_numeric_payload(t) {
			opt := lab_numeric_option(t) ? t : option_of(t)
			oct := lab_box_ctype(opt)
			u, known := g.lab_mem_unions[oct]
			layout, fits := lab_mem_layout(g, oct)
			out := lab_con_zeros(&c, oct)
			if !known || !fits || !c.ok || oct.held == "" || call.result != .Obj do return nil
			lab_mem_op(&c.b, .Write, .Void, out.room, lab_mem_const(&c.b, 1), 0, u.tag)
			none := lab_mem_op(&c.b, .When, .Void, lab_con_null(&c, 0))
			v := lab_con_load(&c, 0, at, held)
			if !c.ok do return nil
			if held != oct do lab_mem_op(&c.b, .Write, .Void, out.room, lab_mem_const(&c.b, 0), 0, u.tag)
			lab_con_store(&c, out.room, held == oct ? 0 : layout.payload, v)
			lab_mem_land(&c.b, none)
			lab_con_give_ir(&c, lab_con_settle(&c, out), .Held)
			break
		}
		rep, as := lab_con_kept_rep(g, t)
		if as != held do return nil
		there := lab_mem_op(&c.b, .Unless, .Void, lab_con_null(&c, 0))
		lab_con_zero(&c)
		lab_mem_land(&c.b, there)
		if rep == .Word && !as.heap {
			_, plain := lab_con_mask(as)
			if !plain || call.result != .Optional || as.name == "double" || as.name == "float" do return nil
			v := lab_con_load(&c, 0, at, as)
			lab_mem_op(&c.b, .Pair, .Void, lab_mem_const(&c.b, 0), lab_con_narrow(&c, as, v.words[0]))
		} else do lab_con_take(&c, 0, at, t, call.result)
	case .JsonWrap:
		base := prune(shape.type.info.base)
		rep, as := lab_con_kept_rep(g, base)
		if as != ct || ct.heap || ct.held == "" || ct.rc && ct.held_drop == "" || !lab_con_adapter(&c, g, call) do return nil
		v := lab_con_zeros(&c, ct)
		if !c.ok || shape.index == 1 && ct.name != "double" do return nil
		#partial switch rep {
		case .Pair:
			if len(call.params) != 2 do return nil
			lab_con_put(&c, v.room, 0, base, 1, 0)
		case .Nullable, .Word:
			if len(call.params) != 1 do return nil
			lab_con_put(&c, v.room, 0, base, 0)
			if rep == .Nullable do lab_con_count(&c, v, true)
		case: return nil
		}
		if !c.ok do return nil
		lab_con_give_ir(&c, v, .Held)
	case .JsonNew:
		if !lab_con_adapter(&c, g, call) || ct.drop_fn == "" do return nil
		name := lab_json_in(shape.type) ? "sl_json_in_new" : "sl_json_new"
		args := make([]int, len(c.fn.params), context.temp_allocator)
		for &a, i in args do a = i
		made := lab_con_words(&c, name, args, .I64)
		fine := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, made, 0))
		lab_con_panic(&c, at, aprintf("%s returned NULL, but its `extern` declaration doesn't say it can be empty", name))
		lab_mem_land(&c.b, fine)
		h := lab_con_words(&c, "sl_alloc", {lab_mem_const(&c.b, 24), lab_entry_symbol(&c.b, ct.drop_fn)}, .Obj)
		lab_mem_op(&c.b, .Write, .Void, h, made, 16, 8)
		lab_mem_op(&c.b, .Return, a = h)
	case .ClosureConvert:
		adapter := lab_fn_conversion(shape.other, shape.type)
		if len(call.params) != 1 || !lab_con_adapter(&c, g, call) do return nil
		lab_mem_op(&c.b, .Return, a = adapter == "" ? 0 : lab_con_words(&c, adapter, {0}, .I64))
	case .JsonHeld:
		option := shape.type.info == option_info
		t := option ? shape.type.args[0] : subst(shape.type.info.base, shape.type.info.params, shape.type.args)
		if !lab_con_adapter(&c, g, call) || len(c.fn.params) != 1 || c.fn.params[0] != .Obj do return nil
		if ct.heap {
			lab_con_words(&c, "lab_retain", {0})
			lab_mem_op(&c.b, .Return, a = 0)
			break
		}
		at, held := 16, ct
		if option {
			u, known := g.lab_mem_unions[ct]
			layout, ok := lab_mem_layout(g, ct)
			if !known || !ok || len(u.arms) != 2 || len(u.arms[0]) != 1 do return nil
			at, held = at + layout.payload, u.arms[0][0].ct
		}
		if _, as := lab_con_kept_rep(g, t, true); as != held do return nil
		lab_con_take(&c, 0, at, t, call.result)
	case .Compare:
		name := lab_order_name(shape.type)
		if name == "" || len(call.params) != 2 || !lab_con_adapter(&c, g, call) do return nil
		lab_mem_op(&c.b, .Return, a = lab_mem_op(&c.b, .Extend, .I64, lab_con_words(&c, name, {0, 1}, .I64), value = 1, width = 4))
	case .Detach, .Replace:
		at, held, ok := lab_con_part(g, shape.type, shape.index)
		if !ok || !held.heap || ct.id == 0 || !lab_con_adapter(&c, g, call) || c.fn.params[0] != .Obj do return nil
		alone := lab_con_unique(&c, 0)
		if shape.op == .Detach {
			v := lab_mem_op(&c.b, .Read, .I64, 0, value = i64(at), width = 8)
			shared := lab_mem_op(&c.b, .Unless, .Void, alone)
			lab_mem_op(&c.b, .Write, .Void, 0, lab_mem_const(&c.b, 0), i64(at), 8)
			lab_mem_op(&c.b, .Return, a = v)
			lab_mem_land(&c.b, shared)
			lab_con_words(&c, "lab_retain", {v})
			lab_mem_op(&c.b, .Return, a = v)
			break
		}
		if len(c.fn.params) != 2 || c.fn.params[1] != .Obj do return nil
		shared := lab_mem_op(&c.b, .Unless, .Void, alone)
		lab_con_words(&c, "lab_release", {lab_mem_op(&c.b, .Read, .I64, 0, value = i64(at), width = 8)})
		lab_mem_op(&c.b, .Write, .Void, 0, 1, i64(at), 8)
		lab_mem_op(&c.b, .Return, a = 0)
		lab_mem_land(&c.b, shared)
		r := lab_con_words(&c, aprintf("clone_%d", ct.id), {0}, .Obj)
		lab_con_words(&c, "lab_release", {0})
		lab_con_words(&c, "lab_release", {lab_mem_op(&c.b, .Read, .I64, r, value = i64(at), width = 8)})
		lab_mem_op(&c.b, .Write, .Void, r, 1, i64(at), 8)
		lab_mem_op(&c.b, .Return, a = r)
	case .LetGo:
		// Stock's `replaces_receiver`: the field lets go of what was read from it, if it still holds it, so the call has the only reference.
		at, held, ok := lab_con_part(g, shape.type, shape.index)
		if !ok || !held.heap || !lab_con_adapter(&c, g, call) || len(c.fn.params) != 2 || c.fn.params[0] != .Obj || c.fn.params[1] != .Obj do return nil
		v := lab_mem_op(&c.b, .Read, .Obj, 0, value = i64(at), width = 8)
		other := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Eq, .Bool, v, 1))
		lab_mem_op(&c.b, .Write, .Void, 0, lab_mem_const(&c.b, 0), i64(at), 8)
		lab_con_words(&c, "lab_release", {1})
		lab_mem_land(&c.b, other)
		lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 0))
	case .InterfaceStatic:
		name := g.lab_iface_globals[call.instance]
		if len(call.params) != 0 || !strings.has_prefix(name, "let_") || !lab_verify_name(name, "") || ct.held == "" || !lab_con_adapter(&c, g, call) do return nil
		append(&c.texts, name)
		v := lab_con_load(&c, lab_mem_op(&c.b, .Symbol, .Obj, len(c.texts) - 1), 0, ct)
		if !c.ok do return nil
		lab_con_count(&c, v, true)
		lab_con_give_ir(&c, v, .Held)
	case .LiftHeld:
		box := lab_result_box(shape.type)
		u, known := g.lab_mem_unions[box]
		layout, ok := lab_mem_layout(g, box)
		if !known || !ok || len(u.arms) != 2 || len(u.arms[0]) != 1 || u.arms[0][0].ct.heap || call.result != .Optional || !lab_con_adapter(&c, g, call) || c.fn.params[0] != .Obj do return nil
		item := u.arms[0][0].ct
		if _, plain := lab_con_mask(item); !plain || item.name == "double" || item.name == "float" do return nil
		some := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, lab_mem_op(&c.b, .Read, .I64, 0, value = 16, width = u.tag), 0))
		lab_con_zero(&c)
		lab_mem_land(&c.b, some)
		v := lab_con_load(&c, 0, 16 + layout.payload, item)
		if !c.ok do return nil
		lab_mem_op(&c.b, .Pair, .Void, lab_mem_const(&c.b, 0), lab_con_narrow(&c, item, v.words[0]))
	case .Tag, .FieldTag:
		at: int
		width := 4
		if shape.op == .Tag {
			known, ok := lab_con_shape_of(g, ct)
			if !ok || known.kind != .Union do return nil
			at = known.header
		} else {
			field_at, held, ok := lab_con_part(g, shape.type, shape.index)
			if !ok || held.heap do return nil
			at, width = field_at, g.lab_mem_unions[held].tag
			if width == 0 do return nil
		}
		if !lab_con_adapter(&c, g, call) || c.fn.params[0] != .Obj do return nil
		lab_mem_op(&c.b, .Return, a = lab_mem_op(&c.b, .Read, .I64, 0, value = i64(at), width = width))
	case .Exchange, .OptionStoreRef, .OptionStoreInterface, .OptionStoreHeld, .OptionStorePair, .AtomStore, .PoolTokens:
		base := canon(shape.type)
		if base.kind != .Named || base.info.kind != .Record || shape.index >= len(base.info.fields) do return nil
		t := subst(base.info.fields[shape.index].type, base.info.params, base.args)
		at, held, ok := lab_con_part(g, base, shape.index)
		rep, as := lab_con_kept_rep(g, t, shape.op == .OptionStoreInterface)
		if !ok || as != held || !lab_con_adapter(&c, g, call) || len(c.fn.params) < 2 || c.fn.params[0] != .Obj do return nil
		if shape.op == .OptionStorePair && rep != .Pair || shape.op == .Exchange && (rep == .Pair || rep == .Held) do return nil
		old: Lab_Con_Value
		if rep != .Pair do old = lab_con_load(&c, 0, at, held)
		if !c.ok do return nil
		if old.count > 2 {
			// It's still in its place, which the new one goes in.
			now := old
			old = lab_con_zeros(&c, held)
			lab_con_store(&c, old.room, 0, now)
		}
		if rep == .Pair {
			if len(c.fn.params) != 3 do return nil
			lab_con_put(&c, 0, at, t, 1, 2)
		} else do lab_con_put(&c, 0, at, t, 1)
		if shape.op == .Exchange {
			if (call.result == .Obj || call.result == .Str) != (rep == .Nullable || held.heap) do return nil
			if _, plain := lab_con_mask(held); rep == .Word && !plain do return nil
			lab_con_give_ir(&c, old, rep)
		} else {
			if rep != .Pair do lab_con_count(&c, old, false)
			lab_con_zero(&c)
		}
	case: return nil
	}
	return lab_con_end(&c)
}

@(private = "file")
lab_con_record :: proc(g: ^Gen, call: ^Lab_Call, shape: Lab_Shape) -> ^Lab_Function {
	t := canon(shape.type)
	ct := lab_box_ctype(t)
	known, ok := lab_con_shape_of(g, ct)
	// One that keeps C's struct whole has it in words after its fields, in a strict build: zeros in one made here, and a `with` copies them.
	whole, words, kept := lab_whole_words(g, t)
	if !ok || known.kind != .Fields || is_c_whole(t) && !kept || len(known.slots) != len(t.info.fields) + words do return nil
	offsets := make([]int, len(known.slots), context.temp_allocator)
	if _, _, fits := lab_mem_fields(g, known.slots, known.header, offsets); !fits do return nil
	// What stays the same comes from a record with other type arguments, where it may be somewhere else.
	from, from_at := known, offsets
	if shape.op == .With && call.records[1] != call.records[0] {
		if kept do return nil
		there: bool
		if from, there = g.lab_mem_shapes[tprintf("sl_%s", call.records[1])]; !there || from.kind != .Fields || len(from.slots) != len(known.slots) do return nil
		from_at = make([]int, len(from.slots), context.temp_allocator)
		if _, _, fits := lab_mem_fields(g, from.slots, from.header, from_at); !fits do return nil
	}
	c: Lab_Con
	if !lab_con_adapter(&c, g, call) do return nil
	start, stop := 0, len(t.info.fields)
	if shape.op == .Batch {
		start = shape.index
		stop, _ = lab_record_batch(shape.type, start)
	}
	made := 0
	if start == 0 do made = lab_con_object(&c, ct, known)
	if !c.ok do return nil
	i, bit := 0, shape.index
	#partial switch shape.op {
	case .Batch:
		if start != 0 do i = 1
		bit = i + stop - start
	case .With, .Defaults:
		if shape.op == .With do i = 1
		bit = i + int(intrinsics.count_ones(uint(shape.index)))
	case .ReadRecord: bit = len(t.info.fields)
	}
	for at in start ..< stop {
		ft := subst(t.info.fields[at].type, t.info.params, t.args)
		held := known.slots[at].ct
		given := shape.index & (1 << uint(at)) != 0
		if shape.op == .With && !given {
			if from.slots[at].ct != held do return nil
			v := lab_con_load(&c, 0, from_at[at], held)
			if !c.ok do return nil
			lab_con_store(&c, made, offsets[at], v)
			lab_con_count(&c, v, true)
			continue
		}
		if shape.op == .Defaults && !given {
			if types_equal(ft, t_string) {
				empty := g.literals[""]
				if !strings.has_prefix(empty, "(&lit_") do return nil
				lab_mem_op(&c.b, .Write, .Void, made, lab_entry_symbol(&c.b, empty[2:len(empty)-1]), i64(offsets[at]), 8)
			} else {
				tag := g.lab_mem_unions[held].tag
				if held.heap || tag == 0 do return nil
				lab_mem_op(&c.b, .Write, .Void, made, lab_mem_const(&c.b, 1), i64(offsets[at]), tag)
			}
			continue
		}
		rep, as := lab_con_kept_rep(g, ft, true)
		if as != held || i >= len(c.fn.params) do return nil
		if shape.op == .ReadRecord && given || shape.op == .Batch && shape.held & (1 << uint(at)) != 0 {
			lab_con_decoded(&c, made, offsets[at], ft, held, i)
		} else if rep == .Pair {
			lab_con_put(&c, made, offsets[at], ft, i, bit)
			bit += 1
		} else do lab_con_put(&c, made, offsets[at], ft, i)
		if !c.ok do return nil
		i += 1
	}
	if shape.op == .With do for k in whole ..< whole + words {
		lab_mem_op(&c.b, .Write, .Void, made, lab_mem_op(&c.b, .Read, .I64, 0, value = i64(from_at[k]), width = 8), i64(offsets[k]), 8)
	}
	lab_mem_op(&c.b, .Return, a = made)
	return lab_con_end(&c)
}

// The same as lab_result_body.
lab_con_result_body :: proc(g: ^Gen, call: ^Lab_Call, part: Lab_Result) -> ^Lab_Function {
	ct := lab_result_box(part.type)
	u, known := g.lab_mem_unions[ct]
	layout, ok := lab_mem_layout(g, ct)
	c: Lab_Con
	if !known && part.op != .Convert || !ok || !lab_con_adapter(&c, g, call) do return nil
	tag :: proc(c: ^Lab_Con, width, at: int) -> int {return lab_mem_op(&c.b, .Read, .I64, 0, value = i64(at), width = width)}
	boxed :: proc(c: ^Lab_Con, v: Lab_Con_Value) -> ^Lab_Function {
		if !c.ok || v.ct.held == "" || v.ct.rc && v.ct.held_drop == "" || c.fn.result != .I64 do return nil
		box := make([dynamic]int, context.temp_allocator)
		lab_con_to_ir(c, v, .Held, &box)
		lab_mem_op(&c.b, .Return, a = box[0])
		return lab_con_end(c)
	}
	lent := len(c.fn.params) > 0 && c.fn.params[0] == .Obj
	#partial switch part.op {
	case .Set_Tag, .Is_Ok, .Is_Err:
		if !lent do return nil
		now := tag(&c, u.tag, 16)
		if part.op == .Set_Tag do lab_mem_op(&c.b, .Return, a = now)
		else do lab_con_yes(&c, lab_con_is(&c, now, part.op == .Is_Ok ? 0 : 1))
		return lab_con_end(&c)
	case .Is_Member, .Set_Value, .Value, .Error:
		if !lent do return nil
		arm := part.op == .Value ? 0 : part.op == .Set_Value ? part.member : 1
		if part.op == .Error && part.type.info == option_info do return nil
		if arm >= len(u.arms) || len(u.arms[arm]) != 1 do return nil
		at, held := 16 + layout.payload, u.arms[arm][0].ct
		if part.op == .Is_Member {
			inner, is_set := g.lab_mem_unions[held]
			if !is_set do return nil
			is_error := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, tag(&c, u.tag, 16), 1))
			lab_con_zero(&c)
			lab_mem_land(&c.b, is_error)
			lab_con_yes(&c, lab_con_is(&c, tag(&c, inner.tag, at), part.member))
			return lab_con_end(&c)
		}
		item := part.op == .Set_Value ? lab_result_members(part.type)[part.member] : lab_result_item(part.type, part.op, part.member)
		if part.op != .Set_Value && part.member >= 0 {
			inner, is_set := g.lab_mem_unions[held]
			inside, fits := lab_mem_layout(g, held)
			if !is_set || !fits || part.member >= len(inner.arms) || len(inner.arms[part.member]) != 1 do return nil
			at += inside.payload
			held = inner.arms[part.member][0].ct
		}
		if _, as := lab_con_kept_rep(g, item); as != held do return nil
		lab_con_take(&c, 0, at, item, call.result)
		return lab_con_end(&c)
	case .Set_Field:
		// Each of them has it in a place of its own.
		if !lent || len(call.params) != 1 do return nil
		set, start := part.type, 16
		if lab_set_option(set) {
			// None has no initialized set tag. Only read it on Some.
			some := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, tag(&c, u.tag, start), 0))
			lab_con_zero(&c)
			lab_mem_land(&c.b, some)
			set, start = set.args[0], start + layout.payload
			ct = lab_result_box(set)
			u, known = g.lab_mem_unions[ct]
			layout, ok = lab_mem_layout(g, ct)
			if !known || !ok do return nil
		}
		now := tag(&c, u.tag, start)
		for member, i in lab_result_members(set) {
			m := canon(member)
			if m.kind != .Named || m.info.kind != .Record || i >= len(u.arms) || len(u.arms[i]) != 1 || !u.arms[i][0].ct.heap do return nil
			index := -1
			for f, j in m.info.fields do if f.name == part.field do index = j
			at, held, ok := lab_con_part(g, m, index)
			if !ok do return nil
			item := subst(m.info.fields[index].type, m.info.params, m.args)
			if _, as := lab_con_kept_rep(g, item, true); as != held do return nil
			other := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, now, i))
			lab_con_take(&c, lab_mem_op(&c.b, .Read, .Obj, 0, value = i64(start + layout.payload), width = 8), at, item, call.result)
			lab_mem_land(&c.b, other)
		}
		lab_con_zero(&c)
		return lab_con_end(&c)
	case .Ok, .None, .Some_Word, .Err, .Err_Unit, .Some_Box:
		arm := part.op == .Err || part.op == .Err_Unit || part.op == .None ? 1 : 0
		v := lab_con_zeros(&c, ct)
		if !c.ok || arm >= len(u.arms) do return nil
		lab_mem_op(&c.b, .Write, .Void, v.room, lab_mem_const(&c.b, arm), 0, u.tag)
		if part.op != .None && (len(call.params) != 0 || part.member >= 0) {
			if len(u.arms[arm]) != 1 do return nil
			at, held := layout.payload, u.arms[arm][0].ct
			if part.member >= 0 {
				inner, is_set := g.lab_mem_unions[held]
				inside, fits := lab_mem_layout(g, held)
				if !is_set || !fits || part.member >= len(inner.arms) do return nil
				lab_mem_op(&c.b, .Write, .Void, v.room, lab_mem_const(&c.b, part.member), i64(at), inner.tag)
				at += inside.payload
				if len(inner.arms[part.member]) == 1 do held = inner.arms[part.member][0].ct
				else if len(call.params) != 0 do return nil
			}
			if len(call.params) != 0 {
				if part.op == .Some_Box {
					if !lent do return nil
					if held.heap || held.held == "" do return nil
					inner := lab_con_load(&c, 0, 16, held)
					if !c.ok do return nil
					lab_con_store(&c, v.room, at, inner)
					lab_con_count(&c, inner, true)
				} else {
					item := part.op == .Some_Word ? prune(part.type.args[0]) : lab_result_item(part.type, part.op, part.member)
					rep, as := lab_con_kept_rep(g, item)
					if as != held do return nil
					if rep == .Pair {
						if len(call.params) != 2 do return nil
						lab_con_put(&c, v.room, at, item, 1, 0)
					} else {
						if len(call.params) != 1 do return nil
						lab_con_put(&c, v.room, at, item, 0)
					}
				}
			}
		}
		return boxed(&c, v)
	case .Ruled:
		refusal := part.refusal
		if len(call.params) != 2 || len(u.arms) != 2 || len(u.arms[0]) != 1 || len(u.arms[1]) != 1 || !u.arms[1][0].ct.heap do return nil
		if g.ir_only == nil {
			if !strings.has_prefix(refusal, "(&") || !strings.has_suffix(refusal, ")") do return nil
			refusal = refusal[2:len(refusal)-1]
		}
		if !lab_verify_name(refusal, "") do return nil
		item := part.type.args[0]
		rep, as := lab_con_kept_rep(g, item)
		if rep != .Word && !(g.ir_only != nil && rep == .Held && lab_decimal_type(item)) || as != u.arms[0][0].ct do return nil
		v := lab_con_zeros(&c, ct)
		if !c.ok do return nil
		bad := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, lab_mem_op(&c.b, .And, .I64, 1, lab_mem_const(&c.b, 0xff)), 0))
		lab_con_put(&c, v.room, layout.payload, item, 0)
		// Held payloads are copied from the incoming box, not moved.
		if rep == .Held do lab_con_words(&c, "lab_release", {0})
		done := lab_mem_op(&c.b, .Jump)
		lab_mem_land(&c.b, bad)
		if lent do lab_con_words(&c, "lab_release", {0})
		lab_mem_op(&c.b, .Write, .Void, v.room, lab_mem_const(&c.b, 1), 0, u.tag)
		lab_mem_op(&c.b, .Write, .Void, v.room, lab_entry_symbol(&c.b, refusal), i64(layout.payload), 8)
		lab_mem_land(&c.b, done)
		return boxed(&c, v)
	case .Set_Widen:
		src := lab_result_box(part.from)
		if !lent || len(call.params) != 1 || !lab_verify_name(part.convert, "") do return nil
		x := lab_con_load(&c, 0, 16, src)
		if !c.ok do return nil
		lab_con_count(&c, x, true)
		out, called := lab_con_call(&c, part.convert, {x}, ct)
		if !called do return nil
		lab_con_words(&c, "lab_release", {0})
		return boxed(&c, out)
	case .Propagate, .Widen:
		src := lab_result_box(part.from)
		source, source_known := g.lab_mem_unions[src]
		inside, fits := lab_mem_layout(g, src)
		if !lent || !source_known && part.op != .Widen || !fits do return nil
		as_it_is := part.op == .Propagate && part.convert == ""
		if !as_it_is && !lab_verify_name(part.convert, "") do return nil
		if part.op == .Widen {
			x := lab_con_load(&c, 0, 16, src)
			if !c.ok do return nil
			lab_con_count(&c, x, true)
			out, called := lab_con_call(&c, part.convert, {x}, ct)
			if !called do return nil
			return boxed(&c, out)
		}
		if len(source.arms) != 2 || len(source.arms[1]) != 1 || len(u.arms) != 2 || len(u.arms[1]) != 1 do return nil
		x := lab_con_load(&c, 0, 16 + inside.payload, source.arms[1][0].ct)
		if !c.ok do return nil
		lab_con_count(&c, x, true)
		err, called := x, x.ct == u.arms[1][0].ct
		if !as_it_is do err, called = lab_con_call(&c, part.convert, {x}, u.arms[1][0].ct)
		if !called do return nil
		v := lab_con_zeros(&c, ct)
		lab_mem_op(&c.b, .Write, .Void, v.room, lab_mem_const(&c.b, 1), 0, u.tag)
		lab_con_store(&c, v.room, layout.payload, err)
		return boxed(&c, v)
	case .Convert:
		if lab_verify_name(part.convert, "") == false do return nil
		rep, as := lab_con_kept_rep(g, part.from, true)
		if rep == .Pair && len(call.params) == 2 {
			// An option of a word, whether it's there and what it holds (lab_set_expr), made the C option the converter takes.
			room := lab_con_zeros(&c, as)
			lab_con_put(&c, room.room, 0, part.from, 1, there = 0)
			x := lab_con_settle(&c, room)
			if !c.ok do return nil
			out, called := lab_con_call(&c, part.convert, {x}, ct)
			if !called do return nil
			return boxed(&c, out)
		}
		if len(call.params) != 1 do return nil
		if rep == .Unknown || rep == .Pair || lent != (rep == .Nullable || rep == .Held || rep == .Boxed || as.heap) do return nil
		x := rep == .Held ? lab_con_load(&c, 0, 16, as) : Lab_Con_Value{ct = as, count = 1, room = -1, words = {0, 0}}
		if rep == .Boxed do x = lab_con_from_ir_owned(&c, as, rep, 0)
		if rep == .Nullable {
			room := lab_con_zeros(&c, as)
			lab_con_put(&c, room.room, 0, part.from, 0)
			x = lab_con_settle(&c, room)
		}
		if !c.ok do return nil
		// What's held is read from the box when it's passed, so the box is let go of after the call, not before: released first, it
		// can be freed with the value still to be read from it (ASan saw that in tests/run/nested_widening).
		if rep == .Held do lab_con_count(&c, x, true)
		out, called := lab_con_call(&c, part.convert, {x}, ct)
		if !called do return nil
		if rep == .Held do lab_con_words(&c, "lab_release", {0})
		return boxed(&c, out)
	}
	return nil
}

// A result with the error that's lent to it, as another type. See lab_propagate_entry.
lab_con_propagated :: proc(g: ^Gen, name: string, err, ct: ^C_Type, convert: string) -> ^Lab_Function {
	u, known := g.lab_mem_unions[ct]
	layout, ok := lab_mem_layout(g, ct)
	if !known || !ok || len(u.arms) != 2 || len(u.arms[1]) != 1 || ct.held == "" || ct.rc && ct.held_drop == "" do return nil
	c: Lab_Con
	if !lab_con_begin(&c, g, name, {err}, &lab_con_pointer) do return nil
	x := c.params[0]
	lab_con_count(&c, x, true)
	if convert != "" {
		called: bool
		if x, called = lab_con_call(&c, convert, {x}, u.arms[1][0].ct); !called do return nil
	} else if u.arms[1][0].ct != err do return nil
	v := lab_con_zeros(&c, ct)
	if !c.ok do return nil
	lab_mem_op(&c.b, .Write, .Void, v.room, lab_mem_const(&c.b, 1), 0, u.tag)
	lab_con_store(&c, v.room, layout.payload, x)
	lab_con_give_ir(&c, v, .Held)
	return lab_con_end(&c)
}

// Whether a position is out of range, having said so: see lab_check_call.
lab_con_check :: proc(c: ^Lab_Con, unfit, at: string, index, length: int) {
	outside := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Ult, .Bool, index, length))
	lab_con_zero(c)
	lab_mem_land(&c.b, outside)
	lab_con_words(c, unfit, {lab_con_location(c, at), index, length})
	lab_mem_op(&c.b, .Return, a = lab_mem_const(&c.b, 1))
}

// The same as lab_list_body.
lab_con_list :: proc(g: ^Gen, call: ^Lab_Call, list: Lab_List, placed := false) -> ^Lab_Function {
	if list.op == .Checked do return lab_con_checked(g, call, list.key, list.at)
	c: Lab_Con
	#partial switch list.op {
	case .PushNone: return lab_con_push_none(g, call, list.key, list.item)
	case .PushHeld:
		ct := lab_box_ctype(list.item)
		if !lab_con_adapter(&c, g, call) || len(c.fn.params) != 2 || c.fn.params[1] != .Obj || !lab_verify_name(list.key, "") do return nil
		v := lab_con_load(&c, 1, 16, ct)
		if !c.ok do return nil
		lab_con_count(&c, v, true)
		if _, ok := lab_con_call(&c, list.key, {{ct = &lab_con_pointer, count = 1, room = -1, words = {0, 0}}, v}, lab_box_ctype(t_void)); !ok do return nil
		lab_con_zero(&c)
		return lab_con_end(&c)
	case .SetUsed, .SetLive, .SetItem, .SetChanges:
		room, known := g.lab_table_rooms[list.key]
		if !known || !lab_con_adapter(&c, g, call) do return nil
		start := room ? 24 : 16
		if list.op == .SetChanges || list.op == .SetUsed && list.at != "" {
			if shape := g.lab_mem_shapes[tprintf("sl_%s", list.key)]; !shape.counts || shape.header != start do return nil
			changes := lab_mem_op(&c.b, .Read, .I64, 0, value = i64(start + 56), width = 8)
			if list.op == .SetChanges {
				lab_mem_op(&c.b, .Return, a = changes)
				return lab_con_end(&c)
			}
			same := lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Eq, .Bool, changes, 1))
			lab_con_panic(&c, list.at, MUTSET_CHANGED)
			lab_con_zero(&c)
			lab_mem_land(&c.b, same)
		}
		if list.op == .SetUsed {
			lab_mem_op(&c.b, .Return, a = lab_mem_op(&c.b, .Read, .I64, 0, value = i64(start + 8), width = 8))
			return lab_con_end(&c)
		}
		rep, key := lab_con_kept_rep(g, list.item)
		unit, _ := lab_mem_layout(g, lab_box_ctype(t_void))
		k, fits := lab_mem_layout(g, key)
		if rep == .Unknown || !fits || k.size == 0 || k.align > 8 do return nil
		hash_at := lab_mem_round(k.size + unit.size, 8)
		entry := lab_mem_op(&c.b, .Offset, .Obj, lab_mem_op(&c.b, .Read, .Obj, 0, value = i64(start + 24), width = 8), 1, i64(hash_at + 8))
		if list.op == .SetLive do lab_con_yes(&c, lab_mem_op(&c.b, .Ult, .Bool, lab_mem_op(&c.b, .Read, .I64, entry, value = i64(hash_at), width = 8), lab_mem_const(&c.b, min(i64)))) // SL_ENTRY_DEAD is the top bit
		else do lab_con_take(&c, entry, 0, list.item, call.result)
		return lab_con_end(&c)
	}
	layout, ok := g.lab_list_layouts[list.key]
	if !ok || !lab_con_adapter(&c, g, call) do return nil
	at := layout.room ? 24 : 16
	#partial switch list.op {
	case .Length:
		lab_mem_op(&c.b, .Return, a = lab_mem_op(&c.b, .Read, .I64, 0, value = i64(at), width = 8))
	case .Reserve:
		made := lab_con_new_list(&c, layout.owner, 0)
		lab_mem_op(&c.b, .Return, a = made)
	case .Check:
		if len(c.fn.params) != 2 || call.result != .Bool do return nil
		length := c.fn.params[0] == .Obj ? lab_mem_op(&c.b, .Read, .I64, 0, value = i64(at), width = 8) : 0
		lab_con_check(&c, "sl_index_unfit", list.at, 1, length)
	case .Items:
		if len(c.fn.params) != 1 do return nil
		lab_mem_op(&c.b, .Return, a = lab_mem_op(&c.b, .Read, .I64, 0, value = i64(at + 16), width = 8))
	case .At, .AtKnown, .Put, .PutKnown:
		// Through the address of the items, as a word, that a loop read once (see lab_read_lists_once), checked against the length read with it.
		put, checked := list.op == .Put || list.op == .PutKnown, list.op == .At || list.op == .Put
		rep, as := lab_con_kept_rep(g, list.item)
		if as != layout.item || rep != .Word || put && as.heap || len(c.fn.params) != 2 + int(put) + int(checked) do return nil
		length := 2 + int(put)
		outside: [2]int
		if checked do outside = lab_con_outside(&c, 1, length)
		layout_of, fits := lab_mem_layout(g, as)
		if !fits || layout_of.size == 0 do return nil
		items := lab_mem_op(&c.b, .Offset, .Obj, lab_mem_op(&c.b, .Const, .Obj), 0, 1)
		place := lab_mem_op(&c.b, .Offset, .Obj, items, 1, i64(lab_mem_round(layout_of.size, layout_of.align)))
		if put {
			lab_con_put(&c, place, 0, list.item, 2)
			lab_con_zero(&c)
		} else do lab_con_take(&c, place, 0, list.item, call.result)
		if !c.ok do return nil
		if checked {
			for branch in outside do lab_mem_land(&c.b, branch)
			lab_con_words(&c, "sl_index_unfit", {lab_con_location(&c, list.at), 1, length})
			lab_con_never_back(&c)
			lab_con_zero(&c)
		}
	case .Item:
		rep, as := lab_con_kept_rep(g, list.item)
		if as != layout.item || rep != .Word || len(c.fn.params) != 2 || call.lent && call.result != .Obj && call.result != .Str do return nil
		place := lab_con_item(&c, 0, i64(at), 1, as)
		if !c.ok do return nil
		lab_con_take(&c, place, 0, list.item, call.result, moves = call.lent)
	case .Index, .Exchange:
		exchange := list.op == .Exchange
		rep, as := lab_con_kept_rep(g, list.item, !exchange && g.ir_only != nil && lab_interface_option(list.item))
		// A held item, as a Decimal, a Result or an option held in a box (`string??`), comes in its box, which put copies from, and goes back
		// in a box of its own: the old one is copied out before the new one is put where it was.
		if as != layout.item || exchange && rep != .Word && rep != .Nullable && rep != .Held || len(c.fn.params) < (exchange ? 3 : 2) do return nil
		length := lab_mem_op(&c.b, .Read, .I64, 0, value = i64(at), width = 8)
		outside := lab_con_outside(&c, 1, length)
		place := lab_con_item(&c, 0, i64(at), 1, as)
		if !c.ok do return nil
		if exchange {
			if _, plain := lab_con_mask(as); rep == .Word && !plain || (call.result == .Obj || call.result == .Str) != (rep == .Nullable || rep == .Held || as.heap) do return nil
			old := lab_con_copy(&c, lab_con_load(&c, place, 0, as))
			lab_con_put(&c, place, 0, list.item, 2)
			if !c.ok do return nil
			lab_con_give_ir(&c, old, rep)
		} else {
			if call.lent && (rep != .Word || call.result != .Obj) do return nil
			lab_con_take(&c, place, 0, list.item, call.result, moves = call.lent)
		}
		for branch in outside do lab_mem_land(&c.b, branch)
		where_at := placed ? lab_con_place(&c, len(c.fn.params) - 1) : list.at != "" ? lab_con_location(&c, list.at) : lab_con_where(&c)
		lab_con_words(&c, "sl_index_unfit", {where_at, 1, length})
		lab_con_never_back(&c)
		if exchange do lab_mem_op(&c.b, .Return, a = 2)
		else do lab_con_zero(&c)
	case .Make, .Append:
		// An optional interface comes as its nullable box, which put takes.
		rep, as := lab_con_kept_rep(g, list.item, g.ir_only != nil && lab_interface_option(list.item))
		if rep == .Unknown || as != layout.item do return nil
		made, arg := 0, 1
		step := rep == .Pair ? 2 : 1
		if list.op == .Make {
			made, arg = lab_con_new_list(&c, layout.owner, lab_mem_const(&c.b, len(call.params) / step)), 0
		}
		for ; arg < len(call.params); arg += step {
			v := lab_con_zeros(&c, as)
			if !c.ok do return nil
			if rep == .Pair {
				if arg + 1 >= len(call.params) do return nil
				lab_con_put(&c, v.room, 0, list.item, arg+1, arg)
			} else do lab_con_put(&c, v.room, 0, list.item, arg)
			if c.ok && rep == .Held && (lab_interface(list.item) || lab_result_inner(list.item) || lab_json_wrapper(list.item)) do lab_con_words(&c, "lab_release", {arg})
			if !c.ok do return nil
			lab_con_push(&c, made, layout.owner, v)
		}
		lab_mem_op(&c.b, .Return, a = made)
	case: return nil
	}
	return lab_con_end(&c)
}
