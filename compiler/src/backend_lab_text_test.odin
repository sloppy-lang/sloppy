#+build !wasi
package sloppy

import "core:os"
import "core:strings"
import "core:testing"

@(test)
lab_settles_substitutions_once :: proc(t: ^testing.T) {
	// A generated rule can name a parameter by another object. Its
	// replacement may itself name a parameter of the caller.
	a := Type{kind = .Param, name = "A"}
	b := Type{kind = .Param, name = "B"}
	other := Type{kind = .Param, name = "A"}
	unknown := Type{kind = .Var}
	errors := Type{kind = .Set}
	type_extra_mut(&errors).members = []^Type{&b, t_void}
	fn := Type{kind = .Fn, params = []^Type{&other, &unknown}, ret = &errors}
	got := lab_settle_type(&fn, []^Type{&a, &b}, []^Type{&b, t_void})
	testing.expect(t, got.params[0] == &b && got.params[1] == t_void)
	testing.expect(t, got.ret == t_void)
	testing.expect(t, fn.params[0] == &other && fn.params[1] == &unknown && type_members(&errors)[0] == &b)
}

@(test)
types_equal_through_sets_and_bound_vars :: proc(t: ^testing.T) {
	int1 := Type{kind = .Prim, prim = .Int}
	int2 := Type{kind = .Prim, prim = .Int}
	text := Type{kind = .Prim, prim = .String}
	bound := Type{kind = .Var, bound = &int1}
	testing.expect(t, types_equal(&int1, &int2))
	testing.expect(t, !types_equal(&int1, &text))
	testing.expect(t, types_equal(&bound, &int2))
	info, other_info := Named_Info{}, Named_Info{}
	a := Type{kind = .Named, info = &info}
	b := Type{kind = .Named, info = &info}
	c := Type{kind = .Named, info = &other_info}
	testing.expect(t, types_equal(&a, &b))
	testing.expect(t, !types_equal(&a, &c))
	// A set with the same value under two spellings is flattened to one member.
	set := Type{kind = .Set, extra = &Type_Extra{members = []^Type{&int2, &bound}}}
	testing.expect(t, prune(&set) == &int2)
	testing.expect(t, types_equal(&set, &int1))
	testing.expect(t, types_equal(&set, &set))
}

@(test)
lab_settles_each_specialization_separately :: proc(t: ^testing.T) {
	old, early, apart, layout := lab_enabled, lab_early, positions_apart, c_layout
	defer lab_enabled, lab_early, positions_apart, c_layout = old, early, apart, layout
	lab_enabled, positions_apart = true, true
	file := new(Source_File)
	file.path, file.text = "shapes.slop", `
type Pair<A, B> = { head: A, tail: B }
fn swap<A, B>(p: Pair<A, B>): Pair<B, A> {
  return Pair<B, A> { head: p.tail, tail: p.head }
}
type One = { value: int, label: string }
type Two = { value: int, label: string, flag: bool }
fn round<A>(p: Pair<A, string>): Pair<A, string> {
  let swapped = swap(p)
  return swap(swapped)
}
fn main() {
  let a = round(Pair<One, string> { head: One { value: 1, label: "a" }, tail: "x" })
  let b = round(Pair<Two, string> { head: Two { value: 2, label: "b", flag: true }, tail: "y" })
  print("${a.head.value} ${b.head.value}")
}
`
	lab_check_plan(t, file)
}

@(test)
lab_variant_layout_boundary :: proc(t: ^testing.T) {
	// A ninth distinct variant has the same layout as the eighth.
	// They must have one parent and the same ordered members.
	file := new(Source_File)
	file.path, file.text = "layout.slop", "fn main() {}"
	check_program(file)
	p: Lab_IR_Program
	if !testing.expect_value(t, lab_ir_program(file, &p), "") do return
	defer p.gen^ = {}
	info := new(Named_Info)
	info.kind, info.name = .Union, "Choice"
	members := make([]^Type, 9)
	for name, i in ([]string{"G", "F", "E", "D", "C", "B", "A"}) {
		n := new(Named_Info)
		n.name = name
		members[i] = new_clone(Type{kind = .Named, info = n})
	}
	members[7] = variant_type(info, nil, 0)
	members[8] = variant_type(info, nil, 1)
	small_in := Type{kind = .Set}
	type_extra_mut(&small_in).members = members[:8]
	small := lab_canon(&small_in)
	large_in := Type{kind = .Set}
	type_extra_mut(&large_in).members = members
	large := lab_canon(&large_in)
	testing.expect(t, small == large)
	testing.expect_value(t, len(type_members(small)), 8)
	for m, i in type_members(small) {
		testing.expect(t, m.kind == .Named)
		if i > 0 do testing.expect(t, type_members(small)[i-1].info.name < m.info.name)
	}
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_direct_generic_leaves :: proc(t: ^testing.T) {
	old, early, apart, layout := lab_enabled, lab_early, positions_apart, c_layout
	defer lab_enabled, lab_early, positions_apart, c_layout = old, early, apart, layout
	lab_enabled, positions_apart = true, true
	file := new(Source_File)
	file.path, file.internal = "generic.slop", true
	file.text = `
fn numeric<T>(): bool {
  return match type T {
    int => true
    _ => false
  }
}
fn main() {
  yield()
  let a: int? = Some(0)
  let b = $none<string>()
  let r: Result<string, int> = Ok("ok")
  let xs = ["text"]
  print("${numeric<int>()} ${numeric<string>()} ${a.isSome()} ${b.isNone()}")
  print("${r.isOk()} ${r.isErr()} ${xs.isEmpty()} ${xs.toMut().isEmpty()}")
}
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	lab_early = false
	before := generate_c(file, .Program)
	module, _, _ := lab_module()
	ir := lab_json(module)
	parts := split_c(before, 5)
	lab_early = true
	after := generate_c(file, .Program)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	testing.expect(t, program_uses_tasks())
	testing.expect_value(t, lab_skipped(), 9)
	module, _, _ = lab_module()
	testing.expect(t, lab_json(module) == ir)
	testing.expect(t, before == after)
	direct := split_c(after, 5)
	for _, i in parts.files do testing.expect(t, part_text(parts, i) == part_text(direct, i))
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_direct_list_callbacks :: proc(t: ^testing.T) {
	old, early, apart, layout := lab_enabled, lab_early, positions_apart, c_layout
	defer lab_enabled, lab_early, positions_apart, c_layout = old, early, apart, layout
	lab_enabled, positions_apart = true, true
	file := new(Source_File)
	file.path, file.internal = "callbacks.slop", true
	file.text = `
type Row = { text: string }
fn show(r: Row, prefix: string? = None) {
  let p = prefix else { print(r.text); return }
  print("${p}${r.text}")
}
fn main() {
  yield()
  $mark<int, Row>()
  let rows = ["a", "bb"].map(x => Row {text: x})
  let kept = rows.filter(r => r.text.length > 0)
  let lengths = kept.map(r => r.text.length)
  print("${lengths.any(n => n > 1)}")
  print(kept.find(r => r.text == "a").expect("missing").text)
  kept.forEach(r => {
    if $marked<int, Row>() { show(r, prefix: ">") } else { show(r) }
  })
  show(rows[0])
}
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	lab_early = false
	before := generate_c(file, .Program)
	module, _, _ := lab_module()
	ir := lab_json(module)
	parts := split_c(before, 5)
	lab_early = true
	after := generate_c(file, .Program)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	testing.expect(t, program_uses_tasks())
	testing.expect_value(t, lab_skipped(), 6)
	module, _, _ = lab_module()
	testing.expect(t, lab_json(module) == ir)
	testing.expect(t, before == after)
	direct := split_c(after, 5)
	for _, i in parts.files do testing.expect(t, part_text(parts, i) == part_text(direct, i))
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_direct_record_computations :: proc(t: ^testing.T) {
	old, early, apart, layout := lab_enabled, lab_early, positions_apart, c_layout
	defer lab_enabled, lab_early, positions_apart, c_layout = old, early, apart, layout
	lab_enabled, positions_apart = true, true
	file := new(Source_File)
	file.path = "record.slop"
	file.text = `
type Row = { label: string?, active: bool, value: int, rate: float }
fn price(s: string, n: int): int {
  let r = Row { label: Some(s), active: n > 0, value: n, rate: 1.25 }
  let base = r.value * 4
  let p = r with { value: base + 1 }
  if p.active && p.rate == 1.25 { return p.value + (p.label ?? "").length }
  return 0
}
fn replace(r: Row, name: string): Row {
  return r with { label: Some(name) }
}
fn fallback(r: Row): string {
  let p = r with { value: r.value + 3 }
  return debug(p.value)
}
fn main() {
  yield()
  let row = Row { label: None, active: false, value: 0, rate: 0.0 }
  print(fallback(replace(row, "text")))
  print(debug(price("abc", 5)))
}
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	lab_early = false
	before := generate_c(file, .Program)
	module, _, _ := lab_module()
	ir := lab_json(module)
	parts := split_c(before, 5)
	lab_early = true
	after := generate_c(file, .Program)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	testing.expect(t, lab_skipped() >= 2)
	module, _, _ = lab_module()
	testing.expect(t, lab_json(module) == ir)
	testing.expect(t, before == after)
	direct := split_c(after, 5)
	for _, i in parts.files do testing.expect(t, part_text(parts, i) == part_text(direct, i))
}

@(test)
lab_keeps_cleanup_signatures :: proc(t: ^testing.T) {
	file := new(Source_File)
	file.path = "cleanup.slop"
	file.text = `
fn saved(s: string, yes: bool): int {
  defer {
    if yes { print(s) }
  }
  return twice(s.length)
}
fn twice(n: int): int { return n + n }
fn main() { print(debug(saved("ok", yes: true))) }
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	p: Lab_IR_Program
	if !testing.expect_value(t, lab_ir_program(file, &p), "") do return
	defer p.gen^ = {}
	entries: [dynamic]Lab_Function
	if !testing.expect_value(t, lab_ir_resolve(&p, &entries), "") do return
	testing.expect_value(t, lab_verify(p.module), "")
	parent, cleanup := false, false
	for &f in p.module.functions {
		if strings.has_prefix(f.name, "lab_fn_cleanup_") {
			cleanup = len(f.params) == 2 && f.params[0] == .Bool && f.params[1] == .Str
		} else if f.display == "saved" {
			parent = len(f.params) == 2 && f.params[0] == .Str && f.params[1] == .Bool
		}
	}
	testing.expect(t, parent && cleanup)
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_split_literals_share_c_identity :: proc(t: ^testing.T) {
	old_enabled, old_early, old_layout := lab_enabled, lab_early, c_layout
	defer lab_enabled, lab_early, c_layout = old_enabled, old_early, old_layout
	old, set := os.lookup_env("SLOPPY_SPLIT_BYTES", context.allocator)
	defer {
		if set do os.set_env("SLOPPY_SPLIT_BYTES", old)
		else do os.unset_env("SLOPPY_SPLIT_BYTES")
	}
	lab_enabled = true
	file := new(Source_File)
	file.path, file.text = "literal.slop", `
fn direct(): string { return "left\0right" }
fn wide(a0: int, a1: int, a2: int, a3: int, a4: int, a5: int, a6: int, a7: int, a8: int, a9: int, a10: int, a11: int, a12: int, a13: int, a14: int, a15: int, a16: int, a17: int, a18: int, a19: int, a20: int, a21: int, a22: int, a23: int, a24: int, a25: int, a26: int, a27: int, a28: int, a29: int, a30: int, a31: int, a32: int, a33: int, a34: int, a35: int, a36: int, a37: int, a38: int, a39: int) {
  print("left\0right")
  print("C only")
}
fn main() {
  wide(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40)
  print(direct())
}
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	for early in ([]bool{false, true}) {
		lab_early = early
		os.set_env("SLOPPY_SPLIT_BYTES", "1000000")
		one := generate_c(file, .Program)
		before, _, _ := lab_module()
		ir := lab_json(before)
		testing.expect(t, len(c_layout.lab_literals) == 0 && strings.contains(one, "SlString *const lab_str_"))
		os.set_env("SLOPPY_SPLIT_BYTES", "1")
		source := generate_c(file, .Program)
		after, _, _ := lab_module()
		testing.expect_value(t, lab_json(after), ir)
		testing.expect_value(t, len(c_layout.lab_literals), len(after.data))
		parts := split_c(source, 7)
		all := strings.builder_make()
		for _, i in parts.files do strings.write_string(&all, part_text(parts, i))
		text := strings.to_string(all)
		testing.expect(t, !strings.contains(text, "lab_str_") && !strings.contains(text, `SL_LITERAL("C only")`))
		c_only := false
		for item in c_layout.lab_c_strings {
			if string(item.bytes) != "C only" do continue
			testing.expect(t, strings.contains(text, tprintf("extern SlString %s;", item.symbol)))
			c_only = true
		}
		testing.expect(t, c_only)
		found := false
		for item, i in after.data {
			if string(item.bytes) != "left\x00right" do continue
			found = true
			name := c_layout.lab_literals[i]
			testing.expect(t, strings.contains(text, tprintf("extern SlString %s;", name)))
			testing.expect(t, !strings.contains(text, tprintf("SlString %s =", name)))
		}
		testing.expect(t, found)
	}
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_split_lists_keep_counted_items_apart_from_values :: proc(t: ^testing.T) {
	old_enabled, old_layout := lab_enabled, c_layout
	defer lab_enabled, c_layout = old_enabled, old_layout
	old, set := os.lookup_env("SLOPPY_SPLIT_BYTES", context.allocator)
	defer {
		if set do os.set_env("SLOPPY_SPLIT_BYTES", old)
		else do os.unset_env("SLOPPY_SPLIT_BYTES")
	}
	lab_enabled = true
	file := new(Source_File)
	file.path, file.text = "lists.slop", `
type Row = { text: string }
fn main() {
  let rows = ["x", "y"].map(s => Row { text: s })
  let more = rows.toMut()
  more.push(rows[0])
  print(more.freeze()[2].text)
  print(debug(rows.length))
  print(debug([1, 2][0]))
}
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	os.set_env("SLOPPY_SPLIT_BYTES", "1000000")
	one := generate_c(file, .Program)
	before, _, _ := lab_module()
	ir := lab_json(before)
	testing.expect(t, !strings.contains(one, "fn_0_list_new"))
	testing.expect_value(t, len(lab_indices()), 0)
	os.set_env("SLOPPY_SPLIT_BYTES", "1")
	split := generate_c(file, .Program)
	after, _, _ := lab_module()
	testing.expect(t, ir == lab_json(after))
	testing.expect(t, strings.count(split, "#define list_copy_") >= 2)
	testing.expect(t, lab_shared_refs())
	testing.expect_value(t, strings.count(split, "extern void fn_0_list_push("), 1)
	testing.expect(t, !strings.contains(split, "sizeof(int64_t) * (size_t)cap"))
	scalar_new, scalar_copy := false, false
	for m in lab_makers() {
		if m.kind == .ListNew && m.layout.item_size == 8 do scalar_new = true
		if m.kind == .ListCopy && !m.layout.retains do scalar_copy = true
	}
	testing.expect(t, scalar_new && scalar_copy)
	testing.expect(t, len(lab_indices()) > 0)
	for name in lab_indices() do testing.expect(t, strings.contains(one, name) && !strings.contains(split, name))
	testing.expect(t, strings.contains(one, "lab_call_fn_list_length_") && !strings.contains(split, "lab_call_fn_list_length_"))
	testing.expect(t, strings.contains(split, "int64_t lab_call_fn_list_index_"))
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_split_reference_list_literals :: proc(t: ^testing.T) {
	old_enabled, old_layout := lab_enabled, c_layout
	defer lab_enabled, c_layout = old_enabled, old_layout
	old, set := os.lookup_env("SLOPPY_SPLIT_BYTES", context.allocator)
	defer {
		if set do os.set_env("SLOPPY_SPLIT_BYTES", old)
		else do os.unset_env("SLOPPY_SPLIT_BYTES")
	}
	lab_enabled = true
	file := new(Source_File)
	file.path, file.text = "refs.slop", `
type Row = { text: string }
fn rows(s: string): List<Row?> {
  let r = Row { text: s }
  return [Some(r), None, Some(r), None, Some(r)]
}
fn main() {
  let s = "x".upper()
  let a: List<string?> = [Some(s), None]
  let b: List<string?> = [Some(s), None, None, None, None, Some(s)]
  let c: List<string> = []
  let d: List<int?> = [Some(3), None]
  print(debug(rows(s).length + a.length + b.length + c.length + d.length + [s].length))
}
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	os.set_env("SLOPPY_SPLIT_BYTES", "1000000")
	one := generate_c(file, .Program)
	before, _, _ := lab_module()
	ir := lab_json(before)
	testing.expect_value(t, len(lab_makers()), 0)
	os.set_env("SLOPPY_SPLIT_BYTES", "1")
	split := generate_c(file, .Program)
	after, _, _ := lab_module()
	testing.expect(t, ir == lab_json(after))
	seen: map[string]bool
	drops: map[string]string
	for m in lab_makers() {
		if m.kind == .ListDrop {
			def := tprintf("%s(SlObj *o) {{", m.symbol)
			testing.expect(t, strings.contains(one, def) && !strings.contains(split, def))
			testing.expect(t, m.symbol not_in drops)
			drops[m.symbol] = m.entry
		}
	}
	for m in lab_makers() {
		if m.kind == .List {
			testing.expect(t, strings.contains(one, m.symbol) && !strings.contains(split, m.symbol))
			testing.expect(t, strings.has_prefix(m.drop, "drop_"))
			testing.expect_value(t, drops[m.drop], strings.has_prefix(m.entry, "fn_0_list_opts_") ? "fn_0_list_opts_drop" : "fn_0_list_refs_drop")
			seen[m.entry] = true
		}
	}
	testing.expect_value(t, len(drops), 4)
	for name in ([]string{"fn_0_list_opts_5", "fn_0_list_opts_2", "fn_0_list_refs_0", "fn_0_list_refs_1"}) {
		testing.expectf(t, seen[name], "missing %s", name)
	}
	testing.expect(t, strings.contains(split, "_6(void * sl_a0") && strings.contains(split, "sl_a0, int64_t sl_a1"))
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_union_lifetimes_only_use_live_pair_entries :: proc(t: ^testing.T) {
	if !lab_forward_native_supported() do return
	old, early, layout := lab_enabled, lab_early, c_layout
	defer lab_enabled, lab_early, c_layout = old, early, layout
	prev, set := os.lookup_env("SLOPPY_SPLIT_BYTES", context.allocator)
	defer {
		if set do os.set_env("SLOPPY_SPLIT_BYTES", prev)
		else do os.unset_env("SLOPPY_SPLIT_BYTES")
	}
	lab_enabled, lab_early = true, true
	file := new(Source_File)
	file.path, file.text = "lifetimes.slop", `
fn main() {
  let xs: List<Result<string, int>> = [Ok("a"), Err(1)]
  let ys: List<Result<int, string>> = [Err("b"), Ok(2)]
  let zs: List<Result<string, string>> = [Err("c"), Ok("d")]
  let nested: List<Result<string?, string>> = [Err("e")]
  print(debug(xs))
  print(debug(ys))
  print(debug(zs))
  print(debug(nested))
}
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	os.set_env("SLOPPY_SPLIT_BYTES", "10000000")
	one := generate_c(file, .Program)
	testing.expect_value(t, len(c_layout.lab_lifetimes), 0)
	os.set_env("SLOPPY_SPLIT_BYTES", "1")
	many := generate_c(file, .Program)
	parts := split_c(many, 7)
	for e in parts.lab_counts do testing.expect(t, strings.contains(one, tprintf("void %s(", e.name)))
	// A drop lets go of a union itself, and what makes or copies one counts what it holds, so only C that's left may still call these.
	copies := 0
	for f in parts.lab_memory {
		if !strings.has_prefix(f.name, "lab_call_") do continue
		for call in f.calls do if call.symbol == "lab_retain" do copies += 1
	}
	testing.expect(t, copies > 0)
	// Nested's first arm needs a further tag check, not just a pointer.
	testing.expect(t, strings.contains(many, "    rel_"))
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_split_lifecycle_helpers_follow_c_callers :: proc(t: ^testing.T) {
	old_enabled, old_early, old_layout := lab_enabled, lab_early, c_layout
	defer lab_enabled, lab_early, c_layout = old_enabled, old_early, old_layout
	lab_enabled = true
	file := new(Source_File)
	file.path, file.text = "helpers.slop", `
fn main() {
  let xs: List<string?> = [Some("a"), None]
  print("${xs.length}")
}
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	for early in ([]bool{false, true}) {
		lab_early = early
		source := generate_c(file, .Program)
		testing.expect(t, strings.contains(source, "static void ret_"))
		parts := split_c(source, 7)
		all := strings.builder_make()
		for _, i in parts.files do strings.write_string(&all, part_text(parts, i))
		text := strings.to_string(all)
		testing.expect(t, strings.contains(text, "void rel_"))
		testing.expect(t, strings.contains(text, "list_new_"))
		testing.expect(t, strings.contains(text, "list_push_"))
		testing.expect(t, !strings.contains(text, "list_copy_"))
		testing.expect(t, !strings.contains(text, "void ret_"))
	}
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_split_makers_keep_conversions_in_c :: proc(t: ^testing.T) {
	old_enabled, old_early, old_layout := lab_enabled, lab_early, c_layout
	defer lab_enabled, lab_early, c_layout = old_enabled, old_early, old_layout
	old, set := os.lookup_env("SLOPPY_SPLIT_BYTES", context.allocator)
	defer {
		if set do os.set_env("SLOPPY_SPLIT_BYTES", old)
		else do os.unset_env("SLOPPY_SPLIT_BYTES")
	}
	lab_enabled, lab_early = true, true
	file := new(Source_File)
	file.path, file.text = "make.slop", `
type Pair = { text: string, n: int }
type Flags = { active: bool, done: bool, text: string, x: float, a: int, b: int, c: int, last: bool }
type Choice = { text: Option<string> }
fn pair(n: int, s: string): Result<Pair, string> {
  if n < 0 { return Err(s) }
  return Ok(Pair { n: n, text: s })
}
fn flags(s: string): Flags {
  return Flags { active: s != "", done: false, text: s, x: 1.25, a: 2, b: 3, c: 4, last: true }
}
fn choice(s: string): Choice { return Choice { text: Some(s) } }
fn main() {
  let v = pair(1, "hi") else err { print(err); return }
  print(choice(flags(v.text).text).text ?? "")
}
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	os.set_env("SLOPPY_SPLIT_BYTES", "1000000")
	one := generate_c(file, .Program)
	before, _, _ := lab_module()
	ir := lab_json(before)
	testing.expect(t, len(lab_makers()) == 0 && strings.contains(one, LAB_REFS) && !lab_shared_refs())
	os.set_env("SLOPPY_SPLIT_BYTES", "1")
	split := generate_c(file, .Program)
	after, _, _ := lab_module()
	testing.expect(t, ir == lab_json(after))
	testing.expect(t, lab_shared_refs() && !strings.contains(split, LAB_REFS) && strings.contains(split, LAB_CHECKS))
	testing.expect_value(t, len(lab_makers()), 5)
	testing.expect_value(t, strings.count(split, "lab_call_fn_make_T"), 0)
	testing.expect(t, strings.contains(one, "r->f_text.tag = sl_a0 == NULL;"))
	testing.expect(t, strings.contains(one, "memcpy(&r->f_x, &sl_a3, sizeof(double));"))
	wide := false
	for m in lab_makers() {
		if m.kind == .Record && m.count == 1 {
			testing.expect(t, m.options == 1 && m.offsets[0] == 16 && m.size == 32)
		}
		if m.kind == .Record && m.count == 8 {
			wide = true
			for off, i in ([8]i16{-16,-17,24,32,40,48,56,-64}) do testing.expect_value(t, m.offsets[i], off)
		}
		testing.expect(t, strings.contains(one, m.symbol) && !strings.contains(split, m.symbol))
		testing.expect(t, m.drop != "" && strings.contains(split, m.drop))
	}
	testing.expect(t, wide)
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_indirect_split_keeps_shared_calls_and_widening :: proc(t: ^testing.T) {
	old_enabled, old_early, old_layout := lab_enabled, lab_early, c_layout
	defer lab_enabled, lab_early, c_layout = old_enabled, old_early, old_layout
	old, set := os.lookup_env("SLOPPY_SPLIT_BYTES", context.allocator)
	defer {
		if set do os.set_env("SLOPPY_SPLIT_BYTES", old)
		else do os.unset_env("SLOPPY_SPLIT_BYTES")
	}
	lab_enabled = true
	file := new(Source_File)
	file.path = "main.slop"
	file.text = `
fn twice(f: fn(string): string, s: string): string { return f(f(s)) }
fn notify(f: fn()) { f() }
fn prefix(on: bool, label: string): fn(string): string {
  return s => if on { label.upper() } else { s }
}
fn main() {
  print(twice(s => s.upper(), "a"))
  notify(() => print("done"))
  print(prefix(on: true, label: "hello")("b"))
}
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	for early in ([]bool{false, true}) {
		lab_early = early
		os.set_env("SLOPPY_SPLIT_BYTES", "1000000")
		before := generate_c(file, .Program)
		module, _, _ := lab_module()
		ir := lab_json(module)
		testing.expect_value(t, len(lab_indirects()), 0)
		testing.expect_value(t, len(lab_callbacks()), 0)
		testing.expect_value(t, strings.count(before, "lab_call_fn_indirect_"), 2)
		os.set_env("SLOPPY_SPLIT_BYTES", "1")
		after := generate_c(file, .Program)
		module, _, _ = lab_module()
		testing.expect(t, ir == lab_json(module))
		testing.expect_value(t, len(lab_indirects()), 1)
		testing.expect_value(t, len(lab_callbacks()), 2)
		for cb in lab_callbacks() {
			testing.expect(t, strings.contains(before, cb.target) && !strings.contains(after, cb.target))
			result := cb.unit ? "SlUnit" : "SlString *"
			testing.expect(t, strings.contains(after, tprintf("extern %s %s(SlClosure *self", result, cb.name)))
			if !cb.unit do testing.expect(t, cb.count == 2 && cb.offsets[0] == -24 && cb.offsets[1] == 32)
		}
		testing.expect_value(t, strings.count(after, "lab_call_fn_indirect_"), 1)
		testing.expect(t, strings.contains(after, "((SlUnit (*)(SlClosure *))f->fn)(f); return 0;"))
		// The first callback still needed its fallback when encountered,
		// but by the end the remaining definitions guarantee a split.
		os.set_env("SLOPPY_SPLIT_BYTES", "600")
		late := generate_c(file, .Program)
		module, _, _ = lab_module()
		testing.expect(t, ir == lab_json(module))
		testing.expect(t, strings.contains(late, "static SlUnit lambda_fn_"))
		testing.expect_value(t, len(lab_callbacks()), 2)
		for cb in lab_callbacks() do testing.expect(t, !strings.contains(late, cb.target))
	}
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_scalar_entries_wait_for_c_callers :: proc(t: ^testing.T) {
	old_enabled, old_early, old_layout := lab_enabled, lab_early, c_layout
	defer lab_enabled, lab_early, c_layout = old_enabled, old_early, old_layout
	old, set := os.lookup_env("SLOPPY_SPLIT_BYTES", context.allocator)
	defer {
		if set do os.set_env("SLOPPY_SPLIT_BYTES", old)
		else do os.unset_env("SLOPPY_SPLIT_BYTES")
	}
	lab_enabled = true
	file := new(Source_File)
	file.path = "main.slop"
	file.text = `
fn direct(n: int): int { return n * 2 }
fn mixed(n: int, yes: bool): int {
  if yes { return direct(n) }
  return n
}
fn zero(): bool { return true }
fn length(s: string): int { return s.length }
fn ignore(s: string): int { return length(s) }
fn eleven(a: int, b: int, c: int, d: int, e: int, f: int, g: int, h: int, i: int, j: int, k: int): int {
  return a + k
}
fn wide(a: int, b: int, c: int, d: int, e: int, f: int, g: int, h: int, i: int,
        j: int, k: int, l: int, m: int, n: int, o: int, p: int, q: int,
        z0: int, z1: int, z2: int, z3: int, z4: int, z5: int, z6: int, z7: int, z8: int, z9: int, z10: int, z11: int, z12: int, z13: int, z14: int, z15: int, z16: int, z17: int, z18: int, z19: int, z20: int, z21: int, z22: int): int {
  let measure = length
  return mixed(q, zero()) + eleven(a, b, c, d, e, f, g, h, i, j, k) + measure(debug(q)) + ignore(debug(q))
}
fn main() { print(debug(wide(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))) }
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	for early in ([]bool{false, true}) {
		lab_early = early
		os.set_env("SLOPPY_SPLIT_BYTES", "1000000")
		eager := generate_c(file, .Program)
		testing.expect_value(t, c_file_count(eager), 1)
		testing.expect_value(t, c_layout.deferred, 0)
		module, _, _ := lab_module()
		ir := lab_json(module)
		before := split_c(eager, 7)
		os.set_env("SLOPPY_SPLIT_BYTES", "1")
		lazy := generate_c(file, .Program)
		module, _, _ = lab_module()
		testing.expect(t, ir == lab_json(module))
		testing.expect(t, len(lazy) < len(eager))
		testing.expect_value(t, len(lazy) + c_layout.deferred, len(eager))
		testing.expect_value(t, c_file_count(lazy), c_files_for_length(len(eager), false, 1, os.get_processor_core_count()))
		after := split_c(lazy, 7)
		testing.expect_value(t, len(after.files), len(before.files))
		all := strings.builder_make()
		for _, i in after.files {
			testing.expect_value(t, part_text(after, i), part_text(before, i))
			testing.expect_value(t, part_key(after, i, 17), part_key(before, i, 17))
			strings.write_string(&all, part_text(after, i))
		}
		text := strings.to_string(all)
		// The wide C caller needs typed declarations, but the callee
		// definitions are in lab.o. Even the zero-argument case binds there.
		for cut in c_layout.cuts {
			if cut.lab_entry == nil do continue
			name, target := cut.only_function, cut.lab_entry.symbol
			if !strings.has_suffix(name, "_f_mixed") && !strings.has_suffix(name, "_f_zero") do continue
			testing.expect_value(t, target, tprintf("lab_%s", name))
			testing.expect(t, strings.contains(text, tprintf(`__asm__("%s");`, target)))
			testing.expect(t, !strings.contains(text, tprintf(" %s(", target)))
		}
		testing.expect(t, strings.contains(text, `_f_mixed(int64_t sl_a0, bool sl_a1) __asm__("lab_fn_`))
		testing.expect(t, strings.contains(text, `_f_zero(void) __asm__("lab_fn_`))
		testing.expect(t, !strings.contains(text, "_f_direct"))
		testing.expect(t, strings.contains(text, "_f_length(SlString * sl_a0) {"))
		testing.expect(t, !strings.contains(text, "_f_ignore(SlString * sl_a0) {"))
	}
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_fallback_keeps_declarations_and_releases :: proc(t: ^testing.T) {
	old_enabled, old_early := lab_enabled, lab_early
	defer lab_enabled, lab_early = old_enabled, old_early
	lab_enabled = true

	// Above the lab argument limit (32 words), so the ordinary body must survive.
	// Exercise calls of different arities, a nested closure, and exits that
	// run a defer while the task is unwinding.
	emit :: proc(early: bool) -> (string, int, int, int) {
		lab_early = early
		file := new(Source_File)
		file.path = "main.slop"
		file.text = `
fn wide(s: string, a: int, b: int, c: int, d: int, e: int, f: int, g: int, h: int,
        i: int, j: int, k: int, l: int, m: int, n: int, o: int, p: int,
        z0: int, z1: int, z2: int, z3: int, z4: int, z5: int, z6: int, z7: int, z8: int, z9: int, z10: int, z11: int, z12: int, z13: int, z14: int, z15: int, z16: int, z17: int, z18: int, z19: int, z20: int, z21: int, z22: int, z23: int): string {
  let first = join(s.upper(), "!")
  let second = "${s}?"
  defer display(second)
  yield()
  let both = () => "${first}${second}"
  if a == p { return first }
  return both()
}
fn join(s: string, end: string): string { return "${s}${end}" }
fn display(s: string) { print(s) }
fn main() {
  display(wide("hello", 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
}
`
		check_program(file)
		if program_has_errors(file) do return format_diagnostics(file), 0, 0, 0
		text := generate_c(file, .Program)
		replaced, total, wrappers := lab_body_bytes()
		return text, replaced, total, wrappers
	}
	before, replaced, total, wrappers := emit(false)
	after, r, n, w := emit(true)
	testing.expectf(t, replaced > 0 && total > replaced, "need both lowering and fallback: %d of %d bytes", replaced, total)
	wide := c_of_function(before, "_f_wide_lent")
	testing.expect(t, strings.contains(wide, "sl_release("))
	testing.expect(t, strings.contains(wide, "_f_join") && strings.contains(wide, "sl_defer_begin()"))
	testing.expect(t, before == after)
	// display now skips C generation. Its body disappears from both
	// counters, leaving exactly the same bytes in the fallback.
	testing.expect_value(t, lab_skipped(), 1)
	testing.expect(t, r < replaced)
	testing.expect_value(t, n - r, total - replaced)
	testing.expect_value(t, w, wrappers)
}
