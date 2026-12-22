package sloppy

import "core:fmt"
import "core:slice"
import "core:strings"

// What lowering a strict test program's bodies needs, which the rest of the lowering calls on every target: see backend_lab_tests.odin.

// One test, and the function its body is lowered as.
Lab_Test_Root :: struct {
	decl: ^Test_Decl,
	f:    ^Fn_Info,
	inst: ^Instance, // set by each pass
}

// Set only while a strict test program is lowered.
lab_testing: bool
lab_test_roots: []Lab_Test_Root

// The test whose body `f` is, or nil.
lab_test_of :: proc(f: ^Fn_Info) -> ^Test_Decl {
	if !lab_testing do return nil
	for root in lab_test_roots do if root.f == f do return root.decl
	return nil
}

// Starts a pass from the tests, as `lab_ir_pass` starts one from `main`. A test program has tasks: a failed `assert` or a panic then
// ends only the test it's in. One that measures, for `--bench` or `--counters`, has them only where what it measures needs them, or a
// fixture, a `sim test` or a scenario does, as emit_test_main has it: there a failed `assert` in a test's body ends that test by returning,
// and one in a function it calls ends the run. Gives the entry the pass checks for, which is the first test's, or nothing.
lab_ir_test_seed :: proc(g: ^Gen) -> ^Instance {
	g.testing = true
	if !test_measures() || c.fixtures_used do g.needs_tasks = true
	for root in lab_test_roots do g.needs_tasks = g.needs_tasks || root.decl.is_sim || root.decl.from_feature
	first: ^Instance
	for &root in lab_test_roots {
		root.inst = instance(root.f, nil, nil)
		if first == nil do first = root.inst
	}
	// What hosts a fixture for the whole run is reached from `main` with `--fixture KEY`, not from a test.
	for f in c.run_fixtures {
		host := instance(f.pkg.fns[strings.trim_prefix(f.name, "$fixture_use_")], nil, nil)
		append(&g.lab_hosts, host)
	}
	// For `--since`, every function someone wrote, as stock's pass for it has: see `since_roots`.
	if since_everything do since_roots()
	return first
}

// What `lab_ir_pass` sets up for a test's own body, as emit_test does: what `callerName` says in it, and that an `assert` in it ends it.
lab_ir_test_ctx :: proc(ctx: ^Fn_Ctx, f: ^Fn_Info) {
	if d := lab_test_of(f); d != nil do ctx.in_test, ctx.test_name = true, d.name
	if lab_testing do ctx.in_fixture, ctx.run_host = lab_parked_fixture(f) || f.decl.fixture_host, f.decl.fixture_host
}

// A fixture for each test, which `use` starts and which parks at `provide`, as against `$fixture_use_NAME`, which asks for one for the whole run.
lab_parked_fixture :: proc(f: ^Fn_Info) -> bool {return f.decl.is_fixture && !f.decl.fixture_run}

// Whether the strict pass lowers this fixture's function, and if so, notes it for the table.
lab_test_fixture :: proc(g: ^Gen, inst: ^Instance) -> bool {
	if !lab_testing || g.ir_only == nil || len(inst.params) != 0 || len(inst.from) != 0 do return false
	f := inst.f
	if lab_parked_fixture(f) && !slice.contains(g.lab_fixtures[:], inst) do append(&g.lab_fixtures, inst)
	return true
}

// An `assert` directly in a test's `for`, as emit_assert_check has it: what each `for` around it is on, said on a `case:` line, and the
// test goes on to the next item and fails at its end. `names` are the bindings each of those loops names, outermost first.
Lab_Test_Cases :: struct {
	names: []^Binding,
}

// A loop the lowering of a test's own body is in. Only a test's: a lambda in it is lowered apart, as a function of its own.
lab_test_loop_push :: proc(l: ^Lab_Lowering, s: ^Stmt) {
	if gf.fc == nil || !gf.fc.in_test do return
	append(&gf.fc.loops, Test_Loop{s = s, lab = l})
}

lab_test_loop_pop :: proc(l: ^Lab_Lowering) {
	if gf.fc == nil || !gf.fc.in_test do return
	if n := len(gf.fc.loops); n > 0 && gf.fc.loops[n - 1].lab == l do pop(&gf.fc.loops)
}

// Whether an `assert` being lowered is directly in a test's `for`, which is so when the innermost loop around it is a `for` of the test's own body.
lab_test_loop_names :: proc(l: ^Lab_Lowering) -> ^Lab_Test_Cases {
	fc := gf.fc
	if fc == nil || !fc.in_test || l.loop == nil || len(fc.loops) == 0 do return nil
	last := fc.loops[len(fc.loops) - 1]
	if last.lab != l do return nil
	if _, is_for := last.s.v.(For_Stmt); !is_for do return nil
	names := make([dynamic]^Binding, context.temp_allocator)
	for loop in fc.loops {
		if _, is_for := loop.s.v.(For_Stmt); is_for && loop.lab == l do loop_bindings(loop.s, &names)
	}
	cases := new(Lab_Test_Cases, context.temp_allocator)
	cases.names = names[:]
	return cases
}

// The lines of an assertion's pieces, but for the loops' names, which the `case:` line shows. A comparison's own sides are kept, as
// emit_assert_parts keeps them in stock.
lab_test_case_lines :: proc(lines: []Lab_Assert_Line, cases: ^Lab_Test_Cases, e: ^Expr) -> []Lab_Assert_Line {
	out := make([dynamic]Lab_Assert_Line, context.temp_allocator)
	v, binary := e.v.(Binary)
	comparison := binary && (v.op == .Eq || v.op == .Ne || v.op == .Lt || v.op == .Gt || v.op == .Le || v.op == .Ge)
	for line in lines {
		if comparison && (line.expr == v.left || line.expr == v.right) {
			append(&out, line)
			continue
		}
		if res, local := line.expr.res.(Res_Local); local && slice.contains(cases.names, res.binding) do continue
		append(&out, line)
	}
	return out[:]
}

// `  case:  i = 0, x = 2`, each value as the assertion shows one.
lab_test_case_show :: proc(l: ^Lab_Lowering, builder: int, cases: ^Lab_Test_Cases) -> bool {
	for b, i in cases.names {
		t := lab_binding_type(l, b)
		e := new(Expr, context.temp_allocator)
		e.pos, e.end, e.v, e.type, e.res = b.pos, b.pos.offset, Ident{b.name}, t, Res_Local{b}
		// An option is a pair of words, which only lab_option reads.
		if lab_option_type(t) {
			if _, ok := lab_option(l, e); !ok do return false
		} else if _, ok := lab_expr(l, e); !ok do return false
		label := fmt.tprintf("%s%s = ", i == 0 ? "  case:  " : ", ", b.name)
		seen := make(map[^Type]bool, context.temp_allocator)
		if !lab_ir_show(l.gen, lab_canon(t), &seen, true) do return false
		if !lab_assert_show(l, builder, {e, lab_canon(t), label}, joined = i < len(cases.names) - 1) do return false
	}
	return true
}

// `x?` in a test's own body, as emit_try has it there: an error is said, `file:line: test failed with an error: ...`, and the test fails.
lab_test_try :: proc(l: ^Lab_Lowering, e: ^Expr, same_frame_start: bool) -> (result: int, success: bool) {
	t := lab_body_type(l, e)
	if l.early || l.gen.ir_only == nil || !lab_result_type(t) do return 0, false
	err_t := lab_canon(t.args[1])
	seen := make(map[^Type]bool, context.temp_allocator)
	if !lab_ir_show(l.gen, err_t, &seen, true) do return 0, false
	box: int
	if same_frame_start {
		op := lab_call(l, e, false) or_return
		box = lab_invoke(l, op)
	} else do box = lab_result_expr(l, e) or_return
	ok := lab_result_part(l, e, .Is_Ok, box)
	pass := lab_add(l, {op = .When, a = ok})
	base := len(l.temps)
	header := fmt.aprintf("%s:%d: test failed with an error: ", path_at(gf.file, e.pos.offset), e.pos.line)
	key := lab_assert_key()
	// Once a fixture can skip the test, what it failed with is said only if none has: see sl_test_error_write.
	held := c.fixtures_used ? "_held" : ""
	builder := lab_call_at(l, e.pos, {instance = fmt.aprintf("fn_assert_begin%s", held), result = .Obj, records = slice.clone([]string{key, ""}),
	                                  params = slice.clone([]Lab_Kind{.Str}), takes = make([]bool, 1), args = slice.clone([]int{lab_literal(l, header)})})
	failed := lab_result_part(l, e, .Error, box)
	if !lab_test_show(l, e, builder, failed, err_t) do return 0, false
	end := fmt.aprintf("fn_assert_end%s_%s_%d", held, gf.fc.name, len(l.fn.calls))
	// Without tasks, which only a test program that measures can be (see lab_ir_test_seed), it's said, the test is failed, and it returns.
	if !l.gen.tasks do end = "fn_assert_said"
	lab_call_at(l, e.pos, {instance = end, result = .I64, records = slice.clone([]string{"", key}),
	                       params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1), args = slice.clone([]int{builder})})
	lab_release(l, l.temps[base:])
	resize(&l.temps, base)
	if !l.gen.tasks {
		lab_release(l, l.temps[:])
		lab_leave(l, 0, 0)
		lab_add(l, {op = .Return, a = lab_add(l, {op = .Const, kind = .I64})})
	}
	l.fn.code[pass].target = len(l.fn.code)
	if lab_unit_param(prune(t.args[0])) do return lab_add(l, {op = .Const, kind = .I64}), true
	return lab_result_part(l, e, .Value, box), true
}

// What a value says, as `${value}` says it, onto an assertion's text.
@(private = "file")
lab_test_show :: proc(l: ^Lab_Lowering, e: ^Expr, builder, id: int, t: ^Type) -> bool {
	kind := lab_kind(t)
	if lab_ref_option(t) || lab_result_inner(t) do kind = .Obj
	if lab_char_type(t) || lab_float_type(t) || lab_number_type(t) do kind = .I64
	if kind == .Void || kind == .Optional || l.fn.code[id].kind != kind do return false
	call := Lab_Call{result = .I64}
	call.records = slice.clone([]string{"", kind == .Obj ? lab_record_key(t) : "", lab_assert_key(), ""})
	call.params = slice.clone([]Lab_Kind{kind, .Obj, .Str})
	call.args = slice.clone([]int{id, builder, lab_literal(l, "")})
	call.takes = make([]bool, len(call.args))
	call.instance = fmt.aprintf("fn_assert_show_%d_plain", lab_assert_formatter_id(t))
	l.assert_formats[call.instance] = t
	lab_text_call(l, e, call)
	return true
}

// `skip "why"`: said instead of how the test went, and it ends the test, which hasn't failed.
lab_test_skip :: proc(l: ^Lab_Lowering, why: ^Expr) -> bool {
	if l.early || l.gen.ir_only == nil || !gf.fc.in_test || why == nil do return false
	text := lab_expr(l, why) or_return
	if l.fn.code[text].kind != .Str do return false
	lab_call_at(l, why.pos, {instance = "fn_assert_skip", result = .I64, records = slice.clone([]string{"", ""}),
	                         params = slice.clone([]Lab_Kind{.Str}), takes = make([]bool, 1), args = slice.clone([]int{text})})
	lab_end_expr(l)
	return lab_return(l, nil)
}

// Before a call of `any`, what it's bound to, or how it's written, as emit_call says it: see sl_test_any_called_as in runtime/sl_tests.c.
lab_any_label :: proc(l: ^Lab_Lowering, e: ^Expr) {
	label := l.any_named.value == e && l.any_named.name != "_" ? l.any_named.name : ""
	if label == "" && e.pos.offset < e.end && e.end <= len(gf.file.text) do label = gf.file.text[e.pos.offset:e.end]
	place := fmt.aprintf("%s:%d", path_at(gf.file, e.pos.offset), e.pos.line)
	lab_call_at(l, e.pos, {instance = "fn_assert_any_label", result = .I64, records = slice.clone([]string{"", "", ""}),
	                       params = slice.clone([]Lab_Kind{.Str, .Str}), takes = make([]bool, 2),
	                       args = slice.clone([]int{lab_literal(l, label), lab_literal(l, place)})})
}

// The prelude's helpers of `any`, whose panics stock says at the call of `any` that asked (names_callers_place in call_facts.odin).
lab_any_helper :: proc(f: ^Fn_Info) -> bool {
	if f == nil || f.library != "prelude" || f.decl == nil || f.decl.body == nil do return false
	return f.owner == nil && strings.has_prefix(f.name, "$any") || f.owner != nil && f.owner.name == "Choices"
}

// Each statement of a scenario's test is a line of its `.feature` file, which a failure names, as emit_test has it: see sl_step_said.
lab_test_step :: proc(l: ^Lab_Lowering, block: ^Block, s: ^Stmt) -> bool {
	if l.early || l.gen.ir_only == nil || !gf.fc.in_test || gf.emitting == nil do return true
	d := lab_test_of(gf.emitting.f)
	if d == nil || !d.from_feature || d.body != block do return true
	// Its tags and `@skip` change how it's called, and not what it does, so they're in its body too, as emit_test has them, for a watched run
	// to see they changed: said as where it is before its first line is, which that line then says.
	if len(d.tags) > 0 && len(block.stmts) > 0 && block.stmts[0] == s {
		tags := fmt.aprintf("%s%s", strings.join(d.tags, " ", context.temp_allocator), d.skipped != "" ? ", skipped" : "")
		lab_call_at(l, s.pos, {instance = "fn_assert_step", result = .I64, records = slice.clone([]string{"", ""}),
		                       params = slice.clone([]Lab_Kind{.Str}), takes = make([]bool, 1), args = slice.clone([]int{lab_literal(l, tags)})})
	}
	text := gf.file.text[s.pos.offset:]
	if newline := strings.index_byte(text, '\n'); newline >= 0 do text = text[:newline]
	at := fmt.aprintf("%s:%d: the scenario failed at `%s`", path_at(gf.file, s.pos.offset), s.pos.line, strings.trim_space(text))
	lab_call_at(l, s.pos, {instance = "fn_assert_step", result = .I64, records = slice.clone([]string{"", ""}),
	                       params = slice.clone([]Lab_Kind{.Str}), takes = make([]bool, 1), args = slice.clone([]int{lab_literal(l, at)})})
	return true
}

lab_error_type :: proc(t: ^Type) -> bool {
	t := canon(t)
	return t.kind == .Named && t.info == error_info
}

// `provide x` in a fixture for a test: the runner holds `Ok(x)` for the test that asked, and this parks until that test is over. Then the fixture's
// defers run and it returns, as emit_return has it. In a `scope`, where it would wait for that scope's tasks, it isn't strict yet.
lab_fixture_provide :: proc(l: ^Lab_Lowering, e: ^Expr) -> bool {
	if l.early || l.gen.ir_only == nil || e == nil || l.fn.result != .Obj || lab_fixture_in_scope(l) do return false
	ret := gf.fc.ret
	id := lab_maybe_interface(l, e, ret) or_return
	if lab_result_abi(ret) do id = lab_result_coerce(l, e, id, ret) or_return
	if l.fn.code[id].kind != .Obj do return false
	lab_call_at(l, e.pos, {instance = fmt.aprintf("fn_fixture_provide_%s", gf.emitting.name), result = .I64, records = slice.clone([]string{"", lab_record_key(ret)}),
	                       params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1), args = slice.clone([]int{id})})
	lab_finish(l, id)
	lab_add(l, {op = .Return, a = id})
	return true
}

// `provide x` as the last of a `scope` that ends a fixture for a test, as sl_fixture_hold has it: the runner holds `Ok(x)` and this parks until
// the test is over, and then the scope's body goes on, so its end waits for its tasks rather than cancelling them. The function then returns
// nothing, which the runner drops: see lab_fixture_held_return.
lab_fixture_hold :: proc(l: ^Lab_Lowering, e: ^Expr) -> bool {
	if l.early || l.gen.ir_only == nil || e == nil || l.fn.result != .Obj do return false
	ret := gf.fc.ret
	id := lab_maybe_interface(l, e, ret) or_return
	if lab_result_abi(ret) do id = lab_result_coerce(l, e, id, ret) or_return
	if l.fn.code[id].kind != .Obj do return false
	lab_call_at(l, e.pos, {instance = fmt.aprintf("fn_fixture_hold_%s", gf.emitting.name), result = .I64, records = slice.clone([]string{"", lab_record_key(ret)}),
	                       params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1), args = slice.clone([]int{id})})
	lab_end_expr(l)
	return true
}

// Named for each fixture, as each returns its own type.
LAB_FIXTURE_HELD :: "fn_fixture_held_"

// The end of a fixture that held what it provides in a `scope`: the runner has it, so what the function returns is nothing, which the runner
// gives it to return (sl_lab_fixture_held). For one for the whole run, that's its `Ok()`, as sl_test_host reads it.
lab_fixture_held_return :: proc(l: ^Lab_Lowering) -> bool {
	if l.gen.ir_only == nil || !gf.fc.in_fixture || l.fn.result != .Obj || !lab_fixture_in_scope(l) do return false
	at := gf.emitting.f.decl.body.close
	nothing := lab_call_at(l, at, {instance = fmt.aprintf("%s%s", LAB_FIXTURE_HELD, gf.emitting.name), result = .Obj, records = slice.clone([]string{lab_record_key(gf.fc.ret)})})
	lab_finish(l, nothing)
	lab_add(l, {op = .Return, a = nothing})
	return true
}

// `provide x` as the last of a `scope` that ends a fixture for the whole run: x is `$fixtureHostGive(...)`, which says it to the broker and holds
// until the run is over, and gives `Ok()`. Then the scope's body goes on to its end, as for a test's.
lab_fixture_host_hold :: proc(l: ^Lab_Lowering, e: ^Expr) -> bool {
	if l.early || l.gen.ir_only == nil || e == nil do return false
	lab_expr(l, e) or_return
	lab_end_expr(l)
	return true
}

// `skip "why"` in a fixture for a test: each test that uses it is skipped, and it ends with `Err(Error(why))`.
lab_fixture_skip :: proc(l: ^Lab_Lowering, why: ^Expr) -> bool {
	if l.early || l.gen.ir_only == nil || why == nil || gf.fc.run_host || l.fn.result != .Obj do return false
	ret := gf.fc.ret
	if !lab_result_type(ret) || !lab_error_type(ret.args[1]) do return false
	text := lab_expr(l, why) or_return
	if l.fn.code[text].kind != .Str do return false
	lab_call_at(l, why.pos, {instance = fmt.aprintf("fn_fixture_skip_%s", gf.emitting.name), result = .I64, records = slice.clone([]string{"", ""}),
	                         params = slice.clone([]Lab_Kind{.Str}), takes = make([]bool, 1), args = slice.clone([]int{text})})
	box := lab_result_access(l, ret, int(why.pos.line), .Err, text)
	lab_finish(l, box)
	lab_add(l, {op = .Return, a = box})
	return true
}

// Whether this is inside a `scope`'s body, where `provide` holds the scope open until the test is over (sl_fixture_hold).
lab_fixture_in_scope :: proc(l: ^Lab_Lowering) -> bool {
	body := gf.emitting.f.decl.body
	if body == nil || len(body.stmts) == 0 do return false
	_, in_scope := body.stmts[len(body.stmts) - 1].v.(Scope_Stmt)
	return in_scope
}
