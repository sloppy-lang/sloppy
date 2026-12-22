package sloppy

import "core:fmt"
import "core:hash"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

// A `where` rule that calls a function is asked at build time about a value that's written out. The checker can't run a function, so the rule itself
// is: the rules that are needed, and whatever they call, are generated as a program of their own from the checked program, and each value's parts are
// sent to it as a line of text. Who runs that program is one of two:
//
//   - The compiler, where it can start one (`rule_runner.odin`). It's built once and kept under a hash of its C, so an edit that changes no rule's code
//     pays for starting one program, and a value that's changed is only another line to it.
//   - Whatever runs the compiler, where it can't, which is the compiler as WebAssembly in a page. SLOPPY_RULES_DIR names a directory, and for a set of
//     questions with no answers there yet the compiler leaves `KEY.c`, the program, and `KEY.asks`, its standard input. Whoever builds and runs that
//     writes what it prints to `KEY.answers` and checks again. A line there is `=` and an answer, or `x` and what the program said as it ended.
//     The key is of the C and the questions, so an answer is only ever read for what was asked.
//
// The compiler that can start one writes `KEY.answers` too if the directory is named, which is how the two are held to say the same.
//
// What can't be asked is left for when the program runs: a rule that needs tasks, a part that can't be sent, and a machine with no C compiler.
// SLOPPY_RULES_IN_A_BUILD=0 leaves every such rule for then.
RULES_VARIABLE :: "SLOPPY_RULES_IN_A_BUILD"
RULES_DIR_VARIABLE :: "SLOPPY_RULES_DIR"

Rule_Answer :: struct {
	answered: bool,
	text:     string, // what `$ruleSaid` gave, or what the program said as it ended without answering
	slow:     bool, // it was still going when its time was up, rather than ended
}

// How long the program has for one answer. A rule that never ends would otherwise hang the check, and an editor with it.
RULE_PATIENCE_MS :: 2000

// What's said of a question that took too long. A page that answers the questions says the same, with its own number of seconds, which is how
// its answers tell that from a panic.
TOO_SLOW :: "it didn't answer in "

too_slow :: proc() -> string {
	return fmt.tprintf("%s%d seconds", TOO_SLOW, RULE_PATIENCE_MS / 1000)
}

rules_run_in_a_build :: proc() -> bool {
	@(static) asked, on: bool
	if !asked {
		asked = true
		on = os.get_env(RULES_VARIABLE, context.temp_allocator) != "0" && (CAN_START_PROGRAMS || os.get_env(RULES_DIR_VARIABLE, context.temp_allocator) != "")
	}
	return on
}

// The rules of a program `check`, `lint`, `fix` and an editor look at. Where this compiler can start a program, through the kit if there is one
// (`rules_by_kit_to_check`), and through C if not. The compiler as WebAssembly can't, and leaves them waiting with no program of rules made:
// the page asks its rules with `check --c-sigs`, as IR, once it has the table. `check --c-sigs` itself goes on through IR as `emit-ll` does.
ask_rules_to_check :: proc(file: ^Source_File) {
	if lab_ll_rules || lab_ll_emitting {
		run_pending_rules(file)
		return
	}
	when CAN_START_PROGRAMS {
		if rules_by_kit_to_check(file) do return
		// With SLOPPY_NO_C=1 there's no C to ask them through, and they wait for the program to run, as the compiler as WebAssembly leaves them.
		run_pending_rules(file, wait = without_c())
	} else {
		run_pending_rules(file, wait = true)
	}
}

// Asks the rule of each value `check_rule_use` couldn't judge. One that holds is known to, so it isn't asked again when the program runs, and one that
// doesn't is an error where it's written.
// With `wait`, no program of rules is made: they're left for when the program runs, as they would be anyway.
run_pending_rules :: proc(file: ^Source_File, strict: ^Lab_IR_Runner = nil, wait := false) {
	if len(pending_rules) == 0 && len(comptime_uses) == 0 do return
	// Taken, so what a template's instances add once code is generated is asked in a round of its own. Making the program of rules can add more.
	pending := slice.clone(pending_rules[:], context.temp_allocator)
	uses := slice.clone(comptime_uses[:], context.temp_allocator)
	clear(&pending_rules)
	clear(&comptime_uses)
	leave_for_run_time :: proc(pending: []Pending_Rule) {
		for p in pending do rule_has_to_be_known(p.file, p.expr, p.info, p.constant)
	}
	// With something else wrong there's no program to make of the rules, and what's wrong is said already. These are asked once that's put right.
	// A value written out that broke a rule the checker worked out changes nothing the program of rules is made of, so the rest are still asked.
	for wrong in files_with_errors(file) do for d in wrong.diagnostics do if !d.broken_rule do return
	roots := make([dynamic]Rule_Root, context.temp_allocator)
	keys := make([dynamic]string, context.temp_allocator)
	root_of := make([]int, len(pending), context.temp_allocator)
	for p, i in pending {
		f := p.info.pkg.fns[rule_run_name(p.info.name)]
		// A generic type's rule is asked for the type the value is, which has to be one by now.
		made := prune(p.expr.type)
		args: []^Type
		if len(f.tparams) > 0 {
			if made == nil || made.kind != .Named || made.info != p.info || len(made.args) != len(f.tparams) || !known_whole(made) {
				root_of[i] = -1
				continue
			}
			args = made.args
		}
		key := fmt.tprintf("%p %s", f, len(args) > 0 ? type_name(made) : "")
		root_of[i] = -1
		for known, at in keys do if known == key do root_of[i] = at
		if root_of[i] < 0 {
			root_of[i] = len(roots)
			append(&roots, Rule_Root{f, args})
			append(&keys, key)
		}
	}
	// One that can't be asked waits for when the program runs, and the rest are asked.
	askable := make([dynamic]Pending_Rule, context.temp_allocator)
	askable_root := make([dynamic]int, context.temp_allocator)
	for p, i in pending {
		if root_of[i] < 0 {
			rule_has_to_be_known(p.file, p.expr, p.info, p.constant)
			continue
		}
		append(&askable, p)
		append(&askable_root, root_of[i])
	}
	pending, root_of = askable[:], askable_root[:]
	// And what each `inline for` over a value goes over, for the calls that wrote out what it's made of: see `Value_Loop`.
	Loop_Ask :: struct {
		use:  Comptime_Use,
		loop: Value_Loop,
		root: int,
	}
	loops := make([dynamic]Loop_Ask, context.temp_allocator)
	for use in uses {
		for loop in use.f.decl.value_loops {
			if loop.eval == "" do continue
			f := use.f.pkg.fns[loop.eval]
			if f == nil || f.decl.not_asked do continue
			// A generic function's is asked for the types of the call, which have to be known by now.
			args: []^Type
			if len(f.tparams) > 0 {
				call, is_call := use.e.res.(Res_Call)
				if !is_call || len(call.to) != len(f.tparams) do continue
				whole := true
				for t in call.to do whole = whole && known_whole(t)
				if !whole do continue
				args = call.to
			}
			key := fmt.tprintf("%p ", f)
			for t in args do key = fmt.tprintf("%s,%s", key, type_name(prune(t)))
			at := -1
			for known, i in keys do if known == key do at = i
			if at < 0 {
				at = len(roots)
				append(&roots, Rule_Root{f, args})
				append(&keys, key)
			}
			append(&loops, Loop_Ask{use, loop, at})
		}
	}
	if len(pending) == 0 && len(loops) == 0 do return
	c_source, ll_source: string
	// `check --c-sigs`'s is lowered as `emit-ll`'s is, a strict build's way, and so are its answers where this compiler can start a program.
	strict_kept := ir_only_build
	defer ir_only_build = strict_kept
	if strict == nil && lab_ll_rules do ir_only_build = true
	if strict == nil && (lab_ll_emitting || lab_ll_rules) {
		// `emit-ll`'s: the program of rules as IR for wasm32 too, which the page runs, and which is what its answers are kept by.
		made, why := lab_ll_build(file, lab_ll_sigs, roots[:])
		if why != "" {
			leave_for_run_time(pending)
			return
		}
		ll_source = made
		// Its entry dispatches by the root's place, as a strict build's does (lab_ir_main).
		rule_root_names = make([dynamic]string)
		for _, i in roots do append(&rule_root_names, fmt.aprintf("%d", i))
	} else if strict != nil {
		when CAN_START_PROGRAMS {
			strict.problem = lab_ir_build(file, strict.runtime, strict.plugin, strict.binary, false, strict.release, roots[:])
			if strict.problem != "" do return
			rule_root_names = make([dynamic]string)
			for _, i in roots do append(&rule_root_names, fmt.aprintf("%d", i))
		}
	} else {
		if wait do return
		made: bool
		c_source, made = generate_rules_c(file, roots[:])
		if !made || len(rule_root_names) != len(roots) {
			leave_for_run_time(pending)
			return
		}
	}
	requests := make([]string, len(pending) + len(loops))
	for p, i in pending {
		b := strings.builder_make()
		strings.write_string(&b, rule_root_names[root_of[i]])
		for leaf in p.leaves do fmt.sbprintf(&b, "\t%s", machine_text(leaf))
		strings.write_string(&b, "\n")
		requests[i] = strings.to_string(b)
	}
	for ask, i in loops {
		b := strings.builder_make()
		strings.write_string(&b, rule_root_names[ask.root])
		for leaf in ask.use.leaves do fmt.sbprintf(&b, "\t%s", machine_text(leaf))
		strings.write_string(&b, "\n")
		requests[len(pending) + i] = strings.to_string(b)
	}
	answers: []Rule_Answer
	ok, asked: bool
	if strict != nil {
		when CAN_START_PROGRAMS {
			answers, ok = answer_rules_binary(file.path, strict.binary, requests)
			if !ok {strict.problem = "couldn't start IR rule evaluator"; return}
			// `!` is what can't be worked out, as a part the evaluator can't read, and `?` what it has no rule for. A check takes each answer
			// on its own, as below. A build can't leave a value for when the program runs yet.
			for answer in answers {
				if !strict.checking && answer.answered && (answer.text == "!" || answer.text == "?") {
					strict.problem = "unsupported: build-time rule input"
					return
				}
			}
		}
	} else if ll_source != "" {
		answers, ok, asked = rules_answered_ll(file, ll_source, roots[:], requests)
	} else do answers, ok, asked = rules_answered(file.path, c_source, requests)
	if !ok {
		// Whoever was left the questions checks again with the answers, so there's nothing to say yet, of a top-level value either.
		if !asked do leave_for_run_time(pending)
		return
	}
	for p, i in pending {
		rule := p.info.type_decl.rule_text
		answer := answers[i].text
		// A generic type with what it's of, as the same text can be a valid `Pattern<PlainDate>` and not a valid `Pattern<PlainTime>`.
		name := len(roots[root_of[i]].args) > 0 ? type_name(prune(p.expr.type)) : p.info.name
		// A library's own type, which the program can't name, is how the library refuses what it's given: what its rule says is all there is to say.
		own := p.info.pkg.lib != nil && !p.info.is_pub
		switch {
		case !answers[i].answered && own:
			said := answer
			if at := strings.index(said, "panic: "); at >= 0 do said = said[at + len("panic: "):]
			rule_said(p, said_shortly(said))
		case !answers[i].answered:
			rule_said(p, fmt.tprintf("the rule of `%s`, `%s`, didn't say whether this is valid: %s", name, rule, said_shortly(answer)), "A rule is checked when the program is built, for a value that's written out.")
		case answer == "":
			p.expr.rule_proved = true
		case answer == "0":
			message, help := rule_broken(name, p.info.type_decl)
			rule_said(p, message, help)
		case answer[0] == '1':
			// The rule's own words, which are for whoever wrote the value: it's in front of them, so saying it gives nothing away.
			if rest := said_in_files(file.path, p, name, runner_text(answer[1:])); rest != "" {
				rule_said(p, own ? said_shortly(rest) : fmt.tprintf("this isn't a valid `%s`: %s", name, said_shortly(rest)))
			}
		case:
			rule_has_to_be_known(p.file, p.expr, p.info, p.constant)
		}
	}
	// A list that wasn't worked out leaves its loop a loop, which is what it is for every call that doesn't write its arguments out: one that took
	// too long, or that can't be written out as source. One whose working out panicked would panic when the program runs too, as everything it
	// was given is written in the call, so that's an error at the call, as a rule's panic is.
	for ask, i in loops {
		answer := answers[len(pending) + i]
		// The prelude's `$source` panics with these words for an item it can't write, which is the build's limit and not the program's panic.
		if !answer.answered && !answer.slow && !strings.contains(answer.text, "can't be written out as source") {
			over := ask.use.f.pkg.file.text[ask.loop.from:ask.loop.to]
			report(ask.use.file, ask.use.e.pos, ask.use.e.end, fmt.tprintf("`%s` panicked while the build evaluated the `inline for` in `%s` for this call: %s", over, ask.use.f.name, said_shortly(answer.text)), "The build evaluates it from what the call writes out, so the program would panic here too.")
			continue
		}
		if !answer.answered || len(answer.text) == 0 || answer.text[0] != '1' do continue
		record_loop_list(ask.use, ask.loop, runner_text(answer.text[1:]))
	}
}

record_loop_list :: proc(use: Comptime_Use, loop: Value_Loop, list: string) {
	call := &use.e.v.(Call)
	values := call_values(call^)
	if values == nil {
		// A copied call can share its syntax, but not a new answer.
		if call.extra != nil do call.extra = new_clone(call.extra^)
		values = new(Comptime_Values)
		values.lists = make(map[int]string)
		call_extra_mut(call).values = values
	}
	values.lists[loop.at] = list
	// Known by what its loops go over, which is all a function made for it has of its arguments, so calls whose loops go over the same share one:
	// every `xml.field` with no format, whatever its path.
	values.key = fmt.aprintf("%s\x1f%d=%s", values.key, loop.at, list)
}

// What's said of a value a rule was asked about: where it's written, or for one in a template's instance, as the instance's own mistakes are.
rule_said :: proc(p: Pending_Rule, message: string, help := "") {
	if p.made_in != nil do report_in_instance(p.made_in, p.expr.pos, p.expr.end, message, help)
	else do report(p.file, p.expr.pos, p.expr.end, message, help)
}

// The most of what a rule or a build function said that an error shows, in bytes. An editor shows an error beside the code, and what was said can
// be anything, as long as a program can make it.
SAID_AT_MOST :: 2000

// What was said, cut at `SAID_AT_MOST` on a character's boundary, with how long it was.
said_shortly :: proc(text: string) -> string {
	if len(text) <= SAID_AT_MOST do return text
	end := SAID_AT_MOST
	for end > 0 && text[end] & 0xC0 == 0x80 do end -= 1
	return fmt.tprintf("%s... (%d bytes in all)", text[:end], len(text))
}

// Whether a type has nothing left in it to work out, and no parameter of whatever it was written in.
@(private = "file")
known_whole :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || t.kind == .Param || t.kind == .Var || t.kind == .Poison do return false
	for arg in t.args do if !known_whole(arg) do return false
	return true
}

// Where a rule that reads a file finds it: the project's root, which is where a program is most often started, or beside a program that's in no
// project. So what a rule says doesn't depend on where the compiler was started, which for an editor is anywhere.
rules_start_in :: proc(path: string) -> string {
	if root := find_project_root(path); root != "" do return root
	real, err := absolute_path(path, context.temp_allocator)
	if err != nil do return ""
	return path_is_dir(real) ? real : filepath.dir(real)
}

// A line of what a rule said that starts with a place in a file, as `config/app.scoop:3:9: ...`, is said there, with the value the rule was
// asked about as a related place. A rule that reads a file points into it this way, as `config.load`'s does. A relative path is from where
// the rule ran, and a line whose place isn't in a file there stays with the rest, which this gives back.
@(private = "file")
said_in_files :: proc(program: string, p: Pending_Rule, name, said: string) -> string {
	rest := make([dynamic]string, context.temp_allocator)
	root := rules_start_in(program)
	lines: for line in strings.split_lines(said, context.temp_allocator) {
		// `path:line:column: message`, with the numbers telling it from a `:` in the path or the message.
		for i := 0; i < len(line); i += 1 {
			if line[i] != ':' do continue
			line_no, col, after, ok := two_numbers(line[i + 1:])
			if !ok do continue
			path := line[:i]
			if !filepath.is_abs(path) do path, _ = filepath.join({root, path}, context.temp_allocator)
			data, err := os.read_entire_file(path, context.allocator)
			if err != nil do break
			text := string(data)
			offset := 0
			for _ in 1 ..< line_no {
				next := strings.index_byte(text[offset:], '\n')
				if next < 0 do break
				offset += next + 1
			}
			offset = min(offset + col - 1, len(text))
			d := report(file_with_mistakes(path, text), pos_of_offset(text, offset), token_end(text, offset), line[i + 1 + after:])
			relate(d, p.expr.pos, p.expr.end, fmt.tprintf("read as a `%s` here", name), p.file)
			continue lines
		}
		append(&rest, line)
	}
	return strings.join(rest[:], "\n")
}

// `3:9: ` at the start of `text`: two numbers from 1 up, and how far it goes.
@(private = "file")
two_numbers :: proc(text: string) -> (a, b, length: int, ok: bool) {
	i := 0
	read :: proc(text: string, i: ^int) -> int {
		n := 0
		for i^ < len(text) && text[i^] >= '0' && text[i^] <= '9' && n < 1_000_000 {
			n = n * 10 + int(text[i^] - '0')
			i^ += 1
		}
		return n
	}
	a = read(text, &i)
	if a == 0 || i >= len(text) || text[i] != ':' do return
	i += 1
	b = read(text, &i)
	if b == 0 || !strings.has_prefix(text[i:], ": ") do return
	return a, b, i + 2, true
}

// How far what's written at `at` goes: a name, a number or a quoted string whole, and anything else one character.
@(private = "file")
token_end :: proc(text: string, at: int) -> int {
	if at >= len(text) do return at
	if text[at] == '"' {
		for i := at + 1; i < len(text) && text[i] != '\n'; i += 1 {
			if text[i] == '\\' {
				i += 1
			} else if text[i] == '"' {
				return i + 1
			}
		}
	}
	end := at
	for end < len(text) && (text[end] == '_' || text[end] == '-' || text[end] == '.' || text[end] >= '0' && text[end] <= '9' || text[end] >= 'a' && text[end] <= 'z' || text[end] >= 'A' && text[end] <= 'Z' || text[end] >= 0x80) do end += 1
	return max(end, at + 1)
}

// The answers, from the program run here, or from whoever ran it. Without either, the questions are left where they can be found, and `asked` says so.
@(private = "file")
rules_answered :: proc(path, c_source: string, requests: []string) -> (answers: []Rule_Answer, ok: bool, asked: bool) {
	dir := os.get_env(RULES_DIR_VARIABLE, context.temp_allocator)
	asks := strings.concatenate(requests, context.temp_allocator)
	key := hash.fnv64a(transmute([]u8)strings.concatenate({c_source, "\x00", asks}, context.temp_allocator))
	answers, ok = answer_rules_by_running(path, c_source, requests)
	if ok {
		if dir != "" {
			b := strings.builder_make(context.temp_allocator)
			for answer in answers do fmt.sbprintf(&b, "%s%s\n", answer.answered ? "=" : "x", answer.answered ? answer.text : machine_text(answer.text))
			try_write_atomic(fmt.tprintf("%s/%x.answers", dir, key), strings.to_string(b))
		}
		return
	}
	if dir == "" do return nil, false, false
	if data, err := os.read_entire_file(fmt.tprintf("%s/%x.answers", dir, key), context.allocator); err == nil {
		lines := strings.split_lines(strings.trim_suffix(string(data), "\n"))
		if len(lines) == len(requests) {
			answers = make([]Rule_Answer, len(lines))
			for line, i in lines {
				if line == "" do return nil, false, false
				text := line[0] == '=' ? line[1:] : runner_text(line[1:])
				answers[i] = Rule_Answer{line[0] == '=', text, line[0] != '=' && strings.has_prefix(text, TOO_SLOW)}
			}
			return answers, true, false
		}
	}
	try_write_atomic(fmt.tprintf("%s/%x.c", dir, key), c_source)
	try_write_atomic(fmt.tprintf("%s/%x.asks", dir, key), asks)
	return nil, false, !CAN_START_PROGRAMS
}

// Whether a program of rules written as IR was left for the page to run (rules_answered_ll), which `emit-ll` waits for.
rules_left_for_page: bool

// rules_answered for `emit-ll`, whose program of rules is `ll_source`, IR for wasm32, which the page runs as it runs a program (`KEY.ll`).
// This compiler can't run that, so where it can start a program it answers with the kit's, built from the same roots as a strict build
// builds it (lab_ir_build), and keeps the answers by the IR's key, for the page's compiler to find.
rules_answered_ll :: proc(file: ^Source_File, ll_source: string, roots: []Rule_Root, requests: []string) -> (answers: []Rule_Answer, ok: bool, asked: bool) {
	dir := os.get_env(RULES_DIR_VARIABLE, context.temp_allocator)
	asks := strings.concatenate(requests, context.temp_allocator)
	key := hash.fnv64a(transmute([]u8)strings.concatenate({ll_source, "\x00", asks}, context.temp_allocator))
	when CAN_START_PROGRAMS {
		answers, ok = rules_answered_by_kit(file, roots, requests)
		if ok && dir != "" {
			b := strings.builder_make(context.temp_allocator)
			for answer in answers do fmt.sbprintf(&b, "%s%s\n", answer.answered ? "=" : "x", answer.answered ? answer.text : machine_text(answer.text))
			try_write_atomic(fmt.tprintf("%s/%x.answers", dir, key), strings.to_string(b))
		}
		return answers, ok, false
	} else {
		if dir == "" do return nil, false, false
		if data, err := os.read_entire_file(fmt.tprintf("%s/%x.answers", dir, key), context.allocator); err == nil {
			lines := strings.split_lines(strings.trim_suffix(string(data), "\n"))
			if len(lines) == len(requests) {
				answers = make([]Rule_Answer, len(lines))
				for line, i in lines {
					if line == "" do return nil, false, false
					text := line[0] == '=' ? line[1:] : runner_text(line[1:])
					answers[i] = Rule_Answer{line[0] == '=', text, line[0] != '=' && strings.has_prefix(text, TOO_SLOW)}
				}
				return answers, true, false
			}
		}
		try_write_atomic(fmt.tprintf("%s/%x.ll", dir, key), ll_source)
		try_write_atomic(fmt.tprintf("%s/%x.asks", dir, key), asks)
		rules_left_for_page = true
		return nil, false, true
	}
}

// What `$ruleSaid` and `machine_text` escaped to keep on one line, back as it was.
@(private = "file")
runner_text :: proc(text: string) -> string {
	b := strings.builder_make()
	for i := 0; i < len(text); i += 1 {
		if text[i] != '\\' || i + 1 >= len(text) {
			strings.write_byte(&b, text[i])
			continue
		}
		i += 1
		switch text[i] {
		case 'n': strings.write_byte(&b, '\n')
		case 'r': strings.write_byte(&b, '\r')
		case 't': strings.write_byte(&b, '\t')
		case: strings.write_byte(&b, text[i])
		}
	}
	return strings.to_string(b)
}
