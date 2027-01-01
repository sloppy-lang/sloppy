package sloppy

import "core:fmt"
import "core:slice"
import "core:strings"

// `sloppy emit-ll`: a program lowered as a build lowers it, and printed for wasm32 as one module of LLVM IR in text, its
// functions and its data, for a clang to compile and link with the runtime compiled for wasm32. It's what the playground's compiler,
// built for WASI, gives the clang in the page (site/src/build.ts). It lowers on one thread, starts no other program and
// writes no file, so it's the same in the compiler for WebAssembly as in this one.
//
// So far it takes what a short program in a page does, with tasks and as a file of tests: no SQL, no build-time evaluation and no C of
// the program's own. What it can't print it says, as a build does (`unsupported: ...`).

// What the runtime's and C's functions take and give on wasm32, read from LLVM's own `define` and `declare` lines for the runtime and the
// libraries (site/c-sigs.sh writes them), and clang's struct types: a word goes to C as the `int`, `size_t` or address C has, and comes back,
// and a struct passed by value goes as its address, made from the words the IR has it in (Lab_LL_C_Struct). One that can't is in `refused`,
// by why.
Lab_LL_C_Sigs :: struct {
	sigs:    map[string]Lab_LL_C_Sig,
	refused: map[string]string,
	globals: map[string]int, // C's data narrower than a word, by its size: see Lab_LL.c_globals
	// What each system header the page has prepared declares and lays out, its facts.txt as a build's preparation writes it, from the
	// table's `;facts\tHEADER\tLINE` lines: what a program's own `extern "stdlib.h"` is checked against (lab_ll_system_prepared).
	headers: map[string]string,
	// What's been prepared of std's C for the page, each of its text files by where it was: see lab_ll_prepared_dir.
	prepared: map[string]string,
}

// What a page's program is built for.
LAB_LL_TRIPLE :: "wasm32-wasip1"

lab_ll_c_sigs :: proc(text: string) -> (out: Lab_LL_C_Sigs) {
	types := make(map[string]string, context.temp_allocator)
	headers, prepared: map[string]^strings.Builder
	headers.allocator, prepared.allocator = context.temp_allocator, context.temp_allocator
	// `;facts\tHEADER\tLINE` of a system header's, and `;std/sl_time.c/facts.txt\tLINE` of what's prepared.
	add :: proc(texts: ^map[string]^strings.Builder, line: string) {
		name, _, rest := strings.partition(line, "\t")
		b := texts[name]
		if b == nil {
			b = new(strings.Builder, context.temp_allocator)
			strings.builder_init(b, context.temp_allocator)
			texts[name] = b
		}
		strings.write_string(b, rest)
		strings.write_byte(b, '\n')
	}
	for line in strings.split_lines(text) {
		switch {
		case strings.has_prefix(line, ";facts\t"):
			add(&headers, line[len(";facts\t"):])
			continue
		case strings.has_prefix(line, ";" + LAB_LL_STD):
			add(&prepared, line[1:])
			continue
		}
		at := strings.index(line, " = type ")
		if at > 0 && line[0] == '%' do types[line[:at]] = line[at + len(" = type "):]
		at = strings.index(line, " = global ")
		if at > 0 && line[0] == '@' {
			switch line[at + len(" = global "):] {
			case "ptr", "i32": out.globals[line[1:at]] = 4
			case "i16": out.globals[line[1:at]] = 2
			case "i8": out.globals[line[1:at]] = 1
			}
		}
	}
	for header, b in headers do out.headers[strings.clone(header)] = strings.clone(strings.to_string(b^))
	for path, b in prepared do out.prepared[strings.clone(path)] = strings.clone(strings.to_string(b^))
	structs := make(map[string]^Lab_LL_C_Struct, context.temp_allocator)
	for line in strings.split_lines(text) {
		rest: string
		if strings.has_prefix(line, "define ") do rest = line[len("define "):]
		else if strings.has_prefix(line, "declare ") do rest = line[len("declare "):]
		else do continue
		at := strings.index(rest, " @")
		if at < 0 do continue
		before := strings.fields(rest[:at])
		after := rest[at + 2:]
		open := strings.index_byte(after, '(')
		if open <= 0 do continue
		name := strings.trim(after[:open], "\"")
		// The parameters, to the bracket that closes theirs.
		depth, close := 0, -1
		for c, i in transmute([]u8)after[open:] {
			if c == '(' || c == '{' || c == '[' do depth += 1
			if c == ')' || c == '}' || c == ']' do depth -= 1
			if depth == 0 {
				close = open + i
				break
			}
		}
		if close < 0 || len(before) == 0 do continue
		sig := Lab_LL_C_Sig{result = before[len(before) - 1]}
		passed := make([dynamic]^Lab_LL_C_Struct)
		if strings.has_suffix(sig.result, "}") || strings.has_suffix(sig.result, "]") {
			out.refused[name] = "gives a struct"
			continue
		}
		for word in before do if word == "zeroext" || word == "signext" do sig.result = fmt.aprintf("%s %s", sig.result, word)
		params := make([dynamic]string)
		variadic, refused := false, ""
		inside := after[open + 1:close]
		from := 0
		depth = 0
		for i := 0; i <= len(inside); i += 1 {
			if i < len(inside) {
				c := inside[i]
				if c == '(' || c == '{' || c == '[' do depth += 1
				if c == ')' || c == '}' || c == ']' do depth -= 1
				if c != ',' || depth != 0 do continue
			}
			words := strings.fields(inside[from:i])
			from = i + 1
			if len(words) == 0 do continue
			if words[0] == "..." {
				variadic = true
				continue
			}
			if words[0][0] == '{' || words[0][0] == '[' {
				refused = "takes a struct"
				continue
			}
			param := words[0]
			st: ^Lab_LL_C_Struct
			for word in words[1:] {
				if word == "zeroext" || word == "signext" do param = fmt.aprintf("%s %s", param, word)
				if strings.has_prefix(word, "byval(") || strings.has_prefix(word, "sret(") {
					open := strings.index_byte(word, '(')
					st = lab_ll_c_struct(strings.trim_right(word[open + 1:], ")"), types, &structs)
					if st == nil || st.wide_size > 16 do refused = "passes a struct by value that the IR doesn't hold in two words"
					if strings.has_prefix(word, "sret(") {
						if len(params) > 0 do refused = "gives a struct back other than first"
						sig.sret = true
					}
				}
			}
			append(&params, param)
			append(&passed, st)
		}
		if refused != "" {
			out.refused[name] = refused
			continue
		}
		// A variadic function is called as the IR says: see ll_call.
		if variadic do continue
		sig.params, sig.structs = params[:], passed[:]
		out.sigs[name] = sig
	}
	return
}

// A struct type of clang's, by name or written out, as its scalars where wasm32 has them and where they are with 8-byte addresses, the
// layout of the IR's words; or nil for one it can't say, such as an opaque one. A `long` or a `size_t` in one is 4 bytes on wasm32 and 8
// here, which clang's type doesn't say: the runtime's structs passed by value have neither (SlDefer, SlBytes, SlFileResult, SlDecimal).
lab_ll_c_struct :: proc(name: string, types: map[string]string, made: ^map[string]^Lab_LL_C_Struct) -> ^Lab_LL_C_Struct {
	if st, found := made^[name]; found do return st
	text := name
	if name[0] == '%' {
		found: bool
		if text, found = types[name]; !found do return nil
	}
	st := new(Lab_LL_C_Struct)
	fields := make([dynamic]Lab_LL_C_Field)
	size, align, wide_size, wide_align, ok := lab_ll_c_layout(strings.trim_space(text), 0, 0, &fields, types, made)
	if !ok do return nil
	_, _ = align, wide_align
	st.fields, st.size, st.wide_size = fields[:], size, wide_size
	made^[name] = st
	return st
}

// Lays a type out from `at` (wasm32) and `wide_at` (8-byte addresses), adding its scalars to `fields`.
@(private = "file")
lab_ll_c_layout :: proc(t: string, at, wide_at: int, fields: ^[dynamic]Lab_LL_C_Field, types: map[string]string,
                        made: ^map[string]^Lab_LL_C_Struct) -> (size, align, wide_size, wide_align: int, ok: bool) {
	up :: proc(n, to: int) -> int {return (n + to - 1) / to * to}
	switch t {
	case "i1", "i8": size, align = 1, 1
	case "i16": size, align = 2, 2
	case "i32", "float": size, align = 4, 4
	case "i64", "double": size, align = 8, 8
	case "ptr":
		append(fields, Lab_LL_C_Field{at, wide_at, t})
		return 4, 4, 8, 8, true
	}
	if size > 0 {
		append(fields, Lab_LL_C_Field{at, wide_at, t == "i1" ? "i8" : t})
		return size, align, size, align, true
	}
	if t[0] == '%' {
		body, found := types[t]
		if !found || body == "opaque" do return
		return lab_ll_c_layout(body, at, wide_at, fields, types, made)
	}
	if t[0] == '[' {
		// [N x T]
		x := strings.index(t, " x ")
		if x < 0 do return
		n := 0
		for c in t[1:x] do n = n * 10 + int(c - '0')
		inner := strings.trim_space(t[x + 3:len(t) - 1])
		one, one_align, wide_one, wide_one_align := 0, 1, 0, 1
		for i in 0 ..< n {
			one, one_align, wide_one, wide_one_align = lab_ll_c_layout(inner, at + i * one, wide_at + i * wide_one, fields, types, made) or_return
		}
		return n * one, one_align, n * wide_one, wide_one_align, true
	}
	packed := strings.has_prefix(t, "<{")
	if !packed && !strings.has_prefix(t, "{") do return
	inside := strings.trim_space(packed ? t[2:len(t) - 2] : t[1:len(t) - 1])
	align, wide_align = 1, 1
	depth, from := 0, 0
	for i := 0; i <= len(inside); i += 1 {
		if i < len(inside) {
			c := inside[i]
			if c == '(' || c == '{' || c == '[' || c == '<' do depth += 1
			if c == ')' || c == '}' || c == ']' || c == '>' do depth -= 1
			if c != ',' || depth != 0 do continue
		}
		member := strings.trim_space(inside[from:i])
		from = i + 1
		if member == "" do continue
		// Its alignment, from a first pass with nowhere to put its scalars.
		scratch := make([dynamic]Lab_LL_C_Field, context.temp_allocator)
		_, a, _, wa := lab_ll_c_layout(member, 0, 0, &scratch, types, made) or_return
		if !packed {
			size, wide_size = up(size, a), up(wide_size, wa)
			align, wide_align = max(align, a), max(wide_align, wa)
		}
		s, _, ws, _ := lab_ll_c_layout(member, at + size, wide_at + wide_size, fields, types, made) or_return
		size += s
		wide_size += ws
	}
	return up(size, align), align, up(wide_size, wide_align), wide_align, true
}

// The table emit-ll was given, for a program of rules it writes as it goes (rule_asks.odin).
lab_ll_sigs: ^Lab_LL_C_Sigs

// What lab_ll_build says when the page has a program of rules to run before the program can be written: see rule_asks.odin.
LAB_LL_WAITING :: "waiting for the page to answer what the build asks"

// The program for wasm32, or what keeps it from being printed. `sigs` is lab_ll_c_sigs's. With `roots`, the program that answers what a
// build asks of them, as lab_ir_ask has a build make one, which reads its questions from standard input (rt/rules).
lab_ll_build :: proc(file: ^Source_File, sigs: ^Lab_LL_C_Sigs, roots: []Rule_Root = nil) -> (text, problem: string) {
	unsupported :: proc(why: string, args: ..any) -> (string, string) {return "", fmt.aprintf(why, ..args)}
	// A program's own `extern`s of system headers, checked against the facts the table has for them for wasm32 (lab_ll_system_prepared). Its
	// own C, a header beside it or an archive, isn't on the page.
	imports, archives, prepared, import_err := lab_ir_imports()
	if import_err != "" do return "", strings.has_prefix(import_err, LAB_IR_WRONG) ? import_err : aprintf("unsupported: %s", import_err)
	// Std's C that needs a library wasn't compiled for a page either, as that hasn't its headers.
	for a in archives do if len(a.args) > 0 && !lab_ir_is_std(a.pkg) do return unsupported("a prebuilt library, `%s`, %s", a.args[0].link, LAB_LL_NOT_HERE)
	for &one in prepared {
		if one.package_dir == STD_DIR do lab_ll_prepared_sigs(&one, sigs)
		else if !one.system do return unsupported("the program's own C, `%s`, %s", one.source, LAB_LL_NOT_HERE)
	}
	facts := len(prepared) > 0 ? prepared[0].read : nil
	p: Lab_IR_Program
	// As a build asks (lab_ir_build): what's left of the rules and the `inline for`s before it starts, and again each time making the
	// program leaves more, as a template's instance can.
	asked: map[^Expr]bool
	for {
		if len(roots) == 0 && (len(pending_rules) > 0 || len(comptime_uses) > 0) {
			site := len(pending_rules) > 0 ? pending_rules[0].expr : comptime_uses[0].e
			if site in asked do return unsupported("unsupported: repeated build-time evaluation")
			asked[site] = true
			rules_left_for_page = false
			run_pending_rules(file)
			if rules_left_for_page do return "", LAB_LL_WAITING
			stop_on_errors(file)
		}
		p = {imports = imports, facts = facts}
		start := Lab_IR_Start{walked = len(roots) == 0}
		why := lab_ir_program(file, &p, roots, &start)
		if len(pending_rules) == 0 && len(comptime_uses) == 0 {
			if why != "" && len(roots) == 0 && p.stopped.message != "" do return "", lab_ir_say_stopped(p.stopped)
			if why != "" do return unsupported("unsupported: %s", why)
			break
		}
		if len(roots) != 0 do return unsupported("unsupported: nested build-time evaluator")
	}
	stop_on_errors(file)
	entries: [dynamic]Lab_Function
	if why := lab_ir_resolve(&p, &entries); why != "" do return unsupported("unsupported: %s", why)
	lab_ir_name_order(&entries, nil)
	lab_ir_by_name(p.traces[:], proc(a: Lab_IR_Trace) -> string {return a.drop})
	lab_ir_by_name(p.shares[:], proc(a: Lab_Share_Row) -> string {return a.drop})
	p.module.data = p.gen.lab_data[:]
	if why := lab_verify(p.module); why != "" do return unsupported("%s", why)
	if why := lab_verify_literals(p.module.data, 0); why != "" do return unsupported("%s", why)
	// What it links besides the runtime, which the page finds by these names: see site/src/build.ts. Std's C is chosen as in any build.
	links := make([dynamic]string)
	choice := lab_ir_choice(prepared)
	for name in lab_ir_called(&p, entries[:]) do choice.names[name] = true
	lab_ir_choose_named(&choice)
	if unmet := lab_ir_unmet(&choice, prepared); len(unmet) > 0 do return "", lab_ir_say_unmet(unmet[0])
	for o in choice.objects do if o.in_program do append(&links, strings.trim_suffix(o.path, ".o"))
	for key in p.bundles {
		if key == "math" || key == "prelude" do continue
		// SQLite's driver, as site/objects.sh builds it for wasm32 (with the scheduler or without, with `notify`'s hub or without, and with
		// SQLite's decimal extension or without), and SQLite itself.
		if key == "sqlite" {
			append(&links, aprintf("sqlite%s%s%s", p.gen.tasks || lab_testing ? "-tasks" : "", c.libraries_imported["notify"] ? "-notify" : "",
			                       c.sqlite_decimal ? "-decimal" : ""), "sqlite3")
			if c.sqlite_decimal do append(&links, "sqlite-extension")
			continue
		}
		// A page has no other library's C, which is said where the program's text calls it.
		known := false
		for lib in LIBRARIES do known ||= lib.name == key
		if !known do return "", lab_ll_not_here(key, "")
	}
	slice.sort(links[:])
	// What the runtime calls through its address, with C's types: see ll_wordy.
	natural: map[string]bool
	for f in p.module.functions do if f.c_form do natural[f.name] = true
	for f in entries do if f.c_form do natural[f.name] = true
	addresses, gives_address: map[string]bool
	for f in entries do if f.c_addresses do addresses[f.name] = true
	for f in entries do if f.c_gives_address do gives_address[f.name] = true
	program := lab_pack(p.module)
	made, err := lab_pack_memory_all(entries[:])
	if err != "" do return unsupported("%s", err)
	all := make([]Lab_ABI_Fn, len(program.functions) + len(made))
	copy(all, program.functions)
	copy(all[len(program.functions):], made)
	module := Lab_ABI_Module{LAB_ABI, size_of(Lab_ABI_Inst), all, nil}
	// One C calls with addresses takes them as addresses, where its kinds say words: C's are 4 bytes here.
	for &f in all do if string(f.sig.name) in addresses {
		for i in 0 ..< int(f.sig.count) do if f.sig.params[i] == .I64 {
			f.sig.params[i] = .Obj
			for &ins in f.code do if ins.op == .Arg && int(ins.a) == i do ins.kind = .Obj
		}
	}
	// And one that gives the runtime an address gives it as one (rt/tasks' `Frames_For_Core`). What it calls through the address it was given takes an address and
	// gives a bool, which the IR has as words.
	for &f in all do if string(f.sig.name) in gives_address {
		if f.sig.result == .I64 do f.sig.result = .Obj
		for &ins in f.code do if ins.op == .Call_Ptr && ins.callee != nil && ins.callee.count == 1 && ins.callee.result == .I64 {
			c_form := new_clone(ins.callee^)
			c_form.params[0], c_form.result = .Obj, .Bool
			ins.callee = c_form
		}
	}
	// A call of one of these, which the IR says with the kinds of what it passes, is as it's defined.
	defined_as: map[string]^Lab_ABI_Sig
	for &f in all do defined_as[string(f.sig.name)] = &f.sig
	for &f in all do for &ins in f.code {
		if ins.op != .Call || ins.callee == nil do continue
		name := string(ins.callee.name)
		if name not_in gives_address && name not_in addresses do continue
		if def := defined_as[name]; def != nil && def.count == ins.callee.count do ins.callee = def
	}
	// Every C function it calls is one the runtime has, as clang says it takes it.
	defined: map[string]bool
	for f in all do defined[string(f.sig.name)] = true
	for f in all do for &ins in f.code {
		if ins.callee == nil || ins.op == .Call_Ptr do continue
		name := string(ins.callee.name)
		if name in defined do continue
		if refused, found := sigs.refused[name]; found do return "", lab_ll_not_here(lab_ll_library_of(&p, name), fmt.tprintf("`%s` %s", name, refused))
		if name not_in sigs.sigs && ins.value == 0 do return "", lab_ll_not_here(lab_ll_library_of(&p, name), name)
		// As many words as C takes, counting a struct's as the IR passes it: see ll_c_fits.
		if c, known := &sigs.sigs[name]; known {
			wanted := 0
			for _, i in c.params do if !(c.sret && i == 0) do wanted += lab_ll_c_words(c, i)
			if wanted != int(ins.callee.count) do return unsupported("unsupported in emit-ll: `%s` takes %d words as C has it, and the IR passes %d", name, wanted, ins.callee.count)
		}
	}
	slots: [dynamic]Lab_Datum
	for binding in p.starts do append(&slots, Lab_Datum{name = p.gen.lets[binding], bytes = make([]u8, 8)})
	if lab_testing do lab_ir_test_table(&p)
	lab_ir_unasked_settle(&p)
	for item in p.const_data do append(&slots, item)
	lab_ir_trace_data(p.traces[:], &slots)
	data := Lab_LL_Data{literals = p.module.data, units = p.gen.lab_units[:], shares = p.shares[:], slots = slots[:]}
	out := strings.builder_make()
	fmt.sbprintf(&out, "; sloppy-link:%s%s\n", len(links) > 0 ? " " : "", strings.join(links[:], " "))
	strings.write_string(&out, lab_ll_program_text(&module, sigs.sigs, &data, natural, sigs.globals))
	return strings.to_string(out), ""
}

// Where a page has what was prepared of a C file of std's, in its table and beside its other objects: `std/sl_time.c` for `<std>/sl_time.c`.
lab_ll_prepared_dir :: proc(source: string) -> string {
	return strings.concatenate({LAB_LL_STD, strings.trim_prefix(source, STD_DIR + "/")})
}

LAB_LL_STD :: "std/"

// Whether the page has the C that a package of std's links.
lab_ll_has_prepared :: proc(pkg: ^Package) -> bool {
	for l in pkg.ast.links do if lab_ir_compiled(l.path) && tprintf("%s/manifest.txt", lab_ll_prepared_dir(l.path)) not_in lab_ll_sigs.prepared do return false
	return true
}

// Adds what the functions of a prepared C file take and give on wasm32, which its headers say.
lab_ll_prepared_sigs :: proc(p: ^Lab_IR_Prepared, sigs: ^Lab_LL_C_Sigs) {
	for name in p.functions {
		fact, _ := lab_ir_fact(p, name)
		if fact.variadic || !fact.prototype do continue
		symbol := p.entries[name] or_else name
		sig := Lab_LL_C_Sig{result = lab_ll_c_type(fact.result.canon), params = make([]string, len(fact.params)), structs = make([]^Lab_LL_C_Struct, len(fact.params))}
		known := sig.result != ""
		for param, i in fact.params {
			sig.params[i] = lab_ll_c_type(param.canon)
			known &&= sig.params[i] != ""
		}
		if known do sigs.sigs[symbol] = sig
		else do sigs.refused[symbol] = "takes or gives a struct"
	}
}

// What a C type is in clang's IR for wasm32, or nothing for one that isn't a word, as a struct is.
@(private = "file")
lab_ll_c_type :: proc(canon: string) -> string {
	canon := lab_ir_unrestricted(strings.trim_space(canon))
	switch canon {
	case "void", "float", "double": return canon
	case "bool", "_Bool": return "i1 zeroext"
	case "long", "unsigned long", "size_t", "ssize_t", "ptrdiff_t": return "i32" // an address's size, 4 bytes here
	}
	if strings.has_suffix(canon, "*") || strings.contains(canon, "(*") do return "ptr"
	number, known := lab_ir_c_int(canon)
	if !known do return ""
	switch number.wide {
	case 1: return number.signed ? "i8 signext" : "i8 zeroext"
	case 2: return number.signed ? "i16 signext" : "i16 zeroext"
	case 4: return "i32"
	}
	return "i64"
}

// What a package of std's declares of C, by C's own names for it, and which headers that is, for one whose C the page hasn't got. That it hasn't is said once
// something reaches it.
lab_ll_std_named :: proc(pkg: ^Package, names: ^map[^Fn_Decl]string) -> (covered: map[string]int) {
	covered = make(map[string]int, context.temp_allocator)
	for h in pkg.ast.includes do covered[h] = 0
	for d in pkg.ast.fns do if d.is_extern do names[d] = d.c_name != "" ? d.c_name : d.name
	return
}

// What's said of what a build for WebAssembly can't have, as `emit-ll` makes one and the playground runs one: true of both, so it's said the
// same way in either. See lab_ll_not_here.
LAB_LL_NOT_HERE :: "isn't available in a build for WebAssembly, as the playground's is"

// The library a function of the runtime that wasm32's hasn't got is called for: the one whose C the program's IR asks for it, or else the
// one its name starts with, as `sl_http_` is `http`'s. Empty if it's none of them.
lab_ll_library_of :: proc(p: ^Lab_IR_Program, name: string) -> string {
	for key, signatures in p.gen.ir_only.bundles do if key != "prelude" && key != "math" && name in signatures do return key
	for pkg in c.packages do if pkg.lib != nil && pkg.ast != nil do for d in pkg.ast.fns do if d.is_extern && p.gen.ir_only.imports[d] == name do return pkg.lib.name
	for lib in LIBRARIES {
		if lib.c_name == "" do continue
		prefix := strings.has_prefix(lib.c_name, "sl_") ? lib.c_name : tprintf("sl_%s", lib.c_name)
		if strings.has_prefix(name, tprintf("%s_", prefix)) do return lib.name
	}
	for lib in LIBRARIES do if strings.has_prefix(name, tprintf("sl_%s_", lib.name)) do return lib.name
	return ""
}

// That `std/KEY` isn't available here, at the program's `import` of it where it has one, with what it needs that wasm32's runtime hasn't
// got where that's known; or, for no library, what isn't there (`detail`).
lab_ll_not_here :: proc(key, detail: string) -> string {
	if key == "" do return tprintf("unsupported: `%s` %s: the runtime for wasm32 hasn't got it", detail, LAB_LL_NOT_HERE)
	shown := key
	for lib in LIBRARIES do if lib.name == key && lib.shown_as != "" do shown = lib.shown_as
	why := ""
	switch shown {
	case "http": why = ": it serves over sockets, which its runtime hasn't got"
	case "fetch": why = ": it connects over sockets, which its runtime hasn't got"
	case "net": why = ": it listens and connects over sockets, which its runtime hasn't got"
	case "process": why = ": it starts processes, which its runtime can't"
	case "term": why = ": it reads and draws on a terminal, which its runtime hasn't got"
	}
	message := tprintf("`std/%s` %s%s", shown, LAB_LL_NOT_HERE, why)
	if lab_ir_say_of_std(shown, message) do return LAB_IR_REPORTED
	return tprintf("unsupported: %s", message)
}
