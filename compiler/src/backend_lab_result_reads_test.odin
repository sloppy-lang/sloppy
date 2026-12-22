#+build !wasi
#+feature dynamic-literals
package sloppy

import "core:os"
import "core:strings"
import "core:testing"

// goes with the C path: only a build that mixes lowered functions with C reads a result in place of its call. A strict build calls it.
@(test)
lab_project_active_payload :: proc(t: ^testing.T) {
	old, early, layout := lab_enabled, lab_early, c_layout
	defer lab_enabled, lab_early, c_layout = old, early, layout
	lab_enabled, lab_early = true, true
	file := new(Source_File)
	file.path, file.text = "projection.slop", `
type Issue = { text: string }
fn fetch(n: int, a: Issue, b: Issue): Result<int, Issue | string> {
  if n < 0 { return Err(b.text) }
  if n == 0 { return Err(a) }
  return Ok(n + 1)
}
fn lift(b: Issue, n: int, a: Issue): Result<bool, Issue | string> {
  let i = try fetch(n, a, b)
  return Ok(i > 2)
}
fn show(n: int, a: Issue): string {
  let k = lift(a, n, a) else e {
    return match e { x: Issue => x.text, y: string => y }
  }
  return debug(k)
}
fn maybe(n: int): float? {
  if n < 0 { return None }
  return Some(0.0)
}
fn pick(n: int): float { return maybe(n) ?? 42.0 }
fn main() {
  let a = Issue { text: "first".upper() }
  for n in -1..3 { print(show(n, a)); print(debug(pick(n))) }
  print(debug(lift(a, 0, a)))
}
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	generate_c(file, .Program)
	m, _, _ := lab_module()
	testing.expect_value(t, lab_verify(m), "")
	seen := 0
	for f in m.functions {
		if strings.has_suffix(f.name, "_f_main") {
			for call in f.calls do if strings.has_suffix(call.instance, "_f_lift") do seen += 1
		}
		if !strings.has_suffix(f.name, "_f_show") && !strings.has_suffix(f.name, "_f_pick") do continue
		for call in f.calls {
			testing.expect(t, !strings.has_suffix(call.instance, "_f_lift") && !strings.has_suffix(call.instance, "_f_maybe"))
			testing.expect(t, !strings.has_prefix(call.instance, "fn_result_"))
		}
		seen += 1
	}
	testing.expect_value(t, seen, 3)
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_split_propagates_active_error :: proc(t: ^testing.T) {
	old, early, layout := lab_enabled, lab_early, c_layout
	defer lab_enabled, lab_early, c_layout = old, early, layout
	size, set := os.lookup_env("SLOPPY_SPLIT_BYTES", context.allocator)
	defer {
		if set do os.set_env("SLOPPY_SPLIT_BYTES", size)
		else do os.unset_env("SLOPPY_SPLIT_BYTES")
	}
	lab_enabled, lab_early = true, true
	file := new(Source_File)
	file.path, file.text = "propagate.slop", `
type Trouble = { text: string }
fn number(e: Trouble): Result<int, Trouble> { return Err(e) }
fn label(e: Trouble): Result<string, Trouble> { return Err(e) }
fn other(s: string): Result<int, string> { return Err(s) }
fn both(e: Trouble): Result<bool, Trouble | string> {
  let n = try number(e)
  let s = try label(e)
  let m = try other(s)
  return Ok(n == m)
}
fn outer(e: Trouble): Result<int, Trouble | string> {
  let b = try both(e)
  return Ok(if b { 1 } else { 0 })
}
fn main() { print(debug(outer(Trouble { text: "error".upper() }))) }
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	os.set_env("SLOPPY_SPLIT_BYTES", "1000000")
	one := generate_c(file, .Program)
	before, _, _ := lab_module()
	ir := lab_json(before)
	testing.expect_value(t, strings.count(one, "lab_call_fn_result_propagate_"), 4)
	os.set_env("SLOPPY_SPLIT_BYTES", "1")
	split := generate_c(file, .Program)
	after, _, _ := lab_module()
	testing.expect_value(t, lab_verify(after), "")
	testing.expect(t, ir == lab_json(after))
	// The anonymous input can forward the identical inline error set.
	testing.expect_value(t, strings.count(split, "lab_call_fn_result_propagate_"), 0)
	entries := lab_propagations()
	testing.expect_value(t, len(entries), 3)
	targets: map[string]bool
	for entry in entries {
		targets[entry.target] = true
		testing.expect_value(t, entry.offsets[0], 24)
		testing.expect(t, strings.contains(one, entry.name) && !strings.contains(split, entry.name))
		testing.expect(t, !strings.contains(split, entry.target))
	}
	// Same destination, but Trouble and string use different converters.
	testing.expect_value(t, len(targets), 2)
	members: map[int]bool
	sets := 0
	for maker in lab_makers() {
		if maker.entry == "fn_0_held_reuse_set" && maker.count == 40 do sets += 1
		if !targets[maker.symbol] do continue
		testing.expect_value(t, maker.entry, "fn_0_held_copy_member")
		testing.expect(t, maker.drop != "" && strings.contains(split, maker.drop))
		members[maker.count] = true
	}
	testing.expect(t, members[0] && members[1])
	testing.expect_value(t, sets, 1)
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_split_dying_results :: proc(t: ^testing.T) {
	old, early, layout := lab_enabled, lab_early, c_layout
	defer lab_enabled, lab_early, c_layout = old, early, layout
	size, set := os.lookup_env("SLOPPY_SPLIT_BYTES", context.allocator)
	defer {
		if set do os.set_env("SLOPPY_SPLIT_BYTES", size)
		else do os.unset_env("SLOPPY_SPLIT_BYTES")
	}
	lab_enabled, lab_early = true, true
	os.set_env("SLOPPY_SPLIT_BYTES", "1")
	for borrowed in ([]bool{false, true}) {
		file := new(Source_File)
		file.path, file.text = "dying.slop", `
type Trouble = { text: string }
fn leaf(s: string): Result<int, string> { return Err(s) }
fn forward(s: string): Result<bool, string> {
  let n = try leaf(s)
  return Ok(n > 0)
}
fn both(s: string): Result<int, Trouble | string> { return Err(s) }
fn fresh(s: string): int {
  let n = both(s) else e {
    return match e { _: Trouble => 1, _: string => 2 }
  }
  return n
}
fn bound(r: Result<int, Trouble | string>): int {
  let n = r else e {
    return match e { _: Trouble => 1, _: string => 2 }
  }
  return n
}
fn main() {
  print(debug(forward("x")))
  print(debug(fresh("x")))
  CALL
}
`
		file.text, _ = strings.replace_all(file.text, "CALL", borrowed ? `print(debug(bound(both("x"))))` : "")
		check_program(file)
		testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
		generate_c(file, .Program)
		m, _, _ := lab_module()
		testing.expect_value(t, lab_verify(m), "")
		seen: map[string]bool
		for maker in lab_makers() do if maker.count == 32 do seen[maker.entry] = true
		testing.expect(t, seen["fn_0_held_reuse_err"])
		// A single non-temporary user must veto reuse for the shared symbol.
		testing.expect_value(t, seen["fn_0_held_reuse_set"], !borrowed)
		testing.expect_value(t, seen["fn_0_held_copy_set"], borrowed)
	}
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_split_held_makers :: proc(t: ^testing.T) {
	old, early, layout := lab_enabled, lab_early, c_layout
	defer lab_enabled, lab_early, c_layout = old, early, layout
	size, set := os.lookup_env("SLOPPY_SPLIT_BYTES", context.allocator)
	defer {
		if set do os.set_env("SLOPPY_SPLIT_BYTES", size)
		else do os.unset_env("SLOPPY_SPLIT_BYTES")
	}
	lab_enabled, lab_early = true, true
	file := new(Source_File)
	file.path, file.text = "held.slop", `
fn maybe(n: int): float? {
  if n == 0 { return None }
  return Some(1.5)
}
fn mixed(n: int): Result<bool, int | string> {
  if n == 0 { return Err("problem".upper()) }
  if n < 0 { return Err(n) }
  return Ok(true)
}
fn relay(n: int): Result<int, int | string> {
  let flag = try mixed(n)
  return Ok(if flag { n } else { 0 })
}
fn main() { print(debug(maybe(0))); print(debug(relay(-1))) }
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	os.set_env("SLOPPY_SPLIT_BYTES", "1")
	split := generate_c(file, .Program)
	// A known Err member can be stored directly, but the whole mixed
	// set must select the active member before retaining a pointer.
	testing.expect(t, strings.contains(split, "lab_call_fn_result_propagate_"))
	seen: map[string]bool
	for m in lab_makers() {
		testing.expect(t, m.entry != "fn_0_held_copy_set")
		if m.entry == "fn_0_held_member" do seen["member"] = true
		if strings.has_prefix(m.symbol, "lab_call_fn_result_none_") do seen["none"] = m.kind == .Empty && m.count == 32
		if strings.has_prefix(m.symbol, "lab_call_fn_result_some_word_") do seen["some"] = m.kind == .Held && m.count == 32
	}
	for name in ([]string{"member", "none", "some"}) do testing.expectf(t, seen[name], "missing %s", name)
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_result_direct_layouts :: proc(t: ^testing.T) {
	old, early, layout := lab_enabled, lab_early, c_layout
	defer lab_enabled, lab_early, c_layout = old, early, layout
	lab_enabled, lab_early = true, true
	file := new(Source_File)
	file.path, file.text = "reads.slop", `
type Entry = { text: string }
fn entry(s: string): Result<Entry, string> {
  if s == "" { return Err("missing".upper()) }
  return Ok(Entry { text: s.upper() })
}
fn label(s: string): string {
  let value = entry(s) else err { return err }
  return value.text
}
fn number(n: int): Result<int, Entry> {
  if n < 0 { return Err(Entry { text: "negative".upper() }) }
  return Ok(n)
}
fn show(n: int): string {
  let value = number(n) else err { return err.text }
  return debug(value)
}
fn narrow(n: i32): Result<i32, string> { return Ok(n) }
fn small(n: i32): i32 {
  let value = narrow(n) else { return 0 }
  return value
}
fn maybe(s: string): Result<string?, string> { return Ok(Some(s)) }
fn nested(s: string): string {
  let value = maybe(s) else { return "failed" }
  return value ?? "absent"
}
fn main() {
  print(label("hi"))
  print(show(-1))
  print(debug(small(-4)))
  print(nested("text"))
  if let Err(e) = entry("") { print(e) }
}
`
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	source := generate_c(file, .Program)
	m, _, _ := lab_module()
	testing.expect_value(t, lab_verify(m), "")
	packed := lab_pack(m)
	seen: map[string]bool
	for &f, i in m.functions {
		for &op, pc in f.code {
			if op.op != .Call do continue
			site := &f.calls[op.a]
			if !strings.has_prefix(site.instance, "fn_result_") do continue
			name := string(packed.functions[i].code[pc].callee.name)
			narrow := strings.has_suffix(f.name, "_f_small")
			if (narrow || strings.has_suffix(f.name, "_f_nested")) && strings.has_prefix(site.instance, "fn_result_value_") {
				testing.expect_value(t, site.result, narrow ? .I64 : .Obj)
				testing.expect_value(t, name, tprintf("lab_call_%s", site.instance))
				seen[narrow ? "narrow" : "nested"] = true
			}
			if !strings.has_prefix(name, "lab_result_") do continue
			seen[name] = true
			testing.expect_value(t, site.symbol, tprintf("lab_intrinsic_%s", site.instance))
			testing.expect(t, !strings.contains(source, tprintf("lab_call_%s(", site.instance)))
			field := name == "lab_result_is_ok" || name == "lab_result_is_err" ? "v.tag) == 16" :
			         strings.has_prefix(site.instance, "fn_result_error_") ? "v.as.v_f_Err.sl_p0) == 24" : "v.as.v_f_Ok.sl_p0) == 24"
			testing.expect(t, strings.contains(source, tprintf("_Static_assert(offsetof(sl_Held%s, %s", site.records[1][1:], field)))
		}
	}
	for name in ([]string{"lab_result_is_ok", "lab_result_is_err", "lab_result_get_obj", "lab_result_get_str", "lab_result_get_i64", "narrow", "nested"}) {
		testing.expectf(t, seen[name], "missing %s", name)
	}
}

@(test)
lab_result_read_contracts :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	m := Lab_Module{version = 2, functions = {{
		name = "lab_fn_reads", params = {.Obj}, takes = {false}, records = {"T2", "T1"}, result = .Obj,
		calls = {{instance = "fn_result_value_T1", symbol = "lab_intrinsic_fn_result_value_T1",
		          params = {.Obj}, takes = {false}, records = {"T2", "T1"}, result = .Obj, args = {0}}},
		code = {{op = .Arg, kind = .Obj}, {op = .Call, kind = .Obj}, {op = .Return, a = 1}},
	}}}
	f := &m.functions[0]
	testing.expect_value(t, lab_verify(m), "")
	saved := f.calls[0]
	for name in ([]string{"fn_result_value_T3", "fn_result_value_T1_extra", "fn_result_error_0_T1", "fn_result_is_ok_T1"}) {
		f.calls[0].instance, f.calls[0].symbol = name, aprintf("lab_intrinsic_%s", name)
		testing.expect(t, strings.contains(lab_verify(m), "bad bridge signature"))
	}
	f.calls[0] = saved
	f.calls[0].no_release = true
	testing.expect(t, strings.contains(lab_verify(m), "bad bridge signature"))
	f.calls[0] = saved
	f.calls[0].deferred = true
	testing.expect(t, lab_verify(m) != "")
	f.calls[0] = saved
	f.calls[0].takes = {true}
	testing.expect(t, strings.contains(lab_verify(m), "bad bridge signature"))
	f.calls[0] = saved
	append(&f.calls, saved)
	f.calls[1].records = {"T3", "T1"}
	testing.expect(t, strings.contains(lab_verify(m), "bad bridge signature"))
}
