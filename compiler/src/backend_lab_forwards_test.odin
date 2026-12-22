#+build linux, amd64
package sloppy

import "core:os"
import "core:strings"
import "core:testing"

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_type_facts_follow_split :: proc(t: ^testing.T) {
	old, early, layout, apart := lab_enabled, lab_early, c_layout, positions_apart
	defer lab_enabled, lab_early, c_layout, positions_apart = old, early, layout, apart
	size, set := os.lookup_env("SLOPPY_SPLIT_BYTES", context.allocator)
	defer {
		if set do os.set_env("SLOPPY_SPLIT_BYTES", size)
		else do os.unset_env("SLOPPY_SPLIT_BYTES")
	}
	lab_enabled, lab_early, positions_apart = true, true, true
	file := new(Source_File)
	file.path, file.internal = "facts.slop", true
	file.text = `
fn apply(f: fn(int): int): int { return f(3) }
fn main() {
  let n = debug(42)
  print(debug(apply(i => n.length + i)))
  print(debug($isType<int, int>()))
  print(debug($isType<int, string>()))
  print($ruleCode<int>())
  print($ruleMessage<int>())
}
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	os.set_env("SLOPPY_SPLIT_BYTES", "1000000")
	one := generate_c(file, .Program)
	before, _, _ := lab_module()
	ir := lab_json(before)
	testing.expect(t, strings.contains(one, "_f___isType(void) {"))
	os.set_env("SLOPPY_SPLIT_BYTES", "1")
	split := generate_c(file, .Program)
	after, _, _ := lab_module()
	testing.expect(t, ir == lab_json(after))
	facts: [2]int
	strings_seen := 0
	for m in lab_makers() {
		if m.kind == .StaticBool do facts[m.count] += 1
		if m.kind == .StaticAddress && strings.contains(m.symbol, "_f___rule") do strings_seen += 1
	}
	testing.expect(t, facts == [2]int{1,1} && strings_seen == 2)
	testing.expect(t, !strings.contains(split, "_f___isType(void) {"))
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_forwards_follow_definitions :: proc(t: ^testing.T) {
	old, early, layout := lab_enabled, lab_early, c_layout
	defer lab_enabled, lab_early, c_layout = old, early, layout
	size, set := os.lookup_env("SLOPPY_SPLIT_BYTES", context.allocator)
	defer {
		if set do os.set_env("SLOPPY_SPLIT_BYTES", size)
		else do os.unset_env("SLOPPY_SPLIT_BYTES")
	}
	lab_enabled, lab_early = true, true
	file := new(Source_File)
	file.path, file.text = "calls.slop", `
fn keep(s: string): List<string> {
  let out: MutList<string> = MutList.empty()
  out.push(s.trim())
  return out.freeze()
}
fn ints(i: int): List<int> {
  let out: MutList<int> = MutList.empty()
  out.push(i)
  return out.freeze()
}
fn main() {
  print(keep(" hi ").join(""))
  print(debug(ints(3)[0]))
}
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	os.set_env("SLOPPY_SPLIT_BYTES", "1000000")
	one := generate_c(file, .Program)
	before, _, _ := lab_module()
	ir := lab_json(before)
	testing.expect(t, !strings.contains(one, "fn_0_lab_alias"))
	testing.expect_value(t, len(lab_forwards()), 0)
	os.set_env("SLOPPY_SPLIT_BYTES", "1")
	source := generate_c(file, .Program)
	after, _, _ := lab_module()
	testing.expect(t, ir == lab_json(after))
	wrappers: map[string]Lab_Forward
	for f in lab_forwards() do wrappers[f.symbol] = f
	builtins: map[string]Lab_Maker
	for m in lab_makers() do if m.kind == .ListBuiltin do builtins[m.symbol] = m
	parts := split_c(source, 7)
	made: map[string]bool // the built-ins that are IR themselves
	for f in parts.lab_memory do made[f.name] = true
	seen: map[string]bool
	for f in after.functions {
		for call in f.calls {
			name := strings.trim_prefix(call.symbol, "lab_call_")
			if name == call.symbol do continue
			if strings.has_suffix(name, "_f_push_lent") {
				// SlUnit is widened to a full word by a native zero-extending frame.
				f, wrapped := wrappers[call.symbol]
				testing.expect(t, wrapped)
				if wrapped do testing.expect_value(t, f.kind, .Zero_U8)
				testing.expect_value(t, f.target, name)
				testing.expect(t, !strings.contains(source, tprintf("int64_t %s(", call.symbol)))
				if m, native := builtins[name]; native {
					testing.expect(t, m.entry == "fn_0_list_push_unit" && m.alias == "" && m.drop == "")
					seen["native push"] = true
					continue
				}
				if made[name] {
					seen["push"] = true
					continue
				}
				kept := false
				for _, i in parts.files {
					text := part_text(parts, i)
					for line in strings.split_lines_iterator(&text) {
						if strings.contains(line, tprintf("SlUnit %s(", name)) && strings.has_suffix(line, ") {") do kept = true
					}
				}
				testing.expect(t, kept)
				seen["push"] = true
				continue
			}
			if !strings.has_suffix(name, "_f_freeze") && !strings.has_suffix(name, "_f___asciiTrim_lent") do continue
			testing.expect(t, !strings.contains(source, tprintf("%s(", call.symbol)))
			if m, native := builtins[name]; native {
				testing.expect(t, call.takes[0] && m.entry == "fn_0_list_freeze" && m.alias == call.symbol && m.drop != "")
				testing.expect(t, !strings.contains(source, tprintf("fn_0_lab_alias(%s);", name)))
				seen["native freeze"] = true
				continue
			}
			if to, renamed := lab_renamed()[call.symbol]; renamed {
				testing.expect(t, to == name && made[name] && !strings.contains(source, tprintf("fn_0_lab_alias(%s);", name)))
				seen[call.takes[0] ? "owned" : "borrowed"] = true
				continue
			}
			for _, i in parts.files {
				text := part_text(parts, i)
				if !strings.contains(text, tprintf("fn_0_lab_alias(%s);", name)) do continue
				testing.expect(t, strings.contains(text, LAB_FORWARD))
				definition := false
				for line in strings.split_lines_iterator(&text) {
					if strings.contains(line, tprintf(" %s(", name)) && strings.has_suffix(line, ") {") do definition = true
				}
				testing.expect(t, definition)
				seen[call.takes[0] ? "owned" : "borrowed"] = true
			}
		}
	}
	for k in ([]string{"push", "owned", "borrowed", "native push", "native freeze"}) do testing.expectf(t, seen[k], "missing %s", k)
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_forwarders_widen_and_alias_char_calls :: proc(t: ^testing.T) {
	old, early := lab_enabled, lab_early
	defer lab_enabled, lab_early = old, early
	old_size, set := os.lookup_env("SLOPPY_SPLIT_BYTES", context.allocator)
	defer {
		if set do os.set_env("SLOPPY_SPLIT_BYTES", old_size)
		else do os.unset_env("SLOPPY_SPLIT_BYTES")
	}
	lab_enabled, lab_early = true, true
	os.set_env("SLOPPY_SPLIT_BYTES", "1")
	file := new(Source_File)
	file.path, file.text = "narrow.slop", `
fn up(s: string): Char { return s.charAt(0).upper() }
fn main() { print("${up("a")}") }
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	source := generate_c(file, .Program)
	module, _, _ := lab_module()
	wrappers: map[string]Lab_Forward
	for f in lab_forwards() do wrappers[f.symbol] = f
	seen: map[string]bool
	for f in module.functions {
		for call in f.calls {
			if strings.has_suffix(call.symbol, "_f_code") {
				// int64_t C return with a uint32_t Char parameter: direct alias.
				testing.expect(t, call.symbol not_in wrappers)
				testing.expect(t, !strings.contains(source, tprintf("int64_t %s(", call.symbol)))
				testing.expect(t, strings.contains(source, tprintf("fn_0_lab_alias(%s);\n", strings.trim_prefix(call.symbol, "lab_call_"))))
				seen["code"] = true
			}
			if strings.has_suffix(call.symbol, "_f___unicodeCase") {
				// uint32_t C return widened to int64_t, Char argument narrowed.
				f, wrapped := wrappers[call.symbol]
				testing.expect(t, wrapped)
				if wrapped do testing.expect_value(t, f.kind, .Zero_U32)
				testing.expect(t, !strings.contains(source, tprintf("int64_t %s(", call.symbol)))
				seen["unicodeCase"] = true
			}
		}
	}
	for k in ([]string{"code", "unicodeCase"}) do testing.expectf(t, seen[k], "missing %s", k)
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_forwarders_alias_heap_enum_layouts :: proc(t: ^testing.T) {
	old, early, layout := lab_enabled, lab_early, c_layout
	defer lab_enabled, lab_early, c_layout = old, early, layout
	old_size, set := os.lookup_env("SLOPPY_SPLIT_BYTES", context.allocator)
	defer {
		if set do os.set_env("SLOPPY_SPLIT_BYTES", old_size)
		else do os.unset_env("SLOPPY_SPLIT_BYTES")
	}
	lab_enabled, lab_early = true, true
	os.set_env("SLOPPY_SPLIT_BYTES", "1")
	file := new(Source_File)
	file.path, file.text = "modes.slop", `
import std/collections { Set }
type Mode = | Fast | Slow
fn has(xs: Set<Mode>, m: Mode): bool { return xs.has(m) }
fn main() { print("${has(Set.empty<Mode>(), .Fast)}") }
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	source := generate_c(file, .Program)
	module, _, _ := lab_module()
	wrappers: map[string]Lab_Forward
	for f in lab_forwards() do wrappers[f.symbol] = f
	seen: bool
	for f in module.functions {
		for call in f.calls {
			if !strings.has_suffix(call.symbol, "_f_has_lent") do continue
			mode := named_type(c.root.types["Mode"], nil)
			borrowed := Fn_Info{borrow_state = .Done, borrows = []bool{true}}
			inst := Instance{f = &borrowed, ret = mode, params = []^Type{mode}}
			key := call.records[2]
			sig := Lab_Verify_Signature{.Obj, []Lab_Kind{.Obj}, []bool{false}, []string{key, key}}
			testing.expect(t, lab_forward_signature(&inst, sig, .Call))
			testing.expect(t, lab_forward_signature(&inst, sig, .Entry))
			sig.takes[0] = true
			testing.expect(t, !lab_forward_signature(&inst, sig, .Call))
			sig.takes[0] = false
			sig.records[1] = call.records[1]
			testing.expect(t, !lab_forward_signature(&inst, sig, .Entry))
			testing.expect(t, call.symbol not_in wrappers)
			testing.expect(t, !strings.contains(source, tprintf("bool %s(", call.symbol)))
			seen = true
		}
	}
	testing.expect(t, seen)
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_narrow_forwarders_guard_signature_and_records :: proc(t: ^testing.T) {
	old, early, layout := lab_enabled, lab_early, c_layout
	defer lab_enabled, lab_early, c_layout = old, early, layout
	lab_enabled, lab_early = true, true
	file := new(Source_File)
	file.path, file.text = "types.slop", "fn main() {}"
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	generate_c(file, .Program)

	fn := Fn_Info{borrow_state = .Done}
	inst := Instance{f = &fn, ret = t_void}
	call := Lab_Call{result = .I64}
	kind, ok := lab_forward_narrow(&inst, &call)
	testing.expect(t, ok && kind == .Zero_U8)
	inst.ret = t_char
	kind, ok = lab_forward_narrow(&inst, &call)
	testing.expect(t, ok && kind == .Zero_U32)
	inst.ret = t_int
	_, ok = lab_forward_narrow(&inst, &call)
	testing.expect(t, !ok)

	// A uint32_t Char parameter narrows from the IR word at the same ABI slot.
	inst = Instance{f = &fn, ret = t_void, params = []^Type{t_char}}
	call = Lab_Call{result = .I64, params = []Lab_Kind{.I64}, takes = []bool{false}}
	kind, ok = lab_forward_narrow(&inst, &call)
	testing.expect(t, ok && kind == .Zero_U8)

	// A double parameter needs its bits in an XMM register, not this frame.
	inst = Instance{f = &fn, ret = t_void, params = []^Type{t_float}}
	_, ok = lab_forward_narrow(&inst, &call)
	testing.expect(t, !ok)

	// The forward-only width relaxation must not bind C callers to IR symbols.
	inst = Instance{f = &fn, ret = t_int, params = []^Type{t_char}}
	sig := Lab_Verify_Signature{call.result, call.params, call.takes, call.records}
	testing.expect(t, lab_forward_signature(&inst, sig, .Call))
	testing.expect(t, !lab_forward_signature(&inst, sig, .Entry))
	inst = Instance{f = &fn, ret = t_char}
	testing.expect(t, lab_forward_signature(&inst, {result = .I64}, .Entry))
	testing.expect(t, !lab_forward_signature(&inst, {result = .I64}, .Call))

	for name in ([]string{"i8", "u8", "i16", "u16", "i32", "u32", "u64", "f32"}) {
		n := c.prims[name]
		p := n.prim
		testing.expect_value(t, lab_forward_slot(n, .I64, "", true), p == .I32 || p == .U32 || p == .U64)
		testing.expect_value(t, lab_forward_slot(n, .I64, "", false), p == .U64)
		testing.expect(t, !lab_forward_slot(n, .I64, "T1", true))
		inst = Instance{f = &fn, ret = n}
		kind, ok = lab_forward_narrow(&inst, &Lab_Call{result = .I64})
		testing.expect_value(t, ok, p == .U8 || p == .U32)
		if ok do testing.expect_value(t, kind, p == .U8 ? Lab_Forward_Kind.Zero_U8 : Lab_Forward_Kind.Zero_U32)
	}

	// A borrowed string must arrive as a borrowed IR reference.
	borrowed := Fn_Info{borrow_state = .Done, borrows = []bool{true}}
	inst = Instance{f = &borrowed, ret = t_void, params = []^Type{t_string}}
	call = Lab_Call{result = .I64, params = []Lab_Kind{.Str}, takes = []bool{true}}
	_, ok = lab_forward_narrow(&inst, &call)
	testing.expect(t, !ok)
	call.takes[0] = false
	_, ok = lab_forward_narrow(&inst, &call)
	testing.expect(t, ok)

	// Records must be absent for scalar keys and the return key must be empty.
	call.records = []string{"T1"}
	_, ok = lab_forward_narrow(&inst, &call)
	testing.expect(t, !ok)
	call.records = []string{"", "T1"}
	_, ok = lab_forward_narrow(&inst, &call)
	testing.expect(t, !ok)

	// A framed call can't receive more than the six register arguments.
	params := make([]^Type, 7)
	args := make([]Lab_Kind, 7)
	takes := make([]bool, 7)
	for i in 0 ..< 7 do params[i], args[i] = t_int, .I64
	inst = Instance{f = &fn, ret = t_void, params = params}
	call = Lab_Call{result = .I64, params = args, takes = takes}
	_, ok = lab_forward_narrow(&inst, &call)
	testing.expect(t, !ok)
}

@(test)
lab_callback_writer_emits_wide_frames :: proc(t: ^testing.T) {
	entries := [?]Lab_Callback_Entry{
		{name = "wide_entry", target = "fn_wide", count = 2, args = 5, offsets = {0 = 24, 1 = 32}},
		{name = "wide_unit", target = "fn_unit", count = 2, args = 6, offsets = {0 = -24, 1 = 32}, unit = true},
	}
	obj := lab_adapter_object(nil, nil, nil, callbacks = entries[:])
	testing.expect(t, obj != nil)
	if obj == nil do return
	text := string(obj)
	for name in ([]string{"wide_entry", "wide_unit", "fn_wide", "fn_unit"}) {
		testing.expectf(t, strings.contains(text, tprintf("%s\x00", name)), "missing %s", name)
	}
	// Wide count 2 + 5 args has one stack argument: sub 8, call, add 8.
	testing.expect(t, strings.contains(text, "\x48\x83\xec\x08"))
	testing.expect(t, strings.contains(text, "\x48\x83\xc4\x08"))
	// Wide unit count 2 + 6 args has two stack arguments: frame 24, narrow al.
	testing.expect(t, strings.contains(text, "\x48\x83\xec\x18"))
	testing.expect(t, strings.contains(text, "\x0f\xb6\x7f\x18")) // movzbl 24(%rdi), %edi
	testing.expect(t, strings.contains(text, "\x0f\xb6\xc0"))
}

@(test)
lab_callback_writer_emits_narrow_forward_frames :: proc(t: ^testing.T) {
	entries := [?]Lab_Callback_Entry{
		{name = "lab_call_fn_byte", target = "fn_byte", unit = true},
		{name = "lab_call_fn_u32", target = "fn_u32", u32 = true},
		{name = "captured", target = "lambda", unit = true, count = 1, offsets = {0 = 24}},
	}
	obj := lab_adapter_object(nil, nil, nil, callbacks = entries[:])
	testing.expect(t, obj != nil)
	if obj == nil do return
	text := string(obj)
	for name in ([]string{"lab_call_fn_byte", "lab_call_fn_u32", "fn_byte", "fn_u32"}) {
		testing.expectf(t, strings.contains(text, tprintf("%s\x00", name)), "missing %s", name)
	}
	testing.expect(t, strings.contains(text, "\x50\xe8")) // push; call
	testing.expect(t, strings.contains(text, "\x59\x0f\xb6\xc0\xc3")) // pop; movzbl; ret
	testing.expect(t, strings.contains(text, "\x59\x89\xc0\xc3")) // pop; mov eax, eax; ret
	testing.expect(t, strings.contains(text, "\x02\x01\x0e\x10\x46\x0e\x08")) // frame unwind
	testing.expect(t, strings.contains(text, "\x02\x05\x0e\x10\x46\x0e\x08")) // load before push
}
