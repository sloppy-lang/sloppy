package sloppy

import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import "../rt/abi"

// What a test program is made of that isn't the runtime's: each test's body as a function, the fixtures, the table of what there is to run, and a `main` that
// gives that to the runner (rt/suite). It's the same in the compiler for WebAssembly, whose `emit-ll --tests` gives the page a file of tests as LLVM IR;
// building and running one natively is backend_lab_tests.odin's.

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

// A test program's `main`, which the runner does the work of. What another program's does before its own code and after it is two functions that the runner
// calls, as it may run a test in a child, or be one.
lab_ir_tests_main :: proc(p: ^Lab_IR_Program, entries: ^[dynamic]Lab_Function) -> bool {
	main := Lab_Con{b = lab_entry_begin("main", 2), into = -1}
	main.g = p.gen
	main.fn.params[1], main.fn.code[1].kind = .Obj, .Obj
	lab_ir_main_uses(&main, p)
	argc := lab_mem_op(&main.b, .Extend, .I64, 0, value = 1, width = 4)
	status := lab_con_words(&main, "sl_test_main", {argc, 1, start_static(&main, "sl_test_program")}, .I64)
	append(entries, lab_entry_end(&main.b, status))
	for entry in ([]struct {name: string, write: proc(main: ^Lab_Con, p: ^Lab_IR_Program)}{{TESTS_BEGIN, lab_ir_main_start}, {TESTS_END, lab_ir_release_globals}}) {
		made := Lab_Con{b = lab_entry_begin(entry.name, 0, .Void), into = -1}
		made.g = p.gen
		made.fn.c_form = true
		entry.write(&made, p)
		if !made.ok do return false
		append(entries, lab_entry_end(&made.b, lab_mem_const(&made.b, 0)))
	}
	for inst in p.gen.lab_fixtures {
		fixture, data := lab_ir_rows(abi.Test_Fixture, 1, lab_ir_fixture_symbol(inst))
		data.fixed = false // what's the same may be made one where it's constant, and the runner knows a fixture by where this is
		lab_ir_point(&data, &fixture[0].setup, fmt.aprintf("lab_%s_setup", inst.name))
		lab_ir_point_text(p, &data, &fixture[0].name, inst.f.name)
		append(&p.const_data, data)
	}
	return true
}

@(private = "file")
TESTS_BEGIN :: "lab_tests_begin"
@(private = "file")
TESTS_END :: "lab_tests_end"

// The symbol of what the runner knows a fixture for a test by, an `abi.Test_Fixture`.
@(private = "file")
lab_ir_fixture_symbol :: proc(inst: ^Instance) -> string {return fmt.aprintf("sl_fx_%s", inst.name)}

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

// A test's `use(name)` of a fixture for it, which calls the runner with the fixture's `abi.Test_Fixture`, and what that fixture's body says to the
// runner, `provide` and `skip`.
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

// What the runner has to know of coverage, which is worked out in backend_lab_cover_hashes.odin. There's none of what the build isn't for.
Lab_Cover_Told :: struct {
	made_of:   []string, // for each host of a fixture for the whole run, as `abi.Test_Host` has it
	recorded:  []string, // and what its function is recorded as
	functions: []Lab_Cover_Function,
}
Lab_Cover_Function :: struct {
	slot:     int,
	recorded: string,
}

// What the runner is given, `sl_test_program`, once everything else is lowered. `covered` is what lab_cover_finish has to tell it, which is nothing for a page.
lab_ir_test_table :: proc(p: ^Lab_IR_Program, covered: Lab_Cover_Told = {}) {
	g := p.gen
	tests, test_data := lab_ir_rows(abi.Test, len(c.user_ast.tests), "sl_test_rows")
	for d, i in c.user_ast.tests {
		test := &tests[i]
		test.line, test.timeout_ms = i64(d.pos.line), d.timeout_ms
		if d.is_sim do test.flags += {.Sim}
		if lab_test_benches(d) do test.flags += {.Benches}
		lab_ir_point(&test_data, &test.body, fmt.aprintf("lab_%s", lab_test_roots[i].inst.name))
		lab_ir_point_text(p, &test_data, &test.name, d.name)
		// After the last function there's no `gf` to read (none at all under SLOPPY_LAB_STATE_CHECK=1): the program's own file is used.
		path := path_at(g.fn_state.file, d.pos.offset)
		absolute, err := absolute_path(path, context.temp_allocator)
		lab_ir_point_text(p, &test_data, &test.path, path)
		lab_ir_point_text(p, &test_data, &test.source, err == nil ? absolute : path)
		lab_ir_point_text(p, &test_data, &test.file, filepath.base(path))
		if len(d.tags) > 0 do lab_ir_point_text(p, &test_data, &test.tags, fmt.tprintf(" %s ", strings.join(d.tags, " ", context.temp_allocator)))
		if d.timeout_ms > 0 do lab_ir_point_text(p, &test_data, &test.timeout, d.timeout_text)
		if d.skipped != "" do lab_ir_point_text(p, &test_data, &test.skipped, d.skipped)
	}

	hosts, host_data := lab_ir_rows(abi.Test_Host, len(g.lab_hosts), "sl_test_hosts")
	for inst, i in g.lab_hosts {
		host := &hosts[i]
		layout, known := lab_mem_layout(g, lab_ir_layout(g, inst.ret)) // always a `Result<void, Error>`
		assert(known)
		host.error_at = i64(16 + layout.payload)
		lab_ir_point(&host_data, &host.setup, fmt.aprintf("lab_%s", inst.name))
		lab_ir_point_text(p, &host_data, &host.key, inst.f.decl.fixture_key)
		if i < len(covered.recorded) do lab_ir_point_text(p, &host_data, &host.recorded, covered.recorded[i])
		if i < len(covered.made_of) do lab_ir_point_text(p, &host_data, &host.made_of, covered.made_of[i])
	}

	functions, function_data := lab_ir_rows(abi.Test_Function, len(covered.functions), "sl_test_functions")
	for told, i in covered.functions {
		functions[i].slot = i64(told.slot)
		lab_ir_point_text(p, &function_data, &functions[i].recorded, told.recorded)
	}

	given, data := lab_ir_rows(abi.Test_Program, 1, "sl_test_program")
	program := &given[0]
	if test_bench do program.flags += {.Bench}
	if lab_cover_on() do program.flags += {.Cover}
	lab_ir_point_rows(p, &data, &program.tests, test_data)
	lab_ir_point_rows(p, &data, &program.hosts, host_data)
	lab_ir_point_rows(p, &data, &program.functions, function_data)
	lab_ir_point(&data, &program.begin, TESTS_BEGIN)
	lab_ir_point(&data, &program.end, TESTS_END)
	if g.tasks do lab_ir_point(&data, &program.tasks, "sl_test_tasks")
	if test_counters do lab_ir_point(&data, &program.counters, "sl_test_counters")
	append(&p.const_data, data)
}

// Rows to fill in, and the datum that has them. Numbers are written in the rows, and what an address is of, for the linker, with the three below.
@(private = "file")
lab_ir_rows :: proc($Row: typeid, count: int, name: string) -> ([]Row, Lab_Datum) {
	rows := make([]Row, count)
	return rows, {name = name, bytes = slice.to_bytes(rows), fixed = true}
}

@(private = "file")
lab_ir_point :: proc(data: ^Lab_Datum, field: ^abi.Word($Pointer), symbol: string) {
	append(&data.refs, Lab_Datum_Ref{int(uintptr(field) - uintptr(raw_data(data.bytes))), symbol, 0})
}

@(private = "file")
lab_ir_point_text :: proc(p: ^Lab_IR_Program, data: ^Lab_Datum, field: ^abi.Word(cstring), text: string) {
	kept := Lab_Datum{name = fmt.aprintf("%s_text_%d", data.name, len(data.refs)), bytes = make([]u8, len(text) + 1), fixed = true}
	copy(kept.bytes, text)
	append(&p.const_data, kept)
	lab_ir_point(data, field, kept.name)
}

@(private = "file")
lab_ir_point_rows :: proc(p: ^Lab_IR_Program, data: ^Lab_Datum, field: ^abi.Rows($Row), rows: Lab_Datum) {
	field.count = i64(len(rows.bytes) / size_of(Row))
	if field.count == 0 do return
	append(&p.const_data, rows)
	lab_ir_point(data, &field.first, rows.name)
}

// Whether a test calls `bench` in its body, which `sloppy test --bench` runs it for.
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
