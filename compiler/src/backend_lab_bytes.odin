package sloppy

import "core:hash/xxhash"
import "core:os"
import "core:slice"
import "core:strings"

// Bytes may hold invalid UTF-8. Keep it an opaque object in the IR, even
// though its C storage is a SlString.
lab_bytes :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Named && t.info == bytes_info
}

lab_mut_bytes :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Named && t.info.is_prelude && t.info.name == "MutBytes"
}

// Bytes and MutBytes builtins with checked conversions or byte bounds.
lab_bytes_checked :: proc(f: ^Fn_Info) -> bool {
	if f.library != "prelude" || f.decl.body != nil do return false
	if f.owner == bytes_info do return f.name == "new" || f.name == "slice" || f.name == "toMut"
	if f.owner != nil && f.owner.is_prelude && f.owner.name == "MutBytes" {
		switch f.name {
		case "empty", "$withCapacity", "$push2", "$push4", "$push8", "zeroed",
		     "push", "pushAll", "at", "set", "slice", "truncate": return true
		}
	}
	return false
}

// Compare bytes, including embedded zeroes, without decoding either side.
lab_bytes_equal :: proc(l: ^Lab_Lowering, e: ^Expr, v: Binary) -> (result: int, success: bool) {
	t := lab_body_type(l, v.left)
	if l.early || !lab_bytes(lab_body_type(l, v.right)) do return 0, false
	a := lab_expr(l, v.left) or_return
	b := lab_expr(l, v.right) or_return
	key := lab_record_key(t)
	call := Lab_Call{instance = "fn_bytes_equal", result = .Bool, params = slice.clone([]Lab_Kind{.Obj, .Obj}),
	                 args = slice.clone([]int{a, b}), takes = make([]bool, 2), records = slice.clone([]string{"", key, key})}
	id := lab_text_call(l, e, call)
	return v.op == .Ne ? lab_not(l, id) : id, true
}

// The representation is identical, but the verifier sees distinct types.
// Transfer one reference through the adapter. Only the prelude may read
// the backing string, which needn't be UTF-8.
lab_bytes_cast :: proc(l: ^Lab_Lowering, e, arg: ^Expr) -> (result: int, success: bool) {
	if l.early do return 0, false
	from, to := lab_body_type(l, arg), lab_body_type(l, e)
	call := Lab_Call{takes = slice.clone([]bool{true}), records = make([]string, 2)}
	if lab_bytes(to) && types_equal(from, t_string) {
		call.instance, call.records[0] = "fn_bytes_wrap", lab_record_key(to)
	} else if lab_bytes(from) && types_equal(to, t_string) && gf.emitting.f.library == "prelude" {
		call.instance, call.records[1] = "fn_bytes_raw", lab_record_key(from)
	} else do return 0, false
	id := lab_expr(l, arg) or_return
	call.result, call.params, call.args = lab_kind(to), slice.clone([]Lab_Kind{lab_kind(from)}), slice.clone([]int{id})
	return lab_text_call(l, e, call), true
}

// A file `build.files` took in, written by the compiler as `$embed(path, hash)`:
// its bytes as immortal data, read now and checked against the hash the
// checker took, so the program holds what was checked. See embedded.odin.
lab_embed :: proc(l: ^Lab_Lowering, e: ^Expr, v: Call) -> (result: int, success: bool) {
	if l.early || l.gen.ir_only == nil || len(v.args) != 2 do return 0, false
	path, path_ok := v.args[0].value.v.(String_Lit)
	want, hash_ok := v.args[1].value.v.(String_Lit)
	if !path_ok || !hash_ok || len(path.segments) != 1 || len(want.segments) != 1 || len(path.parts) != 0 || len(want.parts) != 0 do return 0, false
	to := lab_body_type(l, e)
	if !lab_bytes(to) do return 0, false
	text := ""
	if want.segments[0] != EMPTY_FILE_HASH {
		data, err := os.read_entire_file(path.segments[0], context.allocator)
		if err != nil || len(data) == 0 || tprintf("%016x", xxhash.XXH3_64(data)) != want.segments[0] do return 0, false
		text = string(data)
	}
	append(&l.literals, text)
	append(&l.literal_ops, len(l.fn.code))
	append(&l.literal_records, lab_record_key(to))
	return lab_add(l, {op = .Literal, kind = .Obj, a = len(l.literals) - 1}), true
}

// These checked externs borrow their inputs. A failed decode returns
// NULL; a successful empty decode returns an owned, non-null SlString.
lab_bytes_codec :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call) -> (result: int, success: bool) {
	f := res.f
	n := len(res.slots)
	kind := lab_kind(f.ret)
	switch f.name {
	case "sl_bytes_hex": if n != 1 || kind != .Str do return 0, false
	case "sl_bytes_base32": if n != 2 || kind != .Str do return 0, false
	case "sl_bytes_base64": if n != 3 || kind != .Str do return 0, false
	case "sl_bytes_unbase_fault": if n != 2 || kind != .I64 do return 0, false
	case "sl_bytes_unbase":
		if n != 2 || !lab_ref_option(f.ret) || !lab_bytes(f.ret.args[0]) do return 0, false
		kind = .Obj
	case: return 0, false
	}
	call := Lab_Call{instance = aprintf("fn_%s", f.name), result = kind, params = make([]Lab_Kind, n),
	                 args = make([]int, n), takes = make([]bool, n)}
	if kind == .Obj do call.records = slice.clone([]string{lab_record_key(f.ret), "", ""})
	for arg, i in res.slots {
		t := f.params[i].type
		if arg == nil || !lab_simple_type(t) || !types_equal(t, lab_body_type(l, arg)) do return 0, false
		call.params[i] = lab_kind(t)
		call.args[i] = lab_expr(l, arg) or_return
	}
	return lab_text_call(l, e, call), true
}

lab_bytes_at :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call) -> (int, bool) {
	if res.f.library != "prelude" || !res.f.has_self || res.f.decl.body != nil ||
	   res.receiver == nil || !lab_bytes(res.receiver.type) && !lab_mut_bytes(res.receiver.type) ||
	   len(res.from) != 0 || len(res.to) != 0 ||
	   len(res.slots) != 1 || res.slots[0] == nil || lab_kind(res.slots[0].type) != .I64 {
		return 0, false
	}
	return lab_bytes_read(l, e, res.receiver, res.slots[0])
}

lab_bytes_read :: proc(l: ^Lab_Lowering, e, base, index: ^Expr) -> (result: int, success: bool) {
	if lab_kind(e.type) != .I64 do return 0, false
	key := lab_record_key(base.type)
	if index == nil {
		a := lab_expr(l, base) or_return
		return lab_bytes_load(l, e, key, a), true
	}
	if l.early do append(&l.discovery, Lab_Discovery{e, -1})
	unchecked := false
	if !l.early && l.byte_run[0] != nil {
		data, data_ok := base.res.(Res_Local)
		at, at_ok := index.res.(Res_Local)
		_, data_name := base.v.(Ident)
		_, at_name := index.v.(Ident)
		unchecked = data_ok && at_ok && data_name && at_name && data.binding == l.byte_run[0] && at.binding == l.byte_run[1]
	}
	a, b: int
	if !l.early && base in gf.fc.lab_lent {
		b = lab_expr(l, index) or_return
		a = lab_expr(l, base) or_return
	} else {
		a = lab_expr(l, base) or_return
		b = lab_expr(l, index) or_return
	}
	return lab_bytes_load(l, e, key, a, b, unchecked), true
}

lab_bytes_load :: proc(l: ^Lab_Lowering, e: ^Expr, key: string, a: int, index := -1, unchecked := false) -> int {
	n := index < 0 ? 1 : 2
	unchecked := unchecked
	if index >= 0 && !unchecked && lab_checks_apart(l) {
		check := Lab_Call{instance = aprintf("%s%s_%d", LAB_BYTES_CHECK, gf.fc.name, len(l.fn.calls)), result = .Bool, no_release = true,
		                  params = slice.clone([]Lab_Kind{.Obj, .I64}), takes = make([]bool, 2), records = slice.clone([]string{"", key, ""}),
		                  args = slice.clone([]int{a, index})}
		lab_text_call(l, e, check)
		unchecked = true
	}
	call := Lab_Call{instance = "fn_bytes_length", result = .I64, params = make([]Lab_Kind, n),
	                 takes = make([]bool, n), records = make([]string, n + 1), args = make([]int, n)}
	call.params[0], call.records[1], call.args[0] = .Obj, key, a
	if index >= 0 {
		call.params[1], call.args[1] = .I64, index
		// Bytes and MutBytes have different layouts, as below.
		if unchecked do call.instance = l.gen.ir_only != nil ? aprintf("fn_bytes_byte_%s", key) : "fn_bytes_byte"
		else do call.instance = aprintf("fn_bytes_at_%s_%d", gf.fc.name, len(l.fn.calls))
	} else if l.gen.ir_only != nil {
		// Bytes and MutBytes have different checked argument layouts.
		call.instance = aprintf("fn_bytes_length_%s", key)
	}
	return lab_text_call(l, e, call)
}

// Write one byte in place, checking the index and value at the call's own
// line. Keeping the receiver borrowed lets an alias or a temporary stay live
// through the guard on the same terms as the ordinary C walk.
lab_bytes_set :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call) -> (result: int, success: bool) {
	if l.early do return 0, false
	if res.f.library != "prelude" || !res.f.has_self || res.f.decl.body != nil ||
	   res.f.owner == nil || !res.f.owner.is_prelude || res.f.owner.name != "MutBytes" ||
	   res.f.name != "set" || res.receiver == nil || !lab_mut_bytes(res.receiver.type) ||
	   len(res.from) != 0 || len(res.to) != 0 || len(res.slots) != 2 ||
	   res.slots[0] == nil || res.slots[1] == nil ||
	   lab_kind(res.slots[0].type) != .I64 || lab_kind(res.slots[1].type) != .I64 {
		return 0, false
	}
	a := lab_expr(l, res.receiver) or_return
	at := lab_expr(l, res.slots[0]) or_return
	value := lab_expr(l, res.slots[1]) or_return
	call := Lab_Call{instance = aprintf("fn_bytes_set_%s_%d", gf.fc.name, len(l.fn.calls)), result = .I64,
	                 params = slice.clone([]Lab_Kind{.Obj, .I64, .I64}), takes = make([]bool, 3),
	                 records = slice.clone([]string{"", lab_record_key(res.receiver.type), "", ""}),
	                 args = slice.clone([]int{a, at, value})}
	return lab_text_call(l, e, call), true
}

lab_bytes_bridge :: proc(out: ^strings.Builder, fn: Lab_Function, site: int, tasks: bool) -> bool {
	// As the ordinary C has it: without tasks a failed check never returns, so a loop of reads keeps no call that goes round again.
	never_back := tasks ? "" : " __builtin_unreachable();"
	name := fn.calls[site].instance
	if name == "fn_bytes_equal" {
		strings.write_string(out, "return sl_string_eq(sl_a0, sl_a1); }\n")
		return true
	}
	if name == "fn_bytes_wrap" || name == "fn_bytes_raw" {
		strings.write_string(out, "return sl_a0; }\n")
		return true
	}
	if strings.has_prefix(name, "fn_sl_bytes_") {
		sbprintf(out, "return %s(sl_a0", strings.trim_prefix(name, "fn_"))
		for i in 1..<len(fn.calls[site].params) do sbprintf(out, ", sl_a%d", i)
		strings.write_string(out, "); }\n")
		return true
	}
	if name == "fn_bytes_byte" {
		strings.write_string(out, "return (unsigned char)((SlString *)sl_a0)->bytes[sl_a1]; }\n")
		return true
	}
	if name == "fn_bytes_length" {
		strings.write_string(out, "return ((SlString *)sl_a0)->len; }\n")
		return true
	}
	if strings.has_prefix(name, "fn_bytes_set_") {
		for op in fn.code {
			if op.op != .Call || op.a != site do continue
			strings.write_string(out, "SlString *s = sl_a0; if ((uint64_t)sl_a1 >= (uint64_t)s->len) { ")
			sbprintf(out, "sl_bytes_index_unfit(%s, sl_a1, s->len);%s return 0; } ", lab_location(fn.file, op.line), never_back)
			strings.write_string(out, "if ((uint64_t)sl_a2 > 255) { ")
			sbprintf(out, "sl_byte_unfit(%s, sl_a2);%s return 0; } ", lab_location(fn.file, op.line), never_back)
			strings.write_string(out, "((char *)s->bytes)[sl_a1] = (char)sl_a2; return 0; }\n")
			return true
		}
		panic("missing MutBytes.set call site")
	}
	if !strings.has_prefix(name, "fn_bytes_at_") do return false
	// Each check has its own import. A pending task panic returns through
	// lab_invoke's guard, which releases the receiver if it was a temporary.
	for op in fn.code {
		if op.op != .Call || op.a != site do continue
		strings.write_string(out, "SlString *s = sl_a0; if ((uint64_t)sl_a1 < (uint64_t)s->len) return (unsigned char)s->bytes[sl_a1]; ")
		sbprintf(out, "sl_bytes_index_unfit(%s, sl_a1, s->len);%s return 0; }}\n", lab_location(fn.file, op.line), never_back)
		return true
	}
	panic("missing Bytes.at call site")
}
