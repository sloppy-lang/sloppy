package sloppy

import "core:fmt"
import "core:path/filepath"
import "core:strings"

// What a strict test program is made of that isn't the kit's: each test's body as a function, the table of tests the runner reads
// (runtime/sl_tests.c), and the fixtures. It's the same in the compiler for WebAssembly, whose `emit-ll --tests` gives the page a file of
// tests as LLVM IR; building and running one natively is backend_lab_tests.odin's.

// The function a test's body is lowered as: no parameters, nothing returned, and the body the checker checked.
lab_test_fn :: proc(d: ^Test_Decl, i: int) -> ^Fn_Info {
	decl := new(Fn_Decl)
	decl.name = fmt.aprintf("$test_%d", i)
	decl.pos, decl.end = d.pos, d.body.end
	decl.body = d.body
	decl.is_test = true
	f := new(Fn_Info)
	f.pkg, f.name, f.decl = c.root, decl.name, decl
	f.ret, f.state = t_void, .Done
	f.made = d.made
	return f
}

// Builds the test program and gives its path, or says why it can't and exits.
// Instead of `main`: what goes before the first test and after the last, and the table.
lab_ir_tests_main :: proc(p: ^Lab_IR_Program, entries: ^[dynamic]Lab_Function) -> bool {
	begin := Lab_Con{b = lab_entry_begin("sl_tests_begin", 0, .Void), into = -1}
	begin.g = p.gen
	lab_ir_main_start(&begin, p)
	if !begin.ok do return false
	append(entries, lab_entry_end(&begin.b, lab_mem_const(&begin.b, 0)))
	end := Lab_Con{b = lab_entry_begin("sl_tests_end", 0, .Void), into = -1}
	end.g = p.gen
	lab_ir_main_finish(&end, p)
	if !end.ok do return false
	append(entries, lab_entry_end(&end.b, lab_mem_const(&end.b, 0)))
	lab_ir_test_table(p)
	return lab_ir_test_fixtures(p, entries)
}

// The symbol of what the runner keeps about a fixture for a test, SlLabFixture in runtime/sl_tests.c.
@(private = "file")
lab_ir_fixture_symbol :: proc(inst: ^Instance) -> string {return fmt.aprintf("sl_fx_%s", inst.name)}

// A test's `use(name)` of a fixture for it, which calls the runner with the fixture's SlLabFixture, and what that fixture's body says to the
// runner, `provide` and `skip`.
// The fixture a call to `name` reaches, and what in the runtime does it, if it's one.
lab_ir_fixture_target :: proc(p: ^Lab_IR_Program, name: string) -> (target: ^Instance, symbol: string) {
	// What a fixture that held what it provides in a `scope` returns at its end, for a test's or the whole run's: no fixture's own.
	if strings.has_prefix(name, LAB_FIXTURE_HELD) do return nil, "sl_lab_fixture_held"
	for inst in p.gen.lab_fixtures {
		switch name {
		case inst.name: target, symbol = inst, "sl_lab_fixture_use"
		case fmt.tprintf("fn_fixture_provide_%s", inst.name): target, symbol = inst, "sl_lab_fixture_provide"
		case fmt.tprintf("fn_fixture_skip_%s", inst.name): target, symbol = inst, "sl_lab_fixture_skip"
		case fmt.tprintf("fn_fixture_hold_%s", inst.name): target, symbol = inst, "sl_lab_fixture_hold"
		}
	}
	return
}

lab_ir_fixture_call :: proc(p: ^Lab_IR_Program, call: ^Lab_Call) -> (helper: ^Lab_Function, known: bool) {
	target, symbol := lab_ir_fixture_target(p, call.instance)
	if symbol == "" do return nil, false
	c: Lab_Con
	if !lab_con_adapter(&c, p.gen, call) do return nil, true
	// A function's texts are its records too, so only the one with no parameters names the fixture. The others are said in the fixture's own
	// task, which the runner knows it by.
	args := make([dynamic]int, context.temp_allocator)
	if len(call.params) == 0 && target != nil do append(&args, start_static(&c, lab_ir_fixture_symbol(target)))
	for i in 0 ..< len(call.params) do append(&args, i)
	result := lab_con_words(&c, symbol, args[:], .I64)
	lab_mem_op(&c.b, .Return, a = result)
	return lab_con_end(&c), true
}

// What the runner needs of fixtures: a SlLabFixture for each fixture for a test, `sl_test_hosts` for those for the whole run, and in the flags
// that the program can skip a test, as one a fixture skips is.
@(private = "file")
lab_ir_test_fixtures :: proc(p: ^Lab_IR_Program, entries: ^[dynamic]Lab_Function) -> bool {
	for inst in p.gen.lab_fixtures {
		d := Lab_Datum{name = lab_ir_fixture_symbol(inst), bytes = make([]u8, 24)}
		append(&d.refs, Lab_Datum_Ref{0, fmt.aprintf("lab_%s_setup", inst.name), 0})
		name := fmt.aprintf("sl_fx_name_%s", inst.name)
		bytes := make([]u8, len(inst.f.name) + 1)
		copy(bytes, inst.f.name)
		append(&p.const_data, Lab_Datum{name = name, bytes = bytes, fixed = true})
		append(&d.refs, Lab_Datum_Ref{8, name, 0})
		append(&p.const_data, d)
	}
	ROW :: 24
	hosts := Lab_Datum{name = "sl_test_hosts", bytes = make([]u8, max(len(p.gen.lab_hosts), 1) * ROW), fixed = true}
	for inst, i in p.gen.lab_hosts {
		ct := lab_ir_layout(p.gen, inst.ret)
		layout, ok := lab_mem_layout(p.gen, ct)
		if !ok || !lab_result_type(inst.ret) do return false
		key := fmt.aprintf("sl_test_host_key_%d", i)
		bytes := make([]u8, len(inst.f.decl.fixture_key) + 1)
		copy(bytes, inst.f.decl.fixture_key)
		append(&p.const_data, Lab_Datum{name = key, bytes = bytes, fixed = true})
		append(&hosts.refs, Lab_Datum_Ref{i * ROW, key, 0})
		append(&hosts.refs, Lab_Datum_Ref{i * ROW + 8, fmt.aprintf("lab_%s", inst.name), 0})
		at := i64(16 + layout.payload)
		for b in 0 ..< 8 do hosts.bytes[i * ROW + 16 + b] = u8(at >> uint(8 * b))
	}
	append(&p.const_data, hosts)
	count := Lab_Datum{name = "sl_test_host_count", bytes = make([]u8, 8), fixed = true}
	count.bytes[0] = u8(len(p.gen.lab_hosts))
	append(&p.const_data, count)
	return true
}

// `sl_test_rows`: a row of twelve words for each test, as SlTestRow in runtime/sl_tests.c has them.
@(private = "file")
lab_ir_test_table :: proc(p: ^Lab_IR_Program) {
	ROW :: 96
	tests := c.user_ast.tests
	rows := Lab_Datum{name = "sl_test_rows", bytes = make([]u8, max(len(tests), 1) * ROW)}
	texts := 0
	text :: proc(p: ^Lab_IR_Program, rows: ^Lab_Datum, at: int, s: string, texts: ^int) {
		name := fmt.aprintf("sl_test_text_%d", texts^)
		texts^ += 1
		bytes := make([]u8, len(s) + 1)
		copy(bytes, s)
		append(&p.const_data, Lab_Datum{name = name, bytes = bytes, fixed = true})
		append(&rows.refs, Lab_Datum_Ref{at, name, 0})
	}
	word :: proc(rows: ^Lab_Datum, at: int, value: i64) {
		for i in 0 ..< 8 do rows.bytes[at + i] = u8(value >> uint(8 * i))
	}
	skips := false
	for d, i in tests {
		skips = skips || lab_test_skips(d)
		// SL_TEST_FEATURE, SL_TEST_SIM and SL_TEST_BENCHES
		word(&rows, i * ROW + 80, (d.from_feature ? 2 : 0) | (d.is_sim ? 4 : 0) | (lab_test_benches(d) ? 8 : 0))
		at := i * ROW
		append(&rows.refs, Lab_Datum_Ref{at, fmt.aprintf("lab_%s", lab_test_roots[i].inst.name), 0})
		// After the last function there's no `gf` to read (none at all under SLOPPY_LAB_STATE_CHECK=1): the program's own file is the generator's.
		source := path_at(p.gen.fn_state.file, d.pos.offset)
		whole := source
		if abs, err := absolute_path(source, context.temp_allocator); err == nil do whole = abs
		text(p, &rows, at + 8, d.name, &texts)
		text(p, &rows, at + 16, filepath.base(source), &texts)
		text(p, &rows, at + 24, len(d.tags) > 0 ? fmt.tprintf(" %s ", strings.join(d.tags, " ", context.temp_allocator)) : "", &texts)
		text(p, &rows, at + 32, whole, &texts)
		text(p, &rows, at + 40, source, &texts)
		word(&rows, at + 48, i64(d.pos.line))
		word(&rows, at + 56, d.timeout_ms)
		text(p, &rows, at + 64, d.timeout_text, &texts)
		if d.skipped != "" {
			text(p, &rows, at + 72, d.skipped, &texts)
			skips = true
		}
	}
	append(&p.const_data, rows)
	count := Lab_Datum{name = "sl_test_count", bytes = make([]u8, 8), fixed = true}
	word(&count, 0, i64(len(tests)))
	append(&p.const_data, count)
	flags := Lab_Datum{name = "sl_test_flags", bytes = make([]u8, 8), fixed = true}
	word(&flags, 0, (skips || c.fixtures_used ? 1 : 0) | (test_bench ? 2 : 0) | (test_counters ? 4 : 0))
	append(&p.const_data, flags)
}

// Whether a test calls `bench` in its body, which `sloppy test --bench` runs it for, as emit_test_main has it.
@(private = "file")
lab_test_benches :: proc(d: ^Test_Decl) -> bool {
	found := false
	visit := Tree_Visit{data = &found, expr = proc(v: ^Tree_Visit, e: ^Expr) {
		res, is_call := e.res.(Res_Call)
		if is_call && res.f != nil && res.f.pkg == c.prelude && res.f.owner == nil && res.f.name == "bench" do (^bool)(v.data)^ = true
	}}
	tree_visit_block(&visit, d.body)
	return found
}

// Whether a test says `skip`, which goes only directly in its body. Found from the tree, as `lab_test_benches` is, rather than while its body is
// lowered, which would write to what every function's lowering shares.
lab_test_skips :: proc(d: ^Test_Decl) -> bool {
	found := false
	visit := Tree_Visit{data = &found, stmt = proc(v: ^Tree_Visit, s: ^Stmt) {
		if ret, is_return := s.v.(Return_Stmt); is_return && ret.is_skip do (^bool)(v.data)^ = true
	}}
	tree_visit_block(&visit, d.body)
	return found
}
