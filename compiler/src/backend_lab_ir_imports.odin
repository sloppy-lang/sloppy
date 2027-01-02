package sloppy

import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"

// Why a C name can't be imported. Names starting `sl_`, `fn_` and `lab_` are the runtime's and the program's own, which a
// build links in the same program, so one of the user's could take a runtime symbol's place: that's refused by design, not a gap.
lab_ir_reserved_why :: proc(name: string) -> string {
	if strings.has_prefix(name, "sl_") || strings.has_prefix(name, "fn_") || strings.has_prefix(name, "lab_") {
		return "C names starting `sl_`, `fn_` or `lab_` are reserved for the runtime and the generated code, which a build links beside them, so they're refused by design; give it a lower-case name without those, such as native_bump"
	}
	return "use a non-reserved lower-case C name such as native_bump"
}

// What's wrong with declaring a C function of this name in an `extern` block, where the name is one a program can't have, or nothing. C keeps
// names that start with `_` for itself, and POSIX those that end in `_t`, which a header's macros and types may have.
lab_ir_kept_name :: proc(name: string) -> string {
	if strings.has_prefix(name, "sl_") || strings.has_prefix(name, "fn_") || strings.has_prefix(name, "lab_") {
		return tprintf("`%s` can't be declared here: C names that start with `sl_`, `fn_` or `lab_` are the runtime's and the compiler's own", name)
	}
	if strings.has_prefix(name, "_") || strings.has_suffix(name, "_t") {
		return tprintf("`%s` can't be declared here: C keeps names that start with `_` or end in `_t` for itself", name)
	}
	return ""
}

lab_ir_import_error :: proc(pkg: ^Package, pos: Pos, what, why: string) -> string {
	return aprintf("%s:%d:%d: `%s`: %s", path_at(pkg.file, pos.offset), pos.line, pos.col, what, why)
}

// The same for a declaration that's the program's mistake, which C would refuse a call of: see LAB_IR_WRONG.
lab_ir_wrong :: proc(pkg: ^Package, pos: Pos, what, why: string) -> string {
	return strings.concatenate({LAB_IR_WRONG, lab_ir_import_error(pkg, pos, what, why)})
}

// File_AST keeps only the header name for an empty extern block.
lab_ir_empty_extern :: proc(pkg: ^Package, header: string) -> string {
	for part in parts_of(pkg.file) {
		tokens := tokenize(pkg.file, pkg.file.text[part.start:part.end], Pos{part.start, 1, 1})
		for tok, i in tokens {
			if tok.kind == .Extern && i+1 < len(tokens) && strings.trim(tokens[i+1].text, "\"") == header {
				return lab_ir_import_error(pkg, tok.pos, header, "declare a checked function in the root package or remove the empty extern block")
			}
		}
	}
	return aprintf("%s: unsupported extern \"%s\"", pkg.file.path, header)
}

// The parser rewrites cint to int and records "int" in the C signature.
lab_ir_import_type :: proc(expr: ^Type_Expr, resolved: ^Type) -> bool {
	if expr == nil || resolved != t_int && resolved != t_string do return false
	n, ok := expr.v.(Type_Name)
	return ok && len(n.parts) == 1 && n.parts[0] == (resolved == t_int ? "int" : "string") && len(n.args) == 0
}

// The declared result may be omitted or `: void`, which both mean C's void.
lab_ir_import_void :: proc(expr: ^Type_Expr, resolved: ^Type) -> bool {
	if resolved == nil do return expr == nil
	if prune(resolved).kind != .Void do return false
	if expr == nil do return true
	n, ok := expr.v.(Type_Name)
	return ok && len(n.parts) == 1 && n.parts[0] == "void" && len(n.args) == 0
}

// A nullable result is copied from C's `const char *`, with NULL for None.
// Accept only the written `string?`, not an alias or `Option<string>`.
lab_ir_import_optional_string :: proc(expr: ^Type_Expr, resolved: ^Type) -> bool {
	if expr == nil || resolved == nil do return false
	t := prune(resolved)
	if t.kind != .Named || t.info != option_info || len(t.args) != 1 || t.args[0] == nil ||
	   !types_equal(prune(t.args[0]), t_string) {
		return false
	}
	o, opt := expr.v.(Type_Optional)
	if !opt || o.c_out || o.inner == nil do return false
	n, name := o.inner.v.(Type_Name)
	return name && len(n.parts) == 1 && n.parts[0] == "string" && len(n.args) == 0
}

lab_ir_import_result :: proc(expr: ^Type_Expr, resolved: ^Type) -> bool {
	return lab_ir_import_void(expr, resolved) || lab_ir_import_type(expr, resolved) ||
	       lab_ir_import_optional_string(expr, resolved)
}

lab_ir_import_signature :: proc(d: ^Fn_Decl) -> bool {
	s := d.c_sig
	if s == nil || !s.checked || s.header != d.c_header || s.runtime || s.is_const ||
	   d.is_blocking || d.owner != "" || d.c_name != "" || len(s.params) != len(d.args) ||
	   len(s.params) > 6 || s.ret_c_type != "" && s.ret_c_type != "int" ||
	   s.frees.text != "" || !lab_ir_import_result(s.ret, s.ret_resolved) {return false}
	for p, i in s.params {
		if p.kind != .Plain || p.pointer || p.arg != i || p.c_type != "" && p.c_type != "int" ||
		   p.length_of.text != "" || p.frees.text != "" || !lab_ir_import_type(p.type, p.resolved) {return false}
	}
	return true
}

// Lower-case identifiers keep stdint's macros and implementation-reserved
// names out. Don't mistake a second type specifier for a parameter name.
// With `upper`, it's a function a prepared header declares with a prototype, which can't be one of those macros, so it may have capitals, as
// zlib's `compressBound` and SDL's functions do.
lab_ir_import_identifier :: proc(name: string, upper := false) -> bool {
	if !is_c_name(name) || name[0] == '_' || strings.has_suffix(name, "_t") do return false
	if !upper do for b in transmute([]u8)name do if 'A' <= b && b <= 'Z' do return false
	switch name {
	case "auto", "break", "case", "char", "const", "continue", "default", "do", "double", "else",
	     "enum", "extern", "float", "for", "goto", "if", "inline", "int", "long", "register",
	     "restrict", "return", "short", "signed", "sizeof", "static", "struct", "switch", "typedef",
	     "union", "unsigned", "void", "volatile", "while", "asm", "typeof", "typeof_unqual", "alignas",
	     "alignof", "bool", "constexpr", "false", "nullptr", "static_assert", "thread_local", "true",
	     "linux", "unix", "main":
		return false
	}
	return true
}

// Record what the header says independently of the Sloppy declarations.
Lab_IR_Prototype :: struct {
	header: string,
	line, arity: int,
	result: string,
	params: [6]string,
}

// A single declarator, with an optional parameter name. Consume the
// entire spelling so a writable pointer or a second star cannot slip in.
lab_ir_declarator :: proc(text: string) -> (kind, name: string, ok: bool) {
	text := strings.trim(text, " \t")
	if star := strings.index_byte(text, '*'); star >= 0 {
		spec := strings.fields(text[:star], context.temp_allocator)
		if len(spec) != 2 || spec[0] != "const" || spec[1] != "char" do return
		kind, name = "const char *", strings.trim(text[star+1:], " \t")
	} else {
		fields := strings.fields(text, context.temp_allocator)
		if len(fields) >= 2 && fields[0] == "signed" && fields[1] == "int" do fields = fields[1:]
		if len(fields) == 0 || len(fields) > 2 do return
		switch fields[0] {
		case "int64_t", "int":
			kind = fields[0]
			if len(fields) == 2 do name = fields[1]
		case "void":
			if len(fields) != 2 do return
			kind, name = "void", fields[1]
		case:
			return
		}
	}
	return kind, name, name == "" || lab_ir_import_identifier(name)
}

lab_ir_spelling :: proc(t: ^Type, c_type: string) -> string {
	if c_type != "" do return c_type
	return t == t_string ? "const char *" : "int64_t"
}

lab_ir_result_spelling :: proc(s: ^Extern_Sig) -> string {
	if lab_ir_import_void(s.ret, s.ret_resolved) do return "void"
	if lab_ir_import_optional_string(s.ret, s.ret_resolved) do return "const char *"
	return lab_ir_spelling(s.ret_resolved, s.ret_c_type)
}

lab_ir_local_header :: proc(name: string, files: map[string]bool) -> bool {
	return files[name] && strings.has_suffix(name, ".h") && is_c_name(strings.trim_suffix(name, ".h")) &&
	       name != "sloppy.h" && name != "stdint.h" && !path_exists(tprintf("/usr/include/%s", name)) &&
	       !path_exists(tprintf("/usr/include/%s/%s", LAB_HOST_ARCH == .AArch64 ? "aarch64-linux-gnu" : "x86_64-linux-gnu", name))
}

// Consume the whole file, one prototype per line. Quoted includes must
// themselves be self-contained. No macro expansion or conditional branches.
lab_ir_import_header :: proc(dir, header: string, files: map[string]bool, visiting: ^map[string]bool,
                             used: ^map[string]bool, facts: ^map[string]Lab_IR_Prototype) -> string {
	bad :: "expected #include <stdint.h> and only int, int64_t, void or const char * prototypes, one per line (use (void) for no arguments)"
	if header in visiting^ || len(visiting^) >= 64 do return aprintf("cyclic or too deeply nested header: %s", header)
	if header in used^ do return ""
	if !lab_ir_local_header(header, files) do return aprintf("use a local non-system header such as api.h, not `%s`", header)
	data, err := os.read_entire_file(tprintf("%s/%s", dir, header), context.temp_allocator)
	if err != nil do return aprintf("cannot read %s", header)
	visiting^[header] = true
	defer delete_key(visiting, header)
	used^[header] = true
	once, included := false, false
	rest := string(data)
	number := 0
	for raw in strings.split_iterator(&rest, "\n") {
		number += 1
		line := strings.trim(strings.trim_suffix(raw, "\r"), " \t")
		if line == "" do continue
		invalid := tprintf("%s:%d: %s", header, number, bad)
		for b in transmute([]u8)line {
			if b != '\t' && (b < ' ' || b > '~') do return invalid
		}
		if strings.has_prefix(line, `#include "`) && strings.has_suffix(line, `"`) && len(line) > 11 {
			if why := lab_ir_import_header(dir, line[10:len(line)-1], files, visiting, used, facts); why != "" do return why
			continue
		}
		if !included {
			if !once && line == "#pragma once" {
				once = true
				continue
			}
			if line != "#include <stdint.h>" do return invalid
			included = true
			continue
		}
		open := strings.index_byte(line, '(')
		if open < 0 || !strings.has_suffix(line, ");") do return invalid
		head := line[:open]
		if strings.has_prefix(head, "extern ") || strings.has_prefix(head, "extern\t") do head = head[7:]
		result, name, valid := lab_ir_declarator(head)
		if !valid || name == "" do return invalid
		if name in facts^ do return aprintf("%s:%d: duplicate prototype for `%s`", header, number, name)
		proto := Lab_IR_Prototype{header = header, line = number, result = result}
		args := strings.trim(line[open+1:len(line)-2], " \t")
		if args != "void" {
			params := strings.split(args, ",", context.temp_allocator)
			if len(params) > 6 || args == "" do return invalid
			proto.arity = len(params)
			seen: [6]string
			for param, i in params {
				kind, arg, ok := lab_ir_declarator(param)
				if !ok || kind == "void" do return invalid
				proto.params[i] = kind
				if arg != "" {
					for prev in seen[:i] do if arg == prev do return invalid
					seen[i] = arg
				}
			}
		}
		facts^[name] = proto
	}
	return ""
}

lab_ir_import_archive :: proc(path: string) -> bool {
	f, err := os.open(path)
	if err != nil do return false
	defer os.close(f)
	magic: [8]byte
	n, read_err := os.read(f, magic[:])
	return read_err == nil && n == len(magic) && string(magic[:]) == "!<arch>\n"
}

// What a package's own C is compiled with. The link's own directories and
// defines follow.
LAB_IR_PREPARED_FLAGS :: []string{"-std=gnu11", "-O2", "-fwrapv", "-fstack-protector-strong", "-fstack-clash-protection", "-ffunction-sections", "-fdata-sections", "-D_GNU_SOURCE"}
LAB_IR_PREPARED_FORMAT :: "sloppy-prepared 6" // 2: absent beside the file that includes it; 3: constant and macro entries without `link`'s defines (62caa3b);
// 4: the members of a struct or union with no name, and a function whose type can't be read, as one with no prototype; 5: objects and no archive;
// 6: without the flags, which its directory is named for
LAB_IR_FACTS_FORMAT :: "sloppy-facts 4" // 2: with `enum` rows; 3: without the objects' symbols, which have a file of their own; 4: with `defines` rows
LAB_IR_OBJECTS_FORMAT :: "sloppy-objects 1"
// What a file's compiled to: itself, what reads its headers' constants and what calls their `static` functions.
LAB_IR_FILE_OBJECT :: "object.o"
LAB_IR_CONSTANTS_OBJECT :: "constants.o"
LAB_IR_ENTRIES_OBJECT :: "entries.o"
// Where a kit's runtime has std's packages prepared, and the file there that says from what: see lab_std_id.
LAB_IR_STD :: "std"
LAB_IR_STD_ID :: "id"
// Set in `sloppy __kit`, which prepares them: see backend_kit_std.odin. Any other run takes what's there.
kit_makes_std: bool

// What a package's own C is prepared for: this machine, the target's triple, or the page.
lab_ir_prepared_target :: proc() -> string {
	if lab_ll_sigs != nil do return LAB_LL_TRIPLE
	if lab_target.triple != "" do return lab_target.triple
	if lab_host_musl() do return LAB_HOST_ARCH == .AArch64 ? "aarch64-linux-musl" : "x86_64-linux-musl"
	return LAB_HOST_ARCH == .AArch64 ? "aarch64-linux-gnu" : "x86_64-linux-gnu"
}

// A C type as the header spells it and with its typedefs resolved.
// What the header declares, recorded at preparation from the header alone.
Lab_IR_Fact :: struct {
	name, at, linkage: string,
	variadic, prototype: bool,
	result: Lab_IR_C_Type,
	params: []Lab_IR_C_Type,
}

// What a file that `link` names needs and hasn't got where it's compiled, which isn't a mistake in it: a library's header that isn't there, or whatever its own
// `#error` says. Only a program that needs something the file defines is refused then: see lab_ir_unmet.
Lab_IR_Lacks :: struct {
	header, says: string, // the one or the other, or neither where it lacks nothing
	at:           string, // the line, as `/app/sign.c:3`
}

// A `link "x.c"` that was prepared, or a header on its own.
Lab_IR_Prepared :: struct {
	source, dir: string,
	pkg: ^Package, // whose C it is
	link: Link_Decl, // and the line that names it
	objects: []Lab_IR_Object,
	manifest: string, // the SHA-256 of its manifest.txt, which is this preparation
	headers: []string,
	functions: map[string]string, // each function the headers declare, as its row of facts.txt: see lab_ir_fact
	defined: [dynamic]string, // and each the file defines that they don't declare as it does: see lab_ir_hold_definitions
	macros, exports: map[string]bool,
	typedefs: map[string]string, // each typedef the headers see, resolved, and each enum as `enum X`, as the integer it is
	structs: map[string]^Lab_IR_Struct, // each struct they define, by what it canonically is
	read: ^Lab_IR_Facts, // what the whole build read from these, shared by every one of its preparations
	entries: map[string]string, // what calls a `static` function, which has no symbol of its own, compiled from its prototype
	outside: [dynamic]string, // what its package declares of these headers that none of the package's C defines, and the C library hasn't got
	runtime: bool, // includes the runtime's headers
	tasks: bool, // and the scheduler's, so a program it's in has tasks
	linked: bool, // a C file a package links, and not a header prepared on its own
	lacks: Lab_IR_Lacks, // why it couldn't be compiled, so none of the above is known of it
	// What it was prepared with: its package's directory, the program's root and the defines, or none of them for a system header.
	package_dir, root: string,
	defines: []string,
	system: bool,
}

// Whether a package is one of std's, and its C the kit's.
lab_ir_is_std :: proc(pkg: ^Package) -> bool {
	return pkg != c.root && is_compilers_own(pkg)
}

// Whether a package's C goes by its `link` lines and `extern` blocks alone. Every package's does, but for the prelude, PostgreSQL's driver, which `notify` has a
// part of, and a library whose C is still in LIBRARIES.
lab_ir_links_its_c :: proc(pkg: ^Package) -> bool {
	if !lab_ir_is_std(pkg) do return true
	if is_sql_pkg(pkg) do return pkg.engine != "postgres"
	return pkg.lib != nil && pkg.lib.c_name == "" && !(pkg.lib.name == "notify" && c.sql_engine == "postgres")
}

// Whether what a `link` line names is C to compile, rather than what's built already or a library.
lab_ir_compiled :: proc(path: string) -> bool {
	return (strings.has_suffix(path, ".c") || strings.has_suffix(path, ".h")) && !strings.has_prefix(path, "pkg:")
}

// A file a package names, by what it's known as in a preparation: its whole path, or std's under STD_DIR.
lab_ir_source :: proc(dir, name: string) -> string {
	source, _ := filepath.clean(tprintf("%s/%s", dir, name), context.allocator)
	if dir == STD_DIR do return source
	whole, err := absolute_path(source)
	return err == nil ? whole : source
}

lab_ir_prepared_root :: proc(runtime: string, std := false) -> string {
	if std do return aprintf("%s/%s", runtime, LAB_IR_STD)
	// The kit beside the compiler is read-only: what a build prepares of a package's C is the user's, in the cache.
	if kit_beside do return kit_prepared_root()
	// A sanitized or simulated build's runtime is the kit's asan/, tsan/, sim/ or KIND-sim/, with packages of its own; an explicit directory has them
	// under the same names in it.
	if dir, set := os.lookup_env("SLOPPY_LAB_IR_PREPARED", context.temp_allocator); set && dir != "" {
		if variant := lab_kit_variant(); variant != "" do return aprintf("%s/%s", dir, variant)
		return strings.clone(dir)
	}
	return aprintf("%s/packages", runtime)
}

// What a preparation is kept by, and its directory is named for: the C it's of, and how that's compiled. So what SLOPPY_CC prepares with is apart from
// what clang on the PATH does, and so is what's prepared with the flags pkg-config gives a library's headers, or for a debugger.
lab_ir_prepared_key :: proc(source, package_dir, root: string, defines: []string, cflags: []string = nil) -> string {
	b := strings.builder_make(context.temp_allocator)
	sbprintf(&b, "%s\x00%s\x00%s\x00", source, package_dir, root)
	for d in defines do sbprintf(&b, "%s\x00", d)
	if len(cflags) > 0 {
		strings.write_string(&b, "\x01cflags\x00")
		for f in cflags do sbprintf(&b, "%s\x00", f)
	}
	if cc := lab_ir_sloppy_cc(); cc != nil && package_dir != STD_DIR do sbprintf(&b, "\x01cc\x00%s\x00", cc[0])
	// A target's that can't be read are said to be by what would prepare it. They name headers of the kit's, which can be anywhere.
	flags, _ := lab_ir_prepared_flags(package_dir)
	for f in flags {
		kept := f
		if lab_target.triple != "" do kept, _ = strings.replace_all(f, lab_target.dir, "", context.temp_allocator)
		sbprintf(&b, "%s\x00", kept)
	}
	return sha256_hex(transmute([]u8)strings.to_string(b))[:24]
}

// What a package's C is compiled with, besides its own directories and defines and what pkg-config says: LAB_IR_PREPARED_FLAGS, a sanitizer's, those of
// the clang that compiles it, and a target's. A build for a debugger, which steps into it, leaves out the optimizing. A system header, which has no
// `package_dir`, is only read, so that's the same for both. So is a package of std's: it's prepared once for everyone, whatever a build sets.
lab_ir_prepared_flags :: proc(package_dir: string) -> (flags: []string, problem: string) {
	std := package_dir == STD_DIR
	out := make([dynamic]string)
	append(&out, ..LAB_IR_PREPARED_FLAGS)
	append(&out, ..lab_ir_prepared_sanitized())
	append(&out, ..lab_ir_cc_flags(std))
	target, why := lab_ir_target_flags()
	if why != "" do return nil, why
	append(&out, ..target)
	if package_dir != "" && !std && ir_only_symbols && kit_beside do append(&out, "-O0", "-g")
	return out[:], ""
}

// What pkg-config says the headers of the libraries the program links by `pkg:` need, `-I` and `-D`:
// a package's C and headers are prepared with all of them, after its defines, in this order: the root's lines,
// then the other packages'. So a package's C finds `libpq-fe.h` in a program that uses PostgreSQL, wherever the header is, though the package
// doesn't link it itself.
lab_ir_package_cflags :: proc(pkg: ^Package) -> []string {
	if pkg == nil || pkg.ast == nil || lab_ir_is_std(pkg) do return nil
	add :: proc(flags: ^[dynamic]string, pkg: ^Package) {
		for l in pkg.ast.links do if strings.has_prefix(l.path, "pkg:") {
			name := l.path[len("pkg:"):]
			// SQL's own link is only for its library, which the kit can name with no pkg-config on the machine. Nobody wrote it, so where
			// pkg-config can't answer, what's missing is said by the C that includes the header, if any does.
			known := pkg == c.root || pkg.file == nil || !strings.has_prefix(pkg.file.path, "<")
			if !known {
				_, held := kit_target_packages({name})
				if !held && (cross_target != "" || lab_target.triple != "" || !pkg_config_knows(name)) do continue
			}
			for arg in pkg_config({name}, pkg_config_needs(name)) {
				if (strings.has_prefix(arg, "-I") || strings.has_prefix(arg, "-D")) && !slice.contains(flags[:], arg) do append(flags, arg)
			}
		}
	}
	flags := make([dynamic]string, context.temp_allocator)
	add(&flags, c.root != nil && c.root.ast != nil ? c.root : pkg)
	for other in c.packages do if other != c.root && other.lib == nil && other.ast != nil do add(&flags, other)
	return flags[:]
}

// The C compiler SLOPPY_CC names, word by word, where it's a clang (`clang`, `clang-19`, or a path to one), which a build then prepares
// a package's C and compiles macro entries with: the first word, and the rest its flags. Otherwise
// nil, and they're clang's on the PATH: preparing reads what only clang says, `-H`'s tree of includes and its AST, and gives facts any C
// compiler for the machine agrees with.
lab_ir_sloppy_cc :: proc() -> []string {
	words := strings.fields(os.get_env("SLOPPY_CC", context.temp_allocator), context.temp_allocator)
	if len(words) == 0 do return nil
	name := filepath.base(words[0])
	if name == "clang" do return words
	if !strings.has_prefix(name, "clang-") || len(name) == len("clang-") do return nil
	for c in name[len("clang-"):] do if c < '0' || c > '9' do return nil
	return words
}

// The flags for that clang alone: those SLOPPY_CC gives it (see lab_ir_sloppy_cc), or what the kit's own needs, which is what std's packages have.
lab_ir_cc_flags :: proc(std := false) -> []string {
	if cc := lab_ir_sloppy_cc(); cc != nil && !std do return cc[1:]
	// The kit's is LLVM 22, whose ipsccp can take a parameter that changes for a constant: CopyHandedOn in kit/llvm.cpp says when. C has no pass of ours
	// to keep it from that, so it goes without. A clang on the PATH can be one from before 22, which doesn't know the flag and would refuse it.
	@(static, rodata) CARRIED := []string{"-mllvm", "-opt-disable=ipsccp"}
	return kit_carried_clang() != "" ? CARRIED : nil
}

// The compiler's own copy of a header that a package's C includes: the runtime's, or one of std's C.
lab_ir_embedded_header :: proc(name: string) -> (string, bool) {
	switch name {
	case "sloppy.h": return RUNTIME_H, true
	case "tasks.h": return TASKS_H, true
	case "clay.h", "nanosvg.h", "nanosvgrast.h": return "", false // others', which a package can have a copy of its own of
	}
	if !strings.has_suffix(name, ".h") || strings.contains(name, "/") do return "", false // what's in a directory there is others' too
	return std_file(name)
}

lab_ir_c_type :: proc(field: string) -> Lab_IR_C_Type {
	spelled, _, canon := strings.partition(field, "|")
	// `volatile` says how C reads what's its own, and nothing of what's passed or copied.
	canon, _ = strings.replace_all(canon, "volatile ", "", context.temp_allocator)
	return {strings.clone(spelled), strings.clone(canon)}
}

LAB_IR_NOT_PREPARED :: "not prepared"

// Load and validate a prepared link, or say what's wrong with it: that it's
// missing, that a file it was made from changed, or that it was made in another way.
// For a page, std's is in the table that `emit-ll` reads: see lab_ll_prepared_dir.
lab_ir_prepared :: proc(runtime: string, pkg: ^Package, l: Link_Decl, dir, root: string, system := false, kit: ^Lab_Kit = nil) -> (p: Lab_IR_Prepared, wrong: string) {
	std := lab_ir_is_std(pkg)
	// A system header's facts are the sysroot's, the same for every package.
	source := system ? tprintf("<%s>", l.path) : lab_ir_source(dir, l.path)
	cflags := system ? nil : lab_ir_package_cflags(pkg)
	key := system ? lab_ir_prepared_key(source, std ? STD_DIR : "", "", nil) : lab_ir_prepared_key(source, dir, root, l.defines, cflags)
	page := lab_ll_sigs != nil
	p.dir = page ? lab_ll_prepared_dir(source) : aprintf("%s/%s", lab_ir_prepared_root(runtime, std), key)
	said :: proc(page: bool, dir, name: string) -> (text: string, there: bool) {
		path := tprintf("%s/%s", dir, name)
		if page do return lab_ll_sigs.prepared[path]
		bytes, err := os.read_entire_file(path, context.temp_allocator)
		return string(bytes), err == nil
	}
	text, there := said(page, p.dir, "manifest.txt")
	if !there do return p, LAB_IR_NOT_PREPARED
	// Whether a file it was made from is as it was. The kit's stamp says so of all of std's at once: see lab_std_id.
	stamped := std && !kit_makes_std
	same :: proc(stamped: bool, kit: ^Lab_Kit, path, digest: string) -> bool {
		if stamped do return true
		now, ok := lab_kit_file_digest(kit, path)
		return ok && now == digest
	}
	p.manifest = strings.clone(sha256_hex(transmute([]u8)text))
	lines := strings.split_lines(strings.trim_right(text, "\n"), context.temp_allocator)
	if len(lines) == 0 || lines[0] != LAB_IR_PREPARED_FORMAT do return p, "prepared by another version"
	headers_seen := make([dynamic]string)
	defines := make([dynamic]string, context.temp_allocator)
	objects := make([dynamic]string, context.temp_allocator)
	objects_digest, facts_digest, target, recorded, package_line, root_line := "", "", "", "", "", ""
	for line in lines[1:] {
		fields := strings.split(line, "\t", context.temp_allocator)
		if len(fields) < 2 do return p, "invalid preparation manifest"
		switch fields[0] {
		case "target": target = fields[1]
		case "package": package_line = fields[1]
		case "root": root_line = fields[1]
		case "define": append(&defines, fields[1])
		case "system": if !system || fields[1] != l.path do return p, "invalid preparation manifest"
		case "absent":
			// A file an `#include` would have found first, had it been there.
			if path_exists(fields[1]) do return p, tprintf("`%s` is new, and an `#include` finds it before what was prepared", fields[1])
		case "lacks":
			if len(fields) != 4 || fields[1] != "header" && fields[1] != "says" do return p, "invalid preparation manifest"
			p.lacks.at = strings.clone(fields[2])
			if fields[1] == "header" do p.lacks.header = strings.clone(fields[3])
			else do p.lacks.says = strings.clone(fields[3])
		case "source", "header", "dep", "runtime", "object", "objects", "facts", "library":
			if len(fields) != 3 || len(fields[2]) != 64 do return p, "invalid preparation manifest"
			switch fields[0] {
			case "source":
				recorded = fields[1]
				if !same(stamped, kit, fields[1], fields[2]) do return p, "changed since it was prepared"
			case "header", "dep":
				if fields[0] == "header" do append(&headers_seen, strings.clone(fields[1]))
				if !same(stamped, kit, fields[1], fields[2]) do return p, tprintf("`%s` changed since it was prepared", fields[1])
			case "runtime":
				if !stamped {
					own, known := lab_ir_embedded_header(fields[1])
					if !known || sha256_hex(transmute([]u8)own) != fields[2] do return p, tprintf("prepared with another compiler's `%s`", fields[1])
				}
				p.runtime = true
				p.tasks ||= fields[1] == "tasks.h"
			case "object":
				if !page { // which only has it where it links
					digest, ok := lab_kit_file_digest(kit, tprintf("%s/%s", p.dir, fields[1]))
					if !ok || digest != fields[2] do return p, "what was compiled from it is missing or was changed after preparation"
				}
				append(&objects, fields[1])
			case "objects":
				objects_digest = fields[2]
			case "facts":
				facts_digest = fields[2]
			case "library":
				// What the link recipe's -lc and -lm are, whose symbols a system header's functions are.
				if !system do return p, "invalid preparation manifest"
				if digest, ok := lab_kit_file_digest(kit, fields[1]); !ok || digest != fields[2] do return p, tprintf("`%s` changed since it was prepared", fields[1])
			}
		case: return p, "invalid preparation manifest"
		}
	}
	if target != lab_ir_prepared_target() do return p, tprintf("prepared for %s", target)
	if system {
		if recorded != "" || package_line != "" || root_line != "" || len(defines) != 0 do return p, "invalid preparation manifest"
	} else if recorded != source || package_line != dir || root_line != root || len(defines) != len(l.defines) {
		return p, "prepared for another package or set of defines"
	}
	for d, i in defines do if d != l.defines[i] do return p, "prepared with other defines"
	if p.lacks != {} {
		p.source, p.pkg, p.link, p.package_dir = source, pkg, l, strings.clone(dir)
		return p, ""
	}
	if len(objects) == 0 != system || (objects_digest == "") != system || facts_digest == "" do return p, "incomplete preparation"
	if !system {
		text, there := said(page, p.dir, "objects.txt")
		if !there || sha256_hex(transmute([]u8)text) != objects_digest do return p, "what its objects define is missing or was changed after preparation"
		read: bool
		p.objects, read = lab_ir_read_objects(p.dir, text)
		read &&= len(p.objects) == len(objects)
		for name, i in objects do read = read && p.objects[i].name == name
		if !read do return p, "what its objects define can't be read"
	}
	facts_text, facts_there := said(page, p.dir, "facts.txt")
	if !facts_there || sha256_hex(transmute([]u8)facts_text) != facts_digest do return p, "its header facts are missing or were changed after preparation"
	p.source, p.headers, p.pkg, p.link = system ? l.path : source, headers_seen[:], pkg, l
	if system do p.system = true
	else do p.package_dir, p.root, p.defines = strings.clone(dir), strings.clone(root), slice.clone(l.defines)
	if why := lab_ir_read_facts(&p, facts_text); why != "" do return p, why
	for o in p.objects do for names in ([2][]string{o.defines, o.weak}) do for name in names do p.exports[name] = true
	return p, ""
}

// What's said where C isn't prepared as the program needs it, and this build doesn't prepare it: std's comes with the kit, and only a build with one
// prepares a program's.
lab_ir_unprepared :: proc(pkg: ^Package, pos: Pos, what, why: string) -> string {
	if lab_ir_is_std(pkg) do return tprintf("`%s` of `%s%s`: %s%s", what, STD, pkg.path, why, KIT_AGAIN)
	return lab_ir_import_error(pkg, pos, what, tprintf("%s. A build with SLOPPY_LAB_IR_ONLY doesn't prepare C. Unset it to build with the kit beside the compiler, or name a kit with SLOPPY_KIT", why))
}

// A preparation's facts.txt, read into `p`, or why it can't be: "header facts from another version" or "invalid header facts". A
// build reads them from what was prepared (lab_ir_prepared), and `emit-ll` a system header's from its table (lab_ll_system_prepared).
lab_ir_read_facts :: proc(p: ^Lab_IR_Prepared, facts_text: string) -> string {
	rest := strings.trim_right(strings.clone(facts_text), "\n")
	format, _ := strings.split_lines_iterator(&rest)
	if format != LAB_IR_FACTS_FORMAT do return "header facts from another version"
	for line in strings.split_lines_iterator(&rest) {
		// A system header has hundreds of these three.
		kind, _, row := strings.partition(line, "\t")
		name, _, more := strings.partition(row, "\t")
		switch {
		case kind == "fn" && more != "":
			p.functions[name] = row
			continue
		case kind == "macro" && more == "":
			p.macros[name] = true
			continue
		case kind == "export" && more == "":
			p.exports[name] = true
			continue
		}
		fields := strings.split(line, "\t", context.temp_allocator)
		switch {
		case fields[0] == "struct" && len(fields) == 6:
			size, size_ok := strconv.parse_int(fields[4])
			align, align_ok := strconv.parse_int(fields[5])
			if !size_ok || !align_ok || size < 0 || align <= 0 || fields[1] in p.structs do return "invalid header facts"
			s := new(Lab_IR_Struct)
			s^ = {key = strings.clone(fields[1]), at = strings.clone(fields[2]), tag = strings.clone(fields[3]), size = size, align = align}
			p.structs[s.key] = s
		case fields[0] == "field" && len(fields) == 7:
			s := p.structs[fields[1]]
			offset, offset_ok := strconv.parse_int(fields[4])
			if s == nil || !offset_ok || offset < 0 do return "invalid header facts"
			more := make([]Lab_IR_Struct_Field, len(s.fields) + 1)
			copy(more, s.fields)
			more[len(s.fields)] = {name = strings.clone(fields[2]), kind = strings.clone(fields[3]), offset = offset, type = lab_ir_c_type(fields[5]), bound = strings.clone(fields[6])}
			s.fields = more
		case fields[0] == "defines" && len(fields) >= 6: append(&p.defined, row)
		case fields[0] == "entry" && len(fields) == 3: p.entries[strings.clone(fields[1])] = strings.clone(fields[2])
		case fields[0] == "typedef" && len(fields) == 3: p.typedefs[strings.clone(fields[1])] = strings.clone(fields[2])
		case fields[0] == "enum" && len(fields) == 5:
			// An enum is the integer C chose for it, of its size and sign.
			size, size_ok := strconv.parse_int(fields[3])
			signed := fields[4] == "signed"
			if !size_ok || !strings.has_prefix(fields[1], "enum ") || strings.count(fields[1], " ") != 1 || !signed && fields[4] != "unsigned" do return "invalid header facts"
			spelled := ""
			switch size {
			case 1: spelled = signed ? "signed char" : "unsigned char"
			case 2: spelled = signed ? "short" : "unsigned short"
			case 4: spelled = signed ? "int" : "unsigned int"
			case 8: spelled = signed ? "long" : "unsigned long"
			case: return "invalid header facts"
			}
			p.typedefs[strings.clone(fields[1])] = spelled
		case: return "invalid header facts"
		}
	}
	for _, s in p.structs do for &field in s.fields do lab_ir_enums(&field.type, p.typedefs)
	changed := make([dynamic]Lab_IR_C_Type, context.temp_allocator)
	for name, to in p.typedefs {
		t := Lab_IR_C_Type{name, to}
		lab_ir_enums(&t, p.typedefs)
		if t.canon != to do append(&changed, t)
	}
	for t in changed do p.typedefs[t.spelled] = t.canon
	return ""
}

// What the headers say of a function they declare. It's read from its row when it's asked for, as `math.h` alone declares 1,650 and a program calls a few.
lab_ir_fact :: proc(p: ^Lab_IR_Prepared, name: string) -> (fact: Lab_IR_Fact, found: bool) {
	row := p.functions[name] or_return
	fields := strings.split(row, "\t", context.temp_allocator)
	if len(fields) < 5 do return
	fact = Lab_IR_Fact{name = fields[0], at = fields[1], linkage = fields[2], variadic = fields[3] == "variadic", prototype = true, result = lab_ir_c_type(fields[4])}
	lab_ir_enums(&fact.result, p.typedefs)
	params := make([dynamic]Lab_IR_C_Type)
	for field in fields[5:] {
		if field == "?" {
			fact.prototype = false
			continue
		}
		param := lab_ir_c_type(field)
		lab_ir_enums(&param, p.typedefs)
		append(&params, param)
	}
	fact.params = params[:]
	return fact, true
}

// Whether a function is defined as a header declares it, where both say what it takes: two rows of facts.txt, compared as C does, by what each type is without
// its own qualifiers.
lab_ir_same_function :: proc(declared, defined: []string) -> bool {
	same :: proc(a, b: string) -> bool {
		return lab_ir_unqualified(a[strings.last_index_byte(a, '|') + 1:]) == lab_ir_unqualified(b[strings.last_index_byte(b, '|') + 1:])
	}
	if declared[2] != "extern" || declared[len(declared) - 1] == "?" || defined[len(defined) - 1] == "?" do return true
	if declared[3] != defined[3] || len(declared) != len(defined) do return false
	for t, i in declared[4:] do if !same(t, defined[4 + i]) do return false
	return true
}

// A type without its own `const`, `volatile` and `restrict`: `int` for `const int`, and `const char *` for `const char * restrict`, as what's behind a pointer isn't
// its own. They say what a function does with its copy of what it's given, and nothing to who calls it.
lab_ir_unqualified :: proc(canon: string) -> string {
	qualifies :: proc(word: string) -> bool {return word == "const" || word == "volatile" || word == "restrict"}
	words := strings.fields(canon, context.temp_allocator)
	// A pointer's follow its `*`, which is in parentheses for one to a function or an array: `int ( * const ) ( int )`.
	star := -1
	for word, i in words {
		if word[0] == '*' do star = i
		else if star >= 0 && word != "(" && !qualifies(word) do break
	}
	out := make([dynamic]string, context.temp_allocator)
	own := true
	for word, i in words {
		own &&= i <= star || qualifies(word) || star < 0
		if i > star && own && qualifies(word) do continue
		append(&out, word)
	}
	return strings.join(out[:], " ", context.temp_allocator)
}

// What the headers say is an enum is that integer, wherever it's said.
@(private = "file")
lab_ir_enums :: proc(t: ^Lab_IR_C_Type, typedefs: map[string]string) {
	if !strings.contains(t.canon, "enum ") do return
	words := strings.split(t.canon, " ")
	kept := make([dynamic]string, context.temp_allocator)
	for i := 0; i < len(words); i += 1 {
		if words[i] == "enum" && i + 1 < len(words) {
			if to, known := typedefs[tprintf("enum %s", words[i + 1])]; known {
				append(&kept, to)
				i += 1
				continue
			}
		}
		append(&kept, words[i])
	}
	t.canon = strings.join(kept[:], " ")
}

// A system header's facts as `emit-ll`'s table has them for wasm32 (site/c-sigs.sh), with nothing to check them against: the table is the
// toolchain's own, made from the sysroot the page links with.
lab_ll_system_prepared :: proc(sigs: ^Lab_LL_C_Sigs, header: string) -> (p: Lab_IR_Prepared, why: string) {
	text, known := sigs.headers[header]
	if !known do return p, tprintf("`%s` %s: its C headers are the %d of its C library it has, as `stdio.h` and `math.h` are", header, LAB_LL_NOT_HERE, len(sigs.headers))
	p.source, p.system = strings.clone(header), true
	if why = lab_ir_read_facts(&p, text); why != "" do return p, tprintf("unsupported in emit-ll: %s in the table for `%s`", why, header)
	return p, ""
}

// Integer width and signedness of a resolved C type, as the header has it.

Lab_IR_Want :: enum { Unsupported, Void, String, Int, Narrow, Fixed, Bool, F64, F32, Opaque }

// What C calls an opaque type.
lab_ir_opaque_spelling :: proc(info: ^Named_Info) -> string {
	if info.type_decl != nil && info.type_decl.c_spelling != "" do return info.type_decl.c_spelling
	return tprintf("%s *", info.name)
}

// An opaque type of a package's own `extern` block: a pointer that only
// C knows what's at, owned through its `drops` function if it has one.
lab_ir_opaque :: proc(t: ^Type) -> ^Named_Info {
	t := prune(t)
	if t == nil || t.kind != .Named || t.info.kind != .Foreign || t.info.pkg == nil || (t.info.pkg.lib != nil || is_sql_pkg(t.info.pkg)) && !lab_ir_links_its_c(t.info.pkg) do return nil
	d := t.info.type_decl
	if d == nil || d.c_struct != nil || d.c_number != "" do return nil
	return t.info
}

// Resolve a C spelling through the headers' typedefs, as kit_canonical
// does: tokens joined by spaces, and `* *` as `**`.
lab_ir_canonical :: proc(text: string, typedefs: map[string]string, depth := 0) -> string {
	out := strings.builder_make(context.temp_allocator)
	previous := ""
	i := 0
	for i < len(text) {
		b := text[i]
		if b == ' ' || b == '\t' {
			i += 1
			continue
		}
		j := i + 1
		if b == '_' || 'a' <= b && b <= 'z' || 'A' <= b && b <= 'Z' {
			for j < len(text) && (text[j] == '_' || 'a' <= text[j] && text[j] <= 'z' || 'A' <= text[j] && text[j] <= 'Z' || '0' <= text[j] && text[j] <= '9') do j += 1
		}
		token := text[i:j]
		i = j
		if strings.builder_len(out) > 0 do strings.write_byte(&out, ' ')
		// An enum the headers say the size and sign of is that integer.
		if token == "enum" && previous != "struct" && previous != "union" {
			k := i
			for k < len(text) && (text[k] == ' ' || text[k] == '\t') do k += 1
			m := k
			for m < len(text) && (text[m] == '_' || 'a' <= text[m] && text[m] <= 'z' || 'A' <= text[m] && text[m] <= 'Z' || '0' <= text[m] && text[m] <= '9') do m += 1
			if to, known := typedefs[tprintf("enum %s", text[k:m])]; m > k && known {
				strings.write_string(&out, to)
				previous, i = text[k:m], m
				continue
			}
		}
		tagged := previous == "struct" || previous == "union" || previous == "enum"
		if to, known := typedefs[token]; known && !tagged && depth < 32 {
			strings.write_string(&out, lab_ir_canonical(to, typedefs, depth + 1))
		} else do strings.write_string(&out, token == "_Bool" ? "bool" : token)
		previous = token
	}
	joined := strings.to_string(out)
	for strings.contains(joined, "* *") do joined, _ = strings.replace_all(joined, "* *", "**", context.temp_allocator)
	return joined
}

lab_ir_sloppy_kind :: proc(t: ^Type, c_type: string) -> Lab_IR_Want {
	if t == nil do return .Void
	t := prune(t)
	if t.kind == .Void do return .Void
	if types_equal(t, t_string) do return .String
	if t.kind == .Named && t.info == option_info && len(t.args) == 1 && t.args[0] != nil && types_equal(prune(t.args[0]), t_string) do return .String
	if t == t_int || types_equal(t, t_int) do return c_type != "" ? .Narrow : .Int
	if _, fixed := lab_ir_fixed(t); fixed do return .Fixed
	if t.kind == .Prim && t.prim == .Bool do return .Bool
	if lab_float_type(t) do return .F64
	if lab_f32_prim(t) do return .F32
	if lab_ir_opaque(t) != nil do return .Opaque
	if t.kind == .Named && t.info == option_info && len(t.args) == 1 && lab_ir_opaque(t.args[0]) != nil do return .Opaque
	return .Unsupported
}

// A C type without its pointers' `restrict`.
lab_ir_unrestricted :: proc(canon: string) -> string {
	if !strings.contains(canon, "restrict") do return canon
	out, _ := strings.replace_all(canon, "* restrict", "*", context.temp_allocator)
	out, _ = strings.replace_all(out, "*restrict", "*", context.temp_allocator)
	return out
}

// A pointer to bytes, which C may write through or not.
lab_ir_byte_pointer :: proc(canon: string) -> bool {
	switch strings.trim_prefix(canon, "const ") {
	case "char *", "signed char *", "unsigned char *", "void *": return true
	}
	return false
}

// Whether C has a string or `Bytes` as the program has it, with its length, an `SlString *`, where a declaration says `string`, `Bytes` or
// either with a `?`. It's lent going in, and may be `const` there, and the program's own coming out, with NULL for `None` both ways. Only a
// `checked` block goes by it, as only there is it known that C and the declaration mean the same.
lab_ir_c_takes_whole :: proc(t: ^Type, c_type: Lab_IR_C_Type, result: bool) -> bool {
	switch lab_ir_unrestricted(c_type.canon) {
	case "struct SlString *":
	case "const struct SlString *": if result do return false
	case: return false
	}
	return is_c_bytes(t) || lab_ir_slot_text(t)
}

// Does one Sloppy parameter or result agree with what the header says?
// Returns the C type an unchecked declaration must be converted through.
lab_ir_agrees :: proc(t: ^Type, c_type: string, fact: Lab_IR_C_Type, checked, result: bool, typedefs: map[string]string) -> (through: string, why: string) {
	// `restrict` says nothing of what's passed, only what C may assume of it.
	fact := fact
	fact.canon = lab_ir_unrestricted(fact.canon)
	kind := lab_ir_sloppy_kind(t, c_type)
	shown := fact.spelled != fact.canon ? tprintf("%s (%s)", fact.spelled, fact.canon) : fact.canon
	// `Bytes` lent to C as its bytes and how many: see `SlBytes` in sloppy.h.
	// A `Bytes?` too, with NULL and 0 for `None`.
	if !result && is_c_bytes(t) && fact.canon == "struct SlBytes" do return "", ""
	// And `Bytes` C made with `sl_bytes_alloc`, given back the same way, which becomes the `Bytes` itself. NULL is None, or a panic.
	if result && is_c_bytes(t) && fact.canon == "struct SlBytes" do return "", ""
	switch kind {
	case .Unsupported:
		return "", tprintf("is %s, and `%s` isn't supported there yet", shown, type_name(t))
	case .Void:
		// Outside a `checked` block what C gives back in a register is dropped.
		if _, number := lab_ir_c_int(fact.canon); !checked && (number || fact.canon == "bool" || fact.canon == "float" || fact.canon == "double" || strings.has_suffix(fact.canon, "*")) do return "", ""
		if fact.canon != "void" do return "", tprintf("returns %s; declared with no result", shown)
	case .String:
		if fact.canon == "const char *" do return "", ""
		if result && !checked && fact.canon == "char *" do return "", ""
		// A block lends one to a `char *` as C would, checked or not: its check takes `char *` too.
		if !result && fact.canon == "char *" do return "", ""
		// A `void *` takes any pointer, as a function that frees what C made does, and a string goes to a pointer to bytes of any sign.
		if !result && lab_ir_byte_pointer(fact.canon) do return "", ""
		// Outside a `checked` block a pointer is one, whatever it's said to point at.
		if !checked && strings.has_suffix(fact.canon, "*") do return "", ""
		return "", tprintf("is %s; a string is lent or copied as const char *", shown)
	case .Int:
		// A `long long` is passed as a `long` is, and it's what an `int64_t` is for WebAssembly.
		n, known := lab_ir_c_int(fact.canon)
		if known && n.wide == 8 && n.signed do return "", ""
		// An unchecked block converts as C would. The callee reads only the
		// low 32 bits of an int, which is C's conversion; an unsigned 64-bit
		// result keeps its bits.
		if known && !checked && !result && n.wide >= 4 do return "", ""
		if known && !checked && result && n.wide == 8 do return "", ""
		if known && !checked && result && n.wide < 8 {
			// The spelling the adapter extends a narrow C result from.
			spellings := [2][3]string{{"unsigned char", "unsigned short", "unsigned int"}, {"signed char", "short", "int"}}
			return spellings[n.signed ? 1 : 0][n.wide == 1 ? 0 : n.wide == 2 ? 1 : 2], ""
		}
		if known && n.wide == 4 && n.signed do return "", tprintf("is %s; declare it `cint` in a checked block", shown)
		return "", tprintf("is %s; expected int64_t", shown)
	case .Narrow:
		want, wanted := lab_ir_c_int(c_type)
		if !wanted {
			// A type the header names, which is what that header says it is.
			canon := lab_ir_canonical(c_type, typedefs)
			if canon == c_type do return "", tprintf("is %s; `%s` isn't a type the prepared headers name", shown, c_type)
			want, wanted = lab_ir_c_int(canon)
		}
		n, known := lab_ir_c_int(fact.canon)
		if wanted && known && want == n do return "", ""
		return "", tprintf("is %s; declared as C `%s`", shown, c_type)
	case .Fixed:
		want, _ := lab_ir_fixed(t)
		n, known := lab_ir_c_int(fact.canon)
		if known && want == n do return "", ""
		// Another C integer is converted as C does: a result is read at the declared width, and what's
		// passed is a word C reads as wide as it takes. But C takes it that a `char` or a `short` it's passed is one, so a value that may not
		// be goes through an entry.
		if known && result && n.wide >= want.wide do return "", ""
		if known && !result && (n.wide >= 4 || n.wide > want.wide && (n.signed || !want.signed)) do return "", ""
		return "", tprintf("is %s; declared as `%s`", shown, type_name(t))
	case .Bool:
		if fact.canon == "bool" do return "", ""
		// An unchecked block converts a C integer it's given back as C would, so anything but 0 is true.
		if n, known := lab_ir_c_int(fact.canon); known && !checked && result {
			spellings := [2][4]string{{"unsigned char", "unsigned short", "unsigned int", "uint64_t"}, {"signed char", "short", "int", "int64_t"}}
			return spellings[n.signed ? 1 : 0][n.wide == 1 ? 0 : n.wide == 2 ? 1 : n.wide == 4 ? 2 : 3], ""
		}
		return "", tprintf("is %s; expected bool", shown)
	case .F64:
		if fact.canon == "double" do return "", ""
		// An unchecked block converts between C's floating types as C would.
		if !checked && fact.canon == "float" do return "float", ""
		return "", tprintf("is %s; expected double", shown)
	case .F32:
		if fact.canon == "float" do return "", ""
		if !checked && fact.canon == "double" do return "double", ""
		return "", tprintf("is %s; expected float", shown)
	case .Opaque:
		info := lab_ir_opaque(t)
		if info == nil do info = lab_ir_opaque(prune(t).args[0])
		spelled := lab_ir_opaque_spelling(info)
		want := lab_ir_canonical(spelled, typedefs)
		if want == fact.canon && strings.has_suffix(want, "*") do return "", ""
		// C may promise not to write through what it's lent.
		if !result && fact.canon == tprintf("const %s", want) && strings.has_suffix(want, "*") do return "", ""
		// A pointer to `void` takes any handle, as C converts one to it; and outside a `checked` block, C's `void *` it gives back is taken as
		// the handle declared, as C converts it, where a checked block compares exactly.
		if strings.has_suffix(want, "*") && (!result && (fact.canon == "void *" || fact.canon == "const void *") || result && !checked && fact.canon == "void *") do return "", ""
		if strings.has_suffix(want, "*") && strings.has_suffix(fact.canon, "*") && !checked do return "", ""
		return "", tprintf("is %s; `%s` is %s", shown, info.name, want == spelled ? spelled : tprintf("%s (%s)", spelled, want))
	}
	return "", ""
}

// How a macro's entry spells what the declaration gives it or has it give back, or not ok for what a
// build doesn't pass to one: see kit_macro_entries.
lab_ir_macro_spelling :: proc(t: ^Type, c_type: string, typedefs: map[string]string, result: bool) -> (spelled: string, ok: bool) {
	if t != nil && c_struct_of(t) != nil do return "", false
	switch lab_ir_sloppy_kind(t, c_type) {
	case .Void: return "void", result
	case .String: return result ? "const char *" : "char *", true
	case .Int: return "int64_t", true
	case .Bool: return "bool", true
	case .F64: return c_type != "" ? c_type : "double", true
	case .F32: return c_type != "" ? c_type : "float", true
	case .Narrow:
		_, number := lab_ir_c_int(lab_ir_canonical(c_type, typedefs))
		return c_type, number
	case .Fixed:
		if c_type != "" do return c_type, true
		n, _ := lab_ir_fixed(t)
		return tprintf("%sint%d_t", n.signed ? "" : "u", n.wide * 8), true
	case .Opaque:
		info := lab_ir_opaque(t)
		if info == nil do info = lab_ir_opaque(prune(t).args[0])
		return lab_ir_opaque_spelling(info), true
	case .Unsupported:
	}
	return "", false
}

// What to do about C that has a string as the program has it, in a block that isn't `checked`.
@(private = "file")
lab_ir_whole_help :: proc(header: string) -> string {
	return tprintf("Write `extern \"%s\" checked {{ ... }}`. The whole block is then compared with the header.", header)
}

// The header a declaration's block names, or where there's none, what's prepared.
@(private = "file")
header_named :: proc(d: ^Fn_Decl, prepared: string) -> string {return d.c_header != "" ? d.c_header : prepared}

// Check one declaration against the prepared facts, used or not. An
// unchecked declaration gets the signature the IR call is lowered from.
lab_ir_check_prepared :: proc(pkg: ^Package, d: ^Fn_Decl, p: ^Lab_IR_Prepared) -> string {
	name := d.c_name != "" ? d.c_name : d.name
	f := pkg.fns[d.name]
	// One declared under a type's name is that type's.
	if d.owner != "" do if info := pkg.types[d.owner]; info != nil do f = info.methods[d.name]
	header := filepath.base(p.source)
	if f == nil || f.decl != d do return lab_ir_import_error(pkg, d.pos, name, "unsupported extern declaration")
	sig := d.c_sig
	checked := sig != nil && sig.checked
	// One declared under a type's name, `T.f`, is the same C function reached another way, unless it takes `self`.
	if f.has_self || len(d.params) != 0 do return lab_ir_import_error(pkg, d.pos, name, "unsupported extern declaration")
	if sig != nil && sig.is_const {
		// A macro, an enum constant or a variable, read through the entry preparation compiled for it, which gives it back as C's
		// `(NAME)+0` would be: a variable each time it's read.
		fact, found := lab_ir_fact(p, name)
		symbol, entered := p.entries[name]
		if (!found || fact.linkage != "const" || !entered) && (p.system || p.macros[name]) {
			// A system header's, which its preparation reads no values of, as there are hundreds: read through an entry the build compiles,
			// `(NAME)` as the declaration has it. So is one of a package's headers that preparation couldn't give back.
			if _, ok := lab_ir_macro_spelling(sig.ret_resolved, sig.ret_c_type, p.typedefs, true); !ok || sig.ret_resolved == nil || prune(sig.ret_resolved).kind == .Void {
				return lab_ir_import_error(pkg, d.pos, name, tprintf("what's supported from the headers prepared with %s is a number, a bool, a float, a string or a handle, so far", header))
			}
			append(&p.read.macros, Lab_IR_Macro{pkg = pkg, decl = d, prepared = p.dir})
			return ""
		}
		if !found {
			return lab_ir_mistake(pkg, d.pos, d.pos.offset + len(d.name), tprintf("`%s` isn't in %s: it has no constant, `enum` member or variable of that name", name, header),
			                      tprintf("Check the name against %s, or define it there.", header))
		}
		if fact.linkage != "const" || !entered {
			return lab_ir_import_error(pkg, d.pos, name, tprintf("the headers prepared with %s have no value for it that C can give back; prepare it again, or give the value a function that returns it", header))
		}
		if !p.exports[symbol] do return lab_ir_import_error(pkg, d.pos, name, tprintf("what was prepared from %s lacks its entry; prepare it again", header))
		result := fact.result
		// A string constant is C's `char *`, a literal's, and is copied.
		if result.canon == "char *" && lab_ir_sloppy_kind(sig.ret_resolved, sig.ret_c_type) == .String do result.canon, result.spelled = "const char *", "const char *"
		_, why := lab_ir_agrees(sig.ret_resolved, sig.ret_c_type, result, checked, true, p.typedefs)
		ours, known := lab_ir_c_of(sig.ret_resolved, sig.ret_c_type, p.typedefs, true)
		if known && lab_ir_c_refuses(ours, result.canon, .Result, checked) {
			written := lab_ir_type_written(pkg, sig.ret, type_name(sig.ret_resolved))
			at, end := sig.ret != nil ? sig.ret.pos : d.pos, sig.ret != nil ? sig.ret.end : d.pos.offset + len(d.name)
			return lab_ir_mistake(pkg, at, end, tprintf("`%s` is %s in %s, and this declares `%s`%s", name, lab_ir_c_said(result), lab_ir_header_at(fact, header), written,
			                                            lab_ir_means(written, sig.ret_resolved, sig.ret_c_type, p.typedefs, true)), lab_ir_write_help(result, typedefs = p.typedefs))
		}
		if why != "" {
			// Outside a `checked` block it's converted as C would, by an entry the build compiles, with the type the declaration gives.
			if !checked && lab_ir_c_converts(sig.ret_resolved, sig.ret_c_type, result.canon) {
				append(&p.read.macros, Lab_IR_Macro{pkg = pkg, decl = d, prepared = p.dir})
				return ""
			}
			return lab_ir_import_error(pkg, d.pos, name, tprintf("is %s", strings.trim_prefix(why, "is ")))
		}
		return ""
	}
	if p.macros[name] {
		// A macro that takes arguments is called through an entry the build compiles for it, with the types the declaration gives: see kit_macro_entries. Before a function of its name, which it hides from C's calls.
		if lab_ir_through_entry(pkg, d, f, p) do return ""
		for i in 0 ..< (sig != nil ? len(sig.params) : len(f.params)) {
			x := sig != nil ? sig.params[i] : Extern_Param{kind = .Plain, arg = i, resolved = f.params[i].type}
			if _, _, ok := lab_ir_entry_param(x, p.typedefs, checked); !ok {
				return lab_ir_import_error(pkg, d.pos, name, tprintf("is a macro in the header prepared with %s, and argument %d is `%s`, which can't be passed to one yet", header, i + 1, type_name(x.resolved)))
			}
		}
		return lab_ir_import_error(pkg, d.pos, name, tprintf("is a macro in the header prepared with %s, and taking `%s` back from one isn't supported yet", header, type_name(sig != nil ? sig.ret_resolved : f.ret)))
	}
	fact, found := lab_ir_fact(p, name)
	if !found {
		// The block's header, where what's prepared is a C file the package links.
		named := header_named(d, header)
		return lab_ir_mistake(pkg, d.pos, d.pos.offset + len(d.name), tprintf("`%s` isn't declared in %s, so there's nothing to call", name, named),
		                      tprintf("Check the name against %s, or declare it there.", named))
	}
	takes := sig != nil ? len(sig.params) : len(f.params)
	floats := make([]string, takes, context.temp_allocator)
	if fact.variadic && takes < len(fact.params) {
		return lab_ir_mistake(pkg, d.pos, d.pos.offset + len(d.name), tprintf("`%s` takes %s before its `...` in %s, and this declares %s", name, lab_ir_count(len(fact.params), "parameter"), fact.at, lab_ir_count(takes, "")),
		                      "Declare each parameter the header names before the `...`, and those are what a call passes.")
	} else if !fact.prototype {
		// `int f();`, or one declared with a typedef of its whole type or giving back a function, whose types nothing here read: C has them, so an
		// entry calls it, and in a `checked` block is held to them as a macro's is.
		if fact.linkage != "inline" && lab_ir_through_entry(pkg, d, f, p) do return ""
		return lab_ir_import_error(pkg, d.pos, name, tprintf("%s declares it without a prototype; write (void) for no arguments", fact.at))
	} else if !fact.variadic && len(fact.params) != takes {
		return lab_ir_mistake(pkg, d.pos, d.pos.offset + len(d.name), tprintf("`%s` takes %s in %s, and this declares %s", name, lab_ir_count(len(fact.params), "parameter"), fact.at, lab_ir_count(takes, "")))
	}
	// Each mistake in the declaration is said, then the build stops: see lab_ir_mistake.
	said := false
	// Whether it's held to its header here. One whose types C converts in a `checked` block is held to it by the C compiler.
	agreed := true
	// Why a call from here can't be made as C's calling convention has it, if it can't. Then it's made to an entry, C the build compiles,
	// which calls the function by its name: see lab_ir_through_entry.
	entry := fact.variadic && d.is_blocking ? tprintf("%s takes variable arguments, and passing them to a `blocking` import isn't supported yet; call it on the task's thread", fact.at) : ""
	switch {
	case fact.linkage == "static" && name in p.entries:
		// Called through the entry preparation compiled for it.
		if !p.exports[p.entries[name]] do return lab_ir_import_error(pkg, d.pos, name, tprintf("what was prepared from %s lacks its entry; prepare it again", header))
	case fact.linkage == "static" && fact.variadic:
		// One that takes `...` has no entry of its own, as what it's passed after its parameters is the call's: it's called through one of the
		// program's, with the parameters the declaration gives, as a macro is. See kit_macro_entries. What the header does say of it is held to
		// that first, as any function's is.
		if entry == "" do entry = tprintf("%s declares it `static`, so there's no symbol to call", fact.at)
	case fact.linkage == "static" || fact.linkage == "inline":
		return lab_ir_import_error(pkg, d.pos, name, tprintf("%s declares it `%s`, so there's no symbol to call%s", fact.at, fact.linkage,
		                                                     fact.linkage == "inline" ? "; make it `static inline`, or define it in the C file" : ""))
	case strings.has_prefix(fact.linkage, "asm:"):
		// One the header gives another name to link by, `__asm__("other_name")`, is called by that name, as C would call it.
		label := fact.linkage[len("asm:"):]
		if !lab_ir_import_identifier(label) do return lab_ir_import_error(pkg, d.pos, name, tprintf("%s links it as `%s`, which isn't supported yet: it isn't a name a call can be made by", fact.at, label))
		if !p.exports[label] && !lab_ir_has_more(pkg, p.read) do return lab_ir_import_error(pkg, d.pos, name, tprintf("%s links it as `%s`, but what was prepared from %s doesn't define that", fact.at, label, header))
	case fact.linkage != "extern":
		return lab_ir_import_error(pkg, d.pos, name, tprintf("%s links it under another name (%s)", fact.at, fact.linkage))
	case !p.exports[name] && fact.linkage != "static" && !lab_ir_has_more(pkg, p.read):
		return lab_ir_mistake(pkg, d.pos, d.pos.offset + len(d.name), tprintf("`%s` is declared in %s, and nothing that's linked defines it", name, fact.at),
		                      "`link` the C file or the library that has it.")
	}
	if sig != nil {
		// A string C made for the caller is copied, and then what `frees` names frees it.
		if sig.frees.text != "" && (sig.frees_fn == nil || !lab_ir_slot_text(sig.ret_resolved)) do return lab_ir_import_error(pkg, d.pos, name, "`frees` is supported only for a string C returns, with a function the block declares")
		outs, structs := false, false
		for x in sig.params {
			// An `out` or `inout` number or C struct, in a slot of its own, a struct by value or lent, and the length of a string that's passed.
			is_struct := c_struct_of(x.resolved) != nil
			structs ||= is_struct
			// A string `out`, which C leaves a pointer to, and which `frees` names what frees.
			text := x.kind == .Out && lab_ir_slot_text(x.resolved) && x.length_of.text == "" && (x.frees.text == "" || x.frees_fn != nil)
			// And a handle `out`, which C leaves its pointer to, held at once: on the pool too, as soon as the task has it back.
			handle := x.kind == .Out && lab_ir_slot_handle(x.resolved) && x.length_of.text == ""
			// A buffer lent for the call, as its bytes' address, and how long a string or such a buffer is, passed or in a slot C can change.
			lent := lab_ir_lent_bytes(x) && x.kind == .Plain && x.arg >= 0
			of_lent := x.source >= 0 && (types_equal(prune(sig.params[x.source].resolved), t_string) || lab_ir_lent_bytes(sig.params[x.source]))
			length := x.kind == .Length && x.arg < 0 && of_lent
			length_slot := (x.kind == .Out || x.kind == .Inout) && x.length_of.text != "" && x.arg < 0 && of_lent && lab_ir_slot_number(x.resolved)
			slot := (x.kind == .Out || x.kind == .Inout) && (lab_ir_slot_number(x.resolved) || x.c_type == "" && lab_ir_slot_float(x.resolved) || is_struct) && x.length_of.text == "" || text || handle || length_slot
			outs ||= slot
			if !(x.kind == .Plain && x.arg >= 0 || slot || length) || x.pointer && !is_struct && !lent || x.frees.text != "" && !text || x.length_of.text != "" && !length && !length_slot {
				return lab_ir_import_error(pkg, d.pos, name, "what's supported is plain arguments, C structs, numbers, strings and handles `out`, numbers `inout`, buffers lent with `pointer`, and how long a string or a lent buffer is, so far; not frees of anything but an `out` string")
			}
		}
		ret_struct := sig.ret != nil && c_struct_of(sig.ret_resolved) != nil
		ret_float := lab_ir_slot_float(sig.ret_resolved) && sig.ret_c_type != "float" && sig.ret_c_type != "double"
		ret_whole := lab_ir_c_takes_whole(sig.ret_resolved, fact.result, true)
		if outs && sig.ret != nil && !lab_ir_slot_number(sig.ret_resolved) && !lab_ir_slot_text(sig.ret_resolved) && !ret_struct && !ret_float && !ret_whole {
			return lab_ir_import_error(pkg, d.pos, name, "what's supported is `out` slots beside a number, a string, a struct or a float C returns, or none, so far")
		}
	}

	ret := f.ret
	if sig != nil do ret = sig.ret_resolved
	ret_te := sig != nil ? sig.ret : d.ret
	ret_at, ret_end := d.pos, d.pos.offset + len(d.name)
	if ret_te != nil do ret_at, ret_end = ret_te.pos, ret_te.end
	through, why: string
	if c_struct_of(ret) != nil {
		why = lab_ir_struct_agrees(ret, fact.result, .Value, p)
		if use, known := lab_ir_struct_use(p.read, ret); known && why != "" {
			// Another struct, or no struct, where the header has this one: C's own error, whatever the block.
			said = true
			lab_ir_mistake(pkg, ret_at, ret_end, tprintf("`%s` returns %s in %s, and this declares `%s`, which is `%s` in C", name, lab_ir_c_said(fact.result), fact.at, type_name(ret), use.facts.key))
			why = ""
		} else if why == "" {
			if _, passable := lab_ir_struct_result(use); !passable do entry = tprintf("%s returns `%s`, which C gives back in two registers, and that isn't supported yet; pass it in an `out`", fact.at, type_name(ret))
		}
	} else if returned := lab_ir_unrestricted(fact.result.canon); (returned == "struct SlString *" || returned == "const struct SlString *") && (is_c_bytes(ret) || lab_ir_slot_text(ret)) {
		returns := tprintf("`%s` returns %s in %s", name, lab_ir_c_said(fact.result), fact.at)
		said = true
		switch {
		case !checked:
			lab_ir_mistake(pkg, ret_at, ret_end, tprintf("%s, and only a `checked` block can take one", returns), lab_ir_whole_help(header_named(d, header)))
		case !lab_ir_c_takes_whole(ret, fact.result, true):
			lab_ir_mistake(pkg, ret_at, ret_end, tprintf("%s, and the program needs one of its own", returns), "Return an `SlString *`. If C keeps it too, call `sl_retain` on it first.")
		case d.is_blocking:
			lab_ir_mistake(pkg, ret_at, ret_end, tprintf("%s, and a `blocking` function can't return one", returns),
			               lab_ir_slot_text(ret) ? tprintf("Return a `char *`, and name what frees it, as in `%s frees free`. A `blocking` function runs on a thread that can't make the program's strings.", lab_ir_type_written(pkg, ret_te, type_name(ret))) :
			               "Return an `SlBytes` from `sl_bytes_alloc`. A `blocking` function runs on a thread that can't make the program's `Bytes`.")
		case sig.frees.text != "":
			lab_ir_mistake(pkg, sig.frees.pos, sig.frees.end, tprintf("%s, and `%s` can't free one", returns, sig.frees.text),
			               tprintf("Leave out `frees %s`. The program lets go of this string itself.", sig.frees.text))
		case: said, sig.whole = false, true
		}
	} else {
		result := fact.result
		// A string C made for the caller is its `char *`, which `frees` frees once it's copied.
		if sig != nil && sig.frees.text != "" && result.canon == "char *" do result.canon = "const char *"
		through, why = lab_ir_agrees(ret, sig != nil ? sig.ret_c_type : "", result, checked, true, p.typedefs)
		ours, known := lab_ir_c_of(ret, sig != nil ? sig.ret_c_type : "", p.typedefs, true)
		if known && lab_ir_c_refuses(ours, result.canon, .Result, checked) {
			said = true
			written := lab_ir_type_written(pkg, ret_te, type_name(ret))
			switch {
			case ours == "void":
				help := lab_ir_type_for(result)
				local, named := lab_ir_typedef_named(result, p.typedefs)
				lab_ir_mistake(pkg, ret_at, ret_end, tprintf("`%s` returns %s in %s, and this declares no result, so what it returns would be dropped", name, lab_ir_c_said(result), fact.at),
				               named != "" ? tprintf("In a `checked` block what C returns is declared: name it as the header does, with `type %s = int \"%s\"` in the block, and write `: %s`.", local, named, local) : help != "" ? tprintf("In a `checked` block what C returns is declared: write `: %s`, C's `%s`.", help, lab_ir_c_spelled(result)) : "In a `checked` block what C returns is declared.")
			case strings.trim_space(result.canon) == "void":
				lab_ir_mistake(pkg, ret_at, ret_end, tprintf("`%s` returns nothing in %s, and this declares `%s`", name, fact.at, written), "Leave the result out.")
			case:
				lab_ir_mistake(pkg, ret_at, ret_end, tprintf("`%s` returns %s in %s, and this declares `%s`%s", name, lab_ir_c_said(result), fact.at, written, lab_ir_means(written, ret, sig != nil ? sig.ret_c_type : "", p.typedefs, true)),
				               lab_ir_write_help(result, typedefs = p.typedefs))
			}
			why = ""
		}
	}
	if why != "" && !said {
		why = tprintf("%s returns %s", fact.at, strings.trim_prefix(why, "is "))
		if !lab_ir_c_converts(ret, sig != nil ? sig.ret_c_type : "", fact.result.canon) do return lab_ir_import_error(pkg, d.pos, name, why)
		entry, agreed = why, !checked
	}
	for i in 0 ..< takes {
		t := sig != nil ? sig.params[i].resolved : f.params[i].type
		if i >= len(fact.params) {
			// What goes to C's `...` is promoted as C's call promotes it: a float to a double, a bool and a narrow number to an `int`. Nothing in
			// the header says more of it.
			x := sig != nil ? sig.params[i] : Extern_Param{kind = .Plain, arg = i}
			kind := lab_ir_sloppy_kind(t, x.c_type)
			if x.c_type != "" {
				if _, number := lab_ir_c_int(lab_ir_canonical(x.c_type, p.typedefs)); !number do kind = .Unsupported
			}
			// A buffer lent for the call goes as its bytes' address, as it would to a parameter the header names.
			if x.pointer && lab_ir_lent_bytes(x) && x.kind == .Plain && x.arg >= 0 do continue
			// And a number's slot, `out` or `inout`, as its address, of the C type it's declared as.
			if (x.kind == .Out || x.kind == .Inout) && (lab_ir_slot_number(t) || x.c_type == "" && lab_ir_slot_float(t)) && x.length_of.text == "" && kind != .Unsupported do continue
			// And a string's `out` slot, a `const char **`, or a `char **` whose string `frees` names what frees, once it's copied.
			if x.kind == .Out && lab_ir_slot_text(t) && x.length_of.text == "" && (x.frees.text == "" || x.frees_fn != nil) do continue
			// And a C struct the block declares, by value in the words C's call passes it in, or lent with `pointer`.
			if c_struct_of(t) != nil && x.kind == .Plain && x.arg >= 0 && x.frees.text == "" && x.length_of.text == "" {
				use, known := lab_ir_struct_use(p.read, t)
				ints, floats := lab_c_registers()
				if _, passable := lab_ir_struct_words(use, &ints, &floats); known && (x.pointer || passable) do continue
				if known {
					entry = tprintf("%s argument %d is `%s`, and passing that by value isn't supported yet; pass a `pointer %s`", fact.at, i + 1, type_name(t), type_name(t))
					continue
				}
			}
			plain := x.kind == .Plain && x.arg >= 0 && !x.pointer && x.frees.text == "" && x.length_of.text == "" || x.kind == .Length
			if !plain || c_struct_of(t) != nil || kind == .Unsupported || kind == .Void {
				return lab_ir_import_error(pkg, d.pos, name, tprintf("%s argument %d goes to C's `...`, where what's supported is numbers, bools, floats, strings, handles, C structs, lent buffers and the slots of numbers and strings, so far", fact.at, i + 1))
			}
			continue
		}
		// Where the parameter is written, and what it's called and declared as, for what's said of it.
		x_at, x_end := d.pos, d.pos.offset + len(d.name)
		x_name := tprintf("parameter %d", i + 1)
		x_type: ^Type_Expr
		x_c_type := ""
		x_kind := Extern_Param_Kind.Plain
		if sig != nil {
			x := sig.params[i]
			x_at, x_end, x_type, x_c_type, x_kind = x.pos, x.end, x.type, x.c_type, x.kind
			if x.name != "" do x_name = tprintf("`%s`", x.name)
		} else if i < len(d.args) {
			x_at, x_end, x_type = d.args[i].pos, d.args[i].end, d.args[i].type
			if d.args[i].name != "" do x_name = tprintf("`%s`", d.args[i].name)
		}
		if x_type != nil && x_type.end > x_end do x_end = x_type.end
		x_written := lab_ir_type_written(pkg, x_type, type_name(t))
		if sig != nil && sig.params[i].pointer do x_written = tprintf("pointer %s", x_written)
		if x_kind == .Out || x_kind == .Inout do x_written = tprintf("%s %s", x_kind == .Out ? "out" : "inout", x_written)
		takes_what := tprintf("`%s` takes %s for %s in %s", name, lab_ir_c_said(fact.params[i]), x_name, fact.at)
		given := fact.params[i]
		if sig != nil && (sig.params[i].kind == .Out || sig.params[i].kind == .Inout) {
			// `restrict` says nothing of what's passed, as for lab_ir_agrees: stat's `struct stat *restrict` is a slot's address too.
			given.canon = lab_ir_unrestricted(given.canon)
			// C takes the address of a slot of what's declared.
			if lab_ir_slot_text(t) && sig.params[i].kind == .Out {
				// One it made for the caller, which `frees` frees, through a `char **`, or one of its own through a `const char **`.
				want := sig.params[i].frees.text != "" ? "char **" : "const char **"
				if given.canon != want {
					said = true
					help := ""
					switch given.canon {
					case "char **": help = "C makes that string for the caller: say what frees it, as `out string frees free`."
					case "struct SlString **": help = "Return the string from the function instead. In an `out`, C can only leave a `char *`."
					}
					lab_ir_mistake(pkg, x_at, x_end, tprintf("%s, and this `%s` gives it %s", takes_what, x_written, lab_ir_a(want)), help)
				}
				continue
			}
			// C that only reads what it's lent takes the address of a slot too, and leaves it as it was.
			given.canon = strings.trim_prefix(given.canon, "const ")
			given.spelled = strings.trim_prefix(given.spelled, "const ")
			if !strings.has_suffix(given.canon, "*") {
				said = true
				lab_ir_mistake(pkg, x_at, x_end, tprintf("%s, which isn't the address of a slot C can write, as this `%s` is", takes_what, x_written))
				continue
			}
			given.canon = strings.trim_space(strings.trim_suffix(given.canon, "*"))
			given.spelled = strings.trim_space(strings.trim_suffix(strings.trim_space(given.spelled), "*"))
		}
		problem: string
		mistake, help: string
		if sig != nil && lab_ir_lent_bytes(sig.params[i]) {
			// The address of a buffer's bytes, which C may write through only if it's a `MutBytes`.
			// Outside a `checked` block it goes to a pointer to anything, as samples or pixels do.
			if checked || !strings.has_suffix(given.canon, "*") do problem = lab_ir_lent_agrees(t, given.canon, checked)
			mistake, help = lab_ir_lent_mistake(problem, takes_what, x_written)
			if lab_ir_c_takes_whole(t, given, false) {
				mistake, help = tprintf("%s, and this `%s` gives it only the bytes", takes_what, x_written), tprintf("Write `%s`, without `pointer`.%s", lab_ir_type_written(pkg, x_type), checked ? "" : tprintf(" %s", lab_ir_whole_help(header_named(d, header))))
			}
		} else if c_struct_of(t) != nil {
			how := Lab_IR_Lent.Value
			if sig != nil do how = sig.params[i].pointer ? .Pointer : sig.params[i].kind == .Plain ? .Value : .Slot
			// A slot's pointer was taken off above.
			if how == .Slot do given = fact.params[i]
			problem = lab_ir_struct_agrees(t, given, how, p)
			if use, known := lab_ir_struct_use(p.read, t); known && problem != "" {
				mistake = tprintf("%s, and this `%s` gives it %s", takes_what, x_written, lab_ir_a(how == .Value ? use.facts.key : tprintf("%s *", use.facts.key)))
			}
			if problem == "" && how == .Value {
				use, _ := lab_ir_struct_use(p.read, t)
				// What's left for it is only known at the call, so this asks whether it can go at all.
				ints, floats := lab_c_registers()
				if _, passable := lab_ir_struct_words(use, &ints, &floats); !passable do entry = tprintf("%s argument %d is `%s`, and passing that by value isn't supported yet; pass a `pointer %s`", fact.at, i + 1, type_name(t), type_name(t))
			}
		} else if x_kind == .Plain && lab_ir_c_takes_whole(t, given, false) {
			if checked do sig.params[i].whole = true
			else do mistake, help = tprintf("%s, and only a `checked` block can pass one", takes_what), lab_ir_whole_help(header_named(d, header))
		} else {
			converts: string
			x_c := sig != nil ? sig.params[i].c_type : ""
			converts, problem = lab_ir_agrees(t, x_c, given, checked, false, p.typedefs)
			// A float or a double the header has where the other is declared, which the call converts. See lab_con_extern.
			if problem == "" && (converts == "float" || converts == "double") do floats[i] = converts
			ours, known := lab_ir_c_of(t, x_c, p.typedefs, false)
			slot := x_kind == .Out || x_kind == .Inout
			// An `out` or an `inout` is the address of what's declared, which C writes through as what it says it is, in any block.
			if known && (slot ? lab_ir_c_differs(ours, given.canon) : lab_ir_c_refuses(ours, given.canon, .Param, checked)) {
				if slot {
					mistake = tprintf("%s, and this `%s` gives it %s", takes_what, x_written, lab_ir_a(tprintf("%s *", lab_ir_macro_spelled(t, x_c, p.typedefs))))
					help = lab_ir_write_help(given, x_kind == .Out ? "out " : "inout ", p.typedefs)
				} else {
					mistake = tprintf("%s, and this declares `%s`%s", takes_what, x_written, lab_ir_means(x_written, t, x_c, p.typedefs, false))
					help = lab_ir_write_help(given, typedefs = p.typedefs)
				}
			}
		}
		if mistake != "" {
			said = true
			lab_ir_mistake(pkg, x_at, x_end, mistake, help)
			continue
		}
		if problem != "" && !said {
			problem = tprintf("%s argument %d %s", fact.at, i + 1, problem)
			if x_kind != .Plain && x_kind != .Length || !lab_ir_c_converts(t, x_c_type, given.canon) do return lab_ir_import_error(pkg, d.pos, name, problem)
			entry, agreed = problem, !checked
		}
	}
	if said do return LAB_IR_REPORTED
	// What a call passes, as lab_con_extern counts it: a word for each argument, and each word of a struct that goes by value on the stack.
	words := 0
	ints, singles := lab_c_registers()
	if entry == "" && c_struct_of(ret) != nil {
		use, _ := lab_ir_struct_use(p.read, ret)
		if kind, _ := lab_ir_struct_result(use); kind == 'm' do words += 1
	}
	if entry == "" do for i in 0 ..< takes {
		t := sig != nil ? sig.params[i].resolved : f.params[i].type
		words += 1
		if c_struct_of(t) == nil || sig != nil && (sig.params[i].kind != .Plain || sig.params[i].pointer) do continue
		use, _ := lab_ir_struct_use(p.read, t)
		kinds, _ := lab_ir_struct_words(use, &ints, &singles)
		words += len(kinds) - 1
	}
	if words > LAB_MAX_PARAMS && entry == "" do entry = tprintf("%s takes %d words of arguments, a struct by value counting as each 8 bytes of it, and %d is the most that's supported yet; pass its larger structs with `pointer`", fact.at, words, LAB_MAX_PARAMS)
	if entry != "" {
		// An entry is passed the address of a struct that goes by value.
		if takes + 1 > LAB_MAX_PARAMS || !lab_ir_through_entry(pkg, d, f, p, agreed) do return lab_ir_import_error(pkg, d.pos, name, entry)
		return ""
	}
	if sig == nil {
		// What the C compiler would have converted, from the actual header.
		made := new(Extern_Sig)
		made.header, made.ret, made.ret_resolved, made.ret_c_type = d.c_header, d.ret, f.ret, through
		params := make([]Extern_Param, len(f.params))
		for param, i in f.params {
			params[i] = Extern_Param{name = d.args[i].name, pos = d.args[i].pos, end = d.args[i].end, kind = .Plain,
			                         type = d.args[i].type, arg = i, resolved = param.type}
		}
		made.params = params
		d.c_sig = made
	} else if !checked && through != "" && sig.ret_c_type == "" {
		sig.ret_c_type = through
	}
	for converts, i in floats do if converts != "" && d.c_sig.params[i].c_type == "" do d.c_sig.params[i].c_type = converts
	// A variadic one is called as one, with its `...` after the parameters the header names. See lab_con_extern.
	if fact.variadic do p.read.variadic[d] = len(fact.params)
	return ""
}

// Whether what's passed as one type goes to C as another, or comes back as one, by a conversion C makes in a call: between numbers of any
// kind, and from one pointer to another, which outside a `checked` block the declaration is trusted with.
lab_ir_c_converts :: proc(t: ^Type, c_type, canon: string) -> bool {
	#partial switch lab_ir_sloppy_kind(t, c_type) {
	case .Void: return true // what C gives back is dropped
	case .Int, .Narrow, .Fixed, .Bool, .F64, .F32:
		switch canon {
		case "bool", "float", "double", "long double", "__int128", "unsigned __int128", "_Float16", "__float128": return true
		}
		_, number := lab_ir_c_int(canon)
		return number
	case .String, .Opaque: return strings.has_suffix(canon, "*")
	}
	return false
}

// How an entry takes a parameter, in C, and whether that's the address of a struct C takes by value; not ok for what isn't passed to one.
lab_ir_entry_param :: proc(x: Extern_Param, typedefs: map[string]string, checked: bool) -> (formal: string, by_address, ok: bool) {
	slot := x.kind == .Out || x.kind == .Inout
	if in_c := c_struct_of(x.resolved); in_c != nil do return tprintf("%s *", in_c.c_name), !slot && !x.pointer, slot || x.kind == .Plain
	if x.kind == .Plain && x.arg >= 0 && lab_ir_lent_bytes(x) {
		// A `checked` block's is held to what it is, and any other goes where a pointer does.
		return !checked ? "void *" : prune(x.resolved).info == bytes_info ? "const uint8_t *" : "uint8_t *", false, true
	}
	if slot && lab_ir_slot_text(x.resolved) do return x.frees.text != "" ? "char **" : "const char **", false, x.kind == .Out
	if x.pointer do return "", false, false
	if x.whole do return "struct SlString *", false, true
	formal, ok = lab_ir_macro_spelling(x.resolved, x.c_type, typedefs, false)
	return slot ? tprintf("%s *", formal) : formal, false, ok
}

// Whether a declaration is called through an entry the build compiles for the program, `int64_t sloppy_macro_0_f(int64_t sl_a0) { return f(sl_a0); }`,
// as a macro that takes arguments is (kit_macro_entries), with the parameters the declaration gives: a struct that goes by value, or comes
// back, is there by its address, which passes any of them, however C's calling convention would. Then it's on the list of those. `agreed` is
// one that's already been held to its header, so its entry needs no check.
lab_ir_through_entry :: proc(pkg: ^Package, d: ^Fn_Decl, f: ^Fn_Info, p: ^Lab_IR_Prepared, agreed := false) -> bool {
	sig := d.c_sig
	by_address := false
	for i in 0 ..< (sig != nil ? len(sig.params) : len(f.params)) {
		x := sig != nil ? sig.params[i] : Extern_Param{kind = .Plain, arg = i, resolved = f.params[i].type}
		_, address := lab_ir_entry_param(x, p.typedefs, sig != nil && sig.checked) or_return
		by_address ||= address
	}
	ret := sig != nil ? sig.ret_resolved : f.ret
	if c_struct_of(ret) != nil do by_address = true
	else if sig == nil || !sig.whole do lab_ir_macro_spelling(ret, sig != nil ? sig.ret_c_type : "", p.typedefs, true) or_return
	if sig == nil {
		made := new(Extern_Sig)
		made.header, made.ret, made.ret_resolved = d.c_header, d.ret, f.ret
		params := make([]Extern_Param, len(f.params))
		for param, i in f.params {
			params[i] = Extern_Param{name = d.args[i].name, pos = d.args[i].pos, end = d.args[i].end, kind = .Plain, type = d.args[i].type, arg = i, resolved = param.type}
		}
		made.params = params
		d.c_sig = made
	}
	if by_address do p.read.by_address[d] = true
	append(&p.read.macros, Lab_IR_Macro{pkg = pkg, decl = d, prepared = p.dir, agreed = agreed})
	return true
}

lab_ir_check_struct :: proc(pkg: ^Package, d: ^Type_Decl, covered: map[string]int, ready: []Lab_IR_Prepared, first: int) -> string {
	in_c := d.c_struct
	j, ok := covered[d.c_header]
	if !ok {
		if first < len(ready) do return lab_ir_import_error(pkg, d.pos, d.c_header, tprintf("isn't a header prepared with %s; name it when preparing", filepath.base(ready[first].source)))
		return lab_ir_unprepared(pkg, d.pos, d.name, tprintf("a C struct is read from its header, and `%s` isn't prepared", d.c_header))
	}
	p := &ready[j]
	header := filepath.base(p.source)
	info := pkg.types[d.name]
	if info == nil || info.type_decl != d || len(info.fields) != len(in_c.fields) do return lab_ir_import_error(pkg, d.pos, d.name, "unsupported C struct declaration")
	key := lab_ir_canonical(in_c.c_name, p.typedefs)
	facts := p.structs[key]
	at, end := d.pos, d.pos.offset + len(d.name)
	keeps := in_c.rest ? tprintf("`%s` keeps C's `%s` whole, with `..`", d.name, in_c.c_name) : tprintf("`%s` is C's `%s`", d.name, in_c.c_name)
	if facts == nil {
		// What C has by that name, which isn't a struct its headers say what's in.
		kind, _ := lab_ir_c_kind_of(key)
		_, enumerated := p.typedefs[tprintf("enum %s", strings.trim_prefix(key, "enum "))]
		switch {
		case kind == .Pointer:
			return lab_ir_mistake(pkg, at, end, tprintf("`%s` isn't a struct in %s: it's a pointer, so `%s` can't be one that's copied whole", in_c.c_name, header, d.name),
			                      tprintf("A pointer is an opaque type here, as `type %s = \"%s\"`.", d.name, in_c.c_name))
		case strings.contains(key, "["):
			return lab_ir_mistake(pkg, at, end, tprintf("%s, and %s makes that type an array: C passes one as a pointer to its first item, never by value", keeps, header),
			                      tprintf("Declare the struct it's an array of, by that struct's own name in C, as `type %s = struct \"...\" {{ .. }}`. Passed as `pointer`, `out` or `inout`, it's what C's functions take.", d.name))
		case strings.has_prefix(key, "struct ") || strings.has_prefix(key, "union "):
			return lab_ir_mistake(pkg, at, end, tprintf("%s, and %s only names that type: it doesn't say what's in it or how big it is", keeps, header),
			                      tprintf("Make it an opaque type, `type %s = \"%s *\"`, which C allocates and C's own functions read and set.", d.name, in_c.c_name))
		case kind != .Other || enumerated || strings.has_prefix(key, "enum "):
			return lab_ir_mistake(pkg, at, end, tprintf("`%s` isn't a struct in %s%s, so `%s` can't be one", in_c.c_name, header, key != in_c.c_name ? tprintf(": it's `%s`", key) : ": it's a number", d.name),
			                      tprintf("A number has a type of its own here, as `type %s = int \"%s\"`.", d.name, in_c.c_name))
		}
		return lab_ir_mistake(pkg, at, end, tprintf("%s, and %s has no type of that name", keeps, header), tprintf("Check the name against %s.", header))
	}
	if facts.tag != "struct" {
		if len(d.fields) > 0 || len(in_c.lengths) > 0 {
			return lab_ir_mistake(pkg, at, end, tprintf("`%s` is a %s in %s, whose members share their bytes, so the fields `%s` names would be written over each other", in_c.c_name, facts.tag, facts.at, d.name),
			                      tprintf("Name none and keep it whole, `struct \"%s\" {{ .. }}`, and read and set it through C's own functions.", in_c.c_name))
		}
		// A union kept whole is its bytes, as a struct's are, read and set only by C: it's passed by `pointer`, `out` or `inout`, and by
		// value, which C's calling convention classifies member by member: see lab_ir_struct_classes.
	}
	// What's kept whole with `..` is a member of a record, which is aligned to 16 bytes and no more: one C aligns to more would reach C at an
	// address it can't be at, which is wrong for any build. A build keeps it in words after the record's fields, and copies it to
	// and from room C's call has, which is aligned as C aligns it: see struct_room.
	if in_c.rest && facts.align > 16 {
		return lab_ir_mistake(pkg, at, end, tprintf("%s aligns `%s`, which `%s` keeps whole with `..`, to %d bytes, more than a record here is aligned to, so C would get one at an address it can't be at", facts.at, in_c.c_name, d.name, facts.align),
		                      tprintf("Make it an opaque type, `type %s = \"%s *\"`, which C allocates where it has to be, with `drops` naming what frees one.", d.name, in_c.c_name))
	}
	said := false
	named := make([]int, len(info.fields))
	for field, i in info.fields {
		cf := in_c.fields[i]
		named[i] = -1
		for fact, k in facts.fields do if fact.name == field.name do named[i] = k
		field_at, field_end := d.pos, d.pos.offset + len(d.name)
		field_type: ^Type_Expr
		if i < len(d.fields) do field_at, field_end, field_type = d.fields[i].pos, d.fields[i].end, d.fields[i].type
		if field_type != nil && field_type.end > field_end do field_end = field_type.end
		of := tprintf("`%s` of `%s`", field.name, d.name)
		if named[i] < 0 {
			said = true
			lab_ir_mistake(pkg, field_at, field_end, tprintf("`%s` in %s has no field `%s`", in_c.c_name, facts.at, field.name), tprintf("Check the name against %s.", header))
			continue
		}
		fact := facts.fields[named[i]]
		problem, mistake, help := "", "", ""
		t := prune(field.type)
		bound, bounded := lab_ir_bound(fact)
		switch {
		case fact.kind != "field": problem = "is a bit-field, and copying one isn't supported yet"
		case cf.pointer:
			// A buffer lent in the field: the address of its bytes, which C may write through only if it's a `MutBytes`, and where the block
			// is `checked`, only reads through if it's `Bytes`.
			if !bounded || fact.bound != "0" do problem = tprintf("is an array of %s, so a buffer can't be lent in it", fact.type.canon)
			else do problem = lab_ir_lent_agrees(t, fact.type.canon, in_c.checked)
			mistake, help = lab_ir_lent_mistake(problem, tprintf("%s is %s in %s", of, lab_ir_c_said(fact.type), facts.at), tprintf("pointer %s", lab_ir_type_written(pkg, field_type, type_name(t))))
		case !bounded: problem = tprintf("is an array of %s", fact.bound == "flexible" ? "no fixed length" : "arrays")
		case cf.count > 0 && fact.bound == "0": mistake = tprintf("%s is one `%s` in %s, and this declares an array of %d", of, fact.type.canon, facts.at, cf.count)
		case cf.count == 0 && fact.bound != "0": mistake = tprintf("%s is an array of %d in %s, and this declares one value", of, bound, facts.at)
		case cf.count > 0 && bound != cf.count: mistake = tprintf("%s is an array of %d in %s, and this declares %d", of, bound, facts.at, cf.count)
		case !strings.has_suffix(fact.type.canon, "*") && strings.has_prefix(fact.type.canon, "const "):
			mistake, help = tprintf("%s is `const` in %s, so nothing can be copied into it", of, facts.at), "Leave it out of the declaration, and C has it as zero."
		}
		if problem == "" && mistake == "" && !cf.pointer {
			if cf.count > 0 do t = t.kind == .Named && len(t.args) == 1 ? prune(t.args[0]) : nil
			if inner := c_struct_of(t); inner != nil {
				want := lab_ir_canonical(inner.c_name, p.typedefs)
				if want != fact.type.canon do mistake = tprintf("%s is %s in %s, and this declares `%s`, which is `%s` in C", of, lab_ir_c_said(fact.type), facts.at, type_name(t), want)
			} else {
				_, why := lab_ir_agrees(t, cf.c_type, fact.type, true, false, p.typedefs)
				problem = strings.trim_prefix(why, "is ")
				if problem != "" do problem = tprintf("is %s", problem)
				ours, known := lab_ir_c_of(t, cf.c_type, p.typedefs, true)
				if known && lab_ir_c_refuses(ours, fact.type.canon, .Field, in_c.checked) {
					written := lab_ir_type_written(pkg, field_type, type_name(t))
					if cf.count > 0 do written = strings.trim_suffix(written, tprintf("[%d]", cf.count))
					copied := in_c.checked ? "" : ", which isn't its size or kind of number, so it would be copied wrong"
					mistake = tprintf("%s is %s in %s, and this declares `%s`%s%s", of, lab_ir_c_said(fact.type), facts.at, written, lab_ir_means(written, t, cf.c_type, p.typedefs, true), copied)
					help = lab_ir_write_help(fact.type, typedefs = p.typedefs)
				}
			}
		}
		if mistake != "" {
			said = true
			lab_ir_mistake(pkg, field_at, field_end, mistake, help)
			continue
		}
		if problem != "" && !said do return lab_ir_import_error(pkg, d.pos, d.name, tprintf("%s field `%s` %s", facts.at, field.name, problem))
	}
	// And each field of C's that says how long a lent buffer is, which the record doesn't have: a number, as a field's is.
	lengths := make([]int, len(in_c.lengths))
	for length, i in in_c.lengths {
		lengths[i] = -1
		for fact, k in facts.fields do if fact.name == length.name do lengths[i] = k
		if lengths[i] < 0 || length.source < 0 {
			said = true
			lab_ir_mistake(pkg, length.pos, length.end, tprintf("`%s` in %s has no field `%s`", in_c.c_name, facts.at, length.name), tprintf("Check the name against %s.", header))
			continue
		}
		fact := facts.fields[lengths[i]]
		problem := ""
		if fact.kind != "field" || fact.bound != "0" {
			problem = "isn't one number"
		} else {
			_, why := lab_ir_agrees(length.resolved, length.c_type, fact.type, true, false, p.typedefs)
			if why != "" do problem = tprintf("is %s", strings.trim_prefix(why, "is "))
			ours, known := lab_ir_c_of(length.resolved, length.c_type, p.typedefs, true)
			if known && lab_ir_c_refuses(ours, fact.type.canon, .Field, in_c.checked) {
				written := lab_ir_type_written(pkg, length.type, type_name(length.resolved))
				copied := in_c.checked ? "" : ", which isn't its size or kind of number, so it would be copied wrong"
				said = true
				lab_ir_mistake(pkg, length.pos, length.end, tprintf("`%s` of `%s` is %s in %s, and this declares `%s`%s%s", length.name, in_c.c_name, lab_ir_c_said(fact.type), facts.at, written,
				                                                    lab_ir_means(written, length.resolved, length.c_type, p.typedefs, true), copied), lab_ir_write_help(fact.type, typedefs = p.typedefs))
				continue
			}
		}
		if problem != "" && !said do return lab_ir_import_error(pkg, d.pos, d.name, tprintf("%s field `%s` %s", facts.at, length.name, problem))
	}
	if said do return LAB_IR_REPORTED
	// So a struct in another is checked before it's copied.
	p.read.structs[info] = {facts = facts, all = p.structs, named = named, lengths = lengths}
	return ""
}

Lab_IR_Lent :: enum {Value, Pointer, Slot}

// Whether C's pointer can be lent a buffer: to bytes or to `void`, `const` where it only reads, which it has to be for `Bytes` in a
// `checked` block, and never for `MutBytes`.
lab_ir_lent_agrees :: proc(t: ^Type, canon: string, checked: bool) -> string {
	canon := lab_ir_unrestricted(canon) // as readlink's `char *restrict` is
	reads := prune(t).info == bytes_info
	pointee := strings.trim_space(strings.trim_suffix(canon, "*"))
	constant := strings.has_prefix(pointee, "const ")
	pointee = strings.trim_prefix(pointee, "const ")
	switch {
	case !strings.has_suffix(canon, "*") || pointee != "char" && pointee != "signed char" && pointee != "unsigned char" && pointee != "void":
		return tprintf("is %s, which isn't a pointer to bytes, so a buffer can't be lent to it", canon)
	case constant && !reads: return tprintf("is %s, so C only reads it; lend it a `pointer Bytes`", canon)
	case !constant && reads && checked: return tprintf("is %s, so C may write through it; lend it a `pointer MutBytes`", canon)
	}
	return ""
}

// Whether a C struct the program declares is what the header has where a
// function takes or gives it: by value, through a pointer C only reads, or
// through one it writes.
lab_ir_struct_agrees :: proc(t: ^Type, given: Lab_IR_C_Type, how: Lab_IR_Lent, p: ^Lab_IR_Prepared) -> string {
	given := given
	given.canon = lab_ir_unrestricted(given.canon)
	use, known := lab_ir_struct_use(p.read, t)
	if !known do return tprintf("is %s; `%s` isn't a struct these headers lay out", given.canon, type_name(t))
	key := use.facts.key
	switch how {
	case .Value: if given.canon == key do return ""
	case .Pointer: if given.canon == tprintf("%s *", key) || given.canon == tprintf("const %s *", key) do return ""
	case .Slot: if strings.trim_prefix(given.canon, "const ") == tprintf("%s *", key) do return ""
	}
	name := type_name(t)
	switch how {
	case .Value: return tprintf("is %s; declared `%s` by value, which is %s", given.canon, name, key)
	case .Pointer: return tprintf("is %s; declared `pointer %s`, which is %s * or const %s *", given.canon, name, key, key)
	case .Slot:
	}
	return tprintf("is %s; an `out` or `inout` `%s` is %s *", given.canon, name, key)
}

// The C a package links from source and the declarations its prepared
// headers cover. Returns which headers they are, by their name in the block.
lab_ir_package_prepared :: proc(runtime: string, pkg: ^Package, dir, root: string, names: ^map[^Fn_Decl]string,
                                ready: ^[dynamic]Lab_IR_Prepared, facts: ^Lab_IR_Facts, kit: ^Lab_Kit = nil) -> (covered: map[string]int, err: string) {
	ast := pkg.ast
	std := lab_ir_is_std(pkg)
	if std && lab_ll_sigs != nil && !lab_ll_has_prepared(pkg) do return lab_ll_std_named(pkg, names), ""
	prepares := std ? kit_makes_std : kit_beside
	// The headers this package declares from, for the preparation command.
	declared := make([dynamic]string, context.temp_allocator)
	for h in ast.includes {
		whole, _ := filepath.clean(tprintf("%s/%s", dir, h), context.allocator)
		append(&declared, whole)
	}
	first := len(ready)
	for l in ast.links {
		if lab_ir_compiled(l.path) {
			if !std && lab_ir_linked_elsewhere(pkg, l, dir, declared[:]) do continue
			// `emit-ll` has no C compiler to prepare it with, and only std's was prepared for the page.
			if !std && lab_ll_sigs != nil {
				report(pkg.file, l.pos, l.pos.offset + len(l.path) + 2, tprintf("the program's own C, `%s`, %s: there's no C compiler for it there", l.path, LAB_LL_NOT_HERE))
				return nil, LAB_IR_REPORTED
			}
			p: Lab_IR_Prepared
			why: string
			if prepares {
				p, why = kit_prepare_link(runtime, pkg, l, dir, root, declared[:], kit)
				if why != "" do return nil, why
			} else {
				p, why = lab_ir_prepared(runtime, pkg, l, dir, root, kit = kit)
				if why != "" do return nil, lab_ir_unprepared(pkg, l.pos, l.path, why)
			}
			p.read = facts
			p.linked = true
			if p.lacks != {} do facts.partial[pkg] = true
			append(ready, p)
		}
	}
	linked := len(ready)
	// The package's C files are linked together, so a function that a header declares can be any of theirs, as two files that share a header, or a file that
	// doesn't include it.
	theirs := make(map[string]bool, context.temp_allocator)
	for p in ready[first:linked] do for name in p.exports do theirs[name] = true
	// A header no link covers may have been prepared on its own, for the
	// `static` functions and structs it has. Only if it was: otherwise it's
	// what it was before, a header a prebuilt archive goes with.
	for h, i in ast.includes {
		seen := false
		for j in first ..< len(ready) do for whole in ready[j].headers do seen ||= whole == declared[i]
		if seen do continue
		at: Pos
		for d in ast.fns do if d.is_extern && d.c_header == h do at = d.pos
		l := Link_Decl{path = h, pos = at}
		p: Lab_IR_Prepared
		why: string
		if prepares && package_file_exists(declared[i]) {
			p, why = kit_prepare_header(runtime, pkg, l, dir, root, false, kit)
			if why != "" do return nil, why
		} else {
			p, why = lab_ir_prepared(runtime, pkg, l, dir, root, kit = kit)
			if why == LAB_IR_NOT_PREPARED do continue
			if why != "" do return nil, lab_ir_unprepared(pkg, at, h, why)
		}
		if p.lacks != {} do return nil, lab_ir_import_error(pkg, at, h, tprintf("can't prepare it: %s", lab_ir_lacks_said(&p)))
		// By the name the package has it, which can be a link to where it was prepared.
		p.headers = slice.clone(declared[i:i + 1])
		p.read = facts
		append(ready, p)
	}
	// And one that isn't the package's own, a system header, from facts prepared for this sysroot.
	for h, i in ast.includes {
		if package_file_exists(declared[i]) do continue
		// `emit-ll`'s are wasm32's, from its table, which the page's toolchain prepared with the sysroot it links against.
		if lab_ll_sigs != nil {
			p, why := lab_ll_system_prepared(lab_ll_sigs, h)
			if why != "" {
				at: Pos
				for d in ast.fns do if d.is_extern && (d.c_header == h || d.c_header == "" && d.c_sig != nil && d.c_sig.header == h) do at = d.pos
				if strings.contains(why, LAB_LL_NOT_HERE) {
					report(pkg.file, at, at.offset + 1, why)
					return nil, LAB_IR_REPORTED
				}
				return nil, lab_ir_import_error(pkg, at, h, why)
			}
			p.headers = slice.clone(declared[i:i + 1])
			p.read = facts
			append(ready, p)
			continue
		}
		at: Pos
		for d in ast.fns do if d.is_extern && (d.c_header == h || d.c_header == "" && d.c_sig != nil && d.c_sig.header == h) do at = d.pos
		l := Link_Decl{path = h, pos = at}
		p: Lab_IR_Prepared
		why: string
		if prepares {
			p, why = kit_prepare_header(runtime, pkg, l, dir, root, true, kit)
			if why != "" do return nil, why
		} else {
			p, why = lab_ir_prepared(runtime, pkg, l, dir, root, true, kit)
			if why == LAB_IR_NOT_PREPARED do continue
			if why != "" do return nil, lab_ir_unprepared(pkg, at, h, why)
		}
		// It covers the name the block gives, wherever the sysroot has it.
		p.headers = slice.clone(declared[i:i + 1])
		p.read = facts
		append(ready, p)
	}
	if len(ready) - first > 1 do for &p in ready[first:] do for name in theirs do p.exports[name] = true
	covered = make(map[string]int, context.temp_allocator)
	for h, i in ast.includes {
		for j in first ..< len(ready) {
			for whole in ready[j].headers do if whole == declared[i] do covered[h] = j
		}
	}
	// What the program gets wrong is said of every declaration before the build stops, as the checker says it: see lab_ir_mistake.
	said := lab_ir_hold_definitions(pkg, ready[first:])
	// Each C struct the package declares, used or not, field by field against what the header lays out.
	for d in ast.types {
		if d.c_struct == nil do continue
		if why := lab_ir_check_struct(pkg, d, covered, ready[:], first); why == LAB_IR_REPORTED do said = true
		else if why != "" do return covered, why
	}
	for d in ast.fns {
		if !d.is_extern do continue
		// A constant's header is its block's, which its signature keeps.
		j, ok := covered[d.c_sig != nil && d.c_sig.is_const && d.c_header == "" ? d.c_sig.header : d.c_header]
		if !ok {
			if first < len(ready) && (pkg != c.root || len(ast.links) == linked - first) {
				if d.c_sig != nil && d.c_sig.is_const {
					return covered, lab_ir_import_error(pkg, d.pos, d.c_name != "" ? d.c_name : d.name, "reading this C constant isn't supported yet; give the value a function that returns it, or define it in Sloppy")
				}
				return covered, lab_ir_import_error(pkg, d.pos, d.c_header, tprintf("isn't a header prepared with %s; name it when preparing", filepath.base(ready[first].source)))
			}
			continue
		}
		if why := lab_ir_check_prepared(pkg, d, &ready[j]); why == LAB_IR_REPORTED {
			said = true
			continue
		} else if why != "" do return covered, why
		name := d.c_name != "" ? d.c_name : d.name
		// A constant is reached through its entry, so its own name is the header's and never a symbol here.
		if d.c_sig != nil && d.c_sig.is_const {
			names[d] = ready[j].entries[name]
			continue
		}
		// A macro is called through its entry, named once every one is known: see kit_macro_entries.
		if ready[j].macros[name] do continue
		// One the header links under another name is called by that one. See lab_ir_check_prepared.
		fact, declared := lab_ir_fact(&ready[j], name)
		if declared && strings.has_prefix(fact.linkage, "asm:") do name, declared = fact.linkage[len("asm:"):], false
		// lab_ir_check_prepared found the header's prototype of one it declares.
		if why := std ? "" : lab_ir_kept_name(name); why != "" {
			lab_ir_mistake(pkg, d.pos, d.pos.offset + len(d.name), why, "Call it from a `static inline` function with another name, in a header of your own, and declare that one.")
			said = true
			continue
		}
		if !lab_ir_import_identifier(name, upper = declared && fact.prototype) {
			return covered, lab_ir_import_error(pkg, d.pos, name, lab_ir_reserved_why(name))
		}
		names[d] = ready[j].entries[name] or_else name
		if names[d] not_in ready[j].exports do append(&ready[j].outside, names[d])
	}
	// A handle that `drops` a C function no block declares drops with C's own of that name, which the headers declare with one pointer.
	for d in ast.types {
		info := pkg.types[d.name]
		if d.kind != .Foreign || info == nil || info.type_decl != d || info.drops == nil || !info.drops.decl.drops_only do continue
		name := info.drops.name
		j, ok := covered[d.c_header]
		if !ok do continue
		fact, known := lab_ir_fact(&ready[j], name)
		header := filepath.base(ready[j].source)
		at, end := d.drops.pos, d.drops.end
		drops := tprintf("`%s` drops with `%s`", d.name, name)
		spelled := d.c_spelling != "" ? d.c_spelling : tprintf("%s *", d.name)
		if !known && ready[j].macros[name] {
			if !d.c_checked {
				// Called as the block would declare it, `fn NAME(value: T)`, through an entry compiled for the program: see kit_macro_entries.
				drop := info.drops
				made := new(Extern_Sig)
				made.header, made.ret_resolved = d.c_header, t_void
				made.params = make([]Extern_Param, 1)
				made.params[0] = Extern_Param{name = "value", pos = at, end = end, kind = .Plain, arg = 0, resolved = drop.params[0].type}
				drop.decl.c_sig = made
				append(&ready[j].read.macros, Lab_IR_Macro{pkg = pkg, decl = drop.decl, prepared = ready[j].dir})
				continue
			}
			said = true
			lab_ir_mistake(pkg, at, end, tprintf("%s, which isn't a function in %s: it's a macro, which has no type a `checked` block can ask about", drops, header),
			               tprintf("Declare it in the block, as `fn %s(value: %s)`.", name, d.name))
			continue
		}
		if !known {
			said = true
			lab_ir_mistake(pkg, at, end, tprintf("%s, which no `extern` block here declares, and %s doesn't declare either", drops, header),
			               tprintf("Check the name against %s, or declare what drops a `%s` in the block.", header, d.name))
			continue
		}
		switch {
		case fact.linkage == "static" && name in ready[j].entries:
			// Called through the entry preparation compiled for it, as a declared one is: see lab_ir_check_prepared.
		case fact.linkage == "extern" && (name in ready[j].exports || lab_ir_has_more(pkg, facts)):
		case fact.linkage == "extern":
			said = true
			lab_ir_mistake(pkg, at, end, tprintf("%s, which %s declares and nothing that's linked defines", drops, fact.at), "`link` the C file or the library that has it.")
			continue
		case:
			return covered, lab_ir_import_error(pkg, d.pos, name, tprintf("nothing prepared with %s defines it", header))
		}
		if fact.variadic || len(fact.params) != 1 {
			said = true
			if len(fact.params) > 1 {
				lab_ir_mistake(pkg, at, end, tprintf("%s, and in %s that takes %s, more than the one `%s`, so there's nothing to pass it for the rest", drops, fact.at, lab_ir_count(len(fact.params), "parameter"), d.name),
				               tprintf("Write a small C helper that takes one and calls `%s` with the rest, and drop with that.", name))
			} else {
				lab_ir_mistake(pkg, at, end, tprintf("%s, and in %s that takes %s, where a drop takes the one `%s`", drops, fact.at, fact.variadic ? "`...`" : "nothing", d.name))
			}
			continue
		}
		param := lab_ir_unrestricted(fact.params[0].canon)
		mine := lab_ir_canonical(spelled, ready[j].typedefs)
		if param != mine && param != tprintf("const %s", mine) && param != "void *" && param != "const void *" {
			said = true
			lab_ir_mistake(pkg, at, end, tprintf("%s, which takes %s in %s, and a `%s` is `%s`", drops, lab_ir_c_said(fact.params[0]), fact.at, d.name, spelled),
			               tprintf("What drops a `%s` takes one `%s` and returns nothing or a number.", d.name, spelled))
			continue
		}
		// What a drop returns is thrown away, which a `checked` block holds to a number or nothing, as for a declared one.
		if result := strings.trim_space(fact.result.canon); d.c_checked && result != "void" && result != "bool" {
			if _, number := lab_ir_c_int(result); !number {
				said = true
				lab_ir_mistake(pkg, at, end, tprintf("`%s` can't drop a `%s`: in %s it returns %s, and what a drop returns is thrown away, so a pointer it returned would never be freed", name, d.name, fact.at, lab_ir_c_said(fact.result)),
				               tprintf("Write a small C helper that calls `%s` and returns nothing, and drop with that.", name))
				continue
			}
		}
		names[info.drops.decl] = ready[j].entries[name] or_else name
		if name not_in ready[j].entries && name not_in ready[j].exports do append(&ready[j].outside, name)
	}
	for d in ast.types {
		if d.c_number == "" || d.c_struct != nil do continue
		j, ok := covered[d.c_header]
		if !ok {
			if first < len(ready) do return covered, lab_ir_import_error(pkg, d.pos, d.c_header, tprintf("isn't a header prepared with %s; name it when preparing", filepath.base(ready[first].source)))
			return covered, lab_ir_unprepared(pkg, d.pos, d.name, tprintf("a number type is read from its header, and `%s` isn't prepared", d.c_header))
		}
		canon := lab_ir_canonical(d.c_number, ready[j].typedefs)
		header := filepath.base(ready[j].source)
		// Where the C type is written: `"off_t"` after the `int`.
		number_at, number_end := d.pos, d.end > d.pos.offset ? d.end : d.pos.offset + len(d.name)
		if strings.has_prefix(canon, "enum ") {
			said = true
			lab_ir_mistake(pkg, number_at, number_end, tprintf("`%s` is a number type for C's `%s`, which %s doesn't define, so how wide it is isn't known", d.name, d.c_number, header),
			               tprintf("Define the `enum` in %s, or name a typedef of a whole number there.", header))
			continue
		}
		if _, number := lab_ir_c_int(canon); !number {
			said = true
			kind, _ := lab_ir_c_kind_of(canon)
			if kind == .Other && canon == d.c_number && !strings.contains(canon, " ") {
				lab_ir_mistake(pkg, number_at, number_end, tprintf("`%s` is a number type for C's `%s`, and %s has no type of that name", d.name, d.c_number, header),
				               tprintf("Check the name against %s.", header))
			} else {
				suggest := lab_ir_type_for({d.c_number, canon})
				lab_ir_mistake(pkg, number_at, number_end, tprintf("`%s` is a whole number here, and `%s` isn't one in %s%s", d.name, d.c_number, header, canon != d.c_number ? tprintf(": it's `%s`", canon) : ""),
				               suggest != "" && suggest != "int" ? tprintf("A number type here is for a C type that's an integer or an `enum`. Write `%s` where C has a `%s`.", suggest, d.c_number) : "A number type here is for a C type that's an integer or an `enum`.")
			}
			continue
		}
		if was, seen := ready[j].read.c_numbers[d.c_number]; seen && was != canon {
			return covered, lab_ir_import_error(pkg, d.pos, d.c_number, tprintf("is %s in the headers prepared with %s, and %s in another", canon, header, was))
		}
		ready[j].read.c_numbers[strings.clone(d.c_number)] = strings.clone(canon)
	}
	return covered, said ? LAB_IR_REPORTED : ""
}

// Holds each function that a package's C files define to what its headers say of it, which is how it's called. The C compiler does so for a file that includes the
// header. Returns whether it said that one differs.
@(private = "file")
lab_ir_hold_definitions :: proc(pkg: ^Package, ready: []Lab_IR_Prepared) -> (said: bool) {
	for &p, i in ready do for row in p.defined {
		defined := strings.split(row, "\t", context.temp_allocator)
		for &h, j in ready {
			// A system header says what a library has, and the package's C can take its place.
			if h.system || defined[0] not_in h.functions do continue
			declared := strings.split(h.functions[defined[0]], "\t", context.temp_allocator)
			if lab_ir_same_function(declared, defined) do continue
			// Where the file includes the header, the C compiler has compared them, with whatever macros the file has for it.
			if i != j && kit_included(&p, declared[1]) do continue
			header, _, _ := strings.partition(declared[1], ":")
			lab_ir_mistake(pkg, p.link.pos, p.link.end, tprintf("%s defines `%s` as `%s`, and %s declares it as `%s`", defined[1], defined[0], lab_ir_function_said(defined, declared), declared[1], lab_ir_function_said(declared, defined)),
			               tprintf("Make them the same. The program calls it with the types in %s.", header))
			said = true
			break
		}
	}
	return
}

// What the program declares of C and links: the symbol each declaration calls, each package's prepared C with what its headers say, and what's built
// already. The declarations are held to the headers, whose facts are read without them.
lab_ir_imports :: proc(runtime := "", kit: ^Lab_Kit = nil) -> (names: map[^Fn_Decl]string, prebuilt: []Lab_IR_Prebuilt, prepared: []Lab_IR_Prepared, err: string) {
	names, prebuilt, prepared, err = lab_ir_imports_in(runtime, kit)
	// Another C compiler's flags would be another clang's guess at them: see lab_ir_sloppy_cc. It alone, as `gcc`, gives what clang does.
	own := false
	for p in prepared do own ||= p.package_dir != STD_DIR
	if err == "" && own && lab_ir_sloppy_cc() == nil {
		if cc := strings.fields(os.get_env("SLOPPY_CC", context.temp_allocator), context.temp_allocator); len(cc) > 1 {
			return nil, nil, nil, tprintf("SLOPPY_CC gives `%s` flags, and a program's C is compiled with clang", cc[0])
		}
	}
	if err != "" || len(prepared) == 0 do return
	if lab_ir_defined_twice(prepared) do return nil, nil, nil, LAB_IR_REPORTED
	read := prepared[0].read
	// The macros the program calls, through entries compiled for this program alone.
	if len(read.macros) > 0 {
		made, why := kit_macro_entries(read.macros[:], prepared, &names)
		if why != "" do return nil, nil, nil, why
		for &p in made do p.read = read
		prepared = slice.concatenate([][]Lab_IR_Prepared{prepared, made})
	}
	lab_ir_find_tasks(read, prepared, prebuilt)
	return
}

@(private = "file")
lab_ir_imports_in :: proc(runtime := "", kit: ^Lab_Kit = nil) -> (names: map[^Fn_Decl]string, prebuilt: []Lab_IR_Prebuilt, prepared: []Lab_IR_Prepared, err: string) {
	ast := c.user_ast
	root, root_err := absolute_path(root_package_dir())
	if root_err != nil do return nil, nil, nil, "cannot find the root package directory for IR imports"
	names = make(map[^Fn_Decl]string)
	ready := make([dynamic]Lab_IR_Prepared)
	facts := new(Lab_IR_Facts)
	built := make([dynamic]Lab_IR_Prebuilt)
	for pkg in c.packages {
		if !lab_ir_links_its_c(pkg) do continue
		for d in pkg.ast.types {
			// An opaque type is checked where a prepared function takes or gives it.
			if d.kind == .Foreign && d.c_struct == nil && d.c_number == "" do continue
			// A number type a header names is checked with that header's facts, used or not, and so is a C struct.
			if d.c_number != "" && d.c_struct == nil do continue
			if d.c_struct != nil && d.c_number == "" do continue
			if d.kind == .Foreign || d.c_header != "" || d.c_struct != nil || d.c_number != "" {
				return nil, nil, nil, lab_ir_import_error(pkg, d.pos, d.name, "IR imports support only plain functions and opaque types, not C structs or numbers")
			}
		}
		if pkg == c.root do continue
		// Std's are all in STD_DIR, which is what the root is for a program's: C finds a library there by its path from it, as `<brotli/types.h>`.
		dir, top := STD_DIR, STD_DIR
		if !lab_ir_is_std(pkg) {
			whole, dir_err := absolute_path(pkg.dir)
			if dir_err != nil do return nil, nil, nil, aprintf("cannot find the package directory %s", pkg.dir)
			dir, top = whole, root
		}
		covered, why_not := lab_ir_package_prepared(runtime, pkg, dir, top, &names, &ready, facts, kit)
		if why_not != "" do return nil, nil, nil, why_not
		why :: "prepare the C this package links, or put checked externs and archive links in the root package"
		for d in pkg.ast.fns {
			// A constant's header is its block's, which its signature keeps.
			header := d.c_sig != nil && d.c_sig.is_const && d.c_header == "" ? d.c_sig.header : d.c_header
			if d.is_extern && header not_in covered do return nil, nil, nil, lab_ir_import_error(pkg, d.pos, d.name, why)
		}
		// What's built already of std's is in the kit's runtime.
		args, why_none := lab_ir_prebuilt(pkg, dir == STD_DIR ? runtime : dir)
		if why_none != "" do return nil, nil, nil, why_none
		if len(args) > 0 do append(&built, Lab_IR_Prebuilt{pkg, args})
		for h in pkg.ast.includes do if h not_in covered do return nil, nil, nil, lab_ir_empty_extern(pkg, h)
	}
	prepared = ready[:]
	prebuilt = built[:]
	if len(ast.includes) == 0 && len(ast.links) == 0 do return
	dir := root
	files, list_err := read_directory(dir, context.temp_allocator)
	if list_err != nil do return nil, nil, nil, aprintf("cannot read IR imports in %s", dir)
	regular := make(map[string]bool, context.temp_allocator)
	for f in files do regular[f.name] = f.type == .Regular
	covered, why_not := lab_ir_package_prepared(runtime, c.root, dir, root, &names, &ready, facts, kit)
	// What's wrong with a macro only the C compiler can say, and it's said in the same build as the rest.
	if why_not == LAB_IR_REPORTED && lab_ll_sigs == nil && len(facts.macros) > 0 do kit_macro_entries(facts.macros[:], ready[:], &names)
	if why_not != "" do return nil, nil, nil, why_not
	prepared = ready[:]
	// The root's go first.
	args, why_none := lab_ir_prebuilt(c.root, dir)
	if why_none != "" do return nil, nil, nil, why_none
	if len(args) > 0 do inject_at(&built, 0, Lab_IR_Prebuilt{c.root, args})
	prebuilt = built[:]
	narrow := make([dynamic]string, context.temp_allocator)
	for h in ast.includes do if h not_in covered do append(&narrow, h)
	headers := make(map[string]^Fn_Decl, context.temp_allocator)
	for d in ast.fns {
		if !d.is_extern || d.c_header in covered do continue
		// A constant's header is its block's, which its signature keeps.
		if d.c_sig != nil && d.c_sig.is_const && d.c_header == "" && d.c_sig.header in covered do continue
		if !lab_ir_import_signature(d) {
			if d.c_header != "" && !path_exists(tprintf("%s/%s", dir, d.c_header)) {
				return nil, nil, nil, lab_ir_unprepared(c.root, d.pos, d.name, tprintf("`%s` isn't prepared", d.c_header))
			}
			return nil, nil, nil, lab_ir_import_error(c.root, d.pos, d.name, "use a checked, non-blocking extern with up to six int, cint or string arguments and an int, cint, string, string? or void result")
		}
		if !lab_ir_import_identifier(d.name) || strings.has_prefix(d.name, "lab_") || strings.has_prefix(d.name, "sl_") || strings.has_prefix(d.name, "fn_") {
			return nil, nil, nil, lab_ir_import_error(c.root, d.pos, d.name, lab_ir_reserved_why(d.name))
		}
		if len(prebuilt) == 0 do return nil, nil, nil, lab_ir_import_error(c.root, d.pos, d.name, "link a prebuilt .a archive")
		if d.c_header not_in headers do headers[d.c_header] = d
	}
	all: map[string]Lab_IR_Prototype
	seen: map[string]bool
	for h in narrow {
		d := headers[h]
		if d == nil do return nil, nil, nil, lab_ir_empty_extern(c.root, h)
		visiting, used: map[string]bool
		facts: map[string]Lab_IR_Prototype
		if why := lab_ir_import_header(dir, h, regular, &visiting, &used, &facts); why != "" {
			return nil, nil, nil, lab_ir_import_error(c.root, d.pos, h, why)
		}
		for file in used do seen[file] = true
		for name, fact in facts {
			if prev, ok := all[name]; ok && (prev.arity != fact.arity || prev.result != fact.result || prev.params != fact.params) {
				return nil, nil, nil, lab_ir_import_error(c.root, d.pos, name, "conflicting C declarations")
			}
			all[name] = fact
		}
		for fn in ast.fns {
			if !fn.is_extern || fn.c_header != h do continue
			fact, ok := facts[fn.name]
			if !ok do return nil, nil, nil, lab_ir_import_error(c.root, fn.pos, fn.name, tprintf("missing prototype in %s", h))
			if fact.arity != len(fn.args) {
				return nil, nil, nil, lab_ir_import_error(c.root, fn.pos, fn.name, tprintf("%s:%d takes %d arguments; declared %d", fact.header, fact.line, fact.arity, len(fn.args)))
			}
			if want := lab_ir_result_spelling(fn.c_sig); fact.result != want {
				return nil, nil, nil, lab_ir_import_error(c.root, fn.pos, fn.name, tprintf("%s:%d returns %s; expected %s", fact.header, fact.line, fact.result, want))
			}
			for param, i in fn.c_sig.params {
				if want := lab_ir_spelling(param.resolved, param.c_type); fact.params[i] != want {
					return nil, nil, nil, lab_ir_import_error(c.root, fn.pos, fn.name, tprintf("%s:%d argument %d is %s; expected %s", fact.header, fact.line, i+1, fact.params[i], want))
				}
			}
			names[fn] = fn.name
		}
	}
	if len(narrow) != 0 {
		h := narrow[0]
		d := headers[h]
		for key in ([]string{"CPATH", "C_INCLUDE_PATH", "CCC_OVERRIDE_OPTIONS", "SLOPPY_CC"}) {
			if _, set := os.lookup_env(key, context.temp_allocator); set do return nil, nil, nil, lab_ir_import_error(c.root, d.pos, h, tprintf("unset %s to use the standard stdint.h", key))
		}
		for f in files {
			switch f.name {
			case "stdint.h", "bits", "sys", "gnu", "linux", "asm", "asm-generic":
			case:
				if !strings.has_suffix(f.name, ".h") || f.name in seen || f.name in covered do continue
			}
			return nil, nil, nil, lab_ir_import_error(c.root, d.pos, h, tprintf("move `%s` out of the root directory; it could shadow a system header", f.name))
		}
	}
	return
}

// What a package links that's built already, for the linker as it is, in the order of its `link` lines.
Lab_IR_Prebuilt :: struct {
	pkg:  ^Package,
	args: []Lab_IR_Arg,
}

// An object or an archive by its path, a library as `-lNAME`, where to look for one as `-LDIRECTORY`, or a part of one of the linker's other flags.
Lab_IR_Arg :: struct {
	text: string,
	link: string, // as the `link` line says it
	flag: bool,
}

// What a package links that's built already: an object or an archive by its path from the package, a library by name, and what pkg-config says a library takes
// to link. Each once. A C file is prepared instead, and `m` is in the link recipe anyway. What pkg-config says the library's headers need is for a C file
// that includes them, which is prepared with the package's flags alone.
@(private = "file")
lab_ir_prebuilt :: proc(pkg: ^Package, dir: string) -> (args: []Lab_IR_Arg, why: string) {
	out := make([dynamic]Lab_IR_Arg)
	add :: proc(out: ^[dynamic]Lab_IR_Arg, text, link: string) {
		for arg in out do if !arg.flag && arg.text == text do return
		append(out, Lab_IR_Arg{text = strings.clone(text), link = link})
	}
	for l in pkg.ast.links {
		if lab_ir_compiled(l.path) || l.path == "m" && len(l.defines) == 0 do continue
		if len(l.defines) != 0 do return nil, lab_ir_import_error(pkg, l.pos, l.path, "link a C file with defines, or a prebuilt object, archive or library without them")
		switch {
		case strings.has_suffix(l.path, ".o") || strings.has_suffix(l.path, ".a"):
			if lab_ir_is_std(pkg) && (lab_ll_sigs != nil || kit_makes_std) do continue // nothing's linked, for a page or as a kit's made
			whole, _ := filepath.clean(aprintf("%s/%s", dir, l.path), context.allocator)
			if !path_exists(whole) || path_is_dir(whole) {
				return nil, lab_ir_is_std(pkg) ? lab_ir_say_lacking(pkg, l.path) : lab_ir_wrong(pkg, l.pos, l.path, "there's no such file to link")
			}
			if strings.has_suffix(l.path, ".a") && !lab_ir_import_archive(whole) do return nil, lab_ir_import_error(pkg, l.pos, l.path, "isn't an archive (`!<arch>`), such as a linker script, and linking one isn't supported yet")
			add(&out, whole, l.path)
		case strings.has_prefix(l.path, "pkg:"):
			name := l.path[len("pkg:"):]
			for arg in pkg_config({name}, pkg_config_needs(name)) {
				switch {
				case strings.has_prefix(arg, "-I"), strings.has_prefix(arg, "-D"):
				case strings.has_prefix(arg, "-l"), strings.has_prefix(arg, "-L"), strings.has_prefix(arg, "/"): add(&out, arg, l.path)
				case arg == "-pthread": add(&out, "-lpthread", l.path)
				case strings.has_prefix(arg, "-Wl,"): for part in strings.split(arg[len("-Wl,"):], ",") do append(&out, Lab_IR_Arg{strings.clone(part), l.path, true})
				case: return nil, lab_ir_import_error(pkg, l.pos, l.path, tprintf("pkg-config says it takes `%s`, which isn't supported yet", arg))
				}
			}
		case:
			add(&out, tprintf("-l%s", l.path), l.path)
		}
	}
	return out[:], ""
}

// Whether something else that a package links may define what its headers declare and none of its prepared C does: what's built already, where the linker says
// if nothing does, or C that couldn't be compiled here.
lab_ir_has_more :: proc(pkg: ^Package, facts: ^Lab_IR_Facts) -> bool {
	for l in pkg.ast.links do if !lab_ir_compiled(l.path) && l.path != "m" do return true
	return facts.partial[pkg]
}

// Whether a package's header goes with one of its links: the only link, the same name, or a header the C file includes.
kit_belongs :: proc(source, header: string, links: int) -> bool {
	if links == 1 || filepath.stem(source) == filepath.stem(header) do return true
	text, err := os.read_entire_file(source, context.temp_allocator)
	return err == nil && strings.contains(string(text), tprintf("\"%s\"", filepath.base(header)))
}

// Whether a C file this package links, with no header of its own that goes with it, is linked by another package that has one, as one of
// the program's C files and its header can be a package's and the root links it too. That package's preparation is the file's.
@(private = "file")
lab_ir_linked_elsewhere :: proc(pkg: ^Package, l: Link_Decl, dir: string, declared: []string) -> bool {
	links :: proc(ast: ^File_AST) -> (n: int) {
		for other in ast.links do if lab_ir_compiled(other.path) do n += 1
		return
	}
	source, _ := filepath.clean(tprintf("%s/%s", dir, l.path), context.temp_allocator)
	for h in declared do if path_exists(h) && kit_belongs(source, h, links(pkg.ast)) do return false
	everyone := make([dynamic]^Package, context.temp_allocator)
	append(&everyone, c.root)
	for other in c.packages do if other != c.root && !lab_ir_is_std(other) do append(&everyone, other)
	for other in everyone {
		if other == pkg do continue
		other_dir, err := absolute_path(other == c.root ? root_package_dir() : other.dir)
		if err != nil do continue
		for theirs in other.ast.links {
			if theirs_path, _ := filepath.clean(tprintf("%s/%s", other_dir, theirs.path), context.temp_allocator); theirs_path != source do continue
			for h in other.ast.includes {
				whole, _ := filepath.clean(tprintf("%s/%s", other_dir, h), context.temp_allocator)
				if path_exists(whole) && kit_belongs(source, whole, links(other.ast)) do return true
			}
		}
	}
	return false
}
