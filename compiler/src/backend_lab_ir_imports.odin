#+build !wasi
package sloppy

import "core:os"
import "core:strings"

lab_ir_import_error :: proc(pkg: ^Package, pos: Pos, what, why: string) -> string {
	return aprintf("%s:%d:%d: `%s`: %s", path_at(pkg.file, pos.offset), pos.line, pos.col, what, why)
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
lab_ir_import_identifier :: proc(name: string) -> bool {
	if !is_c_name(name) || name[0] == '_' || strings.has_suffix(name, "_t") do return false
	for b in transmute([]u8)name do if 'A' <= b && b <= 'Z' do return false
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
	       !path_exists(tprintf("/usr/include/x86_64-linux-gnu/%s", name))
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

// Fixed Linux x86-64 stdint ABI. As with checked externs in C, the header
// is the contract; the linker resolves symbols and the archive must honour it.
lab_ir_imports :: proc() -> (names: map[^Fn_Decl]string, archives: []string, err: string) {
	ast := c.user_ast
	for pkg in c.packages {
		if pkg != c.root && (pkg.lib != nil || pkg.file != nil && strings.has_prefix(pkg.file.path, "<")) do continue
		for d in pkg.ast.types {
			if d.kind == .Foreign || d.c_header != "" || d.c_struct != nil || d.c_number != "" {
				return nil, nil, lab_ir_import_error(pkg, d.pos, d.name, "IR imports support only plain functions, not foreign types")
			}
		}
		if pkg == c.root do continue
		why :: "put checked externs and archive links in the root package"
		for d in pkg.ast.fns do if d.is_extern do return nil, nil, lab_ir_import_error(pkg, d.pos, d.name, why)
		for l in pkg.ast.links do return nil, nil, lab_ir_import_error(pkg, l.pos, l.path, why)
		if len(pkg.ast.includes) > 0 do return nil, nil, lab_ir_empty_extern(pkg, pkg.ast.includes[0])
	}
	if len(ast.includes) == 0 && len(ast.links) == 0 do return
	dir, dir_err := absolute_path(root_package_dir())
	if dir_err != nil do return nil, nil, "cannot find the root package directory for IR imports"
	files, list_err := read_directory(dir, context.temp_allocator)
	if list_err != nil do return nil, nil, aprintf("cannot read IR imports in %s", dir)
	regular := make(map[string]bool, context.temp_allocator)
	for f in files do regular[f.name] = f.type == .Regular
	linked := make([dynamic]string)
	for l in ast.links {
		path := aprintf("%s/%s", dir, l.path)
		if len(l.defines) != 0 || strings.has_prefix(l.path, "pkg:") || !strings.has_suffix(l.path, ".a") || !regular[l.path] || !lab_ir_import_archive(path) {
			return nil, nil, lab_ir_import_error(c.root, l.pos, l.path, "link a prebuilt .a archive in the root directory, without defines")
		}
		add_once(&linked, path)
	}
	archives = linked[:]
	headers := make(map[string]^Fn_Decl, context.temp_allocator)
	for d in ast.fns {
		if !d.is_extern do continue
		if !lab_ir_import_signature(d) {
			return nil, nil, lab_ir_import_error(c.root, d.pos, d.name, "use a checked, non-blocking extern with up to six int, cint or string arguments and an int, cint, string, string? or void result")
		}
		if !lab_ir_import_identifier(d.name) || strings.has_prefix(d.name, "lab_") || strings.has_prefix(d.name, "sl_") || strings.has_prefix(d.name, "fn_") {
			return nil, nil, lab_ir_import_error(c.root, d.pos, d.name, "use a non-reserved lower-case C name such as native_bump")
		}
		if len(archives) == 0 do return nil, nil, lab_ir_import_error(c.root, d.pos, d.name, "link a prebuilt .a archive")
		if d.c_header not_in headers do headers[d.c_header] = d
	}
	names = make(map[^Fn_Decl]string)
	all: map[string]Lab_IR_Prototype
	seen: map[string]bool
	for h in ast.includes {
		d := headers[h]
		if d == nil do return nil, nil, lab_ir_empty_extern(c.root, h)
		visiting, used: map[string]bool
		facts: map[string]Lab_IR_Prototype
		if why := lab_ir_import_header(dir, h, regular, &visiting, &used, &facts); why != "" {
			return nil, nil, lab_ir_import_error(c.root, d.pos, h, why)
		}
		for file in used do seen[file] = true
		for name, fact in facts {
			if prev, ok := all[name]; ok && (prev.arity != fact.arity || prev.result != fact.result || prev.params != fact.params) {
				return nil, nil, lab_ir_import_error(c.root, d.pos, name, "conflicting C declarations")
			}
			all[name] = fact
		}
		for fn in ast.fns {
			if !fn.is_extern || fn.c_header != h do continue
			fact, ok := facts[fn.name]
			if !ok do return nil, nil, lab_ir_import_error(c.root, fn.pos, fn.name, tprintf("missing prototype in %s", h))
			if fact.arity != len(fn.args) {
				return nil, nil, lab_ir_import_error(c.root, fn.pos, fn.name, tprintf("%s:%d takes %d arguments; declared %d", fact.header, fact.line, fact.arity, len(fn.args)))
			}
			if want := lab_ir_result_spelling(fn.c_sig); fact.result != want {
				return nil, nil, lab_ir_import_error(c.root, fn.pos, fn.name, tprintf("%s:%d returns %s; expected %s", fact.header, fact.line, fact.result, want))
			}
			for param, i in fn.c_sig.params {
				if want := lab_ir_spelling(param.resolved, param.c_type); fact.params[i] != want {
					return nil, nil, lab_ir_import_error(c.root, fn.pos, fn.name, tprintf("%s:%d argument %d is %s; expected %s", fact.header, fact.line, i+1, fact.params[i], want))
				}
			}
			names[fn] = fn.name
		}
	}
	if len(ast.includes) != 0 {
		h := ast.includes[0]
		d := headers[h]
		for key in ([]string{"CPATH", "C_INCLUDE_PATH", "CCC_OVERRIDE_OPTIONS", "SLOPPY_CC"}) {
			if _, set := os.lookup_env(key, context.temp_allocator); set do return nil, nil, lab_ir_import_error(c.root, d.pos, h, tprintf("unset %s to use the standard stdint.h", key))
		}
		for f in files {
			switch f.name {
			case "stdint.h", "bits", "sys", "gnu", "linux", "asm", "asm-generic":
			case:
				if !strings.has_suffix(f.name, ".h") || f.name in seen do continue
			}
			return nil, nil, lab_ir_import_error(c.root, d.pos, h, tprintf("move `%s` out of the root directory; it could shadow a system header", f.name))
		}
	}
	return
}
