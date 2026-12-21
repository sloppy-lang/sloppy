package sloppy

import "core:strings"

Lab_Field_Slot :: struct {
	offset: int,
	result: string,
}

Lab_Field_Load :: struct {
	symbol: string,
	offset: int,
	boolean: bool,
	exchange: bool,
}

Lab_Variant_Ref :: struct {
	symbol: string,
	offset: int,
	optional: bool,
	nullable_base: bool,
	raw: bool,
}

Lab_Tag_Load :: struct {
	symbol: string,
	offset: u32,
}

// A heap union or enum stores its int32 tag after SlObj and an optional root.
lab_tag_offset :: proc(ct: ^C_Type) -> int {return ct.root ? 24 : 16}

// Read that word directly; no pointer payload is touched.
lab_native_tag :: proc(g: ^Gen, call: ^Lab_Call) -> bool {
	if !strings.has_prefix(call.instance, "fn_tag_T") || !lab_forward_native_supported() || call.deferred || call.no_release || call.result != .I64 ||
	   len(call.params) != 1 || len(call.args) != 1 || call.params[0] != .Obj ||
	   len(call.takes) != 1 || call.takes[0] || len(call.records) != 2 {
		return false
	}
	shape, known := g.lab_shapes[call.instance]
	if !known || shape.op != .Tag do return false
	t := shape.type
	if !lab_union(t) && !lab_enum(t) do return false
	ct := lab_box_ctype(t)
	if !ct.heap || call.records[1] != lab_layout_id(ct.id) || call.instance != tprintf("fn_tag_%s", call.records[1]) {
		return false
	}
	append(&g.lab_tags, Lab_Tag_Load{call.symbol, u32(lab_tag_offset(ct))})
	return true
}

// A read of a counted set member already follows a tag test in the IR.
// A nullable field instead checks the inline byte before touching the
// payload. Both borrow the owner and return a separately owned reference.
lab_native_reference_read :: proc(g: ^Gen, call: ^Lab_Call) -> bool {
	if !lab_forward_native_supported() || call.deferred || call.no_release || !lab_reference(call.result) ||
	   len(call.params) != 1 || len(call.args) != 1 || call.params[0] != .Obj ||
	   len(call.takes) != 1 || call.takes[0] || len(call.records) != 2 {
		return false
	}
	if strings.has_prefix(call.instance, "fn_set_value_T") {
		part, ok := g.lab_results[call.instance]
		if !ok || part.op != .Set_Value || part.type.kind != .Set do return false
		ct := lab_box_ctype(part.type)
		if !g.lab_pointer_sets[ct] || ct.held == "" || call.records[1] != lab_record_key(part.type) ||
		   part.member < 0 || part.member >= len(type_members(part.type)) {
			return false
		}
		item := lab_result_members(part.type)[part.member]
		if !lab_forward_type(item, call.result, call.records[0]) || lab_box_ctype(item).drop != "" do return false
		append(&g.lab_variant_refs, Lab_Variant_Ref{symbol = call.symbol, offset = 24})
		return true
	}
	if strings.has_prefix(call.instance, "fn_lift_field_T") {
		if call.result != .Obj do return false
		shape, known := g.lab_shapes[call.instance]
		if !known || shape.op != .LiftField || !lab_ref_option(shape.type) do return false
		base := prune(shape.type.args[0])
		if base.kind != .Named || base.info.kind != .Record || !lab_heap_record(base) || c_struct_of(base) != nil ||
		   len(base.args) != len(base.info.params) || call.records[1] != lab_record_key(shape.type) ||
		   shape.index < 0 || shape.index >= len(base.info.fields) {
			return false
		}
		owner := lab_record_key(base)
		if !lab_forward_type(base, .Obj, owner) do return false
		field := base.info.fields[shape.index]
		slot, ok := g.lab_slots[{owner, lab_member(field.name)}]
		if !ok do return false
		ft := subst(field.type, base.info.params, base.args)
		if slot.result == "word_union" {
			if slot.offset > 0x7fff_ffff-8 || !lab_ref_option(ft) || lab_record_key(ft) != call.records[0] ||
			   !lab_ref_option_slot(g, ft, lab_box_ctype(ft)) {
				return false
			}
			append(&g.lab_variant_refs, Lab_Variant_Ref{symbol = call.symbol, offset = slot.offset+8, optional = true, nullable_base = true})
			return true
		}
		if slot.result == "obj" || slot.result == "str" {
			ct := lab_box_ctype(ft)
			result := option_of(ft)
			if !ct.heap || ct.drop != "" || !lab_ref_option(result) || call.records[0] != lab_record_key(result) {
				return false
			}
			if !ct.rc && !lab_enum(ft) do return false
			append(&g.lab_variant_refs, Lab_Variant_Ref{symbol = call.symbol, offset = slot.offset, nullable_base = true, raw = !ct.rc})
			return true
		}
		return false
	}
	if !strings.has_prefix(call.instance, "fn_option_field_T") || call.result != .Obj do return false
	shape, known := g.lab_shapes[call.instance]
	if !known || shape.op != .OptionField do return false
	base, owner := shape.type, call.records[1]
	if !lab_heap_record(base) || c_struct_of(base) != nil || !lab_forward_type(base, .Obj, owner) ||
	   shape.index < 0 || shape.index >= len(base.info.fields) {
		return false
	}
	field := base.info.fields[shape.index]
	slot, ok := g.lab_slots[{owner, lab_member(field.name)}]
	if !ok || slot.result != "word_union" || slot.offset > 0x7fff_ffff-8 do return false
	t := subst(field.type, base.info.params, base.args)
	if !lab_ref_option_slot(g, t, lab_box_ctype(t)) || lab_record_key(t) != call.records[0] do return false
	append(&g.lab_variant_refs, Lab_Variant_Ref{symbol = call.symbol, offset = slot.offset+8, optional = true})
	return true
}

// The typed adapter already assumes this arm is active. Only replace a
// plain word projection, never a boxed result or a nullable payload.
lab_native_variant_read :: proc(g: ^Gen, call: ^Lab_Call) -> bool {
	if !strings.has_prefix(call.instance, "fn_variant_field_") || call.deferred || call.no_release ||
	   len(call.params) != 1 || len(call.args) != 1 || call.params[0] != .Obj ||
	   len(call.takes) != 1 || call.takes[0] || len(call.records) != 2 {
		return false
	}
	shape, known := g.lab_shapes[call.instance]
	if !known || shape.op != .VariantField do return false
	base := shape.type
	if base.kind != .Variant || !lab_union(base) || !lab_forward_type(base, .Obj, call.records[1]) do return false
	ct := lab_box_ctype(base)
	arms := g.lab_variant_slots[ct]
	if base.variant < 0 || base.variant >= len(arms) do return false
	arm := arms[base.variant]
	if shape.index < 0 || shape.index >= len(arm) do return false
	field := arm[shape.index]
	if !lab_slot_word(field.ct) || field.ct != lab_box_ctype(field.type) ||
	   !lab_forward_type(field.type, call.result, call.records[0]) {
		return false
	}
	// This field itself requires 8-byte alignment. Start after SlObj,
	// optional root, int32_t tag and padding, then follow declaration order.
	at := 24
	if ct.root do at += 8
	for prev in arm[:shape.index] {
		switch {
		case lab_slot_word(prev.ct): at = ((at+7) &~ 7) + 8
		case g.lab_word_unions[prev.ct]: at = ((at+7) &~ 7) + 16
		case prev.ct.name == "bool": at += 1
		case: return false
		}
	}
	at = (at+7) &~ 7
	if at > 0x7fff_ffff do return false
	#partial switch call.result {
	case .I64:
		append(&g.lab_loads, Lab_Field_Load{call.symbol, at, false, false})
	case .Obj, .Str:
		if !field.ct.heap || !field.ct.rc || !(lab_heap_record(field.type) || lab_union(field.type) || field.ct.name == "SlString *") do return false
		append(&g.lab_variant_refs, Lab_Variant_Ref{symbol = call.symbol, offset = at})
	case: return false
	}
	return true
}

// The typed projection copies a plain double's bits into an integer result.
// Do not advertise this slot as i64 to normal getters, exchanges or makers.
lab_native_double_read :: proc(g: ^Gen, call: ^Lab_Call) -> bool {
	if !strings.has_prefix(call.instance, "fn_option_field_") || call.deferred || call.no_release ||
	   call.result != .I64 || len(call.params) != 1 || len(call.args) != 1 || call.params[0] != .Obj ||
	   len(call.takes) != 1 || call.takes[0] || len(call.records) != 2 || call.records[0] != "" {
		return false
	}
	shape, known := g.lab_shapes[call.instance]
	if !known || shape.op != .OptionField do return false
	base, owner := shape.type, call.records[1]
	if !lab_heap_record(base) || c_struct_of(base) != nil || !lab_forward_type(base, .Obj, owner) ||
	   shape.index < 0 || shape.index >= len(base.info.fields) {
		return false
	}
	field := base.info.fields[shape.index]
	slot, ok := g.lab_slots[{owner, lab_member(field.name)}]
	if !ok || slot.result != "double" || !lab_float_type(subst(field.type, base.info.params, base.args)) {
		return false
	}
	append(&g.lab_loads, Lab_Field_Load{call.symbol, slot.offset, false, false})
	return true
}

// A plain mutable slot takes the new value and returns the old one. The
// caller still owns the receiver and releases the displaced reference.
// Keep conversions (including inline nullable payloads) in typed C.
lab_native_exchange :: proc(g: ^Gen, call: ^Lab_Call) -> bool {
	if !strings.has_prefix(call.instance, "fn_exchange_") || call.deferred || call.no_release ||
	   len(call.params) != 2 || len(call.takes) != 2 || len(call.records) != 3 ||
	   call.params[0] != .Obj || call.takes[0] || call.params[1] != call.result ||
	   call.takes[1] != lab_reference(call.result) || call.records[0] != call.records[2] {
		return false
	}
	shape, known := g.lab_shapes[call.instance]
	if !known || shape.op != .Exchange do return false
	owner := call.records[1]
	if !lab_forward_type(shape.type, .Obj, owner) do return false
	field := shape.type.info.fields[shape.index]
	slot, ok := g.lab_slots[{owner, lab_member(field.name)}]
	if !ok || !field.is_var do return false
	t := subst(field.type, shape.type.info.params, shape.type.args)
	if slot.result == "double" {
		// A whole word either way: the setter exchanges a double's bits.
		if call.result != .I64 || !lab_float_type(t) do return false
		append(&g.lab_loads, Lab_Field_Load{call.symbol, slot.offset, false, true})
		return true
	}
	if slot.result != lab_kind_names[call.result] do return false
	if lab_ref_option(t) || lab_wrapped_option(t) != nil || !lab_forward_type(t, call.result, call.records[0]) {
		return false
	}
	append(&g.lab_loads, Lab_Field_Load{call.symbol, slot.offset, slot.result == "bool", true})
	return true
}

lab_slot_word :: proc(f: ^C_Type) -> bool {
	return f.heap || f.name == "int64_t" || f.name == "double" || f.name == "uint64_t"
}

// define_record supplies the actual, substituted C fields of an ordinary
// record. Stop at the first unknown size or alignment; later fields
// need the C compiler. Never infer a layout from a use or a constructor.
lab_record_slots :: proc(g: ^Gen, ct: ^C_Type, t: ^Type, fields: []^C_Type) {
	owner := lab_layout_id(ct.id)
	at := 16 // SlObj
	if ct.root do at += 8 // ROOT_AT: size_t sl_root
	for f, i in fields {
		size, alignment := 8, 8
		result: string
		switch {
		case f.heap: result = f.name == "SlString *" ? "str" : "obj"
		case f.name == "int64_t": result = "i64"
		case f.name == "double": result = "double" // constructor bit copy, not an IR getter kind
		case f.name == "bool": size, alignment, result = 1, 1, "bool"
		case f.name == "SlUnit": size, alignment, result = 1, 1, "unit"
		case lab_slot_word(f): // layout only
		case g.lab_word_unions[f]: size, result = 16, "word_union"
		case: return
		}
		at = (at + alignment-1) &~ (alignment-1)
		if at > 0x7fff_ffff do return
		if result != "" do g.lab_slots[{owner, lab_member(t.info.fields[i].name)}] = {at, result}
		at += size
	}
}

// Check the Linux x86-64 ABI under the program's actual headers, including
// any packing pragma that could move a word after a bool.
LAB_FIELD_ABI :: `_Static_assert(sizeof(SlObj) == 16 && sizeof(bool) == 1 && sizeof(SlUnit) == 1 && sizeof(void *) == 8 && sizeof(size_t) == 8 &&
               _Alignof(SlObj) == 8 && sizeof(double) == 8 && _Alignof(double) == 8 &&
               _Alignof(int64_t) == 8 && _Alignof(void *) == 8 &&
               sizeof(struct { SlObj h; bool b; int64_t i; bool c; void *p; }) == 48, "lab field layout");
`

// define_by_value_union writes a byte tag, then a union of structs. If
// each nonempty variant holds one word, the payload starts at 8 and the
// whole field takes 16 bytes. Only step past these, never load one.
lab_word_union :: proc(slots: [][]Slot) -> bool {
	payload := false
	for s in slots {
		if len(s) == 0 do continue
		if len(s) != 1 || !lab_slot_word(s[0].ct) do return false
		payload = true
	}
	return payload
}
