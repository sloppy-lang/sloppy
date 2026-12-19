#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

// `sloppy test` in a strict build. Each test's body is lowered as an ordinary function of no arguments, a test fails by panicking, and the kit's
// tests.o (runtime/sl_tests.c) is the program's `main`: it reads `sl_test_rows`, a table this writes as data, and runs what the command line
// chooses, saying what stock's generated `main` says. `sl_tests_begin` and `sl_tests_end` are what a program's `main` does around its body.
//
// What the table can't say yet is refused here, before anything is lowered: see `lab_test_refusal`.

// What a strict test program can't do yet, said once and plainly.
@(private = "file")
lab_test_refusal :: proc(options: Options) -> string {
	return ""
}

// The function a test's body is lowered as: no parameters, nothing returned, and the body the checker checked.
@(private = "file")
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
lab_ir_test_build :: proc(file: ^Source_File, path, runtime: string, options: Options) -> string {
	if why := lab_test_refusal(options); why != "" {
		fmt.eprintln(backend_problem("IR-only test", why))
		os.exit(1)
	}
	if since_identities_out != "" {
		// The child `--since` starts, which lowers every function someone wrote and says what each is: see `lab_cover_finish`. What a build
		// remembers of its passes is for the tests alone.
		test_since, test_cover, since_everything = true, true, true
		lab_ir_passes_path = ""
	}
	// As emit_test_main: asking for tests none of which there are is a mistake, whichever way the program is built.
	asked_for := 0
	for d in c.user_ast.tests {
		in_files := len(test_files) == 0
		for name in test_files do in_files = in_files || name == filepath.base(path_at(file, d.pos.offset))
		if in_files && strings.contains(d.name, test_filter) && tags_choose(d.tags) do asked_for += 1
	}
	if asked_for == 0 && (test_filter != "" || len(test_tags) + len(test_except_tags) > 0) {
		known := make(map[string]bool, context.temp_allocator)
		for d in c.user_ast.tests do for tag in d.tags do known[tag] = true
		message, help := nothing_chosen(known)
		report(file, Pos{0, 1, 1}, 1, message, help)
		stop_on_errors(file)
	}
	// A program with a `sim test` has the simulation in its runtime and libraries: see `lab_sim`.
	for d in c.user_ast.tests do lab_sim = lab_sim || d.is_sim
	defer lab_sim = false
	roots := make([]Lab_Test_Root, len(c.user_ast.tests))
	for d, i in c.user_ast.tests do roots[i] = {decl = d, f = lab_test_fn(d, i)}
	lab_testing, lab_test_roots = true, roots
	defer lab_testing, lab_test_roots = false, nil
	// What a build remembers of its passes is for the program from `main`, not this one.
	if lab_ir_passes_path != "" do lab_ir_passes_path = fmt.aprintf("%s-tests", lab_ir_passes_path)
	// The child `--since` starts writes no program, and the one that started it can be holding this one's directory.
	output := since_identities_out != "" ? "" : fmt.aprintf("%s-tests", ir_run_path(path, runtime, options))
	if err := lab_ir_build(file, runtime, options.lab_plugin, output, options.show_time, options.release); err != "" {
		fmt.eprintln(backend_problem("IR-only build", err))
		os.exit(1)
	}
	return output
}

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

// The kit's runner, which a strict test program links in place of a `main` of its own, runtime/counters.c with it where it measures, and
// runtime/any.c where something reached calls `any`.
lab_ir_test_objects :: proc(p: ^Lab_IR_Program, kit: ^Lab_Kit, objects: ^[dynamic]string) -> string {
	if !lab_testing do return ""
	if stamp, known := lab_kit_stamp(kit, "tests.id"); !known {
		expected := fmt.tprintf("%s:%s:%s:%s", sha256_hex(transmute([]u8)RUNTIME_H), sha256_hex(transmute([]u8)TASKS_LIB.h), sha256_hex(transmute([]u8)SL_TESTS_C),
		                        sha256_hex(transmute([]u8)SNAPSHOT_C))
		if !lab_kit_stamp_right(kit, "tests.id", stamp, expected) do return "missing or stale tests runtime; run prepare29.py"
	}
	append(objects, fmt.aprintf("%s/tests.o", kit.runtime))
	// `--bench` and `--counters` measure with runtime/counters.c, which no other program has.
	if test_bench || test_counters {
		if stamp, known := lab_kit_stamp(kit, "counters.id"); !known {
			expected := fmt.tprintf("%s:%s", sha256_hex(transmute([]u8)COUNTERS_C), sha256_hex(transmute([]u8)COUNTERS_H))
			if !lab_kit_stamp_right(kit, "counters.id", stamp, expected) do return "missing or stale counters runtime; run prepare29.py"
		}
		append(objects, fmt.aprintf("%s/counters.o", kit.runtime))
	}
	if !lab_ir_any_used(p) do return ""
	// Stock can't build this either: any.c needs the simulation, which only a program with a `sim test` has.
	if !lab_sim do return "unsupported: `any` is called, and the program has no `sim test` for it to make values in"
	if stamp, known := lab_kit_stamp(kit, "any.id"); !known {
		expected := fmt.tprintf("%s:%s:%s", sha256_hex(transmute([]u8)RUNTIME_H), sha256_hex(transmute([]u8)TASKS_LIB.h), sha256_hex(transmute([]u8)ANY_C))
		if !lab_kit_stamp_right(kit, "any.id", stamp, expected) do return "missing or stale any.o; `compiler/kit/build.sh` builds it"
	}
	append(objects, fmt.aprintf("%s/any.o", kit.runtime))
	return ""
}

// Whether something reached calls `any`, which is what stock's `any_used` says: one of the built-ins it draws with was lowered.
lab_ir_any_used :: proc(p: ^Lab_IR_Program) -> bool {
	for _, inst in p.gen.ir_only.builtins {
		if inst.f.pkg == c.prelude && inst.f.owner == nil && strings.has_prefix(inst.f.name, "$any") && inst.f.name != "$anyNearest" do return true
	}
	return false
}

SL_TESTS_C :: #load("../runtime/sl_tests.c", string)
