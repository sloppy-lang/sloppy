#+build !wasi
#+feature dynamic-literals
package sloppy

import "core:os"
import "core:strings"
import "core:testing"

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_lifted_set_field_needs_each_record :: proc(t: ^testing.T) {
	old, early, layout := lab_enabled, lab_early, c_layout
	defer lab_enabled, lab_early, c_layout = old, early, layout
	size, set := os.lookup_env("SLOPPY_SPLIT_BYTES", context.allocator)
	defer {
		if set do os.set_env("SLOPPY_SPLIT_BYTES", size)
		else do os.unset_env("SLOPPY_SPLIT_BYTES")
	}
	os.set_env("SLOPPY_SPLIT_BYTES", "1")
	lab_enabled, lab_early = true, true
	file := new(Source_File)
	file.path, file.text = "lift.slop", `
type Cat = { name: string }
type Dog = { name: string }
fn either(cat: bool): (Cat | Dog)? {
  if cat { return Cat { name: "c" } }
  return Dog { name: "d" }
}
fn main() { print(either(true)?.name ?? "-") }
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	text := generate_c(file, .Program)
	s := split_c(text, 32)
	for _, i in s.files {
		part := part_text(s, i)
		if !strings.contains(part, "s.as.sl_m0->f_name") do continue
		testing.expect(t, strings.contains(part, "s.as.sl_m1->f_name"))
		testing.expect_value(t, strings.count(part, "SlString * f_name;"), 2)
		return
	}
	testing.expect(t, false, "missing lifted set field")
}

@(test)
lab_fields_require_known_prefix_and_matching_result :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	gen: Gen
	owner := C_Type{id = 7, root = true}
	info := Named_Info{fields = {{name = "a"}, {name = "b"}, {name = "c"}, {name = "d"}, {name = "e"}}}
	flag := C_Type{name = "bool"}
	word := C_Type{name = "int64_t"}
	unknown := C_Type{name = "SlDecimal"}
	lab_record_slots(&gen, &owner, &Type{info = &info}, {&flag, &word, &word, &unknown, &word})
	fn := Lab_Function{fields = {
		{owner = "T7", member = "f_b", result = .I64},
		{owner = "T7", member = "f_a", result = .Bool},
		{owner = "T7", member = "f_c", result = .Obj},
		{owner = "T7", member = "f_e", result = .I64},
	}}
	written: map[string]bool
	reached := 0
	lab_getters(&gen, fn, &gen.funcs, &written, &reached)
	testing.expect_value(t, len(gen.lab_loads), 2)
	if len(gen.lab_loads) != 2 do return
	testing.expect_value(t, gen.lab_loads[0], Lab_Field_Load{"lab_field_T7_f_b", 32, false, false})
	testing.expect_value(t, gen.lab_loads[1], Lab_Field_Load{"lab_field_T7_f_a", 24, true, false})
	text := strings.to_string(gen.funcs)
	testing.expect(t, strings.contains(text, "lab_field_T7_f_c("))
	testing.expect(t, strings.contains(text, "lab_field_T7_f_e("))
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_variant_reads_keep_owned_results_and_typed_options :: proc(t: ^testing.T) {
	old, early, layout := lab_enabled, lab_early, c_layout
	defer lab_enabled, lab_early, c_layout = old, early, layout
	size, set := os.lookup_env("SLOPPY_SPLIT_BYTES", context.allocator)
	defer {
		if set do os.set_env("SLOPPY_SPLIT_BYTES", size)
		else do os.unset_env("SLOPPY_SPLIT_BYTES")
	}
	lab_enabled, lab_early = true, false
	file := new(Source_File)
	file.path, file.text = "variants.slop", `
type Choice = | Words(bool, string?, string, int) | Other(string)
fn read(c: Choice): string {
  return match c {
    .Words(_, opt, text, n) => if n == 0 { opt ?? text } else { text }
    .Other(s) => s
  }
}
fn main() {
  print(read(.Words(true, None, "ok", 0)))
  print(read(.Other("small")))
}
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	os.set_env("SLOPPY_SPLIT_BYTES", "10000000")
	one := generate_c(file, .Program)
	before, _, _ := lab_module()
	ir := lab_json(before)
	os.set_env("SLOPPY_SPLIT_BYTES", "1")
	split := generate_c(file, .Program)
	after, _, _ := lab_module()
	testing.expect_value(t, lab_verify(after), "")
	testing.expect(t, ir == lab_json(after))
	testing.expect_value(t, strings.count(one, "lab_call_fn_variant_field_"), 4)
	testing.expect_value(t, strings.count(split, "lab_call_fn_variant_field_"), 1)
	testing.expect(t, strings.contains(split, "if (v.tag) return NULL; sl_retain(v.as.v_f_Some.sl_p0)"))
	// The short arm must still allocate room for Words. Its own slot
	// begins at +24, not the following word used by the first option.
	variants := 0
	for m in lab_makers() {
		if m.kind != .Variant do continue
		variants += 1
		testing.expect(t, m.size == 64 && strings.contains(one, m.symbol) && !strings.contains(split, m.symbol))
		if m.tag == 0 {
			testing.expect(t, m.options == 2 && m.count == 4)
			for off, i in ([4]i16{-24,32,48,56}) do testing.expect_value(t, m.offsets[i], off)
		} else {
			testing.expect(t, m.tag == 1 && m.options == 0 && m.offsets[0] == 24 && m.entry == "fn_0_variant_word")
		}
	}
	testing.expect_value(t, variants, 2)
	when ODIN_OS == .Linux && ODIN_ARCH == .amd64 {
		// Both arms start at +24. Skip the flag, padding and 16-byte
		// option in Words. Only the pointer loads tail-call the retain.
		fields := string(lab_field_object())
		testing.expect(t, strings.contains(fields, "\x48\x8b\x7f\x18\xe9"))
		testing.expect(t, strings.contains(fields, "\x48\x8b\x7f\x30\xe9"))
		testing.expect(t, strings.contains(fields, "\x48\x8b\x47\x38\xc3"))
		testing.expect(t, strings.contains(fields, "lab_ref_get_obj\x00"))
	}
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_updates_copy_only_untouched_references :: proc(t: ^testing.T) {
	old, early, layout := lab_enabled, lab_early, c_layout
	defer lab_enabled, lab_early, c_layout = old, early, layout
	size, set := os.lookup_env("SLOPPY_SPLIT_BYTES", context.allocator)
	defer {
		if set do os.set_env("SLOPPY_SPLIT_BYTES", size)
		else do os.unset_env("SLOPPY_SPLIT_BYTES")
	}
	lab_enabled, lab_early = true, false
	file := new(Source_File)
	file.path, file.text = "updates.slop", `
type Row = { text: string, a: bool, b: bool, weight: float, more: string }
type Nested = { name: string, other: string?, index: int }
fn change(row: Row): Row {
  return row with { more: row.text, weight: 1.25, b: true }
}
fn bump(n: Nested): Nested { return n with { index: 1 } }
fn main() {
  let row = change(Row { text: "hello", a: false, b: false, weight: 0.5, more: "" })
  print(row.more)
  print(debug(row.weight))
  print(bump(Nested { name: "a", other: Some("b"), index: 0 }).name)
}
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	os.set_env("SLOPPY_SPLIT_BYTES", "10000000")
	one := generate_c(file, .Program)
	before, _, _ := lab_module()
	ir := lab_json(before)
	testing.expect_value(t, len(lab_updates()), 0)
	os.set_env("SLOPPY_SPLIT_BYTES", "1")
	split := generate_c(file, .Program)
	after, _, _ := lab_module()
	testing.expect_value(t, lab_verify(after), "")
	testing.expect(t, ir == lab_json(after))
	testing.expect(t, strings.contains(one, "double v = ") && strings.contains(one, "lab_call_fn_option_field_"))
	testing.expect(t, !strings.contains(split, "lab_call_fn_option_field_"))
	testing.expect_value(t, strings.count(split, "lab_call_fn_with_T"), 0)
	testing.expect_value(t, len(lab_updates()), 2)
	for update in lab_updates() {
		testing.expect(t, strings.contains(one, update.symbol) && !strings.contains(split, update.symbol))
		if update.guarded {
			// Retain text at +16 and only a present payload at +32.
			testing.expect_value(t, update.plan, u64(0x0008000c_00000530))
			continue
		}
		testing.expect_value(t, update.count, 3)
		// Retain text at +16, write the byte at +25 and words at +32/+40.
		testing.expect_value(t, update.plan, u64(0x00000004_05043930))
	}
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_split_clones_follow_surviving_callers :: proc(t: ^testing.T) {
	old, early, layout := lab_enabled, lab_early, c_layout
	defer lab_enabled, lab_early, c_layout = old, early, layout
	lab_enabled, lab_early = true, false
	file := new(Source_File)
	file.path, file.text = "clone.slop", `
type Row = { name: string, index: int }
type Pair = { left: string, right: string }
fn change(p: Pair): Pair { return p with { left: p.right } }
fn wide(r: Row, a0: int, a1: int, a2: int, a3: int, a4: int, a5: int, a6: int, a7: int, a8: int, a9: int, a10: int, a11: int, a12: int, a13: int, a14: int, a15: int, a16: int, a17: int, a18: int, a19: int, a20: int, a21: int, a22: int, a23: int, a24: int, a25: int, a26: int, a27: int, a28: int, a29: int, a30: int, a31: int, a32: int, a33: int, a34: int, a35: int, a36: int, a37: int, a38: int, a39: int): Row {
  return r with { index: a0 + a39 }
}
fn main() {
  let r = Row { name: "x", index: 0 }
  let p = Pair { left: "a", right: "b" }
  print(change(p).left)
  print(debug(wide(r, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40).index))
}
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	source := generate_c(file, .Program)
	testing.expect_value(t, strings.count(source, " * from) {"), 2)
	s := split_c(source, 7)
	all := strings.builder_make()
	for _, i in s.files do strings.write_string(&all, part_text(s, i))
	kept := strings.to_string(all)
	testing.expect_value(t, strings.count(kept, " * from) {"), 1)
	testing.expect(t, strings.contains(kept, "sl_retain(out->f_name);"))
	testing.expect(t, !strings.contains(kept, "sl_retain(out->f_left);"))
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_small_native_entries_cover_tags_floats_and_stores :: proc(t: ^testing.T) {
	old, early, layout := lab_enabled, lab_early, c_layout
	defer lab_enabled, lab_early, c_layout = old, early, layout
	size, set := os.lookup_env("SLOPPY_SPLIT_BYTES", context.allocator)
	defer {
		if set do os.set_env("SLOPPY_SPLIT_BYTES", size)
		else do os.unset_env("SLOPPY_SPLIT_BYTES")
	}
	lab_enabled, lab_early = true, false
	file := new(Source_File)
	file.path, file.text = "small_entries.slop", `
import std/tasks { catchPanic }
type Color = | Red | Blue(int)
mutable type Counter = { var total: int }
fn main() {
  let c: Color = Color.Blue(3)
  let t = match c {
    .Red => 0
    .Blue(n) => n
  }
  print("${t} ${debug(1.25)} ${debug(-0.0)}")
  let z = Counter { total: 1 }
  let p = catchPanic(() => {
    z.total += 2
    print("${z.total}")
  })
  print(debug(p))
}
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	os.set_env("SLOPPY_SPLIT_BYTES", "1")
	split := generate_c(file, .Program)
	module, _, _ := lab_module()
	testing.expect_value(t, lab_verify(module), "")
	testing.expect_value(t, len(lab_tags()), 1)
	testing.expect(t, len(lab_floats()) >= 2 && len(lab_stores()) == 1)
	testing.expect(t, !strings.contains(split, "lab_call_fn_tag_"))
	testing.expect(t, !strings.contains(split, "lab_call_fn_store_"))
	testing.expect(t, !strings.contains(split, "lab_call_fn_f64_literal_"))
	if lab_forward_native_supported() {
		obj := lab_maker_object(nil, tags = lab_tags(), floats = lab_floats(), stores = lab_stores())
		testing.expect(t, len(obj) > 0)
		text := string(obj)
		testing.expect(t, strings.contains(text, lab_tags()[0].symbol))
		testing.expect(t, strings.contains(text, lab_stores()[0].symbol))
	}
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_native_lifts_updates_and_unit_makers_keep_ir :: proc(t: ^testing.T) {
	if !lab_forward_native_supported() do return
	old, early, layout := lab_enabled, lab_early, c_layout
	defer lab_enabled, lab_early, c_layout = old, early, layout
	size, set := os.lookup_env("SLOPPY_SPLIT_BYTES", context.allocator)
	defer {
		if set do os.set_env("SLOPPY_SPLIT_BYTES", size)
		else do os.unset_env("SLOPPY_SPLIT_BYTES")
	}
	lab_enabled, lab_early = true, false
	file := new(Source_File)
	file.path, file.text = "native.slop", `
type Kind = | Alpha | Beta
type Child = { name: string, kind: Kind, note: string? }
type Box<T> = { value: T, n: int }
fn noop(): void {}
fn build(i: int): Box<void> { return Box<void> { value: noop(), n: i } }
fn main() {
  let b = build(3)
  let b2 = b with { n: 4 }
  let c: Child? = if b2.n > 0 { Some(Child { name: "x", kind: .Alpha, note: Some("y") }) } else { None }
  print("${b2.n} ${c?.name ?? "none"} ${debug(c?.kind ?? .Beta)} ${c?.note ?? "empty"}")
}
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	os.set_env("SLOPPY_SPLIT_BYTES", "10000000")
	one := generate_c(file, .Program)
	before, _, _ := lab_module()
	ir := lab_json(before)
	os.set_env("SLOPPY_SPLIT_BYTES", "1")
	split := generate_c(file, .Program)
	after, _, _ := lab_module()
	testing.expect_value(t, lab_verify(after), "")
	testing.expect(t, ir == lab_json(after))
	testing.expect(t, strings.contains(one, "lab_call_fn_make_T") && strings.contains(one, "lab_call_fn_with_T"))
	testing.expect(t, strings.contains(one, "lab_call_fn_lift_field_"))
	testing.expect(t, !strings.contains(split, "lab_call_fn_make_T"))
	testing.expect(t, !strings.contains(split, "lab_call_fn_with_T"))
	testing.expect(t, !strings.contains(split, "lab_call_fn_lift_field_T"))
	testing.expect(t, len(lab_makers()) >= 2 && len(lab_updates()) >= 1 && len(lab_variant_refs()) >= 2)
}
