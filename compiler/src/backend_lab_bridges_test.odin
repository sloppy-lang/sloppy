#+build !wasi
#+feature dynamic-literals
package sloppy

import "core:slice"
import "core:strings"
import "core:testing"

@(test)
lab_ref_intrinsics_keep_logical_layouts :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	gen := Gen{lab = {{
		name = "lab_fn_refs", params = {.Str, .Obj}, takes = {true, true}, records = {"T5", "", "T2"}, result = .Obj,
		calls = {
			{instance = "fn_ref_some_T1", params = {.Str}, takes = {true}, result = .Obj, records = {"T1", ""}, args = {0}},
			{instance = "fn_ref_some_T3", params = {.Obj}, takes = {true}, result = .Obj, records = {"T3", "T2"}, args = {1}},
			{instance = "fn_ref_get_T1", params = {.Obj}, takes = {false}, result = .Str, records = {"", "T1"}, args = {2}},
			{instance = "fn_ref_get_T3", params = {.Obj}, takes = {false}, result = .Obj, records = {"T2", "T3"}, args = {3}},
			{instance = "fn_ref_present_T1", params = {.Obj}, takes = {false}, result = .Bool, records = {"", "T1"}, args = {2}},
			{instance = "fn_ref_cast_T4_T1", params = {.Obj}, takes = {false}, result = .Obj, records = {"T4", "T1"}, args = {2}},
			{instance = "fn_ref_none_T4", result = .Obj, records = {"T4"}},
			{instance = "fn_ref_none_T5", result = .Obj, records = {"T5"}},
		},
		code = {{op = .Arg, kind = .Str}, {op = .Arg, kind = .Obj, a = 1}},
	}}}
	f := &gen.lab[0]
	for &site, i in f.calls {
		site.symbol = site.instance
		append(&f.code, Lab_Op{op = .Call, kind = site.result, a = i})
	}
	for id in ([]int{2, 3, 4, 5, 7, 8}) do append(&f.code, Lab_Op{op = .Release, a = id})
	append(&f.code, Lab_Op{op = .Return, a = 9})
	out := strings.builder_make()
	lab_bridges(&gen, &out)
	m := Lab_Module{version = 2, functions = gen.lab[:]}
	testing.expect_value(t, lab_verify(m), "")
	text := strings.to_string(gen.funcs)
	testing.expect(t, !strings.contains(text, "fn_ref_"))
	packed := lab_pack(m).functions[0].code
	for name, i in ([]string{"lab_ref_some_str", "lab_ref_some_obj", "lab_ref_get_str", "lab_ref_get_obj",
	                         "lab_ref_present", "lab_ref_cast", "lab_ref_none", "lab_ref_none"}) {
		testing.expect_value(t, string(packed[i+2].callee.name), name)
		testing.expect_value(t, strings.count(text, tprintf("%s(", name)), 1)
		testing.expect_value(t, f.calls[i].symbol, tprintf("lab_intrinsic_%s", f.calls[i].instance))
	}
	m.tasks = true
	testing.expect(t, strings.contains(lab_verify(m), "missing unwind guard"))
	m.tasks = false
	// Each signature is legal on its own. The get must project the
	// payload type previously transferred into this same optional layout.
	f.calls[2].result, f.calls[2].records[0] = .Obj, "T2"
	testing.expect(t, strings.contains(lab_verify(m), "inconsistent nullable payload"))
	f.calls[2].result, f.calls[2].records[0] = .Str, ""
	for &site in f.calls[:6] {
		site.takes[0] = !site.takes[0]
		testing.expect(t, strings.contains(lab_verify(m), "bad bridge signature"))
		site.takes[0] = !site.takes[0]
	}
	site := &f.calls[5]
	saved := site^
	site.no_release = true
	testing.expect(t, lab_verify(m) != "")
	site^ = saved
	site.symbol = "lab_intrinsic_fn_ref_cast_T1_T4"
	testing.expect(t, lab_verify(m) != "")
	site.instance = "fn_ref_cast_T1_T4"
	testing.expect(t, lab_verify(m) != "")
	site.instance, site.symbol = "fn_unknown", "lab_intrinsic_fn_unknown"
	testing.expect(t, lab_verify(m) != "")
	site^ = saved
	site.result = .Bool
	site.records = {"", "T1"}
	testing.expect(t, strings.contains(lab_verify(m), "bad bridge signature"))
}

@(test)
lab_ref_omit_only_exact_adapters :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	gen := Gen{lab = {{calls = {
		{instance = "fn_ref_none_T99999999", result = .Obj, records = {"T99999999"}},
		{instance = "fn_ref_none_T100000000", result = .Obj, records = {"T100000000"}},
		{instance = "fn_ref_present_T7", params = {.Obj}, takes = {false}, result = .Bool,
		 records = {"", "T7"}, args = {0}, no_release = true},
	}}}}
	for &site in gen.lab[0].calls do site.symbol = site.instance
	out := strings.builder_make()
	lab_bridges(&gen, &out)
	text := strings.to_string(gen.funcs)
	testing.expect_value(t, gen.lab[0].calls[0].symbol, "lab_intrinsic_fn_ref_none_T99999999")
	testing.expect(t, !strings.contains(text, "fn_ref_none_T99999999"))
	for site in gen.lab[0].calls[1:] {
		testing.expect_value(t, site.symbol, tprintf("lab_call_%s", site.instance))
		testing.expect(t, strings.contains(text, site.symbol))
	}
}

@(test)
lab_share_adapters_only_with_matching_sites_and_signatures :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	site :: proc(name: string, line: int) -> Lab_Function {
		key := aprintf("fn_caller_site_%s", name)
		return {name = name, file = "example.slop",
		        calls = {{instance = key, symbol = key, result = .I64, params = slice.clone([]Lab_Kind{.I64}),
		                  takes = make([]bool, 1), args = make([]int, 1)}},
		        code = {{op = .Call, line = line}}}
	}
	gen := Gen{lab = {site("a", 1), site("b", 1), site("c", 2), site("b", 1)}}
	gen.lab[1].calls[0].args[0] = 3
	// The same C conversion on erased pointers needn't have the same
	// layout or ownership contract in the module.
	for i in 0..<6 {
		key := aprintf("fn_convert_%d", i)
		gen.lab_math[key] = "sl_a0 != NULL"
		append(&gen.lab[0].calls, Lab_Call{instance = key, symbol = key, result = .Bool,
		                                  params = slice.clone([]Lab_Kind{.Obj}), takes = slice.clone([]bool{i == 2}),
		                                  records = slice.clone([]string{"", i == 1 ? "T2" : "T1"}),
		                                  no_release = i == 3, deferred = i >= 4})
	}
	out := strings.builder_make()
	lab_bridges(&gen, &out)
	text := strings.to_string(gen.funcs)
	testing.expect_value(t, strings.count(text, "lab_call_fn_caller_site_"), 2)
	testing.expect_value(t, strings.count(text, "lab_call_fn_convert_"), 4)
	testing.expect_value(t, strings.count(text, "lab_defer_fn_convert_"), 2)
	testing.expect_value(t, gen.lab[1].calls[0].args[0], 3)
	for i in ([]int{1, 3}) {
		testing.expect_value(t, gen.lab[i].calls[0].instance, "fn_caller_site_a")
		testing.expect_value(t, gen.lab[i].calls[0].symbol, "lab_call_fn_caller_site_a")
	}
	testing.expect_value(t, gen.lab[2].calls[0].symbol, "lab_call_fn_caller_site_c")
}

@(test)
lab_shared_checks_keep_their_locations :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	gen: Gen
	for file, i in ([]string{"a.slop", "b.slop", "a.slop"}) {
		l := Lab_Lowering{gen = &gen, fn = {file = file}}
		arg := lab_add(&l, {op = .Const, kind = .I64, value = 42})
		e := Expr{pos = {line = 12}}
		lab_option_call(&l, &e, aprintf("fn_text_location_site%d", i), {arg})
		append(&gen.lab, l.fn)
	}
	out := strings.builder_make()
	lab_bridges(&gen, &out)
	text := strings.to_string(gen.funcs)
	testing.expect_value(t, strings.count(text, "lab_call_fn_text_location_"), 1)
	testing.expect(t, is_generated_c_name("fn_0_lab_places"))
	testing.expect(t, strings.contains(text, "sl_where = fn_0_lab_places[sl_a1]"))
	testing.expect(t, strings.contains(text, "\"a.slop:12\",\n\"b.slop:12\",\n}"))
	for fn, i in gen.lab {
		call := fn.calls[0]
		testing.expect_value(t, call.symbol, gen.lab[0].calls[0].symbol)
		testing.expect_value(t, fn.code[call.args[0]].value, i64(42))
		testing.expect_value(t, fn.code[call.args[1]].value, i64(i % 2))
	}
}

// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
lab_split_adapters_carry_their_declarations :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	old := c_layout
	defer c_layout = old
	watch := Lab_Call{instance = "fn_pool_watch", symbol = "fn_pool_watch", result = .Obj}
	begin := Lab_Call{instance = "fn_assert_begin", symbol = "fn_assert_begin", params = {.Str}, result = .Obj}
	gen := Gen{tasks = true, lab = {
		{name = "lab_a", calls = {watch}},
		{name = "lab_b", calls = {begin, watch, {instance = "a", symbol = "a"}}},
	}}
	out := strings.builder_make()
	lab_bridges(&gen, &out)
	testing.expect_value(t, gen.lab[1].calls[2].symbol, "lab_a")
	c_layout = {protos = strings.builder_len(out)}
	strings.write_string(&out, strings.to_string(gen.protos))
	c_layout.funcs = strings.builder_len(out)
	for cut in gen.cuts do append(&c_layout.cuts, Cut{name = cut.name, end = c_layout.funcs + cut.end})
	strings.write_string(&out, strings.to_string(gen.funcs))
	c_layout.tail = strings.builder_len(out)
	strings.write_string(&out, "int main(void) { return 0; }\n")

	// lab_a and lab_b hash to different files. Neither should rely on
	// preceding runtime definitions, or re-emit the other's adapter.
	s := split_c(strings.to_string(out), 3)
	watches, assertions := 0, 0
	for _, i in s.files {
		part := part_text(s, i)
		watches += strings.count(part, "lab_call_fn_pool_watch(")
		assertions += strings.count(part, "lab_call_fn_assert_begin(")
		if strings.contains(part, "lab_call_fn_pool_watch(") {
			testing.expect(t, strings.contains(part, "} LabPoolWatch;"))
			testing.expect(t, strings.contains(part, "static void lab_pool_watch_drop("))
			testing.expect(t, !strings.contains(part, "LabAssert"))
		}
		if strings.contains(part, "lab_call_fn_assert_begin(") {
			testing.expect(t, strings.contains(part, "SlDefer pending; } LabAssert;"))
			testing.expect(t, !strings.contains(part, "LabPoolWatch"))
		}
	}
	testing.expect_value(t, watches, 1)
	testing.expect_value(t, assertions, 1)
}
