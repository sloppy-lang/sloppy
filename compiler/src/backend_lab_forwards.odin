package sloppy

import "core:strings"

// A single prototype line: split_c selects it only for units with aliases.
LAB_FORWARD :: `#define fn_0_lab_alias(f) extern __typeof__(f) lab_call_##f __attribute__((alias(#f)))
`

Lab_Forward_Kind :: enum u8 {
	Zero_U8,  // SlUnit or uint8_t result widened to int64_t
	Zero_U32, // uint32_t result widened to int64_t: clear the upper 32 bits
}

Lab_Forward :: struct {
	symbol, target: string,
	kind: Lab_Forward_Kind,
}

// Only ordinary, committed C definitions have a target cut. In particular
// neither a removable owned entry nor a deferred lab entry qualifies.
Lab_Forwards :: struct {
	targets: map[string]struct {inst: ^Instance, cut: int},
	aliases: map[int]string,
	omit: [dynamic][2]int,
	wrappers: [dynamic]Lab_Forward,
}

lab_forward_native_supported :: proc() -> bool {
	when ODIN_OS == .Linux && ODIN_ARCH == .amd64 do return true
	return false
}

// Linux amd64 SysV passes a counted heap pointer exactly as void *, in
// either direction. Require the concrete layout too. No integer extension,
// aggregate packing or other conversion is implied by the alias.
lab_forward_type :: proc(t: ^Type, kind: Lab_Kind, key: string) -> bool {
	ct := lab_box_ctype(t)
	#partial switch kind {
	case .Obj: return ct.heap && ct.rc && key != "" && key == lab_layout_key(t, ct)
	case .Str, .Bool, .I64: return key == "" && ct.name == lab_c_type(kind)
	case: return false
	}
}

// For split function calls only. On amd64 SysV a C int32_t or uint32_t
// consumes the low 32 bits of the IR word in the same register or stack
// slot. Never read a C word as wider than declared. For sub-32-bit types,
// C may assume sign/zero extension through bit 31, even for returns.
lab_forward_slot :: proc(t: ^Type, kind: Lab_Kind, key: string, from_ir: bool) -> bool {
	if lab_forward_type(t, kind, key) do return true
	if !lab_forward_native_supported() do return false
	ct := lab_box_ctype(t)
	if kind == .Obj {
		// Enum objects are immortal, but still require the exact layout.
		return ct.heap && key != "" && lab_enum(t) && key == lab_layout_key(t, ct)
	}
	if kind != .I64 || key != "" || !(lab_number_type(t) || lab_char_type(t)) do return false
	return ct.name == "uint64_t" || from_ir && (ct.name == "int32_t" || ct.name == "uint32_t")
}

Lab_Forward_Direction :: enum {Call, Entry}

lab_forward_signature :: proc(inst: ^Instance, call: Lab_Verify_Signature, direction: Lab_Forward_Direction) -> bool {
	return lab_forward_arguments(inst, call, direction) &&
	       lab_forward_slot(inst.ret, call.result, lab_verify_key(call.records, 0), direction == .Entry)
}

lab_forward_arguments :: proc(inst: ^Instance, call: Lab_Verify_Signature, direction: Lab_Forward_Direction) -> bool {
	if len(inst.params) != len(call.params) || len(call.takes) != len(call.params) ||
	   len(call.records) != 0 && len(call.records) != len(call.params)+1 {
		return false
	}
	for t, i in inst.params {
		kind := call.params[i]
		if !lab_forward_slot(t, kind, lab_verify_key(call.records, i+1), direction == .Call) ||
		   call.takes[i] != (lab_reference(kind) && !param_borrowed(inst.f, i)) {
			return false
		}
	}
	return true
}

// In the reverse direction the definition is in lab.o, not the C file.
// Keep C's actual typed declaration and bind it to the IR symbol. This
// must never bypass the owned entry which releases lent arguments.
lab_forward_entry :: proc(g: ^Gen, inst: ^Instance, fn: ^Lab_Function, ref_option := false) -> bool {
	if s := g.lab_saving; s != nil && s.on do append(&s.forward, ref_option)
	if g.lab_split_size == 0 do return false
	sig := Lab_Verify_Signature{fn.result, fn.params[:], fn.takes[:], fn.records}
	if !lab_forward_arguments(inst, sig, .Entry) do return false
	if ref_option || inst.ret.kind == .Void {
		// An actual call frame: keep stack arguments and any parameter
		// conversions in C. Only the result representation changes here.
		if !lab_forward_native_supported() || len(inst.params) > 6 do return false
		ct := lab_box_ctype(inst.ret)
		if ref_option {
			if fn.result != .Obj || !lab_ref_option(inst.ret) || g.lab_inline_sizes[ct] != 16 ||
			   g.lab_share_tags[ct] != 1 || lab_verify_key(fn.records, 0) != lab_layout_id(ct.id) {
				return false
			}
		} else if fn.result != .I64 || ct.name != "SlUnit" || lab_verify_key(fn.records, 0) != "" do return false
		inst.lab_entry = new(Lab_Entry)
		inst.lab_entry.adapt = ref_option ? .Ref_Option : .Unit
	} else if !lab_forward_slot(inst.ret, fn.result, lab_verify_key(fn.records, 0), true) do return false
	if inst.lab_entry == nil do inst.lab_entry = new(Lab_Entry)
	e := inst.lab_entry
	e.symbol, e.result, e.params = fn.name, lab_c_type(fn.result), fn.params[:]
	return true
}

// Only the two narrow unsigned C results that widen to int64_t by a zero
// extension need a native wrapper; exact signatures keep using the C alias.
// Every parameter still has to pass the forward call type and ownership
// checks, and the six register arguments keep the wrapped call frame safe.
lab_forward_narrow :: proc(inst: ^Instance, call: ^Lab_Call) -> (kind: Lab_Forward_Kind, ok: bool) {
	if call.result != .I64 || len(inst.params) > 6 do return .Zero_U8, false
	switch lab_box_ctype(inst.ret).name {
	case "SlUnit", "uint8_t": kind = .Zero_U8
	case "uint32_t": kind = .Zero_U32
	case: return .Zero_U8, false
	}
	sig := Lab_Verify_Signature{call.result, call.params, call.takes, call.records}
	return kind, lab_verify_signature(sig) == "" && lab_forward_arguments(inst, sig, .Call)
}

// Whether lab_forward would have an alias or a wrapper stand for this call.
lab_forwards_takes :: proc(plan: ^Lab_Forwards, call: ^Lab_Call, callee: string) -> bool {
	target := plan.targets[call.instance] or_return
	inst := target.inst
	if callee != (inst.lent_name != "" ? inst.lent_name : inst.name) do return false
	if lab_forward_signature(inst, {call.result, call.params, call.takes, call.records}, .Call) do return true
	_, narrow := lab_forward_narrow(inst, call)
	return narrow && strings.has_prefix(call.symbol, "lab_call_fn_")
}

// Called only after lab_bridges has established a split. Targets are
// committed body cuts, never the optional owned wrappers of follow_c_entries.
lab_forward :: proc(plan: ^Lab_Forwards, call: ^Lab_Call, callee: string, start, end: int) {
	target, ok := plan.targets[call.instance]
	if !ok do return
	inst := target.inst
	// Use the body entry, never the wrapper which drops lent arguments or
	// supplies a caller location. The caller has already set up its context.
	name := inst.lent_name != "" ? inst.lent_name : inst.name
	if callee != name do return
	if lab_forward_signature(inst, {call.result, call.params, call.takes, call.records}, .Call) {
		plan.aliases[target.cut] = aprintf("fn_0_lab_alias(%s);\n", name)
		append(&plan.omit, [2]int{start, end})
		return
	}
	if !lab_forward_native_supported() || !strings.has_prefix(call.symbol, "lab_call_fn_") do return
	kind, narrow := lab_forward_narrow(inst, call)
	if !narrow do return
	append(&plan.wrappers, Lab_Forward{call.symbol, name, kind})
	append(&plan.omit, [2]int{start, end})
}

// Keep the original bridge text through sharing (which compares offsets
// into it). At final assembly substitute each alias in the defining unit,
// so the split cache hashes it there even if the first caller moves.
lab_write_forwards :: proc(out: ^strings.Builder, text: string, cuts: []Cut, plan: ^Lab_Forwards) {
	base := strings.builder_len(out^)
	from, next := 0, 0
	for &cut, i in cuts {
		for next < len(plan.omit) && plan.omit[next][1] <= cut.end {
			span := plan.omit[next]
			strings.write_string(out, text[from:span[0]])
			from = span[1]
			next += 1
		}
		strings.write_string(out, text[from:cut.end])
		from = cut.end
		if alias, ok := plan.aliases[i]; ok do strings.write_string(out, alias)
		cut.end = strings.builder_len(out^) - base
	}
	assert(next == len(plan.omit))
	strings.write_string(out, text[from:])
}
