package sloppy

// The strict build's driver: the passes that lower a program from `main`, its tests or a rule, again until what they reach stops growing.
// Apart from codegen.odin so it outlives the C generator.

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

rule_root_names: [dynamic]string

// Select the same concrete checked body as a Marshal intrinsic, before
// publishing the caller. Its logical signature is verified with the module.
lab_ir_codec_target :: proc(inst: ^Instance) -> ^Instance {
	if inst.f.name == "$wireOf" do return wire_target(inst)
	return marshal_target(inst, inst.f.name)
}

// A codec held in a table or chosen by a tag consumes the stored value,
// even when its ordinary checked body borrows a parameter.
lab_ir_wire_method :: proc(t: ^Type, name, node: string) -> ^Instance {
	saved := enter_node(node)
	defer gf.node = saved
	return marshal_target_of(t, name)
}

// The wire carries no tag for a closed set. Writers select on the stored
// tag, readers on the same wire-kind test used by unmarshal_union.
lab_ir_union_codec :: proc(gen: ^Gen, inst: ^Instance, t: ^Type) -> bool {
	p := gen.ir_only
	if inst in p.choices do return true
	owned :: proc(p: ^Lab_IR_Program, target: ^Instance) -> string {
		name := aprintf("lab_method_%s", target.name)
		p.methods[name] = target
		return name
	}
	choice: Builtin_Choice
	reading := inst.f.name == "$unmarshal"
	seen := make(map[^Named_Info]bool, context.temp_allocator)
	takes: bit_set[Wire_Kind]
	if reading {
		choice.asks = owned(p, instance(marshal_helper("$unionKind"), nil, nil))
	}
	arms: [dynamic]Builtin_Arm
	for m, i in type_members(t) {
		if lab_interface(m) || !lab_ir_require(gen, m) do return false
		target := marshal_target_of(m, inst.f.name)
		if target == nil || target.f.decl.body == nil || !lab_ir_require(gen, target.ret) do return false
		entry := new_clone(target^)
		entry.name = owned(p, target)
		if !reading {
			append(&arms, Builtin_Arm{i, i, entry, ""})
			continue
		}
		convert := lab_ir_conversion(gen, target.ret, inst.ret)
		if convert == "" do return false
		kinds := wire_kinds(m, &seen)
		takes += kinds
		for k in kinds do append(&arms, Builtin_Arm{int(k), -1, entry, convert})
	}
	if len(arms) == 0 do return false
	choice.arms, choice.takes = arms[:], int(transmute(u8)takes)
	p.choices[inst] = choice
	return true
}

lab_ir_widen_handed :: proc(to: []^Type, asks: u64) {
	widen_handed(to, asks)
}

lab_ir_method_types :: proc(res: Res_Call) -> (to: []^Type, ok: bool) {
	to = make([]^Type, len(res.to))
	for t, i in res.to {
		to[i] = mono(t)
		if !lab_result_closed(to[i]) do return
	}
	widen_handed(to, res.asks)
	return to, true
}

// A default's Self or a bounded type parameter may now be concrete.
// As in finish_call, preserve the checked call for other specializations.
lab_ir_bound_call :: proc(res: Res_Call, iface: ^Named_Info = nil, said: ^^Type = nil) -> Res_Call {
	if res.receiver == nil do return nil
	to, ok := lab_ir_method_types(res)
	if !ok do return nil
	own, from, args := bound_method(res.f, res.receiver, res.from, to)
	if own == nil || own.owner == nil || len(own.params) < len(res.slots) do return nil
	if iface != nil {
		if own.owner != iface || len(own.params) != len(res.slots) do return nil
		if said != nil do said^ = canon_in(res.f.ret, res.from, to)
	} else if own.owner.kind == .Interface do return nil
	slots := res.slots
	if len(own.params) > len(res.slots) {
		slots = make([]^Expr, len(own.params))
		copy(slots, res.slots)
	}
	// The interface's asks were applied before remapping type positions.
	return res_call_with(own, from, args, slots, res.receiver, 0)
}

// A slot belongs to one specialization, even when no argument or result
// carries the method's type parameter. Keep variants distinct as in dispatch.
lab_ir_method_args :: proc(res: Res_Call) -> (given: []^Type, key: string, ok: bool) {
	to, closed := lab_ir_method_types(res)
	if !closed do return
	given = method_args(res.f, res.from, to)
	key = res.f.name
	for t in given {
		key = aprintf("%s,%s", key, key_telling_variants(t))
		// Representation keys collapse every callback to `fn`. As in
		// find_instance, the body can observe the full signature.
		if has_a_fn_type(t) do key = aprintf("%s;%s", key, described_name(t))
	}
	return given, key, true
}

lab_ir_method_instance :: proc(own: ^Fn_Info, args, given: []^Type, node: string) -> ^Instance {
	saved := enter_node(node)
	defer gf.node = saved
	body := own.taken != nil ? own.taken : own
	ready_body(body)
	if body.state != .Done || own.taken != nil && body.decl.reads_types do return nil
	if len(given) == 0 do return lab_ir_instance(own, own_params(own), args)
	from := slice.concatenate([][]^Type{own_params(own), own.tparams})
	to := slice.concatenate([][]^Type{args, own_type_args(own, args, given)})
	return lab_ir_instance(own, from, to)
}

lab_ir_dispatch_need :: proc(node: string) {
	if c.started_lets > 0 do needs(node)
}

// A typed arm in a generic body can be impossible in this instance.
// Use the same conformance queries as pattern_test, without emitting a test.
lab_ir_pattern_miss :: proc(p: ^Pattern, subject: ^Type) -> bool {
	if _, typed := p.v.(Pat_Typed); !typed do return false
	t, target := canon(subject), canon(mono(c.pattern_types[p]))
	if asking_for_interface(target, t) {
		ask := Lab_Interface_Match{target = target}
		items := t.kind == .Set ? lab_result_members(t) : []^Type{t}
		for m, index in items {
			i := t.kind == .Set ? index : -1
			if types_equal(m, target) {
				append(&ask.cases, Lab_Interface_Case{i, "", true})
			} else if lab_interface(m) && (implements_here(m, target) || could_be_both(m, target)) {
				name := lab_ir_lookup(&g, m, target)
				if name == "" do return false
				append(&ask.cases, Lab_Interface_Case{i, name, true})
			} else if implements_here(m, target) {
				if i < 0 {
					gf.fc.lab_matches[p] = ask
					return false
				}
				name := lab_ir_conversion(&g, m, target)
				if name == "" do return false
				append(&ask.cases, Lab_Interface_Case{i, name, false})
			}
		}
		if len(ask.cases) == 0 do return true
		gf.fc.lab_matches[p] = ask
		return false
	}
	if lab_interface(target) && types_equal(t, target) do gf.fc.lab_matches[p] = {target = target}
	if t.kind == .Set do return !has_member(t, target)
	if target.kind == .Variant do return type_key(t.kind == .Variant ? parent_of(t) : t) != type_key(parent_of(target))
	return type_key(t) != type_key(target)
}

lab_ir_condition :: proc(e: ^Expr) -> (taken, known: bool) {
	return known_condition(e)
}

lab_ir_mark :: proc(res: Res_Call) {
	g.marks[strings.clone(marked_key(res.to))] = true
}

// `--time` on a strict build: wall time of each stage since the previous one.
lab_stage_on: bool
lab_stage_at: time.Tick

lab_stage :: proc(name: string, detail := "") {
	if !lab_stage_on do return
	now := time.tick_now()
	fmt.eprintfln("strict: %-10s %6.1f ms%s%s", name, time.duration_milliseconds(time.tick_diff(lab_stage_at, now)), detail == "" ? "" : "  ", detail)
	lab_stage_at = now
}

// Where a strict build remembers the state its last pass started from: see `lab_ir_build`.
lab_ir_passes_path: string

// What a pass starts from, the same however it got there.
lab_ir_state :: proc(tasks: bool) -> string {
	lines := make([dynamic]string, context.temp_allocator)
	for mark in marks_known do append(&lines, aprintf("mark %s\n", mark))
	slice.sort(lines[:])
	return strings.concatenate({tasks ? "tasks true\n" : "tasks false\n", strings.concatenate(lines[:], context.temp_allocator)})
}

// The checked tree is the input. Discover callees as their calls are
// lowered, without asking for prototypes, C layouts or wrapper bodies.
lab_ir_program :: proc(file: ^Source_File, program: ^Lab_IR_Program, roots: []Rule_Root = nil, start: ^Lab_IR_Start = nil) -> string {
	kept := marks_known
	marks_known = make(map[string]bool)
	defer marks_known = kept
	tasks := false
	walked := start != nil && start.walked && len(c.walked_marks) > 0
	if start != nil {
		tasks = start.tasks
		for key in start.marks do marks_known[key] = true
	}
	if walked do for key in c.walked_marks do marks_known[key] = true
	for {
		if start != nil && start.until != "" && lab_ir_state(tasks) == start.until {
			start.reached = true
			return ""
		}
		state := start != nil ? lab_ir_state(tasks) : ""
		problem := lab_ir_pass(file, program, tasks, roots)
		if len(roots) > 0 && g.needs_tasks do return "build-time evaluator needs tasks"
		retry := !tasks && g.needs_tasks
		why := retry ? "tasks" : ""
		tasks ||= g.needs_tasks
		// A newly reachable $mark selects another branch, which may
		// introduce marks of its own. Keep only a stable walk.
		for key in g.marks {
			if key in marks_known do continue
			marks_known[key] = true
			if !retry do why = aprintf("mark %s", key)
			retry = true
		}
		// The walk's marks are only a guess at where the passes from nothing end: one the last pass didn't come to is taken back, from nothing.
		if walked && !retry && problem == "" {
			for key in c.walked_marks do if key not_in g.marks {
				walked, retry, why, tasks = false, true, aprintf("unwalked %s", key), false
				clear(&marks_known)
				break
			}
		}
		if lab_stage_on do lab_stage("pass", aprintf("%d bodies%s%s", len(g.lab), why == "" ? "" : ", again for ", why))
		if start != nil {
			start.state, start.stable = state, !retry
			start.whole = !retry
			if !retry do for key in marks_known do if key not_in g.marks do start.whole = false
			if start.once do return problem
			// Only a walk that gets there without a question or a diagnostic counts.
			if start.until != "" && (len(pending_rules) != 0 || len(comptime_uses) != 0 || program_has_errors(file)) do return problem
		}
		if !retry do return problem
		program^ = {imports = program.imports, facts = program.facts} // what the headers say holds for the retry too
	}
}

// Analyzes each function the walk made an instance of that a strict pass would, in the order the walk made them, which starts at `main` as a
// pass does, or at the tests. A strict build that guesses where discovery ends forks a copy to make sure (see `lab_ir_ahead`), and every page of the tree that
// analysis writes to after that is copied first; done before, it's written once, and the passes find it done.
lab_ir_analyze_walked :: proc(file: ^Source_File) {
	kept := keep_gen()
	defer restore_gen(kept)
	walk_gen_fresh(file)
	// A test program's pass starts from its tests' bodies, taking the last first, which the walk walks in place rather than as instances.
	if lab_testing {
		#reverse for root in lab_test_roots do if root.f.decl.body != nil do analyze_fn(root.f)
	}
	for inst in c.walked {
		f := inst.f
		if f.decl.body == nil || f.decl.is_generated && !lab_generated_body(f) && !lab_sql_entry(inst) || f.pkg == c.prelude && !lab_ir_prelude(f) ||
		   f.taken != nil || f.default_of != nil && (len(inst.from) == 0 || inst.from[0] != f.default_self) ||
		   f.decl.reads_types && f.specialization == nil || f.decl.is_fixture || f.decl.fixture_host {continue}
		analyze_fn(f)
	}
}

// For `check` without the C generator: what `main` reaches, lowered as a build lowers it and thrown away, for what's only said then. False
// with no `main` to start from. A body that can't be lowered is passed over, so what comes after it is still come to, and noted in
// `c.not_built`. What only the tests reach isn't lowered: that's a `test` build's, and would cost a check on a large program a third again.
lower_to_check :: proc(file: ^Source_File) -> bool {
	f, ok := c.root.fns["main"]
	if !ok || f.decl.body == nil || f.owner != nil do return false
	walk_concrete(file)
	// As a strict build lowers it, and not as a build that mixes lowered functions with C's does.
	strict := ir_only_build
	lowering_to_check, ir_only_build = true, true
	defer lowering_to_check, ir_only_build = false, strict
	p: Lab_IR_Program
	start := Lab_IR_Start{walked = true}
	_ = lab_ir_program(file, &p, nil, &start)
	// What the last pass kept to say, as a build's last pass says it. Nothing's being made after, which a report would point at.
	say_gen_errors()
	gf = &g.fn_state
	gf.emitting, gf.fc, gf.at = nil, nil, nil
	// A program with a mistake in it isn't lowered by a build, which stops at the mistake, and what lowering couldn't make of it is the mistake's.
	if program_has_errors(file) do clear(&c.not_built)
	// In the order they're written, as errors are said.
	slice.stable_sort_by(c.not_built[:], proc(a, b: Not_Built) -> bool {
		if a.file != b.file do return a.file.path < b.file.path
		return a.pos.offset < b.pos.offset
	})
	return true
}

// What `build` and `test` would say, for `check`, `lint`, `fix` and an editor's questions, short of making anything: what `main` and the tests reach
// (`walk_concrete`), what `main` reaches lowered as a strict build lowers it and thrown away (`lower_to_check`), and then the rules of the instances
// the walk made. A file with no `main` is fine, as it isn't a program yet, and its tests are walked. What the strict lowering can't lower yet is a
// gap of the compiler's, and not a mistake of the program's, so it's a warning (`say_not_built`) and `build` is what refuses it.
check_as_built :: proc(file: ^Source_File) {
	if !lower_to_check(file) do walk_concrete(file)
	ask_instance_rules(file, checking = true)
}

// What a template's instances made of their types' rules, asked once code is generated, as that's when their types are known. Making the program
// of rules starts the code generator again, so what compiling this program reads of it is kept. `checking`, for `check_as_built`, asks them
// as `check` asks the rest (`ask_rules_to_check`).
ask_instance_rules :: proc(file: ^Source_File, checking := false) {
	if len(pending_rules) == 0 && len(comptime_uses) == 0 do return
	kept, kept_fn, layout, embeds := g, gf, c_layout, program_embeds
	if checking do ask_rules_to_check(file)
	else do run_pending_rules(file)
	g, gf, c_layout, program_embeds = kept, kept_fn, layout, embeds
}

// Set while `lower_to_check` walks, which goes on past what it can't lower.
@(private = "file")
lowering_to_check: bool

// A place in the program `build` can't make yet, as `lower_to_check` found it, which `check` says as a warning and not as an error: there's
// nothing wrong with the program, and the compiler is what has to change. What `build` says of it is `lab_fallback`'s.
Not_Built :: struct {
	file:          ^Source_File,
	pos:           Pos,
	end:           int,
	message, help: string,
}

// What `inst`'s lowering stopped at, said where the program asks for it: at the gap if that's in the program's own code, and otherwise at the
// call in the program's code that the instance was made for, as the walk found it. Once for each place and message.
@(private = "file")
note_not_built :: proc(inst: ^Instance, gap: Lab_Gap) {
	// A build lowers a call into the program's own C from what its headers say, which `check` doesn't read: see `calls_own_c`.
	if calls_own_c(inst.f) do return
	said := not_built_at(inst, gap)
	for each in c.not_built do if each.file == said.file && each.pos.offset == said.pos.offset && each.message == said.message do return
	append(&c.not_built, said)
}

// Where and in what words `inst`'s lowering stopped at `gap`, as `check` warns of it and `build` refuses it. A test's body is named as the test.
@(private = "file")
not_built_at :: proc(inst: ^Instance, gap: Lab_Gap) -> Not_Built {
	f := inst.f
	file := f.pkg != nil ? f.pkg.file : c.root.file
	row := lab_fallback(file, inst, 0, gap)
	pos := row_pos(gap, f)
	end := gap.end > pos.offset ? gap.end : pos.offset + max(len(f.name), 1)
	if !is_users(file) {
		for walked in c.walked {
			if walked.f != f || len(walked.to) != len(inst.to) do continue
			same := true
			for t, i in inst.to do if !types_equal(t, walked.to[i]) do same = false
			if !same do continue
			if user_file, at, at_end := users_place_of(nil, nil, walked); is_users(user_file) do file, pos, end = user_file, at, at_end
			break
		}
	}
	what := gap.reason != "" ? not_built_what(row.reason, row.detail) : ""
	name := fmt.aprintf("`%s`", f.name)
	if f.decl.is_test do for root in lab_test_roots do if root.f == f do name = fmt.aprintf("the test \"%s\"", root.decl.name)
	command := lab_testing ? "test" : "build"
	message := what != "" ? fmt.aprintf("`%s` can't make %s yet: %s", command, name, what) : fmt.aprintf("`%s` can't make %s yet", command, name)
	return Not_Built{file, pos, end, message, NOT_BUILT_HELP}
}

// Whether `f` calls a function or reads a constant of the program's own C, as `extern` declares it, rather than a library's, or holds one of
// its types. A build lowers those from what the headers say, which it prepares first (`lab_ir_imports`), and `check` doesn't, so it can't tell
// what a build of it would stop at.
@(private = "file")
calls_own_c :: proc(f: ^Fn_Info) -> bool {
	if f.decl == nil || f.decl.body == nil do return false
	own :: proc(t: ^Type) -> bool {
		t := prune(t)
		return t != nil && t.kind == .Named && t.info.kind == .Foreign && t.info.pkg != nil && t.info.pkg.lib == nil
	}
	for b in f.bindings do if b != nil && own(b.type) do return true
	found := false
	visit := Tree_Visit{data = &found, expr = proc(v: ^Tree_Visit, e: ^Expr) {
		call, is_call := e.res.(Res_Call)
		if is_call && call.f != nil && call.f.decl != nil && call.f.decl.is_extern && call.f.library == "" || own(e.type) do (^bool)(v.data)^ = true
	}}
	tree_visit_block(&visit, f.decl.body)
	return found
}

NOT_BUILT_HELP :: "There's nothing wrong with the program: it's the compiler that can't build this yet, and `build` stops here until it can."
// The same, as `build` refuses it: what to do until the compiler can. `check` doesn't lower what only the tests reach, so a test build doesn't send
// anyone to it.
NOT_BUILT_BUILD_HELP :: "There's nothing wrong with the program: it's the compiler that can't build this yet. Until it can, this part may build written another way, and `check` warns of every place like it."
NOT_BUILT_TEST_HELP :: "There's nothing wrong with the program: it's the compiler that can't build this yet. Until it can, this part may build written another way."

// What a build that stopped at something the compiler can't make yet says of it: an error there, in the words `check` warns of it in, and
// LAB_IR_REPORTED for the caller to stop on.
lab_ir_say_stopped :: proc(said: Not_Built) -> string {
	report(said.file, said.pos, said.end, said.message, said.help)
	return LAB_IR_REPORTED
}

@(private = "file")
row_pos :: proc(gap: Lab_Gap, f: ^Fn_Info) -> Pos {
	return gap.pos.line != 0 ? gap.pos : f.decl.pos
}

// What `lab_fallback`'s reason and detail say, in a sentence's words. Nothing for a function it didn't say why of.
@(private = "file")
not_built_what :: proc(reason, detail: string) -> string {
	switch reason {
	case "call": return fmt.aprintf("it stops at this call to `%s`", detail)
	case "parameter": return fmt.aprintf("it takes a `%s`", detail)
	case "result": return fmt.aprintf("it gives a `%s`", detail)
	case "capture": return fmt.aprintf("a closure in it captures a `%s`", detail)
	case "mutable capture": return fmt.aprintf("a closure in it captures `%s`, which can change", detail)
	case "argument limit": return fmt.aprintf("it takes more than %d words of arguments", LAB_MAX_PARAMS)
	case "frame limit": return "it holds more than a function can"
	case "type":
		if at := strings.index(detail, ", which strict lowering"); at >= 0 do return fmt.aprintf("it uses %s", detail[:at])
		return fmt.aprintf("it uses %s", detail)
	}
	// The rest name the lowering's own node, as `Char_Lit: Char`, which is the compiler's to know; the type after it is the program's.
	this := reason == "expression" || reason == "statement" ? "this" : "a"
	if at := strings.last_index(detail, ": "); at >= 0 && at + 2 < len(detail) {
		return fmt.aprintf("it stops at %s %s, of type `%s`", this, reason, detail[at + 2:])
	}
	return fmt.aprintf("it stops at %s %s", this, reason)
}

@(private = "file")
lab_ir_pass :: proc(file: ^Source_File, program: ^Lab_IR_Program, tasks: bool, roots: []Rule_Root) -> string {
	main := c.root.fns["main"]
	if len(roots) > 0 do main = roots[0].f
	// A program with no `main` to run is the program's mistake, said as the C path says it, and not something the compiler can't build yet.
	if !lab_testing && len(roots) == 0 && (main == nil || main.decl.body == nil || main.owner != nil) {
		report(file, Pos{0, 1, 1}, 1, "this program needs a `fn main()` to run", "`sloppy check` only checks it, and `sloppy test` runs its tests.")
		return LAB_IR_REPORTED
	}
	if !lab_testing && (main == nil || main.decl.body == nil || main.owner != nil || len(main.params) > 1) do return "expected a main function"
	g = Gen{no_text = true, ir_only = program, lab_ref_runtime = .Shared, tasks = tasks}
	// Only the last pass's are what `build` would refuse.
	if lowering_to_check do clear(&c.not_built)
	gen_fn_start(file)
	program.gen = &g
	c.generating = true
	defer c.generating = false
	check: Lab_State_Check
	asked := os.get_env("SLOPPY_LAB_STATE_CHECK", context.temp_allocator)
	lab_state_check = asked == "1" || asked == "2"
	check.counts = asked == "2"
	if lab_state_check do lab_state_start(&check)
	defer if lab_state_check do lab_state_end(&check)
	redo := lab_redo_mode()
	entry: ^Instance
	if len(roots) > 0 {
		g.asked_in_a_build = true
		program.rule_entries = make([]string, len(roots))
		for root, i in roots {
			inst := instance(root.f, root.f.tparams, root.args)
			if len(inst.params) != 1 || !types_equal(inst.ret, t_string) do return "bad evaluator signature"
			if i == 0 do entry = inst
			else if !types_equal(inst.params[0], entry.params[0]) do return "bad evaluator input"
			program.rule_entries[i] = aprintf("lab_%s", inst.name)
		}
	} else if lab_testing {
		entry = lab_ir_test_seed(&g)
	} else do entry = instance(main, nil, nil)
	if entry != nil && len(roots) == 0 && entry.ret.kind != .Void {
		if !lab_ir_result(&g, entry.ret, true) || entry.ret.args[0].kind != .Void do return aprintf("unsupported main result: %s", type_name(entry.ret))
		program.main_result = lab_ir_layout(&g, entry.ret)
	}
	if entry != nil && len(entry.params) == 1 {
		key, ok := lab_ir_list(&g, entry.params[0])
		if !ok || !types_equal(entry.params[0].args[0], t_string) do return "expected main(args: List<string>)"
		program.argv = g.lab_list_layouts[key].owner
	}
	program.entry = entry != nil ? aprintf("lab_%s", entry.name) : ""
	for len(g.work) != 0 || len(g.let_work) != 0 {
		// Each function starts from nothing of the one before, and leaves nothing behind. With SLOPPY_LAB_STATE_CHECK=1 that's checked, and
		// nothing between functions or after the last has a `gf` to read.
		state := Gen_Fn{file = g.fn_state.file, worker = g.fn_state.worker, check = lab_state_check ? &check : nil}
		state.log = &state.worker.log
		state.log.gen = &g
		gf = &state
		inst: ^Instance
		if lab_state_check do lab_state_before(&check, &g)
		defer {
			if lab_state_check && inst != nil do lab_state_after(&check, &g, &state, inst)
			gf = lab_state_check ? nil : &g.fn_state
		}
		if len(g.work) != 0 {
			inst = pop(&g.work)
			if inst.name in program.builtins do continue
			gf.node = inst.name
		} else {
			b := pop(&g.let_work)
			gf.node = g.lets[b]
			inst = let_instance(b, gf.node, canon(b.type))
		}
		f := inst.f
		evaluator := g.asked_in_a_build && slice.contains(program.rule_entries, aprintf("lab_%s", inst.name))
		if f.decl.body == nil || f.decl.is_generated && !lab_generated_body(f) && !evaluator && !lab_sql_entry(inst) || f.pkg == c.prelude && !lab_ir_prelude(f) ||
		   f.taken != nil || f.default_of != nil && (len(inst.from) == 0 || inst.from[0] != f.default_self) ||
		   f.decl.reads_types && f.specialization == nil ||
		   (f.decl.is_fixture || f.decl.fixture_host) && !lab_test_fixture(&g, inst) {
			if lowering_to_check {
				note_not_built(inst, Lab_Gap{pos = f.decl.pos})
				continue
			}
			return aprintf("unsupported function `%s`", f.name)
		}
		lab_ir_analyze_ahead(f)
		ctx: Fn_Ctx
		gap: Lab_Gap
		lowered: bool
		node := gf.node
		for attempt in 0 ..< 2 {
			if attempt == 1 {
				// Stopped ahead: lowered again from nothing, in its turn.
				state = Gen_Fn{file = g.fn_state.file, worker = g.fn_state.worker, check = lab_state_check ? &check : nil, node = node}
				state.log = &state.worker.log
			}
			gf.emitting, gf.file = inst, f.pkg.file
			gf.written_at = f.decl.written_at
			// Generated decoders ask the predicate themselves to collect
			// field diagnostics instead of trapping at the construction.
			gf.in_decoder = f.decl.is_generated && asks_rules_itself(f.name)
			// The prelude's `Duration.seconds` and the like name their caller's line, as keeps_callers_place has them in C: their one multiply
			// is fn_duration_scale, which reads where the call said it was.
			ctx = Fn_Ctx{from = inst.from, to = inst.to, ret = inst.ret, name = inst.name, fn_info = f, callers_place = about_caller(f) || lab_duration_location(f)}
			lab_ir_test_ctx(&ctx, f)
			gf.fc = &ctx
			gap = Lab_Gap{pos = f.decl.pos}
			if lab_state_check {
				lab_state_track(&check, f)
				lab_state_mark(&check, &g)
			}
			lab_log_reset(gf.log)
			gf.lowering = true
			if attempt == 0 && redo.ahead {
				gf.ahead, gf.forced = true, lab_redo_forced(redo, inst.name)
				if lab_state_check do check.ahead += 1
				done := lab_lower_ahead(&g, inst, &gap, &lowered)
				gf.lowering, gf.ahead = false, false
				if done do break
				// Nothing it made was published, and the checker's tree is as it was: see `lab_abandon`.
				if lab_state_check {
					lab_state_published(&check, &g, inst)
					lab_state_compare(&check, &g, inst)
				}
				lab_log_discard(gf.log)
				continue
			}
			_, lowered = lab_lower(&g, inst, "", gap = &gap)
			gf.lowering = false
			break
		}
		// What it made is added now, in the order functions are taken from the worklist: see `Lab_Fn_Log`.
		if lab_state_check do lab_state_published(&check, &g, inst)
		lab_log_publish(gf.log)
		if lab_state_check do lab_state_compare(&check, &g, inst)
		if !tasks && g.needs_tasks {
			// The first reachable scheduler call changes every caller's
			// cleanup edges, including bodies already verified.
			return ""
		}
		if !lowered && lowering_to_check {
			note_not_built(inst, gap)
			continue
		}
		if !lowered {
			said := not_built_at(inst, gap)
			said.help = lab_testing ? NOT_BUILT_TEST_HELP : NOT_BUILT_BUILD_HELP
			program.stopped = said
			return aprintf("%s:%d: %s", path_at(said.file, said.pos.offset), said.pos.line, said.message)
		}
		if (len(pending_rules) != 0 || len(comptime_uses) != 0) && !lowering_to_check {
			return "compile-time evaluations need IR"
		}
	}
	program.starts = slice.clone(ordered_lets())
	program.module = {version = 2, tasks = tasks, functions = g.lab[:], data = g.lab_data[:]}
	return ""
}

lab_ir_global :: proc(b: ^Binding) -> string {return started_let(b)}

// The checked syntax excludes synthetic arguments and the inside of a
// lambda. Intersect it with the values evaluated on this failing edge.
lab_ir_assert_parts :: proc(l: ^Lab_Lowering, e, whole: ^Expr, lefts: []^Expr) -> []^Expr {
	// One check of several that isn't a comparison, as `on` in `on && x == 2`, is a piece itself, as stock notes it (emit_assert_parts leaves
	// out only the whole condition and a comparison's sides; a comparison's own value is never noted).
	itself := e == whole
	if v, binary := e.v.(Binary); binary {
		#partial switch v.op {
		case .Eq, .Ne, .Lt, .Gt, .Le, .Ge: itself = true
		}
	}
	clear(&gf.fc.written)
	// Only failed alternatives dominate this failure. In particular,
	// successful earlier && checks aren't part of this explanation.
	for left in lefts do note_written(left)
	note_written(e)
	start := len(lefts) > 0 ? lefts[0].pos.offset : e.pos.offset
	parts := make([dynamic]^Expr, context.temp_allocator)
	for part in gf.fc.written {
		if part == e && itself || part not_in l.assert_values^ || !worth_showing(part) do continue
		if part.pos.offset < start || part.end > e.end do continue
		append(&parts, part)
	}
	slice.stable_sort_by(parts[:], proc(a, b: ^Expr) -> bool {
		if a.pos.offset != b.pos.offset do return a.pos.offset < b.pos.offset
		return a.end > b.end
	})
	return parts[:]
}

lab_ir_instance :: proc(f: ^Fn_Info, from, to: []^Type, called := false) -> ^Instance {
	// Both direct calls and table slots need the checked body with Self,
	// the interface arguments and the method arguments in that order.
	f, from, to := f, from, to
	if f.taken != nil do f, from, to = taken_instance(f, from, to)
	inst := find_instance(f, from, to)
	if c.started_lets > 0 do needs(inst.name, f)
	// A call written out says itself what it gives (`lab_ir_unasked_call`). Anything else, as a table's slot or a function's value, may give
	// whatever it likes.
	if !called do lab_ir_unasked_any(inst)
	return inst
}
