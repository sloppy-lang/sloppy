#+build !wasi
#+feature dynamic-literals
package sloppy

import "core:strings"
import "core:testing"

@(test)
lab_verify_repeated_leaf :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	first := Lab_Function{
		name = "lab_fn_first", file = "a.slop", result = "i64", params = {"str"}, takes = {false},
		code = {
			{op = "arg", kind = "str"},
			{op = "const", kind = "i64"},
			{op = "slot", kind = "str_slot", a = 1},
			{op = "const", kind = "bool"},
			{op = "const", kind = "i64", value = 7},
			{op = "add", kind = "i64", a = 4, b = 4, target = 8, line = 10},
			{op = "div", kind = "i64", a = 5, b = 4, line = 11},
			{op = "return", a = 6},
			{op = "panic", a = 5, line = 10},
			{op = "unwind"},
		},
	}
	m := Lab_Module{version = 2, functions = {first, lab_freeze(first)}}
	f := &m.functions[1]
	f.name, f.file = "lab_fn_next", "b.slop"
	f.code[4].value = 9
	f.code[5].line, f.code[6].line, f.code[8].line = 20, 21, 20
	testing.expect_value(t, lab_verify(m), "")
	testing.expect(t, lab_verify_same_body(&first, f))
	// The panic line matches the first function, but not this one's add.
	f.code[8].line = 10
	testing.expect_value(t, lab_verify(m), "lab_fn_next:8: wrong panic location")
	f.code[5].line, f.code[8].line = 0, 0
	testing.expect_value(t, lab_verify(m), "lab_fn_next:8: wrong panic location")
	f.code[5].line, f.code[8].line = 20, 20
	f.file = "b\x00.slop"
	testing.expect_value(t, lab_verify(m), "lab_fn_next: bad source file")
	f.file = "b.slop"
	f.code[6].line = 0
	testing.expect_value(t, lab_verify(m), "lab_fn_next:6: bad division location")
	f.code[6].line = 21
	f.file = ""
	testing.expect_value(t, lab_verify(m), "lab_fn_next:6: bad division location")
	f.file = "b.slop"
	f.code[1].value = 1
	testing.expect_value(t, lab_verify(m), "lab_fn_next:2: invalid empty reference slot")
	f.code[1].value = 0
	f.code[3].value = 2
	testing.expect_value(t, lab_verify(m), "lab_fn_next:3: bad boolean")
	f.code[3].value = 0
	f.code[5].target = 7
	testing.expect_value(t, lab_verify(m), "lab_fn_next:5: wrong overflow edge")
	f.code[5].target = 8
	f.takes[0] = true
	testing.expect_value(t, lab_verify(m), "lab_fn_next:7: unreleased references")
}

@(test)
lab_verify_repeated_calls :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	first := Lab_Function{
		name = "lab_fn_first", result = "i64", params = {"obj"}, takes = {false}, records = {"", "T1"},
		fields = {{owner = "T1", member = "f_label", result = "str"}},
		calls = {{symbol = "lab_call_fn_size", instance = "fn_size", result = "i64",
		          params = {"str"}, takes = {false}, args = {1}}},
		code = {{op = "arg", kind = "obj"}, {op = "field", kind = "str"},
		        {op = "call", kind = "i64"}, {op = "return", a = 2}},
	}
	m := Lab_Module{version = 2, functions = {first, lab_freeze(first)}}
	f := &m.functions[1]
	f.name = "lab_fn_second"
	testing.expect_value(t, lab_verify(m), "")
	testing.expect(t, lab_verify_same_body(&first, f))
	f.calls[0].args = {0}
	testing.expect_value(t, lab_verify(m), "lab_fn_second:2: expected live str value %0")
	f.calls[0].args = {1}
	f.calls[0].takes = nil
	testing.expect_value(t, lab_verify(m), "lab_call_fn_size: bad parameter or ownership count")
	f.calls[0].takes = {false}
	f.calls[0].records = {""}
	testing.expect_value(t, lab_verify(m), "lab_call_fn_size: bad record signature")
	f.calls[0].records = nil
	f.fields[0].owner = "T2"
	testing.expect_value(t, first.fields[0].owner, "T1")
	testing.expect_value(t, lab_verify(m), "lab_fn_second:1: wrong record layout for %0")
	f.fields[0].owner = "T1"
	f.calls[0].takes = {true}
	testing.expect(t, strings.contains(lab_verify(m), "bad bridge signature"))
	f.calls[0].symbol, f.calls[0].instance, f.calls[0].takes = "lab_call_fn_take", "fn_take", {true}
	testing.expect_value(t, lab_verify(m), "lab_fn_second:2: no ownership of %1")
}

@(test)
lab_pack_import_lifetime :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	first := Lab_Function{
		name = "lab_fn_a", result = "i64",
		calls = {{symbol = "lab_call_fn_first", instance = "fn_first", result = "i64"}},
		code = {{op = "call", kind = "i64"}, {op = "return"}},
	}
	m := Lab_Module{version = 2, functions = {first, lab_freeze(first), lab_freeze(first)}}
	m.functions[1].name, m.functions[2].name = "lab_fn_b", "lab_fn_c"
	m.functions[1].calls[0].symbol, m.functions[1].calls[0].instance = "lab_call_fn_second", "fn_second"
	testing.expect_value(t, lab_verify(m), "")
	packed := lab_pack(m, consume_code = true)
	for name, i in ([]string{"lab_call_fn_first", "lab_call_fn_second", "lab_call_fn_first"}) {
		testing.expect_value(t, string(packed.functions[i].code[0].callee.name), name)
	}
}

@(test)
lab_verify_parallel_diagnostics :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	m := Lab_Module{version = 2, functions = {
		{name = "lab_fn_one", result = "i64", code = {{op = "return", a = 4}}},
		{name = "lab_fn_two", result = "i64", code = {{op = "return", a = 5}}},
		{name = "lab_fn_three", result = "i64", code = {{op = "return"}}, calls = {{symbol = "bad"}}},
	}}
	// A later table error must not hide a body error in either half.
	testing.expect_value(t, lab_verify(m, 1), "lab_fn_one:0: expected live i64 value %4")
	m.functions[0].code = {{op = "const", kind = "i64"}, {op = "return"}}
	testing.expect_value(t, lab_verify(m, 1), "lab_fn_two:0: expected live i64 value %5")
	m.functions[1].code = m.functions[0].code
	testing.expect_value(t, lab_verify(m, 1), "bad: invalid call result")
	// More parts than two, and the first of several errors in module order.
	m.functions = make([]Lab_Function, 8)
	for &f, i in m.functions {
		f = {name = aprintf("lab_fn_part%d", i), result = "i64", code = {{op = "const", kind = "i64", value = i64(i)}, {op = "return"}}}
	}
	testing.expect_value(t, lab_verify(m, 2, 4, 6), "")
	for i in ([]int{7, 5, 3, 1}) {
		m.functions[i].code = {{op = "const", kind = "i64", value = i64(i)}, {op = "return", a = 5}}
		testing.expect_value(t, lab_verify(m, 2, 4, 6), tprintf("lab_fn_part%d:1: expected live i64 value %%5", i))
	}
}

@(test)
lab_verify_skipped_owner :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	// Argument 2 is bound at instruction 2, yet the branch could skip
	// both the binding and its release. Argument 1 is loaded after the join.
	m := Lab_Module{version = 2, functions = {{
		name = "lab_fn_skip", result = "i64", params = {"bool", "i64", "str"}, takes = {false, false, true},
		code = {
			{op = "arg", kind = "bool"}, {op = "when", target = 4},
			{op = "arg", kind = "str", a = 2}, {op = "release", a = 2},
			{op = "arg", kind = "i64", a = 1}, {op = "return", a = 4},
		},
	}}}
	testing.expect_value(t, lab_verify(m), "lab_fn_skip:0: owned arguments must be bound at entry")
}

@(test)
lab_verify_div_rem :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	file := Source_File{path = "price.slop"}
	gen := Gen{tasks = true, file = &file}
	l := Lab_Lowering{gen = &gen}
	l.fn = {name = "lab_fn_math", file = "price.slop", result = "i64"}
	a := lab_add(&l, {op = "const", kind = "i64", value = -7})
	b := lab_add(&l, {op = "const", kind = "i64", value = 3})
	q := lab_math_call(&l, .Div, a, b, {line = 9})
	r := lab_math_call(&l, .Rem, q, b, {line = 12})
	lab_add(&l, {op = "return", a = r})
	testing.expect(t, lab_complete(&l))
	testing.expect_value(t, len(l.fn.calls), 0)
	m := Lab_Module{version = 2, tasks = true, functions = {l.fn}}
	testing.expect_value(t, lab_verify(m), "")
	code := lab_pack(m).functions[0].code
	testing.expect_value(t, code[q].op, .Call)
	testing.expect_value(t, string(code[q].callee.name), "lab_div")
	testing.expect_value(t, string(code[q].text[0]), "price.slop:9")
	testing.expect_value(t, string(code[r].callee.name), "lab_rem")
	testing.expect_value(t, string(code[r].text[0]), "price.slop:12")
	testing.expect(t, code[r].args[1] == u16(q) && code[r].args[2] == u16(b))
	l.fn.code[q].line = 0
	testing.expect(t, strings.contains(lab_verify(m), "bad division location"))
	l.fn.code[q].line = 9
	l.fn.code[r+1] = {op = "return", a = r}
	testing.expect(t, strings.contains(lab_verify(m), "missing unwind guard"))
}

@(test)
lab_packed_sites_keep_their_function_file :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	code := [dynamic]Lab_Op{
		{op = "const", kind = "i64", value = 42},
		{op = "div", kind = "i64", line = 123456},
		{op = "rem", kind = "i64", line = 123456},
		{op = "return", a = 2},
	}
	m := Lab_Module{version = 2, functions = {
		{name = "lab_fn_first", file = "a:é/one file.slop", result = "i64", code = code},
		{name = "lab_fn_second", file = "other.slop", result = "i64", code = code},
	}}
	testing.expect_value(t, lab_verify(m), "")
	view := lab_pack(m)
	for i in 1 ..= 2 {
		testing.expect_value(t, string(view.functions[0].code[i].text[0]), "a:é/one file.slop:123456")
		testing.expect_value(t, string(view.functions[1].code[i].text[0]), "other.slop:123456")
	}
}

@(test)
lab_pack_consumes_private_code :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	m := Lab_Module{version = 2, functions = {{
		name = "lab_fn_overflow", result = "i64", file = "price.slop",
		code = {
			{op = "const", kind = "i64", value = -17},
			{op = "mul", kind = "i64", target = 5, line = 4},
			{op = "sub", kind = "i64", a = 1, target = 7, line = 5},
			{op = "add", kind = "i64", a = 2, target = 9, line = 6},
			{op = "return", a = 3},
			{op = "panic", a = 1, line = 4}, {op = "unwind"},
			{op = "panic", a = 2, line = 5}, {op = "unwind"},
			{op = "panic", a = 3, line = 6}, {op = "unwind"},
		},
	}}}
	testing.expect_value(t, lab_verify(m), "")
	storage := rawptr(raw_data(m.functions[0].code))
	code := lab_pack(m, consume_code = true).functions[0].code
	when ODIN_OS == .Linux && ODIN_ARCH == .amd64 {
		testing.expect(t, m.functions[0].code == nil && rawptr(raw_data(code)) == storage)
	}
	testing.expect_value(t, code[0].value, i64(-17))
	testing.expect(t, code[0].callee == nil && code[0].text == {} && code[0].args == {})
	for message, i in ([]string{"integer overflow in *", "integer overflow in -", "integer overflow in +"}) {
		panic_op := code[5+2*i]
		testing.expect_value(t, string(panic_op.text[1]), message)
	}
}

@(test)
lab_division_in_another_file_keeps_its_site :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	file := Source_File{parts = {{path = "values.slop", start = 0}, {path = "use.slop", start = 40}}}
	ctx := Fn_Ctx{name = "use"}
	gen := Gen{file = &file, fc = &ctx}
	l := Lab_Lowering{gen = &gen, fn = {file = "use.slop"}}
	for op in ([]Binary_Op{.Div, .Rem}) {
		id := lab_math_call(&l, op, 0, 1, {offset = 15, line = 1})
		testing.expect_value(t, l.fn.code[id].op, "call")
		id = lab_math_call(&l, op, 0, 1, {offset = 55, line = 1})
		testing.expect_value(t, l.fn.code[id].op, op == .Div ? "div" : "rem")
	}
}

@(test)
lab_verify_owned_join :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	m := Lab_Module{version = 2, functions = {{
		name = "lab_fn_join", params = {"obj", "obj"}, takes = {false, false},
		result = "obj", records = {"T1", "T1", "T1"},
		code = {
			{op = "arg", kind = "obj"},
			{op = "arg", kind = "obj", a = 1},
			{op = "const", kind = "i64"},
			{op = "slot", kind = "obj_slot", a = 2},
			{op = "const", kind = "bool"},
			{op = "when", a = 4, target = 9},
			{op = "retain"},
			{op = "store", a = 3},
			{op = "jump", target = 11},
			{op = "retain", a = 1},
			{op = "store", a = 3, b = 1},
			{op = "load", kind = "obj", a = 3},
			{op = "return", a = 11},
		},
	}}}
	testing.expect_value(t, lab_verify(m), "")
	f := &m.functions[0]
	f.records[2] = "T2"
	testing.expect(t, strings.contains(lab_verify(m), "wrong record layout"))
	f.records[2] = "T1"
	f.code[6].op = "loop"
	testing.expect(t, strings.contains(lab_verify(m), "no ownership"))
	f.code[6].op = "retain"
	f.code[12] = {op = "load", kind = "obj", a = 3}
	testing.expect(t, strings.contains(lab_verify(m), "empty reference slot"))
	f.code[11] = {op = "store", a = 3}
	testing.expect(t, strings.contains(lab_verify(m), "overwrite of owned slot"))
}

@(test)
lab_slot_loan_unwind :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	g := Gen{tasks = true}
	l := Lab_Lowering{gen = &g}
	l.fn = {name = "lab_fn_loan", result = "i64"}
	a := lab_argument(&l, "str", true)
	b := lab_argument(&l, "str", true)
	slot := lab_join_slot(&l, "str")
	lab_join_store(&l, slot, a, "str")
	l.owned[0] = slot
	append(&l.fn.calls, Lab_Call{instance = "fn_finish", symbol = "lab_defer_fn_finish", deferred = true})
	lab_add(&l, {op = "defer_push"})
	append(&l.defers, Lab_Op{op = "defer_call"})
	value := lab_local_read(&l, slot, "str")
	append(&l.fn.calls, Lab_Call{instance = "fn_size", symbol = "lab_call_fn_size", result = "i64",
	                            args = {value}, params = {"str"}, takes = {false}})
	size := lab_invoke(&l, {op = "call", a = 1, kind = "i64"})
	lab_end_expr(&l)
	// As for scope cancel and wait, two sites can share argument storage.
	// Use a value following the loan, whose instruction index will change.
	args := []int{size}
	for _ in 0..<2 {
		append(&l.fn.calls, Lab_Call{instance = "fn_use", symbol = "lab_call_fn_use", result = "i64",
		                            args = args, params = {"i64"}, takes = {false}})
		lab_invoke(&l, {op = "call", a = len(l.fn.calls)-1, kind = "i64"})
	}
	lab_finish(&l)
	lab_add(&l, {op = "return", a = size})
	testing.expect(t, lab_complete(&l))
	m := Lab_Module{version = 2, tasks = true, functions = {l.fn}}
	testing.expect_value(t, lab_verify(m), "")
	code := l.fn.code[:]
	testing.expect_value(t, code[value+1].op, "call")
	testing.expect_value(t, code[value+3].op, "store")
	// The slot and b were originally shared by the call and defer guards.
	// The first failure runs the defer, then drops b before the loan.
	tail := code[code[value+2].target:]
	testing.expect_value(t, tail[0].op, "defer_call")
	testing.expect(t, tail[1].op == "release" && tail[1].a == b)
	testing.expect(t, tail[2].op == "release" && tail[2].a == value)
}

@(test)
lab_exits_share_their_cleanup :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	gen := Gen{tasks = true}
	l := Lab_Lowering{gen = &gen}
	l.fn = {name = "lab_fn_tails", result = "i64"}
	a, b, c := lab_argument(&l, "str", true), lab_argument(&l, "str", true), lab_argument(&l, "str", true)
	d := lab_argument(&l, "str", true)
	guards: [5]int
	expected := [5][]int{{d, c, b, a}, {c, b, a}, {d, b, a}, {b, a}, {a}}
	for list, i in expected {
		// The same owners, with c and d as locals or as temporaries.
		clear(&l.owned)
		clear(&l.temps)
		#reverse for id in list do append(i == 2 && id == d ? &l.temps : &l.owned, id)
		guards[i] = lab_add(&l, {op = "guard"})
	}
	testing.expect(t, lab_complete(&l))
	for list, i in expected {
		pc, n := l.fn.code[guards[i]].target, 0
		for l.fn.code[pc].op != "unwind" {
			op := l.fn.code[pc]
			if op.op == "jump" {
				testing.expect(t, op.target > pc)
				pc = op.target
				continue
			}
			testing.expect_value(t, op.op, "release")
			testing.expect(t, n < len(list) && op.a == list[n])
			n += 1
			pc += 1
		}
		testing.expect_value(t, n, len(list))
	}
	releases := 0
	for op in l.fn.code do if op.op == "release" do releases += 1
	testing.expect_value(t, releases, 5) // a, b, c, and d above c and above b
}

@(test)
lab_slot_loan_repeated_read :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	l := Lab_Lowering{}
	l.fn = {name = "lab_fn_reads", result = "bool"}
	a := lab_argument(&l, "str", true)
	slot := lab_join_slot(&l, "str")
	lab_join_store(&l, slot, a, "str")
	l.owned[0] = slot
	first := lab_local_read(&l, slot, "str")
	second := lab_local_read(&l, slot, "str")
	same := lab_add(&l, {op = "equal", kind = "bool", a = first, b = second})
	lab_end_expr(&l)
	lab_release(&l, l.owned[:])
	lab_add(&l, {op = "return", a = same})
	testing.expect(t, lab_complete(&l))
	testing.expect_value(t, lab_verify({version = 2, functions = {l.fn}}), "")
	testing.expect_value(t, l.fn.code[first+1].op, "retain")
	testing.expect_value(t, l.fn.code[second+1].op, "equal")
}

@(test)
lab_verify_cleanup_cell :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	m := Lab_Module{version = 2, tasks = true, functions = {{
		name = "lab_fn_cell", params = {"str"}, takes = {true}, result = "str",
		calls = {{instance = "fn_check", symbol = "lab_call_fn_check", result = "i64"}},
		code = {
			{op = "arg", kind = "str"},
			{op = "const", kind = "i64"},
			{op = "slot", kind = "str_slot", a = 1},
			{op = "store", a = 2},
			{op = "call", kind = "i64"},
			{op = "guard", target = 8},
			{op = "load", kind = "str", a = 2},
			{op = "return", a = 6},
			{op = "load", kind = "str", a = 2},
			{op = "release", a = 8},
			{op = "unwind"},
		},
	}}}
	testing.expect_value(t, lab_verify(m), "")
	code := m.functions[0].code[:]
	code[9].a = 0
	testing.expect(t, strings.contains(lab_verify(m), "invalid cleanup"))
	code[9].a = 8
	code[8].kind = "i64"
	testing.expect(t, strings.contains(lab_verify(m), "invalid cleanup"))
}

@(test)
lab_verify_result_pair :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	m := Lab_Module{version = 2, tasks = true, functions = {{
		name = "lab_fn_pair", result = "i64",
		calls = {{instance = "fn_pair_source", symbol = "lab_call_fn_pair_source", result = "optional"}},
		code = {
			{op = "const", kind = "bool"},
			{op = "when", target = 2},
			{op = "call", kind = "i64"},
			{op = "payload", kind = "i64", a = 2},
			{op = "guard", target = 6},
			{op = "return", a = 3},
			{op = "unwind"},
		},
	}}}
	testing.expect_value(t, lab_verify(m), "")
	code := m.functions[0].code[:]
	code[1].target = 3
	testing.expect(t, strings.contains(lab_verify(m), "branch into call result"))
	code[1].target = 2
	code[3].a = 0
	testing.expect(t, strings.contains(lab_verify(m), "invalid call payload"))
	code[3].a = 2
	code[4].op = "loop"
	testing.expect(t, strings.contains(lab_verify(m), "missing unwind guard"))
	code[3].op = "loop"
	testing.expect(t, strings.contains(lab_verify(m), "missing call payload"))
}

@(test)
lab_verify_stack_arguments :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	m := Lab_Module{version = 2, functions = {{name = "lab_fn_stack", result = "i64"}}}
	f := &m.functions[0]
	for i in 0..<LAB_MAX_PARAMS {
		append(&f.params, "i64")
		append(&f.takes, false)
		append(&f.code, Lab_Op{op = "arg", kind = "i64", a = i})
	}
	append(&f.code, Lab_Op{op = "return", a = LAB_MAX_PARAMS-1})
	testing.expect_value(t, lab_verify(m), "")
	append(&f.params, "i64")
	append(&f.takes, false)
	testing.expect(t, strings.contains(lab_verify(m), "bad parameter or ownership count"))
}

@(test)
lab_verify_wide_join :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	module := Lab_Module{version = 2, functions = {{
		name = "lab_fn_large", result = "str", params = {"str"}, takes = {false},
		code = {{op = "arg", kind = "str"}},
	}}}
	f := &module.functions[0]
	for len(f.code) < 510 do append(&f.code, Lab_Op{op = "const", kind = "bool"})
	append(&f.code, Lab_Op{op = "when", a = 509, target = 513})
	append(&f.code, Lab_Op{op = "retain", a = 0})
	append(&f.code, Lab_Op{op = "release", a = 0})
	append(&f.code, Lab_Op{op = "retain", a = 0})
	append(&f.code, Lab_Op{op = "return", a = 0})
	testing.expect_value(t, lab_verify(module), "")
	// Incoming ownership is an independent snapshot even beyond PC 255.
	f.code[512] = {op = "const", kind = "i64"}
	testing.expect(t, strings.contains(lab_verify(module), "incompatible join"))
	resize(&f.code, LAB_VERIFY_LIMIT)
	testing.expect(t, strings.contains(lab_verify(module), "bad frame size"))
}

@(test)
lab_verify_cross_word_join :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	m := Lab_Module{version = 2, functions = {{
		name = "lab_fn_words", result = "i64",
		code = {{op = "const", kind = "i64"}, {op = "const", kind = "bool"}},
	}}}
	f := &m.functions[0]
	for len(f.code) < 62 do append(&f.code, Lab_Op{op = "const", kind = "i64"})
	append(&f.code, Lab_Op{op = "unless", a = 1, target = 129})
	for len(f.code) < 129 do append(&f.code, Lab_Op{op = "const", kind = "i64"})
	append(&f.code, Lab_Op{op = "return"})
	testing.expect_value(t, lab_verify(m), "")
	// Bit zero of word zero survives the join; neither edge of the
	// next word does. A check against just the low bits would accept 64.
	for a in ([]int{63, 64, 127, 128}) {
		f.code[129].a = a
		testing.expect(t, strings.contains(lab_verify(m), "expected live i64 value"))
	}
}

@(test)
lab_verify_frame_over_previous_bound :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	module := Lab_Module{version = 2, functions = {{
		name = "lab_fn_large", result = "i64",
	}}}
	f := &module.functions[0]
	// A straight-line frame larger than the old 8192 combined bound.
	for len(f.code) < 8193 do append(&f.code, Lab_Op{op = "const", kind = "i64"})
	append(&f.code, Lab_Op{op = "return", a = len(f.code) - 1})
	testing.expect_value(t, lab_verify(module), "")
}

@(test)
lab_verify_revisits_loop_header :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	module := Lab_Module{version = 2, functions = {{
		name = "lab_fn_loop", result = "i64",
		code = {
			{op = "const", kind = "i64"},
			{op = "const", kind = "bool"},
			{op = "unless", a = 1, target = 3},
			{op = "slot", kind = "slot", a = 0},
			{op = "loop"},
			{op = "load", kind = "i64", a = 3},
			{op = "when", a = 1, target = 8},
			{op = "jump", target = 4},
			{op = "return", a = 0},
		},
	}}}
	testing.expect_value(t, lab_verify(module), "")
	// The first visit to the load succeeds. Only the later backedge
	// reveals that a path skipped initialization of the slot.
	module.functions[0].code[2].target = 7
	testing.expect(t, strings.contains(lab_verify(module), "expected live slot"))
	// Move the slot into the second availability word. The only change
	// at the loop header is in that word, and must still requeue the load.
	f := &module.functions[0]
	tail := f.code[3:]
	code := make([dynamic]Lab_Op, 0, 70)
	append(&code, ..f.code[:2])
	for len(code) < 63 do append(&code, Lab_Op{op = "const", kind = "i64"})
	append(&code, Lab_Op{op = "unless", a = 1, target = 64})
	append(&code, ..tail)
	f.code = code
	f.code[66].a = 64
	f.code[67].target, f.code[68].target = 69, 65
	testing.expect_value(t, lab_verify(module), "")
	f.code[63].target = 68
	testing.expect(t, strings.contains(lab_verify(module), "expected live slot"))
}

@(test)
lab_verify_borrow_survives_argument_transfer :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	module := Lab_Module{version = 2, functions = {{
		name = "lab_fn_alias", result = "bool", params = {"obj"}, takes = {true}, records = {"", "T1"},
		fields = {{owner = "T1", member = "f_name", result = "str"}},
		calls = {{
			instance = "fn_check", symbol = "lab_call_fn_check", result = "bool",
			params = {"obj", "str"}, takes = {true, false}, records = {"", "T1", ""}, args = {0, 1},
		}},
		code = {
			{op = "arg", kind = "obj"},
			{op = "field", kind = "str", a = 0},
			{op = "retain", a = 1},
			{op = "call", kind = "bool"},
			{op = "release", a = 1},
			{op = "return", a = 3},
		},
	}}}
	testing.expect_value(t, lab_verify(module), "")
	f := &module.functions[0]
	f.calls[0].records[1] = "T2"
	testing.expect(t, strings.contains(lab_verify(module), "wrong record layout"))
	f.calls[0].records[1] = "T1"
	// The callee may release the object before it reads the borrowed name.
	f.code[2] = {op = "const", kind = "i64"}
	testing.expect(t, strings.contains(lab_verify(module), "expired field borrow"))
}

@(test)
lab_verify_deferred_failure_owes_return_value :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	module := Lab_Module{version = 2, tasks = true, functions = {{
		name = "lab_fn_pick", result = "str", params = {"str"}, takes = {true},
		calls = {{instance = "fn_finish", symbol = "lab_defer_fn_finish", deferred = true}},
		code = {
			{op = "arg", kind = "str"},
			{op = "defer_push"},
			{op = "defer_call"},
			{op = "guard", target = 5},
			{op = "return", a = 0},
			{op = "release", a = 0},
			{op = "unwind"},
		},
	}}}
	testing.expect_value(t, lab_verify(module), "")
	module.functions[0].code[3].target = 6
	testing.expect(t, strings.contains(lab_verify(module), "unreleased references"))
}
