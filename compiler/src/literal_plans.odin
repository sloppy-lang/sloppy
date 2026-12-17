package sloppy

import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

// The parameter, not the name of the call or an import in the caller, picks
// the checker. A method named check with any other signature is ordinary.
declare_literal_checker :: proc(info: ^Named_Info, f: ^Fn_Info) {
	d := info.type_decl
	if d == nil || f.has_self || f.pkg != info.pkg || !f.decl.is_pub || len(f.tparams) != 0 || len(f.params) != 1 do return
	arg, ret := prune(f.params[0].type), prune(f.ret)
	if arg == nil || arg.kind != .Named || arg.info.name != "Literal" do return
	build := arg.info.pkg
	if build == nil || build.lib == nil || build.lib.name != "build" do return
	if ret == nil || ret.info != result_info || len(ret.args) != 2 || prune(ret.args[0]).info != build.types["Plan"] || prune(ret.args[1]).info != build.types["Problems"] do return
	if !info.is_pub || !info.is_opaque || info.is_mutable || info.kind != .Record || len(d.fields) != 1 || d.fields[0].is_pub || d.fields[0].default != nil || d.rule != nil || says_marshal(d) != nil || len(info.params) > 2 {
		error(d.pos, d.end, "a checked literal needs a public opaque record with one private field", "Use a plain field without a default, rule or Marshal. Give the type at most a schema and a result parameter.")
		return
	}
	info.literal_checker = f
}

takes_literal :: proc(given: ^Type) -> bool {
	t := prune(given)
	return t != nil && t.kind == .Named && t.info.literal_checker != nil
}

Literal_Use :: struct {
	slot: ^Expr,
	target: ^Type,
	in_fn: ^Fn_Info,
}

// Check the holes here, in their lexical context, without checking an
// interpolation as a display. Only the helper calls can wait for the batch.
check_literal_argument :: proc(slot: ^Expr, target: ^Type) {
	lit, written := slot.v.(String_Lit)
	if written && !slot.made && lit.name == nil {
		for part in lit.parts do check_expr(part, nil)
	} else {
		actual := prune(check_expr(slot, nil))
		if actual.kind == .Poison do return
		if actual.info == target.info {
			coerce(actual, target, slot, "this checked value")
			return
		}
		if actual != t_string {
			error(slot.pos, slot.end, fmt.tprintf("this needs a checked `%s`, not `%s`", type_name(target), type_name(actual)), "Write a literal here or pass on a checked value.")
			return
		}
	}
	if f := c.in_fn; f != nil && f.specialization == nil && (len(f.tparams) > 0 || made_with_owner(f)) {
		if f.decl.has_query {
			error(slot.pos, slot.end, "a generic checked literal can't be specialized in a function with SQL yet", "Put the query in a function of its own.")
			return
		}
		f.decl.reads_types = true
		return
	}
	append(&c.literals, Literal_Use{slot, target, c.in_fn})
}

@(private = "file")
Literal_Group :: struct {
	checker: ^Fn_Info,
	schema: ^Type,
	batch: Literal_Batch,
	uses: [dynamic]Literal_Use,
}

// A checked argument has zero type arguments, a requested result alone, or
// a made package's schema followed by the requested result.
settle_checked_literals :: proc() {
	pending := c.literals
	c.literals = nil
	if len(c.file.diagnostics) > 0 do return
	groups := make([dynamic]Literal_Group)
	for u in pending {
		f := u.target.info.literal_checker
		args := u.target.args
		schema, result: ^Type
		if len(args) > 0 do result = prune(args[len(args)-1])
		if len(args) == 2 {
			schema = prune(args[0])
			if schema.kind != .Named || schema.info.pkg == nil || schema.info.pkg.literal_facts == "" {
				error(u.slot.pos, u.slot.end, "the schema must come from a package made from a file")
				continue
			}
		}
		group: ^Literal_Group
		for &g in groups {
			if g.checker == f && (schema == g.schema || schema != nil && g.schema != nil && types_equal(schema, g.schema)) {
				group = &g
				break
			}
		}
		if group == nil {
			append(&groups, Literal_Group{checker = f, schema = schema})
			group = &groups[len(groups)-1]
		}
		if add_literal(&group.batch, c.file, u.slot, result) do append(&group.uses, u)
	}
	if len(c.file.diagnostics) > 0 do return
	for &g in groups do check_literal_batch(&g)
}

// No source from a plan is ever parsed. A helper is resolved in the
// provider's own symbol table, and all text becomes string constants.
@(private = "file")
Literal_Plan :: struct {
	begin, finish: string,
	text: Maybe(string),
	helpers, constants: []string,
	holes: []int,
	interpolate: bool,
	pieces: []string,
}

TOKEN_KINDS :: []string{"keyword", "type", "property", "parameter", "string", "number", "comment", "operator"}

// Only set in the language server's semantic tokens fork.
receive_literal_tokens: proc(file: ^Source_File, expr: ^Expr, encoded: string)

@(private = "file")
plan_error :: proc(g: ^Literal_Group, i: int, why: string) {
	e := g.uses[i].slot
	error(e.pos, e.pos.offset + 1, fmt.tprintf("`%s.%s.check`: %s", g.checker.pkg.path, g.checker.owner.name, why))
}

@(private = "file")
lower_literal :: proc(g: ^Literal_Group, i: int, plan: Literal_Plan) {
	u := g.uses[i]
	slot := u.slot
	request := g.batch.wire.requests[i]
	result := subst(u.target.info.fields[0].type, u.target.info.params, u.target.args)
	pieces := request.pieces
	if len(plan.pieces) > 0 {
		if !plan.interpolate || len(plan.pieces) != len(pieces) {
			plan_error(g, i, "only an interpolation can replace the pieces, with one more piece than holes")
			return
		}
		pieces = plan.pieces
	}
	text, supplied := plan.text.(string)
	if len(plan.helpers) != len(plan.holes) || len(plan.helpers) != len(plan.constants) {
		plan_error(g, i, "each step needs a helper, text and hole number")
		return
	}
	if plan.interpolate && (plan.begin != "" || !supplied || text != "" || plan.finish != "" || len(plan.helpers) != len(request.holes) || !types_equal(result, t_string)) {
		plan_error(g, i, "an interpolation needs one helper per hole, no builder and a string result")
		return
	}
	seen := make([]bool, len(request.holes))
	for hole, n in plan.holes {
		if plan.interpolate && (hole != n || plan.constants[n] != "") {
			plan_error(g, i, "an interpolation needs a helper per hole in order, without step text")
			return
		}
		if hole == -1 do continue
		if hole < 0 || hole >= len(seen) {
			plan_error(g, i, "the plan names a hole outside the literal")
			return
		}
		if seen[hole] {
			plan_error(g, i, fmt.tprintf("the plan repeats hole %d", hole))
			return
		}
		seen[hole] = true
	}
	for used, n in seen do if !used {
		plan_error(g, i, fmt.tprintf("the plan drops hole %d", n))
		return
	}
	info := u.target.info
	saved_fn, saved_body, saved_scope, saved_depth := c.in_fn, c.body, c.scope, c.lambda_depth
	defer c.in_fn, c.body, c.scope, c.lambda_depth = saved_fn, saved_body, saved_scope, saved_depth
	c.in_fn, c.body, c.scope, c.lambda_depth = u.in_fn, new(Body), new(Scope), 0
	stmts := make([dynamic]^Stmt)
	bind :: proc(stmts: ^[dynamic]^Stmt, value: ^Expr) -> ^Expr {
		name := fmt.aprintf("$literal%d", len(stmts))
		s := new_clone(Stmt{pos = value.pos, end = value.end, v = Let_Stmt{name = name, name_pos = value.pos, name_end = value.end, value = value}})
		c.bindings[s] = declare(name, value.type, false, value.pos, value.end)
		append(stmts, s)
		return new_clone(Expr{pos = value.pos, end = value.end, v = Ident{name}})
	}
	values := make([]^Expr, len(seen))
	lit, written := slot.v.(String_Lit)
	for _, n in values {
		part := lit.parts[n] if written && !slot.made && lit.name == nil else new_clone(slot^)
		values[n] = bind(&stmts, part)
	}
	constant :: proc(at: ^Expr, text: string) -> ^Expr {
		segments := make([]string, 1)
		segments[0] = text
		return new_clone(Expr{pos = at.pos, end = at.end, v = String_Lit{segments = segments}})
	}
	// Ordinary call checking also asks generic helpers for their bounds.
	call :: proc(g: ^Literal_Group, i: int, name: string, args: []Call_Arg, want: ^Type) -> ^Expr {
		slot := g.uses[i].slot
		pkg := g.checker.pkg
		f := pkg.fns[name]
		if f == nil || f.pkg != pkg || f.owner != nil || f.decl == nil || !f.decl.is_pub || is_test_fn(f) || f.decl.is_extern || f.decl.is_generated || f.decl.is_component || is_made_name(name) {
			plan_error(g, i, fmt.tprintf("`%s` isn't a public helper of `%s`", name, pkg.path))
			return nil
		}
		if len(f.params) != len(args) {
			plan_error(g, i, fmt.tprintf("`%s` takes %d arguments, but the plan gives it %d", name, len(f.params), len(args)))
			return nil
		}
		for p in f.params do if p.comptime || p.has_default || takes_literal(p.type) || is_template(p.type) {
			plan_error(g, i, fmt.tprintf("`%s` needs ordinary required parameters", name))
			return nil
		}
		callee := new_clone(Expr{pos = slot.pos, end = slot.pos.offset + 1, v = Ident{name}})
		v := Call{callee = callee, args = args}
		e := new_clone(Expr{pos = callee.pos, end = callee.end, v = v})
		before := len(c.file.diagnostics)
		e.type = prune(check_fn_call(e, v, f, nil, nil, fmt.tprintf("%s.%s", pkg.path, name)))
		if len(c.file.diagnostics) != before {
			plan_error(g, i, fmt.tprintf("the call to `%s` doesn't check", name))
			return nil
		}
		if want == nil {
			if e.type.kind == .Void || e.type.kind == .Never || has_unknown(e.type) {
				plan_error(g, i, "the builder must have a concrete value type")
				return nil
			}
		} else if !types_equal(want, e.type) {
			plan_error(g, i, fmt.tprintf("`%s` gives `%s`, expected `%s`", name, type_name(e.type), type_name(want)))
			return nil
		}
		return e
	}
	previous: ^Expr
	if plan.interpolate {
		parts := make([]^Expr, len(values))
		for helper, n in plan.helpers {
			args := make([]Call_Arg, 1)
			args[0].value = values[n]
			parts[n] = call(g, i, helper, args, t_string)
			if parts[n] == nil do return
		}
		text := new_clone(Expr{pos = slot.pos, end = slot.end, type = t_string, v = String_Lit{segments = pieces, parts = parts}})
		previous = bind(&stmts, text)
	} else {
		if !supplied {
			// A cached plan may be shared by sites with different expressions.
			// The first edit of each subsequent piece spans the preceding hole.
			source := g.batch.sites[i].file.text
			b := strings.builder_make()
			n := 0
			for edit in lit.edits {
				if edit.piece != n + 1 do continue
				if edit.source < 0 || edit.source_end > len(source) || edit.source >= edit.source_end do break
				strings.write_string(&b, pieces[n])
				strings.write_string(&b, source[edit.source:edit.source_end])
				n += 1
			}
			if !written || slot.made || lit.name != nil || n != len(request.holes) {
				plan_error(g, i, "only a written literal can supply its spelling to the builder")
				return
			}
			strings.write_string(&b, pieces[n])
			text = strings.to_string(b)
		}
		args := make([]Call_Arg, 1)
		args[0].value = constant(slot, text)
		builder := call(g, i, plan.begin, args, nil)
		if builder == nil do return
		previous = bind(&stmts, builder)
		for helper, n in plan.helpers {
			hole := plan.holes[n]
			args := make([]Call_Arg, hole < 0 ? 2 : 3)
			args[0].value, args[1].value = previous, constant(slot, plan.constants[n])
			if hole >= 0 do args[2].value = values[hole]
			e := call(g, i, helper, args, builder.type)
			if e == nil do return
			previous = bind(&stmts, e)
		}
		args = make([]Call_Arg, 1)
		args[0].value = previous
		e := call(g, i, plan.finish, args, result)
		if e == nil do return
		previous = bind(&stmts, e)
	}
	fields := make([]Record_Field, 1)
	fields[0] = Record_Field{name = info.fields[0].name, pos = slot.pos, end = slot.end, value = previous}
	target := new_clone(Expr{pos = slot.pos, end = slot.end, v = Ident{info.name}})
	made := new_clone(Expr{pos = slot.pos, end = slot.end, v = Record_Lit{known = info, target = target, fields = fields}})
	check_expr(made, u.target)
	append(&stmts, new_clone(Stmt{pos = slot.pos, end = slot.end, v = Expr_Stmt{made}}))
	slot.v = Block_Expr{new_clone(Block{pos = slot.pos, end = slot.end, close = slot.pos, stmts = stmts[:]})}
	slot.type, slot.res = u.target, nil
}

// Only the name of a declared type and its package go in the source of the
// checker. Even the schema path is data. Each request gets exactly one line.
@(private = "file")
checker_source :: proc(pkg, name: string) -> string {
	// Store steps by column so a command doesn't repeat three keys per
	// argument. Keep the optional token stream after a tab, as tuples. A
	// command-line check reuses the same snapshot without decoding them.
	kinds, _ := json.marshal(TOKEN_KINDS)
	return strings.concatenate({`import std/build
import std/io { stdin }
import std/json
import `, pkg, ` as provider

type Request = { pieces: List<string>, holes: List<int>, requested: int }
type Batch = { requests: List<Request>, definitions: List<build.Definition>, schema: int }
type Answer = {
  begin: string, text: string?, finish: string, interpolate: bool, pieces: List<string>,
  helpers: List<string>, constants: List<string>, holes: List<int>,
}

fn main(args: List<string>): Result<void> {
  let kinds = `, string(kinds), `
  let b = try json.decode<Batch>(try stdin.readAll()).context("reading literals")
  for r in b.requests {
    let literal = build.Literal {
      pieces: r.pieces, holes: r.holes, requested: r.requested,
      definitions: b.definitions, schema: b.schema, facts: args[0],
    }
    match provider.`, name, `.check(literal) {
      Ok(plan) => {
        let answer = Answer {
          begin: plan.begin, text: plan.text, finish: plan.finish, interpolate: plan.interpolate, pieces: plan.pieces,
          helpers: plan.steps.map(s => s.helper), constants: plan.steps.map(s => s.text), holes: plan.steps.map(s => s.hole),
        }
        if plan.tokens.isEmpty() { print("+${json.encode(answer)}") }
        else {
          let spans = plan.tokens.map(t => (t.piece, t.start, t.end, kinds.indexOf(t.kind) ?? -1))
          print("+${json.encode(answer)}\t${json.encode(spans)}")
        }
      }
      Err(problems) => print("-${json.encode(problems.items)}")
    }
  }
  return Ok()
}
`})
}

@(private = "file")
check_literal_batch :: proc(g: ^Literal_Group) {
	facts := ""
	if g.schema != nil {
		id, ok := literal_type(&g.batch, g.schema)
		if !ok {
			plan_error(g, 0, "the schema must have a concrete type")
			return
		}
		g.batch.wire.schema = id
		facts = g.schema.info.pkg.literal_facts
	}
	lines, failure := literal_answers(g, facts)
	if failure != "" {
		plan_error(g, 0, failure)
		return
	}
	plans := make(map[string]Literal_Plan)
	for line, i in lines {
		if len(line) > 1 && line[0] == '+' {
			body, _, tokens := strings.partition(line[1:], "\t")
			plan, known := plans[body]
			if known || json.unmarshal(transmute([]u8)body, &plan, .JSON) == nil {
				if !known do plans[body] = plan
				if receive_literal_tokens != nil && tokens != "" {
					site := g.batch.sites[i]
					receive_literal_tokens(site.file, site.expr, tokens)
				}
				lower_literal(g, i, plan)
				continue
			}
		} else if len(line) > 1 && line[0] == '-' {
			problems: []Literal_Problem
			if json.unmarshal(transmute([]u8)line[1:], &problems, .JSON) == nil && len(problems) > 0 {
				for p in problems {
					p := p
					p.request = i
					if !literal_problem(&g.batch, p) do plan_error(g, i, "invalid location in a literal problem")
				}
				continue
			}
		}
		plan_error(g, i, "invalid answer from the literal checker")
	}
}

LITERAL_DIR :: MAPPER_DIR + "literal-"

// One snapshot per caller, checker, schema and generic instance, replaced
// atomically. Every answer depends on the entire table: a checker can inspect
// even definitions reached only through another literal.
@(private = "file")
literal_answers :: proc(g: ^Literal_Group, facts: string) -> (lines: []string, failure: string) {
	if !CAN_START_PROGRAMS do return nil, "checking this literal requires the native compiler"
	if program_limited do return nil, "a restricted build can't start another literal checker"
	cache := cache_dir()
	if cache == "" do return nil, "there's nowhere to build the literal checker"
	f := g.checker
	pkg := f.pkg
	if pkg == c.root || pkg.lib == nil && pkg.project == nil do return nil, "the checker must be in an imported package"
	program := checker_source(package_key(pkg), f.owner.name)
	parts := make([dynamic]string)
	// A standard checker is built entirely from the compiler's own sources.
	// Share that executable, but keep answers (including reads) per caller.
	append(&parts, compiler_identity(), program)
	if ir_only_build do append(&parts, ir_checker_key())
	if pkg.lib == nil {
		append(&parts, c.project_root)
		for dir in source_packages_from(pkg) {
			for path in slop_files_in(dir) {
				text, read_err := os.read_entire_file(path, context.temp_allocator)
				if read_err != nil do return nil, "can't read a source of the literal checker"
				append(&parts, path, string(text))
			}
		}
	}
	key := hash.fnv64a(transmute([]u8)strings.join(parts[:], "\x00", context.temp_allocator))
	dir := fmt.aprintf("%s%s%x", filepath.dir(cache), LITERAL_DIR, key)
	_ = os.change_times(dir, time.now(), time.now())
	instance := ""
	if by := g.uses[0].in_fn; by != nil && by.specialization != nil do instance = by.specialization.label
	slot := strings.join({c.project_root, c.pkg.dir, instance, facts}, "\x00", context.temp_allocator)
	output := fmt.aprintf("%s/%x.answers", dir, mapper_hash(transmute([]u8)slot))
	wire := g.batch.wire
	requests := wire.requests
	wire.requests = nil
	defs, err := json.marshal(wire)
	if err != nil do return nil, "can't encode the literal definitions"
	// Cover the manifest and answer bytes too, so an incomplete or damaged
	// snapshot is a miss. The facts path itself is part of the input.
	stamp :: proc(defs: []u8, facts, body: string) -> string {
		return fmt.tprintf("%x", mapper_hash(transmute([]u8)strings.concatenate({string(defs), facts, "\x00", body}, context.temp_allocator)))
	}
	answers := make(map[string]string, len(requests))
	manifest := ""
	if data, e := os.read_entire_file(output, context.allocator); e == nil {
		header := strings.split_n(string(data), "\x00", 3)
		if len(header) == 3 && header[0] == stamp(defs, facts, string(data[len(header[0])+1:])) {
			if validate_manifest(header[1]) {
				manifest = header[1]
				rest := header[2]
				for line in strings.split_lines_iterator(&rest) {
					if tab := strings.index_byte(line, '\t'); tab > 0 do answers[line[:tab]] = line[tab+1:]
				}
			}
		}
	}
	keys := make([]string, len(requests))
	unique := make(map[string]int, len(requests))
	scratch := strings.builder_make(context.temp_allocator)
	options: json.Marshal_Options
	for r, i in requests {
		strings.builder_reset(&scratch)
		if json.marshal_to_builder(&scratch, r, &options) != nil do return nil, "can't encode the literal request"
		k := fmt.aprintf("%x", mapper_hash(scratch.buf[:]))
		keys[i] = k
		if k in unique do continue
		unique[k] = i
		// Reads are reported per process. If any input changes, ask again
		// as a unit rather than lose a dependency belonging to another site.
		if manifest != "" && k not_in answers {
			clear(&answers)
			manifest = ""
		}
	}
	missing := make([dynamic]string)
	for k, i in keys {
		if i != unique[k] || k in answers do continue
		append(&missing, k)
		append(&wire.requests, requests[i])
	}
	if len(missing) > 0 {
		data, e := json.marshal(wire)
		if e != nil do return nil, "can't encode the literal request"
		reply, reads, why := run_literal_checker(dir, program, string(data), facts)
		if why != "" do return nil, why
		got := strings.split(strings.trim_suffix(reply, "\n"), "\n")
		if len(got) != len(missing) do return nil, "the checker must give one answer per literal"
		for k, i in missing do answers[k] = got[i]
		size := len(reads) + 1
		for k in unique do size += len(k) + len(answers[k]) + 2
		b := strings.builder_make(0, size, context.temp_allocator)
		strings.write_string(&b, reads)
		strings.write_byte(&b, 0)
		for k in unique do fmt.sbprintf(&b, "%s\t%s\n", k, answers[k])
		body := strings.to_string(b)
		write_atomic(output, stamp(defs, facts, body), "\x00", body)
	}
	lines = make([]string, len(keys))
	for k, i in keys do lines[i] = answers[k]
	return lines, ""
}

@(private = "file")
run_literal_checker :: proc(dir, program, batch, facts: string) -> (answer, manifest, failure: string) {
	self, err := os.get_executable_path(context.allocator)
	if err != nil do return "", "", "can't find the compiler to build the literal checker"
	source := fmt.aprintf("%s/check.slop", dir)
	runner := fmt.aprintf("%s/check", dir)
	if ir_only_build do runner = private_name(runner)
	defer if ir_only_build do os.remove(runner)
	if make_directories(dir) != nil do return "", "", "can't create the literal checker cache"
	was_root := os.get_env(MAPPER_ROOT_VARIABLE, context.allocator)
	os.set_env(MAPPER_ROOT_VARIABLE, c.project_root)
	defer os.set_env(MAPPER_ROOT_VARIABLE, was_root)
	if ir_only_build || !path_exists(runner) do write_atomic(source, program)
	run := build_checker(self, source, runner)
	told := private_name(fmt.aprintf("%s/told", dir))
	_ = os.remove(told)
	defer os.remove(told)
	if run.cant_start == "" && run.code == 0 {
		was_reads := os.get_env(MAPPER_READS_VARIABLE, context.allocator)
		os.set_env(MAPPER_READS_VARIABLE, told)
		defer os.set_env(MAPPER_READS_VARIABLE, was_reads)
		// The batch is compiler input, not a dependency. Feeding it on stdin
		// avoids waiting for a newly written file's timestamp to settle.
		input := private_name(fmt.aprintf("%s/batch", dir))
		defer os.remove(input)
		write_atomic(input, batch)
		// Relative reads mean the same in the editor as on the command line.
		was, cwd_err := os.get_working_directory(context.temp_allocator)
		if cwd_err != nil || c.project_root != "" && os.set_working_directory(c.project_root) != nil do return "", "", "can't run the checker from the project root"
		defer os.set_working_directory(was)
		run = run_child({runner, facts}, capture = true, timeout_seconds = LIMITED_SECONDS, stdin = input)
	}
	if run.cant_start != "" do return "", "", fmt.aprintf("can't run the checker: %s", run.cant_start)
	if run.timed_out do return "", "", "the literal checker timed out"
	if run.code != 0 do return "", "", fmt.aprintf("checker failed (exit %d): %s", run.code, said_shortly(strings.trim_space(string(run.stderr))))
	if !path_exists(told) do return "", "", "the checker didn't report its inputs"
	manifest, _ = reads_as_they_are(told)
	return string(run.stdout), manifest, ""
}
